"""Plaud 4.0 credential lifecycle (v0.9): fixed refresh-family horizon, 4.0
request headers, CLI-owned minted pairs, and the app login session horizon."""

from __future__ import annotations

import json
import time
from pathlib import Path

import httpx
import pytest
from typer.testing import CliRunner

import core.ws_refresh as ws_mod
from cli.main import app
from core.auth_status import auth_status, record_auth_rejection
from core.config import read_env_file
from core.web_auth import import_web_auth
from core.ws_refresh import (
    RefreshResult,
    apply_refresh_result,
    parse_workspace_list,
    refresh_token_horizon,
    refresh_workspace_token,
    workspace_request_headers,
)
from tests.test_auth_status import _make_jwt
from tests.test_ws_refresh import NOW, _clear_plaud_env, _fake_post, _seed_env

FAMILY_END = NOW + 29 * 86_400


def _refresh_jwt(exp: int, jti: str) -> str:
    return _make_jwt({"exp": exp, "iat": NOW, "jti": jti, "wid": "ws_abc"})


# ------------------------------------------------------- fixed family horizon


def test_refresh_token_horizon_reads_jwt_exp_and_ignores_opaque_tokens() -> None:
    assert refresh_token_horizon(_refresh_jwt(FAMILY_END, "a")) == FAMILY_END
    assert refresh_token_horizon("opaque-3x-token") is None
    assert refresh_token_horizon(None) is None


