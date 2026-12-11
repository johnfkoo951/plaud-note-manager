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

/// Runs only for the transient, hidden recovery WebView.
///
/// This mirrors Plaud Web's own account-session fallback: a rejected rotating
/// workspace refresh token is replaced through the still-live HttpOnly account
/// session.  The account cookies never cross the WebKit boundary; only the new
/// workspace access/refresh pair is posted to native code and mirrored into the
/// exact namespaced localStorage entry.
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
    if (!userId && !isV4) throw new Error("account_session_missing");

    const listKey = `pld_${userId}:workspaceList`;
    const rawList = isV4
      ? (sessionWorkspace && Array.isArray(sessionWorkspace.list) ? sessionWorkspace.list : [])
      : parseStored(localStorage.getItem(listKey));
    const workspaceList = Array.isArray(rawList)
      ? rawList
      : (rawList && typeof rawList === "object" ? [rawList] : []);
    let workspaceId = isV4
      ? scalar(sessionWorkspace && sessionWorkspace.currentId)
      : scalar(parseStored(localStorage.getItem(`pld_${userId}:currentWorkspaceId`)));
    if (!workspaceId && workspaceList.length === 1) {
      workspaceId = String(
        workspaceList[0].workspaceId ?? workspaceList[0].workspace_id ?? ""
      );
    }
    if (!workspaceId) throw new Error("workspace_missing");

    let index = workspaceList.findIndex((entry) => String(
      entry && (entry.workspaceId ?? entry.workspace_id ?? "")
    ) === workspaceId);
    if (index < 0) throw new Error("workspace_missing");
    const current = workspaceList[index] || {};
    // 4.0 sends `pld_DEVICE_ID` as x-device-id; 3.x used `pld_USER_TAG`.
    const deviceId = scalar(parseStored(localStorage.getItem("pld_DEVICE_ID")))
      || scalar(parseStored(localStorage.getItem("pld_USER_TAG")));
    if (!deviceId) throw new Error("device_id_missing");

    let domain = normalizeDomain(
      current.domain ?? current.apiDomain ?? current.api_domain
      ?? scalar(parseStored(localStorage.getItem("pld_plaud_user_api_domain")))
    );
    const timezone = Intl.DateTimeFormat().resolvedOptions().timeZone || "Asia/Seoul";
    const commonHeaders = {
      "accept": "application/json, text/plain, */*",
      "content-type": "application/json",
      "app-language": "en",
      "app-platform": "web",
      "edit-from": "web",
      "timezone": timezone,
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

    const refreshAccount = async () => {
      for (let attempt = 0; attempt < 3; attempt += 1) {
        const response = await fetch("https://api.plaud.ai/auth/refresh-user-token", {
          method: "POST",
          headers: commonHeaders,
          credentials: "include", redirect: "error", signal: abortController.signal,
          body: "{}"
        });
        const body = await readBody(response);
        if (businessOK(response, body)) return true;
        const code = Number(body.status ?? 0);
        if (authRejected(response, body)) throw new Error("account_session_expired");
        if (response.status !== 409 && code !== -4302) throw new Error("account_refresh_unavailable");
        await sleep(1000);
      }
      throw new Error("account_refresh_busy");
    };

    let result = await requestWorkspacePair();
    if (Number(result.body.status) === -302) {
      const moved = result.body.data && result.body.data.domains
        && result.body.data.domains.api;
      if (moved) {
        domain = normalizeDomain(moved);
        result = await requestWorkspacePair();
      }
    }
    if (!businessOK(result.response, result.body)) {
      if (!authRejected(result.response, result.body)) throw new Error("workspace_token_unavailable");
      await refreshAccount();
      result = await requestWorkspacePair();
      if (Number(result.body.status) === -302) {
        const moved = result.body.data && result.body.data.domains
          && result.body.data.domains.api;
        if (moved) {
          domain = normalizeDomain(moved);
          result = await requestWorkspacePair();
        }
      }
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
    if (isV4) {
      // Mirror the rotated pair into 4.0's own shape so the page keeps working.
      const store = parseStored(localStorage.getItem("pld_session.tokens")) || {};
      store.byWsId = store.byWsId && typeof store.byWsId === "object" ? store.byWsId : {};
      store.byWsId[workspaceId] = Object.assign({}, store.byWsId[workspaceId] || {}, {
        token: accessToken.trim(),
        tokenType: "Bearer",
        expiresAt: next.expiresAt,
        refreshToken: refreshToken.trim(),
        refreshExpiresAt: next.refreshExpiresAt
      });
      localStorage.setItem("pld_session.tokens", JSON.stringify(store));
    } else {
      workspaceList[index] = next;
      localStorage.setItem(listKey, JSON.stringify(workspaceList));
    }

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
      workspaceList: JSON.stringify([next])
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
