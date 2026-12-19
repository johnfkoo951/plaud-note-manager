"""Auth journal: one timeline of refreshes, rejections and app recoveries,
with credentials reduced to short fingerprints."""

from __future__ import annotations

import json
from pathlib import Path

import pytest
from typer.testing import CliRunner

import core.auth_journal as journal
import core.ws_refresh as ws_mod
from cli.main import app
from core.auth_status import record_auth_rejection
from core.ws_refresh import refresh_workspace_token
from tests.test_auth_status import _make_jwt
from tests.test_ws_refresh import NOW, _clear_plaud_env, _fake_post, _seed_env


def _journal_text() -> str:
    path = journal.journal_path()
    return path.read_text(encoding="utf-8") if path.exists() else ""


def test_journal_follows_the_isolated_state_dir(tmp_path: Path) -> None:
    assert journal.journal_path() == tmp_path / "auth_journal.jsonl"


def test_record_and_tail_round_trip_and_skip_empty_fields() -> None:
    journal.record("first", now=NOW, a=1, empty=None)
    journal.record("second", now=NOW + 1)
    events = journal.tail(10)
    assert [item["event"] for item in events] == ["first", "second"]
    assert events[0]["a"] == 1 and "empty" not in events[0]
    assert journal.tail(1)[0]["event"] == "second"


def test_journal_drops_its_oldest_half_past_the_size_cap(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(journal, "MAX_BYTES", 2_000)
    for index in range(80):
        journal.record("tick", now=NOW + index, index=index)
    events = journal.tail(1000)
    assert journal.journal_path().stat().st_size <= 2_000
    assert events[-1]["index"] == 79
    assert events[0]["index"] > 0


def test_fingerprint_hides_the_token_and_ignores_the_bearer_prefix() -> None:
    assert journal.fingerprint("bearer secret-token") == journal.fingerprint("secret-token")
    assert len(journal.fingerprint("secret-token")) == 8
    assert journal.fingerprint("") is None


def test_server_rejection_is_journaled_without_the_credential() -> None:
    record_auth_rejection(status=-419, now=NOW, authorization="bearer live-secret")
    text = _journal_text()
    assert "live-secret" not in text
    [event] = journal.tail()
    assert event["event"] == "server_rejected"
    assert event["scope"] == "access" and event["status"] == -419
    assert len(event["generation"]) == 8


def test_refresh_success_and_rejection_are_journaled(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _clear_plaud_env(monkeypatch)
    env = tmp_path / ".env"
    access = _make_jwt({"exp": NOW - 10, "wid": "ws_abc", "ut_sid": "sess4a7e0000"})
    _seed_env(env, auth_exp=NOW - 10, extra={"PLAUD_AUTHORIZATION": f"bearer {access}"})
    fresh = _make_jwt({"exp": NOW + 86_400, "wid": "ws_abc"})
    monkeypatch.setattr(
        ws_mod.httpx,
        "post",
        _fake_post(
            {
                "status": 0,
                "data": {"workspace_token": fresh, "expires_in": 86_400, "refresh_token": "r-2"},
            }
        ),
    )
    assert refresh_workspace_token(env_path=env, now=NOW).status == "ok"

    monkeypatch.setattr(ws_mod.httpx, "post", _fake_post({"status": -420}))
    assert refresh_workspace_token(env_path=env, now=NOW + 90_000).status == "rejected"

    refreshes = [item for item in journal.tail(20) if item["event"] == "ws_refresh"]
    assert [item["outcome"] for item in refreshes] == ["ok", "rejected"]
    assert refreshes[0]["old"] == journal.fingerprint("refresh-1")
    assert refreshes[0]["new"] == journal.fingerprint("r-2")
    assert refreshes[0]["session"] == "sess4a7e"
    assert refreshes[1]["status"] == -420
    assert "refresh-1" not in _journal_text() and "r-2" not in _journal_text()


def test_auth_log_and_auth_journal_commands() -> None:
    runner = CliRunner()
    logged = runner.invoke(
        app, ["auth-log", "--event", "silent recovery!", "--detail", "page race", "--json"]
    )
    assert logged.exit_code == 0, logged.output

    shown = runner.invoke(app, ["auth-journal", "--json", "-n", "5"])
    assert shown.exit_code == 0, shown.output
    [event] = json.loads(shown.output)["events"]
    assert event["event"] == "silentrecovery"
    assert event["origin"] == "app" and event["detail"] == "page race"