def test_rotation_keeps_the_family_end_instead_of_sliding_it(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """4.0 rotates the refresh token but keeps its exp; a relative TTL in the
    response must not move the recorded end date later."""
    _clear_plaud_env(monkeypatch)
    env = tmp_path / ".env"
    _seed_env(env, auth_exp=NOW + 60, extra={"PLAUD_WS_REFRESH_EXPIRES_AT": str(FAMILY_END)})
    result = RefreshResult(
        workspace_token=_make_jwt({"exp": NOW + 86_400, "wid": "ws_abc"}),
        expires_in=86_400,
        refresh_token=_refresh_jwt(FAMILY_END, "rotated"),
        refresh_expires_in=29 * 86_400 + 5_000,  # would slide the end if trusted
    )

    outcome = apply_refresh_result(result, env, now=NOW + 3_600)

    assert outcome.status == "ok"
    assert outcome.refresh_expires_at == FAMILY_END
    assert read_env_file(env)["PLAUD_WS_REFRESH_EXPIRES_AT"] == str(FAMILY_END)


def test_workspace_list_entry_takes_its_horizon_from_the_token() -> None:
    token = _refresh_jwt(FAMILY_END, "x")
    [entry] = parse_workspace_list(
        json.dumps([{"workspaceId": "ws_abc", "refreshToken": token, "refreshExpiresAt": 1}])
    )
    assert entry.refresh_expires_at == FAMILY_END


# ------------------------------------------------------------ 4.0 headers


def test_refresh_call_sends_plaud_web_4_scope_headers(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _clear_plaud_env(monkeypatch)
    env = tmp_path / ".env"
    _seed_env(env, auth_exp=NOW - 10, extra={"PLAUD_TIMEZONE": "Asia/Seoul"})
    calls: list = []
    monkeypatch.setattr(
        ws_mod.httpx,
        "post",
        _fake_post(
            {
                "status": 0,
                "data": {
                    "workspace_token": _make_jwt({"exp": NOW + 86_400, "wid": "ws_abc"}),
                    "expires_in": 86_400,
                    "refresh_token": "refresh-2",
                },
            },
            calls=calls,
        ),
    )

    assert refresh_workspace_token(env_path=env, now=NOW).status == "ok"

    headers = calls[0]["headers"]
    assert headers["Authorization"] == "bearer refresh-1"
    assert headers["X-Scope-Type"] == "workspace"
    assert headers["X-Scope-Id"] == "ws_abc"
    assert headers["x-device-id"] == "dev-1"
    assert headers["X-Timezone-IANA"] == "Asia/Seoul"


def test_workspace_headers_omit_an_unknown_device_id() -> None:
    headers = workspace_request_headers({}, "ws_abc")
    assert "x-device-id" not in headers
    assert headers["X-Scope-Id"] == "ws_abc"


# ------------------------------------------------- CLI-owned minted pairs


def _live_ok(values) -> str:
    return "ok"


def test_app_mint_replaces_a_stored_refresh_that_still_works(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A pair minted for the CLI is its own family: it must win over the stored
    one even when that one is healthy and the access tokens share an iat."""
    _clear_plaud_env(monkeypatch)
    env = tmp_path / ".env"
    now = int(time.time())
    shared_iat = now - 60
    _seed_env(
        env,
        auth_exp=None,
        ws_token="page-family-token",
        extra={
            "PLAUD_AUTHORIZATION": "bearer "
            + _make_jwt({"exp": now + 86_400, "iat": shared_iat, "wid": "ws_abc"}),
        },
    )
    minted_refresh = _make_jwt({"exp": now + 29 * 86_400, "wid": "ws_abc", "jti": "mint"})
    account_end = now + 30 * 86_400

    result = import_web_auth(
        {
            "authorization": "bearer "
            + _make_jwt({"exp": now + 86_400, "iat": shared_iat, "wid": "ws_abc"}),
            "x_device_id": "dev-1",
            "workspace_list": json.dumps(
                [{"workspaceId": "ws_abc", "refreshToken": minted_refresh}]
            ),
            "credential_source": "app_mint",
            "account_session_expires_at": account_end,
        },
        env_path=env,
        live_validator=_live_ok,
    )

    assert result.status == "ok"
    values = read_env_file(env)
    assert values["PLAUD_WS_REFRESH_TOKEN"] == minted_refresh
    assert values["PLAUD_WS_REFRESH_EXPIRES_AT"] == str(now + 29 * 86_400)
    assert values["PLAUD_CREDENTIAL_SOURCE"] == "app_mint"
    assert values["PLAUD_ACCOUNT_SESSION_EXPIRES_AT"] == str(account_end)
    from core.auth_journal import fingerprint, tail

    [installed] = [item for item in tail() if item["event"] == "credential_installed"]
    assert installed["source"] == "app_mint" and installed["replaced_refresh"] is True
    assert installed["refresh"] == fingerprint(minted_refresh)


def test_page_capture_without_source_is_recorded_as_web_page(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _clear_plaud_env(monkeypatch)
    env = tmp_path / ".env"
    now = int(time.time())
    result = import_web_auth(
        {
            "authorization": "bearer " + _make_jwt({"exp": now + 86_400, "wid": "ws_abc"}),
            "x_device_id": "dev-1",
            "workspace_list": json.dumps([{"workspaceId": "ws_abc", "refreshToken": "r"}]),
        },
        env_path=env,
        live_validator=_live_ok,
    )
    assert result.status == "ok"
    values = read_env_file(env)
    assert values["PLAUD_CREDENTIAL_SOURCE"] == "web_page"
    assert "PLAUD_ACCOUNT_SESSION_EXPIRES_AT" not in values


# ------------------------------------------------ app login session horizon


def _status_with(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, extra: dict[str, str]):
    _clear_plaud_env(monkeypatch)
    monkeypatch.setenv("PLAUD_AUTO_REFRESH", "1")
    env = tmp_path / ".env"
    monkeypatch.setenv("PLAUD_ENV_FILE", str(env))
    _seed_env(env, auth_exp=NOW + 86_400, extra=extra)
    return auth_status(now=NOW)


@pytest.mark.parametrize(
    ("stored", "state", "reauth"),
    [
        (str(NOW + 10 * 86_400), "valid", False),
        (str(NOW + 2 * 86_400), "expiring", True),
        (str(NOW - 1), "expired", True),
        ("missing", "missing", True),
        (None, "unknown", False),
    ],
)
def test_account_session_state_and_reauth_nudge(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, stored, state, reauth
) -> None:
    extra = {"PLAUD_ACCOUNT_SESSION_EXPIRES_AT": stored} if stored else {}
    st = _status_with(tmp_path, monkeypatch, extra)
    assert st.account_session_state == state
    assert st.reauth_recommended is reauth


def test_proactive_mint_is_due_when_the_family_ends_but_the_login_lives(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    st = _status_with(
        tmp_path,
        monkeypatch,
        {
            "PLAUD_WS_REFRESH_EXPIRES_AT": str(NOW + 2 * 86_400),
            "PLAUD_ACCOUNT_SESSION_EXPIRES_AT": str(NOW + 20 * 86_400),
            "PLAUD_CREDENTIAL_SOURCE": "app_mint",
        },
    )
    assert st.auto_refresh == "expiring"
    assert st.proactive_mint_due is True
    assert st.credential_source == "app_mint"


def test_no_proactive_mint_once_the_login_itself_has_ended(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    st = _status_with(
        tmp_path,
        monkeypatch,
        {
            "PLAUD_WS_REFRESH_EXPIRES_AT": str(NOW + 2 * 86_400),
            "PLAUD_ACCOUNT_SESSION_EXPIRES_AT": str(NOW - 5),
        },
    )
    assert st.proactive_mint_due is False
    assert st.reauth_recommended is True


def test_disarmed_after_rejection_reads_rejected_not_never_connected(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _clear_plaud_env(monkeypatch)
    monkeypatch.setenv("PLAUD_AUTO_REFRESH", "1")
    env = tmp_path / ".env"
    monkeypatch.setenv("PLAUD_ENV_FILE", str(env))
    _seed_env(env, auth_exp=NOW + 86_400, ws_token=None)
    authorization = read_env_file(env)["PLAUD_AUTHORIZATION"]
    record_auth_rejection(status=-420, now=NOW, authorization=authorization, scope="refresh")

    assert auth_status(now=NOW).auto_refresh == "rejected"


# ----------------------------------------------------- auth-session bridge


def test_auth_session_command_records_only_metadata(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _clear_plaud_env(monkeypatch)
    env = tmp_path / ".env"
    monkeypatch.setenv("PLAUD_ENV_FILE", str(env))
    _seed_env(env, auth_exp=NOW + 86_400)
    before = read_env_file(env)

    runner = CliRunner()
    out = runner.invoke(app, ["auth-session", "--expires-at", str(NOW + 5), "--json"])
    assert out.exit_code == 0, out.output
    assert json.loads(out.output)["status"] == "ok"
    after = read_env_file(env)
    assert after.pop("PLAUD_ACCOUNT_SESSION_EXPIRES_AT") == str(NOW + 5)
    assert after == before

    out = runner.invoke(app, ["auth-session", "--missing", "--json"])
    assert json.loads(out.output)["status"] == "ok"
    assert read_env_file(env)["PLAUD_ACCOUNT_SESSION_EXPIRES_AT"] == "missing"

    out = runner.invoke(app, ["auth-session", "--json"])
    assert json.loads(out.output)["status"] == "invalid_payload"


def test_curl_import_that_drops_renewal_is_recorded_as_curl(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    from cli.onboard import write_env

    _clear_plaud_env(monkeypatch)
    env = tmp_path / ".env"
    _seed_env(env, auth_exp=NOW + 86_400, extra={"PLAUD_CREDENTIAL_SOURCE": "app_mint"})
    # A token for another workspace cannot keep the stored renewal.
    write_env(
        {
            "PLAUD_AUTHORIZATION": "bearer "
            + _make_jwt({"exp": int(time.time()) + 86_400, "wid": "ws_other"}),
            "PLAUD_X_DEVICE_ID": "dev-2",
        },
        env,
    )
    values = read_env_file(env)
    assert "PLAUD_WS_REFRESH_TOKEN" not in values
    assert values["PLAUD_CREDENTIAL_SOURCE"] == "curl"


def test_fake_post_helper_is_httpx_compatible() -> None:
    # Guard: the refresh test double must keep accepting the headers kwarg.
    resp = _fake_post({"ok": 1})("https://x", json={}, headers={"a": "b"}, timeout=1)
    assert isinstance(resp, httpx.Response)


# ------------------------------------------------- 4.0 API request headers


def test_v4_routes_carry_scope_headers_and_v3_routes_do_not() -> None:
    from core.client import PlaudClient
    from core.config import PlaudConfig

    seen: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        seen.append(request)
        return httpx.Response(200, json={"status": 0, "data": {}})

    cfg = PlaudConfig(
        authorization="bearer " + _make_jwt({"exp": NOW + 86_400, "wid": "ws_abc"}),
        x_device_id="dev-1",
        timezone="Asia/Seoul",
    )
    client = PlaudClient(cfg, record_auth_rejections=False)
    client._client = httpx.Client(
        base_url=cfg.base_url, headers=cfg.headers(), transport=httpx.MockTransport(handler)
    )
    with client:
        client._get_json("/file-app/v4/folders/children", node_id="root")
        client._get_json("/filetag/")

    v4, v3 = seen
    assert v4.headers["X-Scope-Type"] == "workspace"
    assert v4.headers["X-Scope-Id"] == "ws_abc"
    assert v4.headers["X-Timezone-IANA"] == "Asia/Seoul"
    assert v4.headers["x-device-id"] == "dev-1"
    assert "X-Scope-Type" not in v3.headers
