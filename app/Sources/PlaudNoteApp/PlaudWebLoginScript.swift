import Foundation

let plaudAuthCaptureScript = #"""
(() => {
  if (window.__plaudAuthCaptureInstalled) { return; }
  window.__plaudAuthCaptureInstalled = true;
  const captureGeneration = window.__plaudNativeCaptureGeneration;
  const isPlaudAPI = (rawURL) => {
    try {
      const url = new URL(String(rawURL || ""), window.location.href);
      return url.protocol === "https:" && !url.username && !url.password
        && (!url.port || url.port === "443")
        && /^api(?:-[a-z0-9-]+)?\.plaud\.ai$/i.test(url.hostname);
    } catch (_) {
      return false;
    }
  };
  const post = (url, headers) => {
    try {
      const rawURL = String(url || "");
      if (!isPlaudAPI(rawURL)
          || window.__plaudNativeCaptureGeneration !== captureGeneration) { return; }
      window.webkit.messageHandlers.plaudAuthCapture.postMessage({
        kind: "capture", generation: captureGeneration,
        url: rawURL,
        headers: headers || {}
      });
    } catch (_) {}
  };
  const headersObject = (headers) => {
    const out = {};
    if (!headers) { return out; }
    try {
      if (headers instanceof Headers) {
        headers.forEach((value, key) => { out[String(key).toLowerCase()] = String(value); });
        return out;
      }
      if (Array.isArray(headers)) {
        headers.forEach((pair) => {
          if (pair && pair.length >= 2) { out[String(pair[0]).toLowerCase()] = String(pair[1]); }
        });
        return out;
      }
      Object.keys(headers).forEach((key) => { out[String(key).toLowerCase()] = String(headers[key]); });
    } catch (_) {}
    return out;
  };
  const originalFetch = window.fetch;
  window.fetch = function(input, init) {
    const inputHeaders = input && input.headers ? headersObject(input.headers) : {};
    const initHeaders = init && init.headers ? headersObject(init.headers) : {};
    const url = typeof input === "string" ? input : input && input.url;
    post(url, Object.assign({}, inputHeaders, initHeaders));
    return originalFetch.apply(this, arguments);
  };
  const originalOpen = XMLHttpRequest.prototype.open;
  const originalSetRequestHeader = XMLHttpRequest.prototype.setRequestHeader;
  const originalSend = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.open = function(method, url) {
    this.__plaudAuthURL = url;
    this.__plaudAuthHeaders = {};
    return originalOpen.apply(this, arguments);
  };
  XMLHttpRequest.prototype.setRequestHeader = function(key, value) {
    this.__plaudAuthHeaders[String(key).toLowerCase()] = String(value);
    return originalSetRequestHeader.apply(this, arguments);
  };
  XMLHttpRequest.prototype.send = function() {
    post(this.__plaudAuthURL, this.__plaudAuthHeaders);
    return originalSend.apply(this, arguments);
  };
})();
"""#

/// Mints a workspace pair that belongs to the CLI alone.
///
/// Runs in the hidden recovery WebView and, right after a person signs in, in
/// the login window. It does what Plaud Web does when its own refresh fails:
/// asks for a fresh pair through the HttpOnly account session
/// (`/user-app/auth/workspace/token/{wid}`). The account cookies never cross
/// the WebKit boundary; only the new pair is posted to native code.
///
/// The pair is NOT written back into the page's storage. Plaud 4.0 rotates
/// refresh tokens and retires a family when a stale member is reused, so a
/// page and the CLI sharing one family cancel each other (the -420 of
/// 2026-12-13). The page keeps its own family; the CLI gets this one.
///
/// `expectedWorkspaceId` / `expectedDomain` (callAsyncJavaScript arguments)
/// come from the signed-in request native code just saw; empty means "read
/// the page's session store" (silent recovery).
///
/// Plaud 4.0 keeps a workspace family only while its login's 24-hour account
/// token is alive (observed 12-13 and 12-17: each family died about a day
/// after that token was last renewed). `refreshAccountFirst` renews that token
/// before minting, which is how the app keeps the CLI's family alive.
///
/// When the account token has already lapsed, the page renews it on its own
/// as it boots. Renewing it from here at the same moment races the page, and
/// the loser can look like an expired login, so the page gets the first turn.
let plaudAccountSessionRecoveryScript = #"""
(async () => {
  const bridge = window.webkit && window.webkit.messageHandlers
    && window.webkit.messageHandlers.plaudAuthCapture;
  const captureGeneration = window.__plaudNativeCaptureGeneration;
  const currentGeneration = () => window.__plaudNativeCaptureGeneration === captureGeneration;
  const abortController = new AbortController();
  window.__plaudRecoveryAbort = abortController;
  const status = (state, detail) => {
    if (!currentGeneration()) return;
    try { bridge.postMessage({ kind: "recoveryStatus", generation: captureGeneration,
                              status: state, detail: detail || "" }); }
    catch (_) {}
  };
  const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
  const parseStored = (raw) => {
    if (raw === null || raw === undefined) return null;
    let value = raw;
    for (let i = 0; i < 3 && typeof value === "string"; i += 1) {
      const text = value.trim();
      if (!text) return "";
      try { value = JSON.parse(text); } catch (_) { break; }
    }
    return value;
  };
  const scalar = (value) => {
    if (typeof value === "string") return value.trim();
    if (!value || typeof value !== "object") return "";
    const candidate = value.value ?? value.data ?? value.id
      ?? value.deviceId ?? value.device_id ?? value.userId ?? value.user_id;
    return typeof candidate === "string" ? candidate.trim() : "";
  };
  const normalizeDomain = (raw) => {
    const value = String(raw || "https://api.plaud.ai").trim();
    const url = new URL(value.includes("://") ? value : `https://${value}`);
    if (url.protocol !== "https:" || url.username || url.password
        || (url.port && url.port !== "443") || url.search || url.hash
        || (url.pathname !== "/" && url.pathname !== "")
        || !/^api(?:-[a-z0-9-]+)?\.plaud\.ai$/i.test(url.hostname)) {
      throw new Error("workspace_domain_untrusted");
    }
    return url.origin;
  };
  const readBody = async (response) => {
    try { return await response.json(); } catch (_) { return {}; }
  };
  const businessOK = (response, body) => response.ok
    && (body.status === 0 || body.status === "0" || body.status === undefined);
  // These rejection codes match core.client.PlaudAPIError. Other failures,
  // including rate limits and unavailable services, cannot prove expiry.
  const authRejected = (response, body) => response.status === 401 || response.status === 403
    || [-419, 419, -420, 420].includes(Number(body.status));

  try {
    status("starting", "Refreshing the saved Plaud account session…");
    // Plaud Web 4.0 (Dec 2026) moved the workspace pairs to
    // `pld_session.tokens` and the workspace list to `pld_session.workspace`.
    const sessionTokens = parseStored(localStorage.getItem("pld_session.tokens"));
    const sessionWorkspace = parseStored(localStorage.getItem("pld_session.workspace"));
    const isV4 = !!(sessionTokens && typeof sessionTokens === "object"
      && sessionTokens.byWsId && typeof sessionTokens.byWsId === "object");
    const userId = scalar(parseStored(localStorage.getItem("pld_userId")));
    const hintedWorkspace = typeof expectedWorkspaceId === "string" ? expectedWorkspaceId.trim() : "";
    const hintedDomain = typeof expectedDomain === "string" ? expectedDomain.trim() : "";
    if (!userId && !isV4 && !hintedWorkspace) throw new Error("account_session_missing");

    const listKey = `pld_${userId}:workspaceList`;
    const rawList = isV4
      ? (sessionWorkspace && Array.isArray(sessionWorkspace.list) ? sessionWorkspace.list : [])
      : parseStored(localStorage.getItem(listKey));
    const workspaceList = Array.isArray(rawList)
      ? rawList
      : (rawList && typeof rawList === "object" ? [rawList] : []);
    let workspaceId = hintedWorkspace || (isV4
      ? scalar(sessionWorkspace && sessionWorkspace.currentId)
      : scalar(parseStored(localStorage.getItem(`pld_${userId}:currentWorkspaceId`))));
    if (!workspaceId && workspaceList.length === 1) {
      workspaceId = String(
        workspaceList[0].workspaceId ?? workspaceList[0].workspace_id ?? ""
      );
    }
    if (!workspaceId) throw new Error("workspace_missing");

    let index = workspaceList.findIndex((entry) => String(
      entry && (entry.workspaceId ?? entry.workspace_id ?? "")
    ) === workspaceId);
    if (index < 0 && !hintedWorkspace) throw new Error("workspace_missing");
    const current = (index >= 0 && workspaceList[index]) || {};
    // 4.0 sends `pld_DEVICE_ID` as x-device-id; 3.x used `pld_USER_TAG`.
    const deviceId = scalar(parseStored(localStorage.getItem("pld_DEVICE_ID")))
      || scalar(parseStored(localStorage.getItem("pld_USER_TAG")));
    if (!deviceId) throw new Error("device_id_missing");

    let domain = normalizeDomain(
      hintedDomain || current.domain || current.apiDomain || current.api_domain
      || scalar(parseStored(localStorage.getItem("pld_plaud_user_api_domain")))
    );
    const timezone = Intl.DateTimeFormat().resolvedOptions().timeZone || "Asia/Seoul";
    const commonHeaders = {
      "accept": "application/json, text/plain, */*",
      "content-type": "application/json",
      "app-language": "en",
      "app-platform": "web",
      "edit-from": "web",
      "timezone": timezone,
      "x-timezone-iana": timezone,
      "x-device-id": deviceId
    };

    const requestWorkspacePair = async () => {
      const url = `${domain}/user-app/auth/workspace/token/${encodeURIComponent(workspaceId)}`;
      const response = await fetch(url, {
        method: "POST",
        headers: commonHeaders,
        credentials: "include", redirect: "error", signal: abortController.signal,
        body: "{}"
      });
      const body = await readBody(response);
      return { response, body, url };
    };

    // Plaud Web sends account requests to the region domain it stored for
    // this login (e.g. api-apne1), not to the global host; the global host
    // may answer with a -302 region switch instead of renewing.
    let accountDomain = (() => {
      try {
        const stored = parseStored(localStorage.getItem("pld_plaud_user_api_domain"));
        const raw = stored && typeof stored === "object" ? stored.domain : stored;
        return normalizeDomain(raw || "https://api.plaud.ai");
      } catch (_) {
        return "https://api.plaud.ai";
      }
    })();
    const refreshAccount = async () => {
      let regionHops = 0;
      for (let attempt = 0; attempt < 3; attempt += 1) {
        const response = await fetch(`${accountDomain}/auth/refresh-user-token`, {
          method: "POST",
          headers: commonHeaders,
          credentials: "include", redirect: "error", signal: abortController.signal,
          body: "{}"
        });
        const body = await readBody(response);
        if (businessOK(response, body)) return true;
        const code = Number(body.status ?? 0);
        if (code === -302) {
          const moved = body.data && ((body.data.domains && body.data.domains.api) || body.data.domain);
          if (!moved || regionHops >= 1) throw new Error("account_refresh_unavailable");
          regionHops += 1;
          accountDomain = normalizeDomain(moved);
          attempt -= 1;
          continue;
        }
        if (authRejected(response, body)) throw new Error("account_session_expired");
        if (response.status !== 409 && code !== -4302) throw new Error("account_refresh_unavailable");
        await sleep(1000);
      }
      throw new Error("account_refresh_busy");
    };

    // The page records its account token's end in `pld_session.meta` when it
    // renews it (seconds since the epoch).
    const pageAccountTokenEnd = () => {
      const meta = parseStored(localStorage.getItem("pld_session.meta"));
      const end = meta && typeof meta === "object" ? Number(meta.ut_expire_at) : NaN;
      return Number.isFinite(end) ? end * 1000 : 0;
    };
    const waitForPageAccountRenewal = async (ms) => {
      for (let polls = Math.ceil(ms / 500); polls > 0; polls -= 1) {
        if (pageAccountTokenEnd() > Date.now() + 60000) return true;
        await sleep(500);
      }
      return pageAccountTokenEnd() > Date.now() + 60000;
    };
    const requestFollowingDomain = async () => {
      let attempt = await requestWorkspacePair();
      if (Number(attempt.body.status) === -302) {
        const moved = attempt.body.data && attempt.body.data.domains
          && attempt.body.data.domains.api;
        if (moved) {
          domain = normalizeDomain(moved);
          attempt = await requestWorkspacePair();
        }
      }
      return attempt;
    };

    const renewFirst = typeof refreshAccountFirst !== "undefined" && refreshAccountFirst === true;
    if (renewFirst) await refreshAccount();
    let result = await requestFollowingDomain();
    if (!businessOK(result.response, result.body)) {
      if (!authRejected(result.response, result.body)) throw new Error("workspace_token_unavailable");
      if (await waitForPageAccountRenewal(8000)) {
        result = await requestFollowingDomain();
      }
    }
    if (!businessOK(result.response, result.body) && authRejected(result.response, result.body)) {
      try {
        await refreshAccount();
      } catch (error) {
        // A rejection here can mean the page renewed first and moved the
        // renewal cookie on. Only a login that still fails after that is gone.
        const code = error && error.message ? String(error.message) : "";
        if (code !== "account_session_expired" || !(await waitForPageAccountRenewal(4000))) throw error;
      }
      result = await requestFollowingDomain();
    }
    if (!businessOK(result.response, result.body)) {
      throw new Error(authRejected(result.response, result.body)
        ? "account_session_expired" : "workspace_token_unavailable");
    }

    const data = result.body.data || {};
    const accessToken = data.workspace_token ?? data.access_token ?? data.workspaceToken;
    const refreshToken = data.refresh_token ?? data.refreshToken;
    if (typeof accessToken !== "string" || !accessToken.trim()
        || typeof refreshToken !== "string" || !refreshToken.trim()) {
      throw new Error("workspace_pair_missing");
    }
    const now = Date.now();
    const accessSeconds = Number(data.expires_in ?? data.expiresIn ?? 86400);
    const refreshSeconds = Number(data.refresh_expires_in ?? data.refreshExpiresIn ?? 0);
    if (!currentGeneration()) return { status: "cancelled" };
    const next = Object.assign({}, current, {
      workspaceId,
      workspaceToken: accessToken.trim(),
      expiresAt: now + Math.max(accessSeconds, 1) * 1000,
      refreshToken: refreshToken.trim(),
      refreshExpiresAt: Number.isFinite(refreshSeconds) && refreshSeconds > 0
        ? now + refreshSeconds * 1000 : null,
      domain
    });
    // Never inherit an earlier pair's expiry (including snake_case aliases).
    delete next.refresh_expires_at;
    delete next.refresh_expires_in;
    delete next.refreshExpiresIn;
    delete next.refresh_token;
    // Deliberately not mirrored into the page's storage (see above).

    bridge.postMessage({
      kind: "recoveryCapture", generation: captureGeneration,
      url: result.url,
      headers: {
        "authorization": `bearer ${accessToken.trim()}`,
        "x-device-id": deviceId,
        "app-language": "en",
        "app-platform": "web",
        "edit-from": "web",
        "timezone": timezone
      },
      workspaceList: JSON.stringify([next]),
      credentialSource: "app_mint"
    });
    status("ok", "Plaud account session issued a fresh workspace credential.");
    return { status: "ok" };
  } catch (error) {
    const code = error && error.message ? String(error.message) : "recovery_failed";
    const needsLogin = code === "account_session_expired";
    status(needsLogin ? "needsLogin" : "deferred", code);
    return { status: needsLogin ? "needsLogin" : "deferred", detail: code };
  }
})()
"""#
