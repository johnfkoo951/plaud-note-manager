from __future__ import annotations

import time
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from pathlib import Path

from pydantic import AliasChoices, BaseModel, ConfigDict, Field, ValidationError

from cli.onboard import DEFAULTS

from .auth_status import _decode_jwt_payload, auth_rejected_at
from .client import PlaudAPIError, PlaudClient
from .config import PlaudConfig, resolve_env_path
from .secret_store import (
    CredentialStoreError,
    credential_lock,
    load_credential_values,
    update_credential_values,
)
from .ws_refresh import (
    CREDENTIAL_SOURCES,
    SOURCE_APP_MINT,
    SOURCE_WEB_PAGE,
    _normalize_epoch_seconds,
    credential_env_updates,
)


class WebAuthCapture(BaseModel):
    model_config = ConfigDict(extra="ignore", frozen=True, populate_by_name=True)

    authorization: str | None = None
    x_device_id: str | None = Field(
        default=None,
        validation_alias=AliasChoices("x_device_id", "x-device-id", "xDeviceID"),
    )
    x_pld_user: str | None = Field(
        default=None,
        validation_alias=AliasChoices("x_pld_user", "x-pld-user", "xPldUser"),
    )
    cookie: str | None = None
    x_pld_tag: str | None = Field(
        default=None,
        validation_alias=AliasChoices("x_pld_tag", "x-pld-tag", "xPldTag"),
    )
    base_url: str | None = None
    app_language: str | None = Field(
        default=None,
        validation_alias=AliasChoices("app_language", "app-language", "appLanguage"),
    )
    app_platform: str | None = Field(
        default=None,
        validation_alias=AliasChoices("app_platform", "app-platform", "appPlatform"),
    )
    edit_from: str | None = Field(
        default=None,
        validation_alias=AliasChoices("edit_from", "edit-from", "editFrom"),
    )
    origin: str | None = None
    referer: str | None = None
    timezone: str | None = None
    # Raw web.plaud.ai localStorage `workspaceList` JSON. Carries the workspace
    # *refresh* token, which never appears in request headers — capturing it
    # here is what arms automatic refresh from a single embedded login.
    workspace_list: str | None = Field(
        default=None,
        validation_alias=AliasChoices("workspace_list", "workspaceList"),
    )
    # `app_mint`: the app asked Plaud for a pair of the CLI's own (cookie mint
    # on the app's account session). `web_page`: the pair the web page itself
    # holds (legacy; the page keeps rotating it). Missing = legacy capture.
    credential_source: str | None = Field(
        default=None,
        validation_alias=AliasChoices("credential_source", "credentialSource"),
    )
    # When the app's Plaud account session ends (`pld_urt` cookie expiry,
    # epoch seconds). Metadata only — the cookie never leaves WebKit.
    account_session_expires_at: int | None = Field(
        default=None,
        validation_alias=AliasChoices("account_session_expires_at", "accountSessionExpiresAt"),
    )


@dataclass(frozen=True, slots=True)
class WebAuthResult:
    status: str
    detail: str = ""
    cookie_captured: bool = False
    auto_refresh_armed: bool = False  # workspace refresh token captured + stored


CaptureInput = WebAuthCapture | Mapping[str, str | None]
# Probes the assembled candidate values; returns "ok" | "rejected" | "unreachable".
LiveValidator = Callable[[Mapping[str, str]], str]


def _clean(value: str | None) -> str | None:
    if value is None:
        return None
    stripped = value.strip()
    return stripped or None


def _parse_capture(capture: CaptureInput) -> WebAuthCapture | WebAuthResult:
    if isinstance(capture, WebAuthCapture):
        return capture
    try:
        return WebAuthCapture.model_validate(capture)
    except ValidationError as exc:
        return WebAuthResult("invalid_payload", exc.errors()[0]["msg"])


