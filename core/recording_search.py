"""Local recording retrieval. Share the query and ranking policy with the app bridge."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import unicodedata
from dataclasses import dataclass, field
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from .storage import Storage


def key(text: str) -> str:
    return " ".join(unicodedata.normalize("NFC", text).lower().split())


def dictionary() -> dict[str, list[str]]:
    """No chaining through shared nicknames, one-character names, or model proposals."""
    from .glossary import read_glossary, strip_frontmatter
    from .hotwords import parse_confirmed_entries

    text = re.split(r"^##\s+검토 대기", strip_frontmatter(read_glossary()), maxsplit=1, flags=re.M)[
        0
    ]
    groups: dict[str, dict[str, str]] = {}
    owners: dict[str, set[str]] = {}
    for entry in parse_confirmed_entries(text):
        owner = key(entry.term)
        if len(owner) < 2:
            continue
        for name in (entry.term, *entry.aliases, *entry.search_aliases, *entry.errors):
            normalized = key(name)
            if len(normalized) < 2 or normalized.isdecimal():
                continue
            groups.setdefault(owner, {}).setdefault(normalized, name.strip())
            owners.setdefault(normalized, set()).add(owner)
    out = {}
    for group in groups.values():
        safe = {k: v for k, v in group.items() if len(owners[k]) == 1}
        if len(safe) > 1:
            for word in safe:
                out[word] = [v for k, v in safe.items() if k != word]
    return out


@dataclass
class Query:
    terms: list[str] = field(default_factory=list)
    excluded: list[str] = field(default_factory=list)
    required: list[str] = field(default_factory=list)
    groups: list[list[str]] = field(default_factory=list)

    @property
    def expanded(self) -> list[str]:
        return list(dict.fromkeys(word for group in self.groups for word in group[1:]))

    @classmethod
    def parse(cls, text: str, aliases: dict[str, list[str]] | None = None) -> Query:
        result = cls()
        aliases = aliases or {}
        literal = []
        for match in re.finditer(
            r'(?:^|\s)(-?)(?:"([^"]*)"?|(\S+))', unicodedata.normalize("NFC", text)
        ):
            term = (match[2] or match[3] or "").strip()
            if not term:
                continue
            if match[1]:
                result.excluded.append(term)
            else:
                result.terms.append(term)
                quoted = match[2] is not None
                if quoted:
                    result.required.append(term)
                literal.append(quoted)
        # A multi-word spelling can occur inside a longer query. Take the
        # longest confirmed spelling and never consume a quoted token.
        widths = sorted({len(k.split()) for k in aliases}, reverse=True)
        i = 0
        while i < len(result.terms):
            for n in widths:
                if i + n > len(result.terms) or any(literal[i : i + n]):
                    continue
                phrase = " ".join(result.terms[i : i + n])
                if variants := aliases.get(key(phrase)):
                    result.groups.append([phrase, *variants])
                    i += n
                    break
            else:
                result.groups.append([result.terms[i]])
                i += 1
        return result


class SemanticError(RuntimeError):
    pass


def runtime() -> tuple[Path, Path, Path]:
    """Use a matching Node + QMD installation, including in a Finder-launched app."""
    home = Path.home()
    model = Path(
        os.environ.get(
            "PLAUD_EMBED_MODEL",
            str(home / ".cache/qmd/models/hf_ggml-org_embeddinggemma-300M-Q8_0.gguf"),
        )
    ).expanduser()
    if model.suffix != ".gguf" or not model.is_file():
        raise SemanticError("로컬 GGUF 모델이 없습니다. PLAUD_EMBED_MODEL 경로를 확인하세요.")
    roots = []
    if node := shutil.which("node"):
        roots.append(Path(node).parent.parent)
    roots.extend(sorted((home / ".nvm/versions/node").glob("v*"), reverse=True))
    for root in roots:
        node = root / "bin/node"
        adapter = (
            Path(os.environ.get("PLAUD_QMD_DIR", root / "lib/node_modules/@tobilu/qmd"))
            / "dist/llm.js"
        )
        if node.is_file() and adapter.is_file():
            return node, adapter.resolve(), model.resolve()
    raise SemanticError("로컬 QMD 모듈과 Node 22.13 이상이 필요합니다. PLAUD_QMD_DIR을 확인하세요.")


def vectors(storage: Storage, *, action: str, **options) -> dict:
    node, adapter, model = runtime()
    db = storage._db_path.resolve()
    cache = db.with_name(
        "search-vectors.sqlite3" if db.name == "plaud.db" else db.stem + "-vectors.sqlite3"
    )
    request = dict(
        options, action=action, adapter=str(adapter), model=str(model), db=str(db), cache=str(cache)
    )
    try:
        result = subprocess.run(
            [str(node), str(Path(__file__).with_name("semantic.mjs"))],
            input=json.dumps(request),
            capture_output=True,
            text=True,
            timeout=6900 if action == "index" else 45,
            check=True,
            env={
                k: v
                for k, v in os.environ.items()
                if k in ("HOME", "PATH", "TMPDIR", "LANG", "QMD_LLAMA_GPU")
            },
        )
        return json.loads(result.stdout)
    except (OSError, subprocess.SubprocessError, ValueError) as exc:
        raise SemanticError(
            "로컬 의미 검색 실패. 모델과 Node/QMD 설치를 확인한 후 색인을 갱신하세요."
        ) from exc


def fuse(lexical: list[dict], semantic: list[dict], limit: int) -> list[dict]:
    """Reciprocal rank fusion, one row per recording. Keep exact titles first."""
    scores: dict[str, float] = {}
    rows: dict[str, dict] = {}
    for hits in (lexical, semantic):
        for rank, hit in enumerate(hits, 1):
            fid = hit["file_id"]
            scores[fid] = scores.get(fid, 0.0) + 1 / (60 + rank)
            if fid not in rows:
                rows[fid] = dict(hit)
            elif hit["match"] == "semantic":
                rows[fid].update({k: hit[k] for k in ("first", "last", "kind", "score")})
    return sorted(
        rows.values(), key=lambda h: (h["match"] != "exact_title", -scores[h["file_id"]])
    )[:limit]


def search(
    storage: Storage,
    text: str,
    *,
    limit: int,
    ids: list[str] | None = None,
    expand: bool = True,
    semantic: bool = False,
) -> dict:
    query = Query.parse(text, dictionary() if expand else None)
    depth = max(60, limit) if semantic else limit
    lexical = storage.search_parsed(query, limit=depth, ids=ids)
    out = {"query": text, "expanded": query.expanded, "hits": lexical[:limit]}
    if semantic and query.terms:
        try:
            response = vectors(
                storage,
                action="search",
                query=" ".join(query.terms),
                ids=ids,
                required=query.required,
                excluded=query.excluded,
                limit=40,
            )
            # A fixed fusion window keeps earlier pages stable when loading more.
            ranked = fuse(lexical[:60], response["hits"], 60 + len(response["hits"]))
            seen = {h["file_id"] for h in ranked}
            ranked.extend(h for h in lexical[60:] if h["file_id"] not in seen)
            out["hits"] = ranked[:limit]
            out["indexed"] = response["indexed"]
            out["total"] = response["total"]
        except SemanticError as exc:
            out["warning"] = str(exc)
    out["count"] = len(out["hits"])
    return out
