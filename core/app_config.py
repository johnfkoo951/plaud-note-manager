"""User-tunable application config: backend mode per model + output paths.

Lives at `data/config.json`. CLI commands `plaud config-*` and the SwiftUI
Settings sheet read/write the same file so changes are instantly visible to
both surfaces.
"""

from __future__ import annotations

import json
import os
from copy import deepcopy
from pathlib import Path
from typing import Literal

from .paths import DATA_DIR

CONFIG_FILE = DATA_DIR / "config.json"

Backend = Literal["cli", "api"]

DEFAULT_CONFIG: dict = {
    "backends": {
        "claude": "cli",
        "codex": "cli",
        "gemini": "cli",
        # All four default to the vendor CLI's OAuth / subscription session
        # (Claude Max · ChatGPT · Google · SuperGrok). Switch a provider to
        # "api" only when you deliberately want metered API-key billing.
        "grok": "cli",
    },
    "models": {
        # Used by both backends: the API request's model, and the CLI's
        # --model / -m (core.summarize.MODEL_FLAGS). Empty = the CLI default.
        # /api-model-sync keeps these current (verified 2026-12-20).
        "claude": "claude-fable-5-2",
        "codex": "gpt-6.2-sol",
        "gemini": "gemini-3.1-pro-preview",
        "grok": "grok-4.7",
    },
    "paths": {
        # Empty string = fall back to the project default.
        "transcripts": "",
        "summaries": "",
        "integrated": "",
    },
    # Personal / environment-specific locations. Empty = unset; a fresh clone
    # gets safe empty defaults and the user opts in via env or `plaud config-*`.
    "obsidian_vault": "",
    # Wiki (LLM satellite) vault for `vault-compose --to wiki`. Empty = derive
    # the sibling CMDS_LLM_Wiki directory next to the main vault.
    "wiki_vault": "",
    "author": "",
    "api_info_dir": "",
    # Glossary note (people, nicknames, proper nouns, jargon) and the roster
    # note fed to the final-transcript and speaker-name prompts. Absolute or
    # `~/` paths as given, anything else is relative to obsidian_vault; empty
    # = the default under `50. Assets/53. Transcription Context/`.
    "glossary_path": "",
    "transcription_context_path": "",
    # After a final transcript is made, append names/terms the glossary does
    # not have yet to its review section (one model call per recording).
    "glossary_auto_update": True,
    # Which model runs auto-classify (its backend — cli subscription vs api
    # key — follows the per-model "backends" entry above).
    "classify_model": "claude",
    # Which model runs metadata-generate. Default is codex (GPT via the Codex
    # CLI's ChatGPT subscription login — no API key needed while
    # backends.codex stays "cli"). Empty = fall back to classify_model.
    "metadata_model": "codex",
    # Auto-generate metadata for eligible files right after sync (files with a
    # cached transcript/summary and no metadata yet). Folder placement stays
    # suggestion-only in this path.
    "auto_metadata": True,
    # Max files processed per auto-metadata batch (cost/latency guard).
    "auto_metadata_limit": 20,
    # Tags the user pinned to the top of the app's Tags sidebar.
    "pinned_tags": [],
    # Auto-foldering: let the classify model arbitrate when keyword rules are
    # weak (confidence below the threshold or the default meeting bucket).
    "classify_llm_assist": True,
    "classify_llm_threshold": 0.6,
    # Reasoning effort recorded in vault frontmatter `effort:` for agent-
    # written notes (frontmatter-standard.md). Informational.
    "model_effort": "medium",
}


def load() -> dict:
    if not CONFIG_FILE.exists():
        return deepcopy(DEFAULT_CONFIG)
    try:
        data = json.loads(CONFIG_FILE.read_text(encoding="utf-8"))
    except Exception:
        return deepcopy(DEFAULT_CONFIG)
    # Merge with defaults so new keys are filled in.
    merged = deepcopy(DEFAULT_CONFIG)
    for key, val in data.items():
        if isinstance(val, dict) and isinstance(merged.get(key), dict):
            merged[key].update(val)
        else:
            merged[key] = val
    return merged


def save(config: dict) -> None:
    CONFIG_FILE.parent.mkdir(parents=True, exist_ok=True)
    CONFIG_FILE.write_text(
        json.dumps(config, indent=2, ensure_ascii=False),
        encoding="utf-8",
    )


def backend_for(model: str) -> Backend:
    return load().get("backends", {}).get(model, "cli")  # type: ignore[return-value]


def model_id_for(model: str) -> str:
    return load().get("models", {}).get(model, "")


def path_override(kind: str) -> Path | None:
    raw = load().get("paths", {}).get(kind, "")
    if not raw:
        return None
    return Path(os.path.expanduser(raw)).resolve()