def _write_env(
    values: Mapping[str, str],
    env_path: Path,
    *,
    workspace_list_json: str | None = None,
    retire_auth_rejection: bool = True,
    credential_source: str | None = None,
    account_session_expires_at: int | None = None,
) -> tuple[bool, str]:
    """Atomically save one WebKit credential generation.

    The captured access token has already passed a non-mutating API probe.  Do
    not consume the accompanying rotating refresh token merely to "prove" it:
    doing so leaves WebKit localStorage one generation behind Keychain and is
    the root of the recurring -420 loop.  A later real refresh rotates the
    Keychain generation; if another browser wins the chain first, the app's
    persistent account session can mint a new pair silently.
    """

    with credential_lock(env_path):
        existing = load_credential_values(env_path, already_locked=True)
        existing_refresh = existing.get("PLAUD_WS_REFRESH_TOKEN")
        stored_claims = _authorization_claims(existing.get("PLAUD_AUTHORIZATION", ""))
        captured_claims = _authorization_claims(values.get("PLAUD_AUTHORIZATION", ""))
        stored_iat = _numeric_claim(stored_claims, "iat")
        captured_iat = _numeric_claim(captured_claims, "iat")
        rejected_at = auth_rejected_at(existing.get("PLAUD_AUTHORIZATION"))
        stored_generation_rejected = bool(
            existing_refresh
            and rejected_at is not None
            and (stored_iat is None or rejected_at >= stored_iat)
        )
        captured_generation_is_newer = bool(
            existing_refresh
            and captured_iat is not None
            and (stored_iat is None or captured_iat > stored_iat)
        )
        # A pair minted for the CLI is a family of its own, validated just now:
        # it replaces whatever was stored, even a refresh that still works.
        dedicated_pair = credential_source == SOURCE_APP_MINT and bool(workspace_list_json)
        replace_workspace_refresh = (
            dedicated_pair or stored_generation_rejected or captured_generation_is_newer
        )
        updates = credential_env_updates(
            values,
            env_path,
            workspace_list_json=workspace_list_json,
            replace_workspace_refresh=replace_workspace_refresh,
            already_locked=True,
        )
        if stored_generation_rejected and "PLAUD_WS_REFRESH_TOKEN" not in updates:
            # A live access capture without a matching workspace candidate must
            # not leave the conclusively dead refresh token marked as ready.
            updates["PLAUD_WS_REFRESH_TOKEN"] = None
            updates["PLAUD_WS_REFRESH_EXPIRES_AT"] = None
        updates["PLAUD_CREDENTIAL_SOURCE"] = (
            credential_source if credential_source in CREDENTIAL_SOURCES else SOURCE_WEB_PAGE
        )
        if account_session_expires_at:
            updates["PLAUD_ACCOUNT_SESSION_EXPIRES_AT"] = str(account_session_expires_at)
        update_credential_values(
            updates,
            env_path,
            already_locked=True,
            retire_auth_rejection=retire_auth_rejection,
        )
        from .auth_journal import fingerprint, record
        from .ws_refresh import workspace_refresh_is_armed

        stored = load_credential_values(env_path, already_locked=True)
        token_present = workspace_refresh_is_armed(stored)
        record(
            "credential_installed",
            source=updates["PLAUD_CREDENTIAL_SOURCE"],
            replaced_refresh=replace_workspace_refresh,
            refresh=fingerprint(stored.get("PLAUD_WS_REFRESH_TOKEN")),
            auto_refresh_armed=token_present,
        )
        return token_present, ""


def _authorization_claims(authorization: str) -> Mapping[str, object]:
    token = authorization.strip()
    for prefix in ("bearer ", "Bearer "):
        if token.startswith(prefix):
            token = token[len(prefix) :].strip()
            break
    return _decode_jwt_payload(token) or {}


def _numeric_claim(claims: Mapping[str, object], key: str) -> int | None:
    value = claims.get(key)
    return int(value) if isinstance(value, (int, float)) else None


def _token_expired(authorization: str, *, now: int | None = None) -> bool:
    """True only when the captured JWT decodes AND its exp is in the past."""
    token = authorization
    for prefix in ("bearer ", "Bearer "):
        if token.startswith(prefix):
            token = token[len(prefix) :]
            break
    claims = _decode_jwt_payload(token.strip())
    if not claims:
        return False  # opaque token — let the live probe decide
    exp = claims.get("exp")
    now = int(time.time()) if now is None else now
    return isinstance(exp, (int, float)) and int(exp) <= now


def _default_live_validator(values: Mapping[str, str]) -> str:
    """Probe the candidate credentials in memory — Keychain is not read here."""
    cfg = PlaudConfig(
        base_url=values.get("PLAUD_BASE_URL", "https://api-apne1.plaud.ai"),
        authorization=values["PLAUD_AUTHORIZATION"],
        x_device_id=values["PLAUD_X_DEVICE_ID"],
        x_pld_user=values.get("PLAUD_X_PLD_USER", ""),
        x_pld_tag=values.get("PLAUD_X_PLD_TAG", ""),
        app_language=values.get("PLAUD_APP_LANGUAGE", "en"),
        app_platform=values.get("PLAUD_APP_PLATFORM", "web"),
        edit_from=values.get("PLAUD_EDIT_FROM", "web"),
        origin=values.get("PLAUD_ORIGIN", "https://web.plaud.ai"),
        referer=values.get("PLAUD_REFERER", "https://web.plaud.ai/"),
        timezone=values.get("PLAUD_TIMEZONE", "Asia/Seoul"),
        cookie=values.get("PLAUD_COOKIE", ""),
    )
    try:
        # 10s timeout keeps the app's 40s watchdog comfortable.
        with PlaudClient(
            cfg,
            timeout=10.0,
            # This credential is only a candidate. A rejection must not mark
            # the currently stored Keychain generation dead and trigger its
            # self-heal path.
            record_auth_rejections=False,
        ) as client:
            client.list_files(limit=1)
    except PlaudAPIError as exc:
        # HTTP 401/403 and Plaud's HTTP-200 business status -419 are genuine
        # auth rejection; 5xx and status-less network errors are inconclusive.
        return "rejected" if exc.is_auth_rejection else "unreachable"
    return "ok"


def import_web_auth(
    capture: CaptureInput,
    *,
    env_path: Path | None = None,
    live_validator: LiveValidator | None = None,
    validate_live: bool = True,
) -> WebAuthResult:
    """Validate-before-write: probe the candidate credentials in memory before
    replacing the atomic Keychain bundle — no rollback path needed."""
    env_path = resolve_env_path(env_path)
    parsed = _parse_capture(capture)
    if isinstance(parsed, WebAuthResult):
        return parsed

    required = {
        "authorization": _clean(parsed.authorization),
        "x_device_id": _clean(parsed.x_device_id),
    }
    missing = [key for key, value in required.items() if value is None]
    cookie = _clean(parsed.cookie)
    if missing:
        return WebAuthResult(
            "missing_required",
            "missing required Web Login fields: " + ", ".join(missing),
            cookie_captured=cookie is not None,
        )

    values = dict(DEFAULTS)
    if base_url := _clean(parsed.base_url):
        values["PLAUD_BASE_URL"] = base_url
    values["PLAUD_AUTHORIZATION"] = required["authorization"] or ""
    values["PLAUD_X_DEVICE_ID"] = required["x_device_id"] or ""
    if x_pld_user := _clean(parsed.x_pld_user):
        values["PLAUD_X_PLD_USER"] = x_pld_user
    if cookie:
        values["PLAUD_COOKIE"] = cookie

    optional = {
        "PLAUD_X_PLD_TAG": parsed.x_pld_tag,
        "PLAUD_APP_LANGUAGE": parsed.app_language,
        "PLAUD_APP_PLATFORM": parsed.app_platform,
        "PLAUD_EDIT_FROM": parsed.edit_from,
        "PLAUD_ORIGIN": parsed.origin,
        "PLAUD_REFERER": parsed.referer,
        "PLAUD_TIMEZONE": parsed.timezone,
    }
    for key, value in optional.items():
        if clean := _clean(value):
            values[key] = clean

    # Local expiry pre-check: an already-expired capture is a known rejection —
    # no network call, Keychain untouched.
    if _token_expired(values["PLAUD_AUTHORIZATION"]):
        return WebAuthResult(
            "live_auth_failed",
            "captured token is already expired — log in again",
            cookie_captured=cookie is not None,
        )

    workspace_list = _clean(parsed.workspace_list)
    if workspace_list:
        from .ws_refresh import parse_workspace_list, select_workspace_entry

        wid = _authorization_claims(values["PLAUD_AUTHORIZATION"]).get("wid")
        try:
            entry = select_workspace_entry(
                parse_workspace_list(workspace_list), wid=str(wid) if wid else None
            )
        except ValueError:
            entry = None
        if not wid or entry is None:
            return WebAuthResult(
                "invalid_payload",
                "workspace renewal capture does not match the access token; Keychain unchanged",
                cookie_captured=cookie is not None,
            )

    status = "ok"
    detail = "credentials refreshed from Plaud Web Login"
    if validate_live:
        verdict = (live_validator or _default_live_validator)(values)
        if verdict == "rejected":
            return WebAuthResult(
                "live_auth_failed",
                "Plaud rejected the captured credentials; Keychain unchanged",
                cookie_captured=cookie is not None,
            )
        if verdict == "unreachable":
            return WebAuthResult(
                "live_check_unavailable",
                "could not verify the captured credentials; Keychain unchanged — check your network",
                cookie_captured=cookie is not None,
            )

    try:
        armed, refresh_detail = _write_env(
            values,
            env_path,
            workspace_list_json=workspace_list,
            retire_auth_rejection=status == "ok",
            credential_source=_clean(parsed.credential_source),
            account_session_expires_at=_normalize_epoch_seconds(parsed.account_session_expires_at),
        )
    except (OSError, CredentialStoreError) as exc:
        return WebAuthResult("write_failed", str(exc), cookie_captured=cookie is not None)

    if armed and status == "ok":
        detail += " — automatic renewal captured and stored in macOS Keychain"
    elif status == "ok":
        detail += " — connected, but automatic renewal is not ready"
        if refresh_detail:
            detail += f" ({refresh_detail})"
    return WebAuthResult(
        status, detail, cookie_captured=cookie is not None, auto_refresh_armed=armed
    )