def obsidian_vault() -> Path | None:
    """Resolved Obsidian vault path: env > config > None."""
    raw = os.environ.get("PLAUD_OBSIDIAN_VAULT") or load().get("obsidian_vault", "")
    if not raw:
        return None
    return Path(os.path.expanduser(raw)).resolve()


def author() -> str:
    """Author name for generated notes: env > config > empty string."""
    return os.environ.get("PLAUD_AUTHOR") or load().get("author", "") or ""


def api_info_dir() -> Path | None:
    """CMDS API Information directory: env > config > derived from vault > None."""
    raw = os.environ.get("PLAUD_API_INFO_DIR") or load().get("api_info_dir", "")
    if raw:
        return Path(os.path.expanduser(raw)).resolve()
    vault = obsidian_vault()
    if vault:
        return vault / "40. Docs/49. API Information"
    return None


def classify_model() -> str:
    """Model used by auto-classify when no --model given."""
    return load().get("classify_model") or "claude"


def set_classify_model(model: str) -> None:
    cfg = load()
    cfg["classify_model"] = model
    save(cfg)


def metadata_model() -> str:
    """Model used by metadata-generate when no --model given.

    Falls back to classify_model when unset so older configs keep their
    previous behavior.
    """
    return load().get("metadata_model") or classify_model()


def set_metadata_model(model: str) -> None:
    cfg = load()
    cfg["metadata_model"] = model
    save(cfg)


def dual_model() -> str:
    """Model used by the dual-transcribe cross-analysis (Plaud x ElevenLabs).

    Falls back to metadata_model when unset. The dual run fuses two full
    transcripts in one prompt, so it is the most context-hungry job here and
    is worth pointing at a different provider from the short metadata calls.
    """
    return load().get("dual_model") or metadata_model()


def set_dual_model(model: str) -> None:
    cfg = load()
    cfg["dual_model"] = model
    save(cfg)


def auto_metadata_enabled() -> bool:
    return bool(load().get("auto_metadata", True))


def set_auto_metadata(enabled: bool) -> None:
    cfg = load()
    cfg["auto_metadata"] = bool(enabled)
    save(cfg)


def auto_metadata_limit() -> int:
    try:
        limit = int(load().get("auto_metadata_limit", 20))
    except (TypeError, ValueError):
        return 20
    return max(1, limit)


def pinned_tags() -> list[str]:
    raw = load().get("pinned_tags") or []
    return [t for t in raw if isinstance(t, str)]


def set_pinned_tags(tags: list[str]) -> None:
    cfg = load()
    # De-dupe, preserve order.
    seen: set[str] = set()
    cleaned = [t for t in tags if t and not (t in seen or seen.add(t))]
    cfg["pinned_tags"] = cleaned
    save(cfg)


def toggle_pinned_tag(tag: str) -> bool:
    """Pin/unpin one tag. Returns True if now pinned."""
    tags = pinned_tags()
    if tag in tags:
        tags.remove(tag)
        set_pinned_tags(tags)
        return False
    tags.append(tag)
    set_pinned_tags(tags)
    return True


def set_backend(model: str, backend: Backend) -> None:
    cfg = load()
    cfg["backends"][model] = backend
    save(cfg)


def set_model_id(model: str, model_id: str) -> None:
    cfg = load()
    cfg["models"][model] = model_id
    save(cfg)


def set_path(kind: str, path: str) -> None:
    cfg = load()
    cfg["paths"][kind] = path
    save(cfg)


def set_obsidian_vault(path: str) -> None:
    cfg = load()
    cfg["obsidian_vault"] = path
    save(cfg)


def set_author(name: str) -> None:
    cfg = load()
    cfg["author"] = name
    save(cfg)


def classify_llm_assist() -> bool:
    return bool(load().get("classify_llm_assist", True))


def set_classify_llm_assist(enabled: bool) -> None:
    cfg = load()
    cfg["classify_llm_assist"] = bool(enabled)
    save(cfg)


def classify_llm_threshold() -> float:
    try:
        return float(load().get("classify_llm_threshold", 0.6))
    except (TypeError, ValueError):
        return 0.6


def model_effort() -> str:
    return str(load().get("model_effort") or "medium")


def set_glossary(
    *, path: str | None = None, context: str | None = None, auto_update: bool | None = None
) -> None:
    """None leaves a setting alone; an empty string clears a path to its default."""
    cfg = load()
    if path is not None:
        cfg["glossary_path"] = path.strip()
    if context is not None:
        cfg["transcription_context_path"] = context.strip()
    if auto_update is not None:
        cfg["glossary_auto_update"] = bool(auto_update)
    save(cfg)
