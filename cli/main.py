"""`plaud` CLI — typer wrapper over core."""

from __future__ import annotations

import json
import shlex
import subprocess
import sys
import time
import unicodedata
from dataclasses import asdict
from datetime import datetime
from functools import wraps
from pathlib import Path
from typing import Any, Callable, TypeVar

import typer
from rich.console import Console
from rich.markdown import Markdown
from rich.markup import escape
from rich.table import Table

from core import PlaudClient, app_config, load_config
from core.classification import rule_cmds, taxonomy
from core.client import PlaudAPIError
from core.config import ConfigError
from core.model_registry import PROVIDER_LABELS
from core.storage import DEFAULT_DB, Storage
from core.summarize import ModelCallError, ProviderBreaker, failure_reason
from core.tags import normalize_tags

# The app starts this CLI through Foundation's Process, which hands every
# argument over in decomposed form (NFD): a Korean speaker label, title or
# folder name then matched nothing and reached Plaud decomposed. Normalize
# before Typer parses anything (2026-12-20).
sys.argv[1:] = [unicodedata.normalize("NFC", arg) for arg in sys.argv[1:]]

app = typer.Typer(no_args_is_help=True, add_completion=False)
console = Console()
MODEL_HELP = " | ".join(PROVIDER_LABELS)
F = TypeVar("F", bound=Callable[..., Any])


def _require_vault(vault: Path | None) -> Path:
    """Resolve the Obsidian vault or exit with a friendly hint."""
    resolved = vault or app_config.obsidian_vault()
    if resolved is None:
        console.print(
            "[red]Obsidian vault not configured[/red] — set PLAUD_OBSIDIAN_VAULT "
            "or run: [bold]uv run plaud config-vault <path>[/bold]"
        )
        raise typer.Exit(1)
    return resolved


def _handle_cli_errors(fn: F) -> F:
    @wraps(fn)
    def wrapper(*args: Any, **kwargs: Any) -> Any:
        try:
            return fn(*args, **kwargs)
        except ConfigError:
            console.print(
                "[red]not configured[/red] — run: [bold]pbpaste | uv run plaud onboard[/bold]"
            )
            raise typer.Exit(1) from None
        except PlaudAPIError as exc:
            console.print(f"[red]Plaud command failed[/red]: {exc}")
            raise typer.Exit(1) from None
        except ModelCallError as exc:
            # One line with the provider's reason instead of a traceback.
            Console(stderr=True, soft_wrap=True).print(
                f"[red]model call failed[/red]: {escape(failure_reason(exc))}"
            )
            raise typer.Exit(1) from None

    return wrapper  # type: ignore[return-value]


def safe_command(*args: Any, **kwargs: Any) -> Callable[[F], F]:
    def decorator(fn: F) -> F:
        return app.command(*args, **kwargs)(_handle_cli_errors(fn))

    return decorator


def _emit_json(obj: Any) -> None:
    """Write a JSON document to stdout for --json command output."""
    sys.stdout.write(json.dumps(obj, ensure_ascii=False, indent=2))
    sys.stdout.write("\n")


def _require_template(name: str, *kinds: str) -> Any:
    """Load template `name`, one of `kinds` when given; otherwise say why on
    stderr and exit 1 — before a command touches the model, the DB or a file."""
    from core.templates import TemplateKindError, load_template, require_kind

    try:
        template = load_template(name)
        if kinds and template.kind not in kinds:
            require_kind(template, kinds[0])  # raises, naming what to run instead
        return template
    except FileNotFoundError:
        message = f"template not found: {name}"
    except (OSError, UnicodeDecodeError) as exc:
        message = f"template unreadable: {name} ({exc})"
    except TemplateKindError as exc:
        message = str(exc)
    typer.echo(message, err=True)
    raise typer.Exit(1)


def _warn_if_deprecated(template: Any) -> None:
    """Name a deprecated template's replacement and carry on — slots keep running it."""
    from rich.markup import escape

    from core.templates import deprecation_notice

    if notice := deprecation_notice(template):
        console.print(f"[yellow]{escape(notice)}[/yellow]", soft_wrap=True)


def _peek_date(start_time_ms: int | None, edit_time_s: int | None) -> str | None:
    """Format a recording date (start_time is epoch-ms, edit_time epoch-s)."""
    for ts, divisor in ((start_time_ms, 1000), (edit_time_s, 1)):
        if not ts:
            continue
        try:
            dt = datetime.fromtimestamp(int(ts) / divisor)
        except (ValueError, OSError, OverflowError):
            continue
        if 2000 <= dt.year <= 2100:
            return dt.strftime("%Y-%m-%d")
    return None


def ensure_content_cached(storage: Storage, file_id: str) -> None:
    """Fetch Plaud detail once when local transcript/summary cache is empty."""
    if storage.get_content_row(file_id):
        return
    cfg = load_config()
    with PlaudClient(cfg) as client:
        content = client.file_content(file_id)
    storage.save_content(content, now=int(time.time()))


@safe_command(name="peek")
def peek_cmd(file_id: str, json_out: bool = typer.Option(False, "--json")) -> None:
    """L0 — fastest. filename · date · duration · folders · cache status."""
    from core.disclosure import peek as do_peek

    r = do_peek(file_id)
    if not r:
        console.print(f"[red]not found[/red] {file_id}")
        raise typer.Exit(1)
    if json_out:
        _emit_json(asdict(r))
        return
    console.print(f"[bold]{r.filename}[/bold]  [dim]{r.file_id}[/dim]")
    when = _peek_date(r.start_time, r.edit_time)
    if when:
        console.print(f"  date: {when}")
    console.print(f"  folders: {', '.join(r.folders) or '(unfiled)'}")
    if r.duration_ms:
        secs = int(r.duration_ms / 1000)
        console.print(f"  duration: {secs // 60}m {secs % 60}s")
    console.print(
        f"  cache: content={'✓' if r.has_content_cache else '·'} "
        f"cmds={'✓' if r.has_cmds_transcript else '·'} "
        f"integrated={r.integrated_count}"
    )


@safe_command(name="brief")
def brief_cmd(file_id: str, json_out: bool = typer.Option(False, "--json")) -> None:
    """L1 — + title · keywords · tags · vault link counts · speakers."""
    from core.disclosure import brief as do_brief

    r = do_brief(file_id)
    if not r:
        console.print(f"[red]not found[/red] {file_id}")
        raise typer.Exit(1)
    if json_out:
        _emit_json(asdict(r))
        return
    console.print(f"[bold]{r.title or r.filename}[/bold]  [dim]{r.file_id}[/dim]")
    console.print(f"  folders : {', '.join(r.folders) or '(unfiled)'}")
    if r.keywords:
        console.print(
            f"  keywords: {', '.join(r.keywords[:12])}{' …' if len(r.keywords) > 12 else ''}"
        )
    if r.tags:
        console.print(f"  tags    : {', '.join(r.tags)}")
    if r.speakers:
        console.print(f"  speakers: {', '.join(r.speakers)}")
    if r.vault_links:
        parts = [f"{k}={v}" for k, v in r.vault_links.items()]
        console.print(f"  vault   : {' '.join(parts)}")


@safe_command(name="outline-of")
def outline_of_cmd(file_id: str, json_out: bool = typer.Option(False, "--json")) -> None:
    """L2 — + Plaud auto-summary preview · outline · integrated preview."""
    from core.disclosure import outline as do_outline

    r = do_outline(file_id)
    if not r:
        console.print(f"[red]not found[/red] {file_id}")
        raise typer.Exit(1)
    if json_out:
        _emit_json(asdict(r))
        return
    console.print(f"[bold]{r.title or r.filename}[/bold]\n")
    if r.plaud_summary_preview:
        console.print("[bold]Plaud summary preview[/bold]")
        console.print(r.plaud_summary_preview, "\n")
    if r.plaud_outline_preview:
        console.print("[bold]Outline preview[/bold]")
        console.print(r.plaud_outline_preview, "\n")
    if r.integrated_summary_preview:
        console.print("[bold]Integrated summary preview[/bold]")
        console.print(r.integrated_summary_preview)


@safe_command(name="deep")
def deep_cmd(
    file_id: str,
    json_out: bool = typer.Option(False, "--json"),
    section: str = typer.Option(
        "", help="just one section: transcript|cmds|integrated-summary|integrated-transcript|vault"
    ),
) -> None:
    """L3 — full content. Heavy; use --section to narrow."""
    from core.disclosure import deep as do_deep

    valid_sections = {
        "transcript",
        "cmds",
        "integrated-summary",
        "integrated-transcript",
        "vault",
    }
    if section and section not in valid_sections:
        console.print(
            f"[red]invalid --section '{section}'[/red] — choose one of: "
            f"{', '.join(sorted(valid_sections))}"
        )
        raise typer.Exit(1)
    r = do_deep(file_id)
    if not r:
        console.print(f"[red]not found[/red] {file_id}")
        raise typer.Exit(1)
    if json_out:
        _emit_json(asdict(r))
        return
    if section == "transcript":
        console.print(r.plaud_transcript or "(no Plaud transcript)")
        return
    if section == "cmds":
        console.print(r.cmds_transcript or "(no CMDS transcript)")
        return
    if section == "integrated-summary":
        console.print(r.integrated_summary or "(no integrated summary)")
        return
    if section == "integrated-transcript":
        console.print(r.integrated_transcript or "(no integrated transcript)")
        return
    if section == "vault":
        for link in r.vault_link_details:
            console.print(
                f"[{link['confidence']:.1f}] {link['vault']}/"
                f"{link['rel_path']}  [dim]({link['match_kind']}: {link['keyword']})[/dim]"
            )
        return
    # default summary
    console.print(f"[bold]{r.title or r.filename}[/bold]\n")
    console.print(f"keywords: {', '.join(r.keywords[:15])}")
    console.print(f"vault links: {len(r.vault_link_details)}")
    console.print(
        f"transcript: {'✓' if r.plaud_transcript else '·'} "
        f"cmds: {'✓' if r.cmds_transcript else '·'} "
        f"integrated: {'✓' if r.integrated_summary else '·'}"
    )


@safe_command(name="vault-index")
def vault_index_cmd(
    vault: str = typer.Option(
        "",
        help="main | wiki | a vault folder path | a dirname next to the main vault; "
        "default = every configured vault",
    ),
    full: bool = typer.Option(False, "--full", help="reindex even unchanged files"),
) -> None:
    """Walk Obsidian vault(s) and refresh vault_notes table."""
    from core.vault_index import configured_vaults, index_vault
    from core.vault_send import resolve_vault

    if vault:
        root = resolve_vault(vault)
        if root is None and vault not in ("main", "wiki"):
            # A bare dirname next to the main vault, as before.
            touched, skipped = index_vault(vault, full=full)
            console.print(f"[green]{escape(vault)}[/green]: touched={touched} skipped={skipped}")
            return
        if root is None or not root.is_dir():
            console.print(f"[red]vault not found[/red]: {escape(vault)}")
            raise typer.Exit(1)
        pairs = [(root.name, root)]
    else:
        pairs = configured_vaults()
        if not pairs:
            console.print("set PLAUD_OBSIDIAN_VAULT to index vaults")
            return
    for name, root in pairs:
        touched, skipped = index_vault(name, vault_root=root.parent, full=full)
        console.print(
            f"  {escape(name):30s} touched={touched:5d} skipped={skipped:5d}  {escape(str(root))}",
            soft_wrap=True,
        )


@safe_command(name="vault-link")
def vault_link_cmd(
    file_id: str = typer.Argument("", help="resolve one file; default = all"),
    sync_keywords: bool = typer.Option(
        True,
        "--sync-keywords/--no-sync-keywords",
        help="copy Plaud `keywords` into keywords + file_keywords first",
    ),
) -> None:
    """Match Plaud keywords against vault_notes; populate vault_links."""
    from core.vault_index import resolve_links, sync_plaud_keywords

    if sync_keywords:
        n = sync_plaud_keywords()
        console.print(f"keywords synced for {n} files")
    counts = resolve_links(file_id=file_id or None)
    parts = [f"{k}={v}" for k, v in counts.items()]
    console.print(f"[green]links inserted[/green]: {'  '.join(parts)}")


@safe_command(name="query")
def query_cmd(
    keyword: str = typer.Option("", "--keyword", "-k"),
    tag: str = typer.Option("", "--tag", "-t"),
    folder: str = typer.Option("", "--folder", "-f"),
    vault_note: str = typer.Option(
        "", "--vault-note", "-v", help="title of a vault note linked to the file"
    ),
    limit: int = typer.Option(30, "--limit", "-n"),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Search files by keyword / tag / folder / vault note. Returns L1 briefs."""
    from core.disclosure import search

    results = search(
        keyword=keyword or None,
        tag=tag or None,
        folder=folder or None,
        vault_note_title=vault_note or None,
        limit=limit,
    )
    if json_out:
        _emit_json([asdict(r) for r in results])
        return
    if not results:
        console.print("[yellow]no matches[/yellow]")
        return
    table = Table(title=f"{len(results)} match(es)")
    table.add_column("file_id", overflow="fold")
    table.add_column("title")
    table.add_column("folders")
    table.add_column("keywords (preview)")
    for r in results:
        table.add_row(
            r.file_id,
            (r.title or r.filename or "-")[:60],
            ", ".join(r.folders) or "(unfiled)",
            ", ".join(r.keywords[:5]),
        )
    console.print(table)


@safe_command(name="resources")
def resources_cmd(
    file_id: str = typer.Argument(""),
    since: float = typer.Option(0.0, help="only resources modified after this unix mtime"),
    json_out: bool = typer.Option(False, "--json", help="emit JSON for piping"),
    manifest: bool = typer.Option(False, "--manifest", help="write data/manifest.json"),
) -> None:
    """List local resources (transcripts/summaries/integrated) as URIs + paths.

    Examples:
      plaud resources                          # everything
      plaud resources <file_id>                # one recording
      plaud resources --since 1714000000       # incremental for embeddings
      plaud resources --json | jq              # pipe to embedder
      plaud resources --manifest               # write data/manifest.json
    """
    import json as _json
    from core.locator import (
        DATA_DIR,
        build_manifest,
        iter_resources,
        resources_for,
    )

    if manifest:
        out = build_manifest()
        path = DATA_DIR / "manifest.json"
        path.write_text(_json.dumps(out, ensure_ascii=False, indent=2), encoding="utf-8")
        console.print(f"[green]wrote[/green] {path}  ({out['count']} items)")
        return

    if file_id:
        items = resources_for(file_id)
    else:
        items = [r for r in iter_resources(since_mtime=since)]

    if json_out:
        # Plain stdout (not rich) so downstream `jq` pipelines parse cleanly.
        import sys

        sys.stdout.write(_json.dumps([r.to_dict() for r in items], ensure_ascii=False, indent=2))
        sys.stdout.write("\n")
        return

    table = Table(title=f"{len(items)} local resource(s)")
    table.add_column("uri", overflow="fold")
    table.add_column("size", justify="right")
    table.add_column("path", overflow="fold")
    for r in items:
        table.add_row(r.uri, f"{r.size}", str(r.path))
    console.print(table)


@safe_command(name="show")
def show_cmd(uri: str) -> None:
    """Print one local resource by its plaud:// uri or absolute path."""
    from core.locator import parse_uri, resources_for

    parsed = parse_uri(uri)
    if parsed:
        _, file_id, _ = parsed
        for r in resources_for(file_id):
            if r.uri == uri:
                console.print(r.path.read_text(encoding="utf-8"))
                return
        console.print(f"[red]not found[/red] {uri}")
        raise typer.Exit(1)
    path = Path(uri)
    if not path.exists():
        console.print(f"[red]not found[/red] {uri}")
        raise typer.Exit(1)
    console.print(path.read_text(encoding="utf-8"))


@safe_command(name="list")
def list_cmd(limit: int = 20, skip: int = 0, trash: bool = False) -> None:
    """List recent files from Plaud Cloud."""
    cfg = load_config()
    with PlaudClient(cfg) as client:
        page = client.list_files(limit=limit, skip=skip, is_trash=1 if trash else 0)

    table = Table(title=f"Plaud files ({len(page.items)} of {page.total})")
    table.add_column("id", overflow="fold")
    table.add_column("filename")
    table.add_column("dur", justify="right")
    table.add_column("edit_time", justify="right")
    for f in page.items:
        table.add_row(
            f.id, f.filename or f.fullname or "-", f"{f.duration or 0:.0f}", str(f.edit_time or "")
        )
    console.print(table)


@safe_command()
def sync() -> None:
    """Pull file list + folders into local SQLite (fast: metadata only)."""
    cfg = load_config()
    storage = Storage()
    now = int(time.time())
    known_active = storage.active_file_ids()
    listed: dict[int, set[str]] = {0: set(), 1: set()}
    with PlaudClient(cfg) as client:
        folders = client.list_folders()
        storage.replace_folders(folders, now=now)

        for is_trash in (0, 1):
            skip = 0
            seen = listed[is_trash]
            while True:
                page = client.list_files(limit=2000, skip=skip, is_trash=is_trash)
                if not page.items:
                    break
                ids = {file.id for file in page.items}
                if not ids - seen:
                    raise PlaudAPIError("Plaud repeated a sync page; pagination did not advance")
                storage.upsert_files(page.items, now=now, is_trash=is_trash)
                seen.update(ids)
                skip += len(page.items)
                if page.total > 0 and skip >= page.total:
                    break
                if page.total <= 0 and len(page.items) < 2000:
                    break

    new_ids = listed[0] - known_active
    console.print(
        f"[green]synced[/green] recordings={len(listed[0])} new={len(new_ids)} "
        f"trash={len(listed[1])} folders={len(folders)} -> {DEFAULT_DB}"
    )
    if new_ids:
        console.print(
            "Run [bold]plaud sync-content[/bold] (or click Backfill in the app) "
            "to fetch transcripts/summaries for the new recordings."
        )


@safe_command(name="sync-content")
def sync_content(
    parallel: int = typer.Option(6, min=1, max=16),
    force: bool = typer.Option(False, help="Retry deferred empty/failed files immediately."),
) -> None:
    """Background backfill: fetch transcript/summary for every file lacking cache."""
    from concurrent.futures import ThreadPoolExecutor, as_completed

    storage = Storage()
    pending = storage.files_without_content(include_deferred=force)
    if not pending:
        deferred = len(storage.files_without_content(include_deferred=True))
        if deferred:
            console.print(f"no content fetches due; {deferred} uncached files deferred for retry")
        else:
            console.print("[green]all files already cached[/green]")
        _maybe_auto_metadata(storage)
        return
    cfg = load_config()
    console.print(f"backfilling {len(pending)} files with parallel={parallel}")
    done = 0
    cached = 0
    deferred_empty = 0
    failed = 0

    def fetch(file_id: str, source_edit_time: int | None) -> bool:
        with PlaudClient(cfg) as client:
            content = client.file_content(file_id)
            storage.save_content(content, now=int(time.time()))
        if content.is_empty:
            storage.record_content_fetch_attempt(
                file_id,
                source_edit_time=source_edit_time,
                outcome="empty",
                now=int(time.time()),
            )
        return not content.is_empty

    with ThreadPoolExecutor(max_workers=parallel) as ex:
        futures = {ex.submit(fetch, f["id"], f["edit_time"]): f for f in pending}
        for fut in as_completed(futures):
            done += 1
            try:
                if fut.result():
                    cached += 1
                else:
                    deferred_empty += 1
            except Exception as e:
                failed += 1
                file = futures[fut]
                storage.record_content_fetch_attempt(
                    file["id"],
                    source_edit_time=file["edit_time"],
                    outcome="failed",
                    now=int(time.time()),
                )
                console.print(f"[red]err[/red] {file['id']}: {e}")
            if done % 10 == 0:
                console.print(f"  {done}/{len(pending)}")
    console.print(
        f"fetched {done}/{len(pending)}; cached {cached}; "
        f"deferred-empty {deferred_empty}; failed {failed}"
    )
    _maybe_auto_metadata(storage)
    if failed:
        raise typer.Exit(1)


def _maybe_auto_metadata(storage: Storage) -> None:
    """Post-sync hook: generate metadata for fresh files when enabled."""
    if not app_config.auto_metadata_enabled():
        return
    from core.auto_metadata import run_auto_metadata

    try:
        report = run_auto_metadata(storage)
    except Exception as exc:  # never let metadata break a sync
        console.print(f"[yellow]auto-metadata skipped[/yellow] {exc}")
        return
    if report.aborted:
        console.print(f"[yellow]{escape(report.summary())}[/yellow]")
    elif report.generated or report.failed or report.remaining or report.stopped:
        console.print(escape(report.summary()))


@safe_command()
def folders() -> None:
    """List folders (filetags)."""
    cfg = load_config()
    with PlaudClient(cfg) as client:
        for f in client.list_folders():
            console.print(f"[{f.color or '-'}] {f.name}  [dim]{f.id}[/dim]")


@safe_command(name="folder-create")
def folder_create(name: str, color: str = "", icon: str = "") -> None:
    """Create a new folder (filetag)."""
    cfg = load_config()
    with PlaudClient(cfg) as client:
        folder = client.create_folder(name, color=color or None, icon=icon or None)
    console.print(f"[green]created[/green] {folder.id}  {folder.name}")


@safe_command(name="folder-rename")
def folder_rename(folder_id: str, name: str = "", color: str = "", icon: str = "") -> None:
    """Rename / restyle a folder. Pass empty string to leave a field unchanged."""
    cfg = load_config()
    with PlaudClient(cfg) as client:
        client.rename_folder(
            folder_id,
            name=name or None,
            color=color or None,
            icon=icon or None,
        )
    console.print(f"[green]updated[/green] {folder_id}")


@safe_command(name="move")
def move(file_id: str, folder_id: str = typer.Argument(None)) -> None:
    """Assign a file to ONE folder (replacing the old one). Omit folder to clear.

    Plaud web supports a single folder per file — multiple assignments corrupt
    the web UI, so this command no longer accepts more than one folder.
    """
    folder_ids = [folder_id] if folder_id else []
    cfg = load_config()
    with PlaudClient(cfg) as client:
        client.set_file_folders(file_id, folder_ids)
    storage = Storage()
    storage.set_file_folders(file_id, folder_ids)
    console.print(f"[green]moved[/green] {file_id} -> {folder_id or '(Unfiled)'}")


@safe_command(name="folder-doctor")
def folder_doctor(
    apply: bool = typer.Option(False, "--apply", help="Fix by keeping one folder per file."),
) -> None:
    """Find files whose local mapping has >1 folder and repair to a single one.

    Keeps the folder recorded in note_metadata when available, otherwise the
    first linked folder; with --apply the fix is pushed to Plaud and SQLite.
    """
    storage = Storage()
    broken = storage.files_with_multiple_folders()
    if not broken:
        console.print("[green]ok[/green] every file has at most one folder")
        return
    fixes: list[tuple[str, str]] = []
    for file_id, ids in broken:
        meta = storage.get_note_metadata(file_id)
        keep = ids[0]
        if meta and meta["folder_id"] in ids:
            keep = meta["folder_id"]
        fixes.append((file_id, keep))
        console.print(f"  {file_id}: {len(ids)} folders -> keep {keep}")
    if not apply:
        console.print(f"[yellow]{len(fixes)} files need repair[/yellow] — rerun with --apply")
        return
    cfg = load_config()
    with PlaudClient(cfg) as client:
        for file_id, keep in fixes:
            client.set_file_folders(file_id, [keep])
            storage.set_file_folders(file_id, [keep])
    console.print(f"[green]repaired[/green] {len(fixes)} files to single-folder")


@safe_command()
def rename(file_id: str, name: str) -> None:
    """Rename a Plaud session (PATCH /file/{file_id})."""
    new_name = name.strip()
    if not new_name:
        raise typer.BadParameter("name cannot be empty")
    cfg = load_config()
    with PlaudClient(cfg) as client:
        client.rename_file(file_id, new_name)
    Storage().set_file_name(file_id, new_name, now=int(time.time()))
    console.print(f"[green]renamed[/green] {file_id} -> {new_name}")


@safe_command(name="folder-delete")
def folder_delete(folder_id: str) -> None:
    """Delete a folder."""
    cfg = load_config()
    with PlaudClient(cfg) as client:
        client.delete_folder(folder_id)
    console.print(f"[green]deleted[/green] {folder_id}")


@safe_command()
def detail(file_id: str) -> None:
    """Fetch full content for a file and cache it locally."""
    cfg = load_config()
    storage = Storage()
    with PlaudClient(cfg) as client:
        content = client.file_content(file_id)
    storage.save_content(content, now=int(time.time()))
    console.print(f"[bold]{content.title}[/bold]")
    console.print(f"folders: {content.folder_ids}")
    console.print(f"keywords: {', '.join(content.keywords[:10])}")
    console.print(f"transcript segments: {len(content.transcript)}")


@safe_command()
def transcript(file_id: str) -> None:
    """Print transcript text."""
    cfg = load_config()
    with PlaudClient(cfg) as client:
        content = client.file_content(file_id)
    console.print(content.transcript_text())


@safe_command()
def summary(file_id: str) -> None:
    """Print AI summary (auto_sum_note)."""
    cfg = load_config()
    with PlaudClient(cfg) as client:
        content = client.file_content(file_id)
    if content.summary_md:
        console.print(Markdown(content.summary_md))
    else:
        console.print("[yellow]no summary[/yellow]")


@safe_command()
def outline(file_id: str) -> None:
    """Print topic outline."""
    cfg = load_config()
    with PlaudClient(cfg) as client:
        content = client.file_content(file_id)
    console.print(content.outline_text())


@safe_command()
def download(file_id: str, output_dir: Path = Path("downloads"), force: bool = False) -> None:
    """Download audio for one file."""
    cfg = load_config()
    storage = Storage()
    with PlaudClient(cfg) as client:
        path = client.download(file_id, output_dir, force=force)
    storage.mark_downloaded(file_id, path, now=int(time.time()))
    console.print(f"[green]ok[/green] {path}")


@safe_command()
def status(
    json_out: bool = typer.Option(False, "--json"),
    stage: str = typer.Option(
        None, "--stage", help="list files in one stage (new/cached/transcribed/integrated)"
    ),
    limit: int = typer.Option(20, "--limit", help="max files listed with --stage"),
) -> None:
    """Library progress — derived from cached/transcribed/integrated artifacts.

    Stages: new (metadata only) → cached (Plaud detail cached) → transcribed
    (CMDS STT exists) → integrated (integrated output on disk). Derived live
    from artifacts, so it cannot go stale like the old files.status column.
    """
    from core.progress import STAGES, derive_progress

    if stage is not None and stage not in STAGES:
        raise typer.BadParameter(f"stage must be one of: {', '.join(STAGES)}")

    storage = Storage()
    prog = derive_progress(storage)
    total = len(prog.stages)

    def stage_files(name: str) -> list[str]:
        ids = [fid for fid, s in prog.stages.items() if s == name]
        rows = [storage.get_file_row(fid) for fid in ids]
        rows = [r for r in rows if r is not None]
        rows.sort(key=lambda r: r["edit_time"] or 0, reverse=True)
        return [r["id"] for r in rows]

    if json_out:
        payload: dict = {"counts": prog.counts, "total": total}
        if stage:
            payload["stage"] = stage
            payload["files"] = stage_files(stage)[:limit]
        _emit_json(payload)
        return

    console.print("[bold]Library progress[/bold] (derived)")
    width = 24
    for s in reversed(STAGES):
        n = prog.counts.get(s, 0)
        bar = "█" * (round(width * n / total) if total else 0)
        console.print(f"  {s:>11}: {n:>5}  [dim]{bar}[/dim]")
    console.print(f"  {'total':>11}: {total:>5}")
    if stage:
        ids = stage_files(stage)
        console.print(f"\n[bold]{stage}[/bold] ({len(ids)} files, showing {min(limit, len(ids))})")
        for fid in ids[:limit]:
            row = storage.get_file_row(fid)
            console.print(f"  {fid}  {(row['filename'] or '') if row else ''}")


_AUTH_ICON = {
    "valid": "[green]✅ valid[/green]",
    "expiring": "[yellow]⚠️ expiring soon[/yellow]",
    "expired": "[red]❌ expired[/red]",
    "unconfigured": "[red]❌ not configured[/red]",
    "unknown": "[yellow]? unknown[/yellow]",
}


@safe_command(name="official-status")
def official_status_cmd(
    json_out: bool = typer.Option(False, "--json"),
    live: bool = typer.Option(
        False, "--live", help="Validate the official CLI's separate OAuth connection."
    ),
) -> None:
    """Inspect the official @plaud-ai/cli read connection without importing tokens."""
    from core.official_cli import status

    result = status(live=live)
    if json_out:
        _emit_json(result)
    else:
        console.print_json(data=result)


@safe_command(name="official-read")
def official_read_cmd(
    file_id: str = typer.Argument(...),
    kind: str = typer.Option("summary", help="summary or transcript"),
    block: str = typer.Option(
        "transaction", help="Transcript block, e.g. transaction_polish or outline."
    ),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Read through official OAuth; never changes Plaud records or the local cache."""
    from core.official_cli import OfficialCLIError, read_recording

    try:
        result = {"status": "ok", **read_recording(file_id, kind=kind, block=block)}
    except OfficialCLIError as exc:
        result = {"status": exc.code, "detail": exc.detail}
    if json_out:
        _emit_json(result)
        return
    if result["status"] != "ok":
        console.print(f"[red]{result['status']}[/red] — {result['detail']}")
        raise typer.Exit(1)
    console.print_json(data=result)


@safe_command(name="auth")
def auth_cmd(
    json_out: bool = typer.Option(False, "--json"),
    live: bool = typer.Option(False, "--live", help="also ping the API to confirm the token works"),
) -> None:
    """Plaud credential status — token validity + expiry countdown."""
    from dataclasses import asdict

    from core.auth_status import auth_status as get_auth

    st = get_auth(live=live)
    if json_out:
        _emit_json(asdict(st))
        return
    console.print(f"Plaud auth: {_AUTH_ICON.get(st.state, st.state)}")
    if st.detail:
        console.print(f"  {st.detail}")
    if st.workspace_id:
        console.print(f"  workspace: {st.workspace_id}   member: {st.member_id}   role: {st.role}")
    if st.expires_at:
        exp = datetime.fromtimestamp(st.expires_at).strftime("%Y-%m-%d %H:%M")
        left = "expired" if st.remaining_human == "expired" else f"{st.remaining_human} left"
        console.print(f"  expires:   {exp}  ({left})")
    if st.live_state is not None:
        live_label = {
            "ok": "[green]reachable[/green]",
            "rejected": "[red]rejected[/red]",
            "unreachable": "[yellow]could not reach Plaud (network)[/yellow]",
        }.get(st.live_state, st.live_state)
        console.print(f"  live ping: {live_label}")
    if st.auto_refresh:
        auto_label = {
            "ready": "[green]on[/green] — token renews headlessly",
            "expiring": "[yellow]on — refresh token expiring soon, re-bootstrap recommended[/yellow]",
            "expired": "[red]off — refresh token expired, re-bootstrap needed[/red]",
            "not_bootstrapped": "[dim]off — not bootstrapped[/dim]",
            "rejected": "[red]off — Plaud rejected the refresh token; renewal stopped[/red]",
        }.get(st.auto_refresh, st.auto_refresh)
        console.print(f"  auto-refresh: {auto_label}")
        if st.refresh_expires_at:
            rexp = datetime.fromtimestamp(st.refresh_expires_at).strftime("%Y-%m-%d %H:%M")
            console.print(f"  refresh token expires: {rexp}  (fixed end of this renewal family)")
    source_label = {
        "app_mint": "app login (the CLI's own renewal)",
        "web_page": "app login (shared with the web page)",
        "browser_import": "borrowed from a browser tab — temporary",
        "curl": "copied request — no renewal",
    }.get(st.credential_source)
    if source_label:
        console.print(f"  source:    {source_label}")
    session_label = {
        "valid": "[green]signed in[/green]",
        "expiring": "[yellow]ends soon — sign in again in the app[/yellow]",
        "expired": "[red]ended — sign in again in the app[/red]",
        "missing": "[red]not signed in — sign in once in the app[/red]",
    }.get(st.account_session_state)
    if session_label:
        line = f"  app login: {session_label}"
        if st.account_session_expires_at:
            end = datetime.fromtimestamp(st.account_session_expires_at).strftime("%Y-%m-%d %H:%M")
            line += f"  (ends {end})"
        console.print(line)
    if st.proactive_mint_due:
        console.print(
            "  [yellow]renewal family ends within 3 days — the app will mint a new one "
            "from its login session[/yellow]"
        )
    if st.state in ("expired", "expiring", "unconfigured"):
        if st.auto_refresh == "ready":
            console.print(
                "  [dim]headless refresh is armed — any command renews it, "
                "or force one: uv run plaud ws-refresh[/dim]"
            )
        else:
            console.print(
                "  [dim]refresh: use the app Auth button > Authenticate with Plaud. "
                "Advanced fallback: uv run plaud refresh-auth[/dim]"
            )
    if st.auto_refresh == "not_bootstrapped":
        console.print(
            "  [dim]enable headless renewal (one-time): log in once via the app's "
            "Embedded Web Login, or run: uv run plaud ws-bootstrap[/dim]"
        )


@safe_command(name="hotwords-diff")
def hotwords_diff_cmd(
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Preview the glossary against Plaud 4.0 Hotwords — writes nothing.

    Lists confirmed glossary spellings Plaud's transcription vocabulary is
    missing, the ones it already has, and Plaud hotwords the glossary lacks.
    """
    from core.glossary import glossary_path, read_glossary
    from core.hotwords import diff, fetch_plaud_hotwords, parse_confirmed_entries

    path = glossary_path()
    if path is None or not path.exists():
        result = {"status": "no_glossary", "detail": "glossary note not found (설정 › 용어집)"}
    else:
        entries = parse_confirmed_entries(read_glossary(path))
        with PlaudClient(load_config()) as client:
            if client.api_version != "v4":
                result = {"status": "unsupported", "detail": "Hotwords need a Plaud 4.0 account"}
            else:
                report = diff(entries, fetch_plaud_hotwords(client))
                result = {"status": "ok", "entries": len(entries), **report.as_dict()}
    if json_out:
        _emit_json(result)
        return
    if result["status"] != "ok":
        console.print(f"[yellow]{result['status']}[/yellow] — {result['detail']}")
        raise typer.Exit(1)

    def pair(item: dict) -> str:
        return (
            f"{item['replaced_word']} → {item['word']}" if item["replaced_word"] else item["word"]
        )

    console.print(f"용어집 확정 항목 {result['entries']}개 · Plaud에 쓰지 않는 미리보기")
    console.print(f"\n[bold]Plaud에 없음 ({len(result['to_add'])})[/bold]")
    for item in result["to_add"]:
        console.print(f"  + {pair(item)}")
    console.print(f"\n[bold]이미 있음 ({len(result['matched'])})[/bold]")
    for item in result["matched"]:
        console.print(f"  = {pair(item)}")
    console.print(f"\n[bold]Plaud에만 있음 ({len(result['plaud_only'])})[/bold]")
    for item in result["plaud_only"]:
        console.print(f"  ? {pair(item)}  (교정 {item['correction_count']}회)")


@safe_command(name="auth-session")
def auth_session_cmd(
    expires_at: int = typer.Option(
        None, "--expires-at", help="epoch seconds when the app's Plaud login session ends"
    ),
    missing: bool = typer.Option(
        False, "--missing", help="the app holds no Plaud login session at all"
    ),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Record when the app's Plaud login (account session) ends — app bridge.

    The app reads its own `pld_urt` cookie expiry (never the cookie) and
    reports it here, so `plaud auth` can warn before the fixed 30-day login
    runs out. Only metadata is written; tokens and rejection memos stay as is.
    """
    from core.auth_status import ACCOUNT_SESSION_MISSING
    from core.config import resolve_env_path
    from core.secret_store import CredentialStoreError, update_credential_values
    from core.ws_refresh import _normalize_epoch_seconds

    if missing == (expires_at is not None):
        result = {
            "status": "invalid_payload",
            "detail": "pass exactly one of --expires-at / --missing",
        }
    else:
        value = ACCOUNT_SESSION_MISSING if missing else _normalize_epoch_seconds(expires_at)
        if value is None:
            result = {
                "status": "invalid_payload",
                "detail": "--expires-at must be a positive epoch",
            }
        else:
            try:
                update_credential_values(
                    {"PLAUD_ACCOUNT_SESSION_EXPIRES_AT": str(value)},
                    resolve_env_path(),
                    retire_auth_rejection=False,
                )
                result = {"status": "ok", "account_session_expires_at": value}
            except (OSError, CredentialStoreError) as exc:
                result = {"status": "write_failed", "detail": str(exc)}
    if json_out:
        _emit_json(result)
        return
    if result["status"] != "ok":
        console.print(f"[red]{result['status']}[/red] — {result['detail']}")
        raise typer.Exit(1)
    console.print("[green]recorded[/green] app login session horizon")


@safe_command(name="auth-log")
def auth_log_cmd(
    event: str = typer.Option(..., "--event", help="short event name, e.g. silent_recovery"),
    detail: str = typer.Option(None, "--detail", help="free text; never a token"),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Append an app-side auth event to the auth journal — app bridge.

    The app's WebView steps (silent recovery, login keep-alive) happen outside
    the CLI. Logging them next to the CLI's own refresh events puts both sides
    of a renewal failure on one timeline (`plaud auth-journal`).
    """
    from core.auth_journal import record

    name = "".join(ch for ch in event.strip() if ch.isalnum() or ch in "_-.:")[:64] or "app_event"
    record(name, origin="app", detail=(detail or "")[:500] or None)
    if json_out:
        _emit_json({"status": "ok"})


@safe_command(name="auth-journal")
def auth_journal_cmd(
    limit: int = typer.Option(30, "--limit", "-n", help="number of newest events"),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Show recent auth lifecycle events: refreshes, rejections, recoveries."""
    from core.auth_journal import journal_path, tail

    events = tail(limit)
    if json_out:
        _emit_json({"path": str(journal_path()), "events": events})
        return
    if not events:
        console.print(f"[dim]no auth events yet ({journal_path()})[/dim]")
        return
    skip = {"ts", "at", "event", "pid"}
    for item in events:
        rest = " ".join(f"{key}={value}" for key, value in item.items() if key not in skip)
        console.print(f"{item.get('at', '?')}  [bold]{item.get('event', '?')}[/bold]  {rest}")


@safe_command(name="refresh-auth")
def refresh_auth_cmd(
    json_out: bool = typer.Option(
        False,
        "--json",
        help="Emit JSON and always exit 0; callers must check the status field.",
    ),
    stdin: bool = typer.Option(
        False,
        "--stdin",
        help="Read the Plaud cURL from stdin instead of the macOS clipboard.",
    ),
    validate_live: bool = typer.Option(
        False,
        "--validate-live",
        help="Verify recording-list access before replacing Keychain credentials.",
    ),
    arm_auto_refresh: bool = typer.Option(
        False,
        "--arm-auto-refresh",
        help=(
            "After a valid import, try to capture the matching rotating token "
            "from the already logged-in Chrome session."
        ),
    ),
) -> None:
    """Refresh macOS Keychain from a fresh Plaud API cURL."""
    from core.refresh_auth import refresh_auth

    curl_text = sys.stdin.read() if stdin else None
    result = refresh_auth(
        curl_text=curl_text,
        validate_live=validate_live,
        arm_auto_refresh=arm_auto_refresh,
    )
    if json_out:
        _emit_json(
            {
                "status": result.status,
                "detail": result.detail,
                "cookie_captured": result.cookie_captured,
                "auto_refresh_armed": result.auto_refresh_armed,
                "auto_refresh_detail": result.auto_refresh_detail,
            }
        )
        return
    if result.status == "ok":
        cookie = "yes" if result.cookie_captured else "no"
        console.print("[green]✅ credentials refreshed from copied cURL[/green]")
        console.print(f"  cookie captured: {cookie}")
        if result.auto_refresh_armed:
            console.print("  [green]automatic renewal: armed[/green]")
        elif arm_auto_refresh:
            console.print(
                "  [yellow]automatic renewal: not armed[/yellow]"
                + (f" — {result.auto_refresh_detail}" if result.auto_refresh_detail else "")
            )
        from core.auth_status import auth_status as get_auth

        st = get_auth()
        if st.expires_at:
            exp = datetime.fromtimestamp(st.expires_at).strftime("%Y-%m-%d %H:%M")
            console.print(f"  valid until {exp}")
    elif result.status == "clipboard_empty":
        console.print(f"[yellow]clipboard empty[/yellow] — {result.detail}")
        raise typer.Exit(2)
    elif result.status == "pbpaste_missing":
        console.print(f"[red]pasteboard unavailable[/red] — {result.detail}")
        raise typer.Exit(3)
    else:
        console.print(f"[red]refresh failed[/red] ({result.status}) — {result.detail}")
        raise typer.Exit(1)


@safe_command(name="web-auth")
def web_auth_cmd(
    json_out: bool = typer.Option(
        False,
        "--json",
        help="Emit JSON and always exit 0; callers must check the status field.",
    ),
    stdin: bool = typer.Option(
        False,
        "--stdin",
        help="Read the structured Plaud Web Login capture JSON from stdin.",
    ),
    skip_live: bool = typer.Option(
        False,
        "--skip-live",
        help="Write captured credentials without the live API validation step "
        "(validation runs by default).",
    ),
) -> None:
    """Import a Plaud Web Login capture into macOS Keychain (app bridge)."""
    from core.web_auth import import_web_auth

    if not stdin:
        result = {
            "status": "stdin_required",
            "detail": "send Plaud Web Login capture JSON on stdin",
            "cookie_captured": False,
            "auto_refresh_armed": False,
        }
    else:
        raw = sys.stdin.read()
        try:
            payload = json.loads(raw)
        except json.JSONDecodeError as exc:
            result = {
                "status": "invalid_payload",
                "detail": f"invalid JSON: {exc.msg}",
                "cookie_captured": False,
                "auto_refresh_armed": False,
            }
        else:
            imported = import_web_auth(payload, validate_live=not skip_live)
            result = {
                "status": imported.status,
                "detail": imported.detail,
                "cookie_captured": imported.cookie_captured,
                "auto_refresh_armed": imported.auto_refresh_armed,
            }

    if json_out:
        _emit_json(result)
        return
    if result["status"] == "ok":
        console.print("[green]credentials refreshed from Plaud Web Login[/green]")
        return
    if result["status"] == "live_check_unavailable":
        console.print(
            f"[yellow]credentials unchanged; verification unavailable[/yellow] — {result['detail']}"
        )
        raise typer.Exit(1)
    console.print(f"[red]web auth failed[/red] ({result['status']}) — {result['detail']}")
    raise typer.Exit(1)


_WS_BOOTSTRAP_SNIPPET = (
    "copy(localStorage.getItem(Object.keys(localStorage).find(k => "
    'k.startsWith("pld_") && k.endsWith(":workspaceList"))))'
)


def _print_ws_outcome(outcome: Any) -> None:
    """Shared pretty-printer for ws-refresh / ws-bootstrap outcomes."""
    if outcome.status in ("ok", "fresh"):
        icon = "✅ refreshed" if outcome.status == "ok" else "✅ already fresh"
        console.print(f"[green]{icon}[/green] — {outcome.detail}")
        if outcome.access_expires_at:
            exp = datetime.fromtimestamp(outcome.access_expires_at).strftime("%Y-%m-%d %H:%M")
            console.print(f"  token valid until {exp}")
        if outcome.refresh_expires_at:
            rexp = datetime.fromtimestamp(outcome.refresh_expires_at).strftime("%Y-%m-%d %H:%M")
            note = (
                "  [yellow](expiring soon — re-bootstrap recommended)[/yellow]"
                if outcome.refresh_expiring_soon
                else ""
            )
            console.print(f"  headless refresh armed until {rexp}{note}")
        return
    color = "yellow" if outcome.status in ("not_bootstrapped", "unreachable") else "red"
    console.print(f"[{color}]{outcome.status}[/{color}] — {outcome.detail}")


@safe_command(name="ws-refresh")
def ws_refresh_cmd(
    json_out: bool = typer.Option(
        False,
        "--json",
        help="Emit JSON and always exit 0; callers must check the status field.",
    ),
    only_if_needed: bool = typer.Option(
        False,
        "--only-if-needed",
        help="Skip the network call while the current token still has >6h left.",
    ),
) -> None:
    """Mint a fresh 24h Plaud token headlessly — no browser, no cURL."""
    from core.ws_refresh import refresh_workspace_token

    outcome = refresh_workspace_token(only_if_needed=only_if_needed)
    if json_out:
        _emit_json(asdict(outcome))
        return
    _print_ws_outcome(outcome)
    if outcome.status in ("ok", "fresh"):
        return
    raise typer.Exit(2 if outcome.status == "not_bootstrapped" else 1)


@safe_command(name="ws-bootstrap")
def ws_bootstrap_cmd(
    json_out: bool = typer.Option(
        False,
        "--json",
        help="Emit JSON and always exit 0; callers must check the status field.",
    ),
    stdin: bool = typer.Option(
        False,
        "--stdin",
        help="Read the workspaceList JSON from stdin instead of the macOS clipboard.",
    ),
) -> None:
    """One-time arm of headless token refresh from web.plaud.ai's workspaceList.

    In the web.plaud.ai devtools Console run
    copy the current `pld_<account>:workspaceList` value, then run this command.
    It stores the workspace refresh token in Keychain and validates it with one refresh.
    (App users don't need this: the Embedded Web Login bootstraps automatically.)
    """
    from core.refresh_auth import _read_pasteboard
    from core.ws_refresh import bootstrap_workspace

    if stdin:
        text = sys.stdin.read()
    else:
        try:
            text = _read_pasteboard()
        except RuntimeError as exc:
            text = ""
            if not json_out:
                console.print(f"[red]could not read clipboard[/red] — {exc}")

    if not text.strip():
        if json_out:
            _emit_json({"status": "invalid_payload", "detail": "no workspaceList JSON provided"})
            return
        console.print(
            "[yellow]nothing to import[/yellow] — in the web.plaud.ai devtools Console run:"
        )
        console.print(f"  [bold]{_WS_BOOTSTRAP_SNIPPET}[/bold]")
        console.print("then re-run this command (the JSON lands on your clipboard).")
        raise typer.Exit(2)

    outcome = bootstrap_workspace(text)
    if json_out:
        _emit_json(asdict(outcome))
        return
    _print_ws_outcome(outcome)
    if outcome.status != "ok":
        raise typer.Exit(1)


@safe_command(name="auth-recover")
def auth_recover_cmd(
    driver: str = typer.Option(
        "auto",
        help=(
            "Driver: auto (chrome-disk→chrome→cmux) | chrome-disk | chrome | cmux. "
            "chrome-disk reads Chrome's localStorage on disk — no browser setting needed."
        ),
    ),
    force: bool = typer.Option(
        False,
        "--force",
        help="Skip the 'chain already works' precheck and re-harvest from the browser.",
    ),
    json_out: bool = typer.Option(
        False,
        "--json",
        help="Emit JSON and always exit 0; callers must check the status field.",
    ),
) -> None:
    """Tier-1 auth recovery: re-harvest workspaceList from your browser session.

    No password is ever typed — this only reads the localStorage of a browser
    already logged in to web.plaud.ai (on disk by default, no browser setting
    or running window required), then re-arms headless refresh (same as
    ws-bootstrap). Falls back to the app Auth sheet when nothing is found.
    """
    from core.auth_recover import CAPTURE_JS, recover

    outcome = recover(driver=driver, force=force)
    if json_out:
        _emit_json(asdict(outcome))
        return
    if outcome.status == "ok":
        console.print(f"[green]✅ recovered[/green] via {outcome.driver} — {outcome.detail}")
        return
    color = "yellow" if outcome.status in ("no_session", "driver_unavailable") else "red"
    console.print(f"[{color}]{outcome.status}[/{color}] — {outcome.detail}")
    console.print(
        "\n[dim]Other recovery paths:[/dim]\n"
        "  • Claude session with a browser tool (aside 등): run this JS on web.plaud.ai\n"
        f"    [bold]{CAPTURE_JS}[/bold]\n"
        "    then pipe the value to: [bold]uv run plaud ws-bootstrap --stdin[/bold]\n"
        "  • App toolbar Auth → Embedded Web Login (Tier 2, one manual login)"
    )
    raise typer.Exit(2 if outcome.status == "driver_unavailable" else 1)


def _render_dashboard_md(st: Any, counts: dict[str, Any], now: int) -> str:
    gen = datetime.fromtimestamp(now).strftime("%Y-%m-%d %H:%M")
    icon = {
        "valid": "✅ valid",
        "expiring": "⚠️ expiring soon",
        "expired": "❌ expired",
        "unconfigured": "❌ not configured",
        "unknown": "? unknown",
    }.get(st.state, st.state)
    exp_line = ""
    fm_exp = ""
    if st.expires_at:
        exp = datetime.fromtimestamp(st.expires_at).strftime("%Y-%m-%d %H:%M")
        exp_line = f"- **Expires**: {exp}  ({st.remaining_human} left)\n"
        fm_exp = datetime.fromtimestamp(st.expires_at).isoformat(timespec="minutes")
    live_line = ""
    if st.live_state is not None:
        live_label = {
            "ok": "reachable ✅",
            "rejected": "rejected ❌ — re-onboard",
            "unreachable": "could not reach Plaud (network) ⚠️",
        }.get(st.live_state, st.live_state)
        live_line = f"- **Live ping**: {live_label}\n"
    usage = counts.get("usage_status", {})
    usage_rows = "\n".join(f"| {k} | {v} |" for k, v in sorted(usage.items())) or "| (none) | 0 |"
    callout = (
        "> [!warning] 토큰 만료/임박 — 앱 Auth 버튼 → `Authenticate with Plaud`로 재인증"
        if st.state in ("expired", "expiring", "unconfigured")
        else "> [!tip] 토큰 정상"
    )
    self_name = app_config.author()
    author_block = f'author:\n  - "[[{self_name}]]"\n' if self_name else "author:\n"
    return f"""---
type: dashboard
aliases:
  - Plaud Status
  - Plaud 인증 상태
description: "Plaud Cloud auth health + library metrics. Auto-generated by `plaud dashboard --vault`; authState/expiresAt/libraryCount are Dataview-queryable."
{author_block}date created: {gen}
date modified: {gen}
tags:
  - plaud
  - dashboard
  - auth
  - system
project: "[[Plaud Note Manager]]"
authState: {st.state}
expiresAt: {fm_exp}
libraryCount: {counts.get("total", 0)}
generatedAt: {gen}
status: completed
---

# 🔌 Plaud 상태

> 자동 생성: {gen} · `uv run plaud dashboard --vault` 로 갱신

## 인증 (Auth)

- **상태**: {icon}
{exp_line}- **Workspace**: {st.workspace_id or "—"}  ·  **Member**: {st.member_id or "—"}  ·  **Role**: {st.role or "—"}
{live_line}
{callout}

## 라이브러리 (Library)

- **전체 녹음**: {counts.get("total", 0)}  ·  **휴지통**: {counts.get("trash", 0)}  ·  **미분류(Unfiled)**: {counts.get("unfiled", 0)}
- **폴더**: {counts.get("folders", 0)}  ·  **콘텐츠 캐시됨**: {counts.get("cached", 0)}

### usage_status 분포

| status | count |
|---|---|
{usage_rows}

---
관련: [[Plaud Note Manager]] (프로젝트 MOC) · 채널 매뉴얼은 같은 폴더 `Manuals/`
"""


@safe_command(name="dashboard")
def dashboard_cmd(
    vault: bool = typer.Option(
        False, "--vault", help="write the dashboard note into the Obsidian vault"
    ),
    out: str = typer.Option("", "--out", help="override output path"),
    live: bool = typer.Option(True, "--live/--no-live", help="ping the API for liveness"),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Plaud status dashboard — auth health + library metrics; optionally write to the vault."""
    from dataclasses import asdict

    from core.auth_status import auth_status as get_auth

    now = int(time.time())
    st = get_auth(live=live, now=now)
    counts = Storage().counts()
    if json_out:
        _emit_json({"auth": asdict(st), "library": counts, "generated_at": now})
        return
    md = _render_dashboard_md(st, counts, now)
    if vault or out:
        if out:
            target = Path(out)
        else:
            vault_root = _require_vault(None)
            target = vault_root / "70. Outputs/74. Projects/Plaud Note Manager/🔌 Plaud Status.md"
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(md, encoding="utf-8")
        console.print(f"[green]wrote[/green] {target}")
    else:
        console.print(md)


@safe_command(name="metadata")
def metadata_show(file_id: str) -> None:
    """Show local note metadata, tags, and vault references for one Plaud file."""
    import json as _json

    storage = Storage()
    row = storage.get_note_metadata(file_id)
    metadata = dict(row) if row else {"file_id": file_id}
    if metadata.get("metadata_json"):
        try:
            metadata["metadata"] = _json.loads(metadata.pop("metadata_json") or "{}")
        except Exception:
            pass
    payload = {
        "file_id": file_id,
        "metadata": metadata,
        "tags": [dict(r) for r in storage.list_note_tags(file_id)],
        "references": [dict(r) for r in storage.list_note_references(file_id)],
    }
    console.print_json(json=_json.dumps(payload, ensure_ascii=False))


@safe_command(name="usage-status")
def usage_status_set(
    file_id: str,
    usage_status: str = typer.Argument(
        ..., help="unused | metadata-ready | vault-linked | used-elsewhere | archived"
    ),
) -> None:
    """Set whether a recording has been used in Obsidian or another context."""
    allowed = {"unused", "metadata-ready", "vault-linked", "used-elsewhere", "archived"}
    if usage_status not in allowed:
        console.print(f"[red]usage_status must be one of: {', '.join(sorted(allowed))}[/red]")
        raise typer.Exit(1)
    Storage().update_usage_status(file_id, usage_status, now=int(time.time()))
    console.print(f"[green]ok[/green] {file_id} usage_status -> {usage_status}")


@safe_command(name="folder-plan")
def folder_plan() -> None:
    """Show the active Plaud folder taxonomy with its CMDS vault mapping."""
    from core.classification import default_index_for

    table = Table(show_header=True, header_style="bold")
    table.add_column("Plaud folder")
    table.add_column("type")
    table.add_column("CMDS (📚)")
    table.add_column("index (🏷)")
    table.add_column("vault dest")
    for rule in taxonomy():
        cmds = rule_cmds(rule)
        table.add_row(
            rule.folder_name,
            rule.note_type,
            cmds or "-",
            rule.index or default_index_for(cmds, rule.note_type),
            rule.vault_dest or "-",
        )
    console.print(table)


@safe_command(name="taxonomy-upgrade")
def taxonomy_upgrade(
    dry_run: bool = typer.Option(False, "--dry-run", help="Show changes without writing."),
) -> None:
    """Add CMDS/index/vault_dest/hint fields to data/classification.json.

    Missing fields are filled from the shipped default taxonomy (matched by
    folder name); existing values are never overwritten. A `.bak` copy is
    written next to the file first.
    """
    import json as _json
    import shutil

    from core.classification import DEFAULT_TAXONOMY, reload_taxonomy
    from core.paths import DATA_DIR

    user_file = DATA_DIR / "classification.json"
    if not user_file.exists():
        console.print(
            "[dim]no data/classification.json — shipped defaults already carry the fields[/dim]"
        )
        return
    raw = _json.loads(user_file.read_text(encoding="utf-8"))
    folders = raw.get("folders", raw) if isinstance(raw, dict) else raw
    defaults = {r.folder_name: r for r in DEFAULT_TAXONOMY}
    changed: list[str] = []
    for entry in folders:
        name = entry.get("folder_name", "")
        default = defaults.get(name)
        added = []
        for key in ("cmds", "index", "vault_dest", "hint"):
            if entry.get(key):
                continue
            value = getattr(default, key, "") if default else ""
            if key == "cmds" and not value and str(entry.get("cmds_category", "")).startswith("📚"):
                value = entry["cmds_category"]
            if value:
                entry[key] = value
                added.append(f"{key}={value}")
        if added:
            changed.append(f"{name}: " + ", ".join(added))
    for line in changed:
        console.print(f"  + {line}")
    if not changed:
        console.print("[green]already up to date[/green]")
        return
    if dry_run:
        console.print(f"[dim]dry-run — {len(changed)} folders would change[/dim]")
        return
    shutil.copy2(user_file, user_file.with_suffix(".json.bak"))
    user_file.write_text(_json.dumps(raw, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    reload_taxonomy()
    console.print(
        f"[green]updated {len(changed)} folders[/green] (backup: classification.json.bak)"
    )


@safe_command(name="tags")
def tags_list(file_id: str) -> None:
    """List Obsidian-style local tags for one Plaud file."""
    storage = Storage()
    rows = storage.list_note_tags(file_id)
    if not rows:
        console.print("[yellow]no tags[/yellow]")
        return
    for row in rows:
        console.print(f"#{row['tag']}  [dim]{row['source']}[/dim]")


@safe_command(name="tag-add")
def tag_add(
    file_id: str,
    tags: list[str] = typer.Argument(..., help="One or more tags, no # needed."),
) -> None:
    """Add manual Obsidian-style tags. Spaces are normalized to hyphens."""
    storage = Storage()
    added = storage.add_note_tags(file_id, tags, source="manual", now=int(time.time()))
    if not added:
        console.print("[yellow]no valid tags[/yellow]")
        return
    console.print("[green]added[/green] " + ", ".join(f"#{tag}" for tag in added))


@safe_command(name="tags-all")
def tags_all(json_out: bool = typer.Option(False, "--json")) -> None:
    """List every tag with its file count, busiest first. Pinned tags marked."""
    storage = Storage()
    counts = storage.tag_counts()
    pinned = set(app_config.pinned_tags())
    if json_out:
        _emit_json(
            {
                "pinned": app_config.pinned_tags(),
                "tags": [{"tag": t, "count": n, "pinned": t in pinned} for t, n in counts],
            }
        )
        return
    if not counts:
        console.print("[yellow]no tags yet[/yellow]")
        return
    for tag, n in counts:
        mark = "📌 " if tag in pinned else "   "
        console.print(f"{mark}#{tag}  [dim]{n}[/dim]")


@safe_command(name="tag-pin")
def tag_pin(
    tag: str,
    off: bool = typer.Option(False, "--off", help="Unpin instead of pin."),
) -> None:
    """Pin (or --off to unpin) a tag to the top of the app's Tags sidebar."""
    normalized = normalize_tags([tag])
    if not normalized:
        raise typer.BadParameter(f"invalid tag: {tag}")
    clean = normalized[0]
    current = app_config.pinned_tags()
    if off:
        app_config.set_pinned_tags([t for t in current if t != clean])
        console.print(f"[green]unpinned[/green] #{clean}")
    elif clean not in current:
        app_config.set_pinned_tags([*current, clean])
        console.print(f"[green]pinned[/green] #{clean}")
    else:
        console.print(f"[dim]already pinned[/dim] #{clean}")


@safe_command(name="tag-remove")
def tag_remove(
    file_id: str,
    tags: list[str] = typer.Argument(..., help="One or more tags, no # needed."),
) -> None:
    """Remove local tags from one Plaud file."""
    storage = Storage()
    removed = storage.remove_note_tags(file_id, tags)
    if not removed:
        console.print("[yellow]no valid tags[/yellow]")
        return
    console.print("[green]removed[/green] " + ", ".join(f"#{tag}" for tag in removed))


@safe_command(name="metadata-generate")
def metadata_generate(
    file_id: str,
    model: str = typer.Option(
        "", help=MODEL_HELP + " Empty = configured metadata model (plaud config-metadata-model)."
    ),
    model_id: str = typer.Option("", help="Optional provider API model id override."),
    vault: Path | None = None,
    no_ai: bool = typer.Option(False, help="Use deterministic keyword fallback only."),
    no_auto_folder: bool = typer.Option(False, help="Do not move the Plaud file into folder."),
    min_folder_confidence: float = typer.Option(0.5, help="Minimum confidence for auto-folder."),
) -> None:
    """Generate local metadata + auto tags using summaries/transcripts and CMDS context."""
    import json as _json
    from core.metadata import generate_note_metadata

    storage = Storage()
    ensure_content_cached(storage, file_id)
    model = model or app_config.metadata_model()
    metadata = generate_note_metadata(
        storage,
        file_id,
        model=model,
        model_id=model_id,
        vault_path=vault or app_config.obsidian_vault(),
        use_ai=not no_ai,
    )
    confidence = float(metadata.get("classification_confidence") or 0)
    if not no_auto_folder and metadata.get("folder_name") and confidence >= min_folder_confidence:
        try:
            folder_id = move_to_named_folder(
                storage,
                file_id,
                str(metadata["folder_name"]),
            )
            metadata["folder_id"] = folder_id
            storage.update_note_folder(
                file_id,
                folder_id=folder_id,
                folder_name=str(metadata["folder_name"]),
                now=int(time.time()),
            )
        except Exception as exc:
            console.print(f"[yellow]folder auto-move skipped[/yellow] {exc}")
    elif not no_auto_folder and metadata.get("folder_name"):
        console.print(
            f"[yellow]folder auto-move skipped[/yellow] "
            f"low confidence {confidence:.2f} < {min_folder_confidence:.2f}"
        )
    console.print_json(json=_json.dumps(metadata, ensure_ascii=False))


@safe_command(name="dual")
def dual_cmd(
    file_id: str,
    map_pairs: list[str] = typer.Option(
        [], "--map", help="Speaker real names: --map speaker_0=구요한 --map speaker_1=홍길동"
    ),
    auto_approve: bool = typer.Option(
        False, "--auto-approve", help="Accept proposed names with confidence ≥ 0.7 without asking."
    ),
    continue_unmapped: bool = typer.Option(
        False,
        "--continue-unmapped",
        help="Continue to final transcript/summary with existing speaker labels; names can be edited later.",
    ),
    to_vault: bool = typer.Option(
        False, "--to-vault", help="After vault-ready, land the transcript note in the vault inbox."
    ),
    model: str = typer.Option("", help=MODEL_HELP + " Empty = configured metadata model."),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Dual-transcribe pipeline: ElevenLabs 전사 → 실명 매핑 → Plaud×CMDS 교차분석 → (볼트).

    Idempotent & resumable — re-run to continue from where it paused.
    Pauses at `relabel-pending` until speaker names are confirmed
    (--map / --auto-approve), unless --continue-unmapped is selected.
    """
    from dataclasses import asdict as _asdict

    from core.dual_pipeline import advance

    speaker_map: dict[str, str] = {}
    for pair in map_pairs:
        if "=" not in pair:
            raise typer.BadParameter(f"expected speaker_n=이름, got {pair}")
        k, v = pair.split("=", 1)
        speaker_map[k.strip()] = v.strip()

    report = advance(
        Storage(),
        file_id,
        speaker_map=speaker_map or None,
        auto_approve=auto_approve,
        continue_unmapped=continue_unmapped,
        to_vault=to_vault,
        model=model,
        progress=lambda msg: None if json_out else console.print(f"  [dim]{msg}[/dim]"),
    )
    if json_out:
        _emit_json(_asdict(report))
        return
    if report.error:
        console.print(f"[red]{report.status}[/red] — {report.error}")
        raise typer.Exit(1)
    if report.status == "relabel-pending":
        console.print("[yellow]⏸ relabel-pending[/yellow] — 화자 실명을 확인해 주세요:")
        for p in report.proposal:
            name = p.get("name") or "?"
            conf = f" ({float(p.get('confidence') or 0):.0%})" if p.get("name") else ""
            ev = f" — {p['evidence']}" if p.get("evidence") else ""
            console.print(f"  {p['speaker']:>12} → {name}{conf}{ev}")
        console.print(
            "\n적용: [bold]uv run plaud dual "
            f"{file_id} --map speaker_0=이름 …[/bold]  (또는 --auto-approve)"
        )
        return
    steps = ", ".join(report.steps) or "nothing to do"
    console.print(f"[green]{report.status}[/green] — {steps}")
    if report.vault_path:
        console.print(f"  → {report.vault_path}")


@safe_command(name="dual-speakers")
def dual_speakers_cmd(
    file_id: str,
    refresh: bool = typer.Option(False, "--refresh", help="Regenerate the proposal."),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Show (or regenerate) the speaker real-name proposal for a recording."""
    import json as _json

    from core.dual_pipeline import mark
    from core.dual_speakers import (
        SpeakerProposalUnavailable,
        proposal_is_empty,
        propose_speaker_names,
        speaker_skeleton,
    )

    storage = Storage()
    mark(storage, file_id)
    row = storage.get_dual(file_id)
    proposal = _json.loads(row["speaker_proposal"] or "[]") if row else []
    unavailable = ""
    # A failed run persists one blank entry per speaker. That is truthy, so
    # testing `not proposal` alone would treat it as an answer and never retry.
    if refresh or not proposal or proposal_is_empty(proposal):
        try:
            proposal = propose_speaker_names(storage, file_id)
        except SpeakerProposalUnavailable as exc:
            # Keep the speaker list so the confirmation sheet still works by
            # hand, and record why no names were suggested.
            unavailable = str(exc)
            proposal = speaker_skeleton(storage, file_id)
        storage.upsert_dual(
            file_id,
            speaker_proposal=_json.dumps(proposal, ensure_ascii=False),
            error=unavailable or None,
            now=int(time.time()),
        )
    if json_out:
        payload = {"file_id": file_id, "proposal": proposal}
        if unavailable:
            payload["unavailable"] = unavailable
        _emit_json(payload)
        return
    if not proposal:
        console.print("[yellow]no proposal[/yellow] — run cmds-transcribe (or plaud dual) first")
        return
    if unavailable:
        console.print(f"[yellow]no suggestions[/yellow] — {unavailable}")
        console.print("  speakers are listed below; confirm the names by hand")
    for p in proposal:
        name = p.get("name") or "?"
        conf = f" ({float(p.get('confidence') or 0):.0%})" if p.get("name") else ""
        ev = f" — {p['evidence']}" if p.get("evidence") else ""
        console.print(f"  {p['speaker']:>12} → {name}{conf}{ev}")


@safe_command(name="dual-status")
def dual_status_cmd(json_out: bool = typer.Option(False, "--json")) -> None:
    """List recordings in the dual-transcribe pipeline and their stage."""
    rows = Storage().list_dual()
    if json_out:
        payload = [
            {
                "file_id": r["file_id"],
                "status": r["status"],
                "error": r["error"] or "",
                "vault_path": r["vault_path"] or "",
                "updated_at": r["updated_at"],
            }
            for r in rows
        ]
        _emit_json({"items": payload})
        return
    if not rows:
        console.print("[dim]no recordings in the dual pipeline[/dim]")
        return
    for r in rows:
        err = f"  [red]{r['error']}[/red]" if r["error"] else ""
        console.print(f"  {r['status']:>15}  {r['file_id']}{err}")


@safe_command(name="dual-send")
def dual_send_cmd(
    file_id: str,
    model: str = typer.Option(
        "", help="Integrated artifact's model label. Empty = metadata model."
    ),
    open_note: bool = typer.Option(
        False, "--open", help="Open the note in Obsidian after landing."
    ),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Land the dual-transcribed final note in the vault's Plaud transcript inbox lane."""
    from dataclasses import asdict as _asdict

    from core.dual_vault import send_dual_to_vault

    storage = Storage()
    provider = model or app_config.metadata_model()
    label = app_config.model_id_for(provider) or provider
    result = send_dual_to_vault(storage, file_id, model=label)
    if result.status == "ok":
        storage.upsert_dual(
            file_id, status="vault-sent", vault_path=result.path, now=int(time.time())
        )
        storage.update_usage_status(file_id, "vault-linked", now=int(time.time()))
        if open_note and result.obsidian_url:
            subprocess.run(["open", result.obsidian_url], check=False)
    if json_out:
        _emit_json(_asdict(result))
        return
    if result.status == "ok":
        console.print(f"[green]landed[/green] → {result.path}")
        return
    console.print(f"[red]dual-send failed[/red] ({result.status}) — {result.detail}")
    raise typer.Exit(1)


@safe_command(name="dual-unmark")
def dual_unmark_cmd(file_id: str) -> None:
    """Remove a recording from the dual pipeline (generated artifacts stay)."""
    from core.dual_pipeline import unmark

    unmark(Storage(), file_id)
    console.print(f"[green]unmarked[/green] {file_id}")


@safe_command(name="reuse")
def reuse_mark(
    file_id: str,
    channel: str = typer.Argument(
        "",
        help="newsletter | lecture | shorts | sns | consulting | research | other. Empty = list.",
    ),
    status: str = typer.Option("flagged", help="flagged | drafted | published"),
    note: str = typer.Option("", help="Free-text context (e.g. 게임 지식확장 사례로)."),
    clear: bool = typer.Option(False, "--clear", help="Remove the mark for this channel."),
    json_output: bool = typer.Option(False, "--json"),
) -> None:
    """Mark a recording as material for an output channel (content reuse check)."""
    import json as _json

    from core import reuse as reuse_mod

    storage = Storage()
    if not channel:
        summary = reuse_mod.reuse_summary(storage, file_id)
        if json_output:
            console.print_json(json=_json.dumps(summary, ensure_ascii=False))
            return
        if not summary["targets"]:
            console.print("[dim]no reuse marks[/dim]")
            return
        for t in summary["targets"]:
            note_part = f"  — {t['note']}" if t["note"] else ""
            console.print(f"  {t['channel']:>10}: {t['status']}{note_part}")
        return

    try:
        channel = reuse_mod.validate_channel(channel)
        status = reuse_mod.validate_status(status)
    except ValueError as exc:
        raise typer.BadParameter(str(exc)) from exc

    if clear:
        removed = storage.clear_reuse(file_id, channel)
        console.print(
            f"[green]cleared[/green] {channel} ({removed})"
            if removed
            else f"[yellow]no mark for {channel}[/yellow]"
        )
        return
    storage.set_reuse(file_id, channel, status=status, note=note or None, now=int(time.time()))
    note_part = f" — {note}" if note else ""
    console.print(f"[green]marked[/green] {channel}: {status}{note_part}")


@safe_command(name="reuse-query")
def reuse_query(
    channel: str = typer.Argument("", help="Filter by channel. Empty = all marks."),
    status: str = typer.Option("", help="Filter: flagged | drafted | published."),
    json_output: bool = typer.Option(False, "--json"),
) -> None:
    """What material do I have for a channel? (e.g. plaud reuse-query newsletter)"""
    import json as _json

    from core import reuse as reuse_mod

    if channel:
        channel = reuse_mod.validate_channel(channel)
    if status:
        status = reuse_mod.validate_status(status)
    rows = Storage().query_reuse(channel=channel or None, status=status or None)
    if json_output:
        payload = [
            {
                "file_id": r["file_id"],
                "filename": r["filename"],
                "channel": r["channel"],
                "status": r["status"],
                "note": r["note"] or "",
                "updated_at": r["updated_at"],
            }
            for r in rows
        ]
        console.print_json(json=_json.dumps(payload, ensure_ascii=False))
        return
    if not rows:
        console.print("[dim]no reuse marks[/dim]")
        return
    table = Table(box=None)
    table.add_column("channel")
    table.add_column("status")
    table.add_column("recording")
    table.add_column("note")
    for r in rows:
        table.add_row(
            r["channel"], r["status"], (r["filename"] or r["file_id"])[:48], r["note"] or ""
        )
    console.print(table)


@safe_command(name="metadata-auto")
def metadata_auto(
    limit: int = typer.Option(0, help="Max files this run. 0 = configured limit."),
    since_days: int = typer.Option(
        7, help="Only files whose content was cached in the last N days."
    ),
    backfill: bool = typer.Option(
        False, "--backfill", help="Ignore recency — process the whole backlog."
    ),
    model: str = typer.Option("", help=MODEL_HELP + " Empty = configured metadata model."),
    dry_run: bool = typer.Option(
        False, "--dry-run", help="List what would be generated, change nothing."
    ),
    json_output: bool = typer.Option(False, "--json", help="Print the report as JSON."),
) -> None:
    """Generate metadata for eligible files (cached content, no metadata yet).

    This is what sync-content triggers automatically when auto_metadata is on.
    Folder placement is suggestion-only here; use `plaud classify --apply` to move files.
    """
    import json as _json
    from dataclasses import asdict

    from core.auto_metadata import run_auto_metadata

    report = run_auto_metadata(
        Storage(),
        model=model,
        limit=limit or None,
        since_days=since_days,
        backfill=backfill,
        dry_run=dry_run,
    )
    if json_output:
        console.print_json(json=_json.dumps(asdict(report), ensure_ascii=False))
        return
    console.print(escape(report.summary()))
    for file_id, err in report.failed.items():
        console.print(f"  [red]failed[/red] {file_id}: {escape(err[:120])}")
    if report.stopped:
        console.print(
            "  [yellow]stopped after a provider failure[/yellow] — "
            "the rest waits for the next sync or run"
        )
    if report.remaining:
        console.print(
            f"  [yellow]{report.remaining} more eligible[/yellow] — "
            "run again or raise the limit (plaud config-auto-metadata on --limit N)"
        )


@safe_command(name="classify")
def classify_recordings(
    apply: bool = typer.Option(False, "--apply", help="Move files into classified folders."),
    include_filed: bool = typer.Option(False, help="Also reclassify files already in folders."),
    limit: int = typer.Option(0, help="Max files to inspect. 0 = no limit."),
    min_confidence: float = typer.Option(0.5, help="Minimum confidence required for --apply."),
    json_output: bool = typer.Option(False, "--json", help="Print JSON rows."),
    only: list[str] = typer.Option(
        None, "--only", help="Restrict to these file ids (repeatable). Used by the app preview."
    ),
    llm: bool | None = typer.Option(
        None,
        "--llm/--no-llm",
        help="Let the classify model arbitrate weak rule verdicts (default: config classify_llm_assist).",
    ),
    folder: str = typer.Option(
        "",
        "--folder",
        help="Force this taxonomy folder for the --only files (app preview override).",
    ),
    append_undo: bool = typer.Option(
        False, "--append-undo", help="Append to the previous undo group (app multi-folder apply)."
    ),
) -> None:
    """Classify recordings into the Plaud folder taxonomy (rules first, LLM arbitration for weak verdicts)."""
    import json as _json
    from core.auto_folder import classify_with_assist
    from core.classify_history import capture_state, write_manifest
    from core.metadata import build_recording_snapshot
    from core.paths import DATA_DIR

    storage = Storage()
    rows = storage.files_for_classification(
        include_filed=include_filed,
        limit=limit or None,
    )
    if only:
        wanted = set(only)
        rows = [r for r in rows if r["id"] in wanted]
    results = []
    moved_manifest: list[dict] = []
    manifest_path = DATA_DIR / "last_classify.json"
    if apply and append_undo and manifest_path.exists():
        moved_manifest = _json.loads(manifest_path.read_text(encoding="utf-8")).get("moved", [])
    manifest = {"version": 2, "at": int(time.time()), "moved": moved_manifest}
    # After one provider failure the remaining weak rows keep their rule verdict
    # instead of calling the same dead provider again.
    breaker = ProviderBreaker()
    for row in rows:
        snapshot = build_recording_snapshot(storage, row["id"])
        if folder:
            from core.classification import classification_from_rule, rule_by_folder

            rule = rule_by_folder(folder)
            if rule is None:
                raise typer.BadParameter(f"unknown taxonomy folder: {folder}")
            from core.auto_folder import AssistedClassification

            assisted = AssistedClassification(
                classification_from_rule(
                    rule,
                    keywords=list(snapshot.get("keywords") or []),
                    confidence=1.0,
                    reason="chosen by user",
                    source="manual",
                )
            )
        else:
            assisted = classify_with_assist(snapshot, use_llm=llm, breaker=breaker)
        classification = assisted.classification
        moved_to = ""
        error = assisted.llm_error if assisted.llm_error and not assisted.used_llm else ""
        if apply and classification.confidence >= min_confidence:
            before = capture_state(storage, row["id"])
            entry = None
            try:
                if len(before["folder_ids"]) > 1:
                    raise ValueError("repair multiple folder assignments with folder-doctor first")
                moved_to = move_to_named_folder(storage, row["id"], classification.folder_name)
                previous = next(
                    (item for item in moved_manifest if item["file_id"] == row["id"]), None
                )
                entry = {
                    "file_id": row["id"],
                    "folder_id": moved_to,
                    "folder_name": classification.folder_name,
                    "title": snapshot["title"],
                    "before": previous.get("before", before) if previous else before,
                    "after": capture_state(storage, row["id"]),
                }
                if previous:
                    moved_manifest[moved_manifest.index(previous)] = entry
                else:
                    moved_manifest.append(entry)
                write_manifest(manifest_path, manifest)
                now = int(time.time())
                # usage_status=None → COALESCE keeps an existing lifecycle
                # value (metadata-ready / vault-linked) instead of resetting
                # it to "unused" on every re-classify.
                existing = storage.get_note_metadata(row["id"])
                existing_json = _json.loads(existing["metadata_json"] or "{}") if existing else {}
                storage.upsert_note_metadata(
                    file_id=row["id"],
                    title=snapshot["title"],
                    note_type=classification.note_type,
                    status=None if existing else "inProgress",
                    usage_status=None if existing else "unused",
                    category=classification.cmds or classification.cmds_category,
                    folder_id=moved_to,
                    folder_name=classification.folder_name,
                    metadata={
                        **existing_json,
                        "file_id": row["id"],
                        "title": snapshot["title"],
                        "category": classification.cmds or classification.cmds_category,
                        "cmds": classification.cmds,
                        "index": classification.index,
                        "vault_dest": classification.vault_dest,
                        "folder_name": classification.folder_name,
                        "classification_confidence": classification.confidence,
                        "classification_reason": classification.reason,
                        "classification_source": classification.source,
                        "classification_alternatives": list(classification.alternatives),
                        "classification_llm_status": assisted.llm_status,
                        "classification_llm_error": assisted.llm_error,
                    },
                    now=now,
                )
                storage.replace_generated_note_tags(
                    row["id"],
                    normalize_tags([*classification.tags, *assisted.llm_tags]),
                    source="auto",
                    now=now,
                )
            except Exception as exc:
                error = str(exc)
                Console(stderr=json_output).print(
                    f"[yellow]classify apply skipped[/yellow] {row['id']}: {error}"
                )
            finally:
                if entry is not None:
                    entry["after"] = capture_state(storage, row["id"])
                    write_manifest(manifest_path, manifest)
        payload = {
            "file_id": row["id"],
            "title": snapshot["title"],
            "folder_name": classification.folder_name,
            "note_type": classification.note_type,
            "category": classification.cmds or classification.cmds_category,
            "cmds": classification.cmds,
            "index": classification.index,
            "vault_dest": classification.vault_dest,
            "confidence": classification.confidence,
            "reason": classification.reason,
            "source": classification.source,
            "alternatives": list(classification.alternatives),
            "moved_to": moved_to,
            "error": error,
            "llm_status": assisted.llm_status,
            "llm_error": assisted.llm_error,
        }
        results.append(payload)

    if json_output:
        console.print_json(json=_json.dumps(results, ensure_ascii=False))
        return

    not_assisted = ("failed", "unavailable", "skipped")
    llm_failed = [i for i in results if i["llm_status"] in not_assisted]
    for item in results:
        action = f" -> {item['moved_to']}" if item["moved_to"] else ""
        error = f" [red]{escape(item['error'])}[/red]" if item["error"] else ""
        src = " [magenta]llm[/magenta]" if item["source"] == "llm" else ""
        if item["llm_status"] in not_assisted:
            src += f" [yellow]llm {item['llm_status']}[/yellow]"
        console.print(
            f"{item['confidence']:.2f}{src}  [bold]{item['folder_name']}[/bold]{action}  "
            f"[dim]{item['title']} · {item['cmds'] or '-'} · {item['index']}[/dim]{error}"
        )
    if llm_failed:
        reason = breaker.reason or llm_failed[0]["llm_error"]
        console.print(
            f"[yellow]LLM assist failed for {len(llm_failed)} recordings[/yellow]: {escape(reason)}",
            soft_wrap=True,
        )
    if apply:
        console.print(
            f"[green]moved {len(moved_manifest)}[/green] — undo with `plaud classify-undo`"
        )


@safe_command(name="search")
def search_cmd(
    query: str = typer.Argument(..., help='All terms must match. Use "exact phrase" and -exclude.'),
    limit: int = typer.Option(50, "--limit", min=1),
    json_out: bool = typer.Option(False, "--json"),
    semantic: bool = typer.Option(False, "--semantic", help="Also rank local embedding matches."),
    literal: bool = typer.Option(
        False, "--no-glossary", help="Disable confirmed glossary expansion."
    ),
) -> None:
    """Search the local cache. No cloud calls, including in semantic mode."""
    from core.recording_search import search

    result = search(Storage(), query, limit=limit, expand=not literal, semantic=semantic)
    if json_out:
        _emit_json(result)
        return
    if result["expanded"]:
        console.print("Glossary: " + ", ".join(result["expanded"]), markup=False)
    if "warning" in result:
        console.print(result["warning"], style="yellow", markup=False)
    if "indexed" in result:
        console.print(
            f"Semantic index: {result['indexed']}/{result['total']} (refresh: search-index)"
        )
    if not result["hits"]:
        console.print(f"[yellow]no matches[/yellow] for {escape(repr(query))}")
    for h in result["hits"]:
        name = h["filename"] or h["file_id"]
        console.print(
            f"[bold]{escape(name)}[/bold]  [dim]{escape(h['file_id'])} · {h['match']}[/dim]"
        )
        if h["snippet"]:
            console.print(f"  {h['snippet']}", markup=False, emoji=False)


@safe_command(name="search-index")
def search_index(json_out: bool = typer.Option(False, "--json")) -> None:
    """Build or refresh offline speech and summary embeddings; resume unchanged rows."""
    from core.recording_search import SemanticError, vectors

    try:
        result = vectors(Storage(), action="index")
    except SemanticError as exc:
        if json_out:
            _emit_json({"warning": str(exc)})
        else:
            Console(stderr=True).print(str(exc), markup=False)
        raise typer.Exit(1) from None
    if json_out:
        _emit_json(result)
    else:
        console.print(
            f"{result['total']} recordings · {result['chunks']} chunks · {result['indexed']} updated · {result['removed']} removed"
        )


@safe_command(name="search-app", hidden=True)
def search_app() -> None:
    """Native bridge: never put personal search text or lists of IDs in argv."""
    from core.recording_search import search

    req = json.load(sys.stdin)
    if not isinstance(req.get("ids"), list) or not all(isinstance(i, str) for i in req["ids"]):
        raise typer.BadParameter("expected scoped IDs")
    _emit_json(
        search(
            Storage(),
            req["query"],
            limit=req["limit"],
            ids=req["ids"],
            semantic=req["semantic"],
            expand=req.get("expand", True),
        )
    )


@safe_command(name="search-glossary", hidden=True)
def search_glossary() -> None:
    from core.recording_search import dictionary

    _emit_json(dictionary())


@safe_command(name="search-reindex")
def search_reindex() -> None:
    """Rebuild the full-content search index from cached recordings."""
    n = Storage().rebuild_search_index()
    console.print(f"[green]indexed {n}[/green] recordings for search")


@safe_command(name="prune-empty-cache")
def prune_empty_cache(
    refetch: bool = typer.Option(
        False, "--refetch", help="Immediately re-fetch each cleared file from Plaud."
    ),
) -> None:
    """Clear stale empty caches (recordings stored before Plaud finished
    processing) so they show as uncached and re-fetch with real content."""
    storage = Storage()
    ids = storage.delete_empty_content()
    if not ids:
        console.print("[green]ok[/green] no empty caches to prune")
        return
    console.print(f"[green]pruned {len(ids)}[/green] empty caches")
    if not refetch:
        console.print("  re-fetch via the app Backfill button, by clicking each, or --refetch")
        return
    cfg = load_config()
    ok = 0
    with PlaudClient(cfg) as client:
        for fid in ids:
            try:
                content = client.file_content(fid)
                storage.save_content(content, now=int(time.time()))
                if not content.is_empty:
                    ok += 1
            except Exception as exc:  # noqa: BLE001 — report, keep going
                console.print(f"[yellow]skip[/yellow] {fid}: {exc}")
    console.print(f"[green]re-fetched {ok}[/green] / {len(ids)} (still-empty ones stay uncached)")


@safe_command(name="classify-undo")
def classify_undo(
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Restore the most recent classify run's folders, metadata, and tags."""
    import json as _json
    from core.classify_history import capture_state, restore_state, write_manifest
    from core.paths import DATA_DIR

    manifest_path = DATA_DIR / "last_classify.json"
    if not manifest_path.exists():
        msg = "no classify run to undo (no manifest found)"
        if json_out:
            _emit_json({"status": "nothing", "detail": msg, "reverted": 0})
        else:
            console.print(f"[yellow]{msg}[/yellow]")
        return
    manifest = _json.loads(manifest_path.read_text(encoding="utf-8"))
    moved = manifest.get("moved", [])
    cfg = load_config()
    storage = Storage()
    reverted = 0
    failed = []
    errors = {}
    with PlaudClient(cfg) as client:
        for entry in moved:
            fid = entry["file_id"]
            try:
                before = entry.get("before")
                if before is not None:
                    current = capture_state(storage, fid)
                    if entry.get("after") is not None and current not in (entry["after"], before):
                        raise ValueError("recording changed since classification; undo skipped")
                    client.set_file_folders(fid, before["folder_ids"])
                    restore_state(storage, fid, before)
                else:
                    # Old manifests did not capture pre-existing metadata.
                    # Preserve it; only undo the folder move they recorded.
                    client.set_file_folders(fid, [])
                    storage.set_file_folders(fid, [])
                    storage.update_note_folder(
                        fid, folder_id=None, folder_name=None, now=int(time.time())
                    )
                reverted += 1
            except Exception as exc:  # noqa: BLE001 — report, keep going
                failed.append(entry)
                errors[fid] = str(exc)
                Console(stderr=json_out).print(f"[yellow]skip[/yellow] {fid}: {exc}")
    if failed:
        write_manifest(manifest_path, {**manifest, "moved": failed})
    else:
        manifest_path.unlink(missing_ok=True)
    if json_out:
        _emit_json(
            {
                "status": "partial" if failed else "ok",
                "reverted": reverted,
                "failed": list(errors),
                "errors": errors,
            }
        )
    else:
        console.print(f"[green]reverted {reverted}[/green] files; {len(failed)} pending")
    if failed:
        raise typer.Exit(1)


def move_to_named_folder(storage: Storage, file_id: str, folder_name: str) -> str:
    """Ensure a Plaud folder exists, then assign a file to it both remotely and locally."""
    cfg = load_config()
    now = int(time.time())
    with PlaudClient(cfg) as client:
        folder = storage.folder_by_name(folder_name)
        if folder:
            folder_id = folder["id"]
        else:
            created = client.create_folder(folder_name)
            folder_id = created.id
            storage.replace_folders(client.list_folders(), now=now)
        client.set_file_folders(file_id, [folder_id])
    storage.set_file_folders(file_id, [folder_id])
    return folder_id


@safe_command(name="meeting-note")
def meeting_note(
    file_id: str,
    model: str = typer.Option("claude", help=MODEL_HELP),
    model_id: str = typer.Option("", help="Optional provider API model id override."),
    vault: Path | None = None,
    draft: Path | None = typer.Option(None, help="Optional manual draft note to merge."),
    out: Path | None = typer.Option(None, help="Optional explicit output markdown path."),
    no_ai: bool = typer.Option(False, help="Use deterministic fallback only."),
) -> None:
    """Write a CMDS-style meeting note into the main Obsidian vault."""
    from core.metadata import write_meeting_note

    # Need the vault unless an explicit output path was supplied.
    vault_path = vault or app_config.obsidian_vault()
    if out is None:
        vault_path = _require_vault(vault_path)

    storage = Storage()
    ensure_content_cached(storage, file_id)
    path = write_meeting_note(
        storage,
        file_id,
        model=model,
        model_id=model_id,
        vault_path=vault_path,
        draft_path=draft,
        out_path=out,
        use_ai=not no_ai,
    )
    console.print(f"[green]wrote[/green] {path}")


@safe_command()
def export(
    file_id: str,
    kind: str = typer.Argument(..., help="transcript|summary|outline|notes"),
    out: Path | None = None,
) -> None:
    """Export a content block to a file (or stdout)."""
    cfg = load_config()
    with PlaudClient(cfg) as client:
        content = client.file_content(file_id)

    if kind == "transcript":
        text = content.transcript_text()
    elif kind == "summary":
        text = content.summary_md or ""
    elif kind == "outline":
        text = content.outline_text()
    elif kind == "notes":
        text = "\n\n---\n\n".join(filter(None, [content.summary_md, *content.summary_extra_md]))
    else:
        raise typer.BadParameter(f"unknown kind: {kind}")

    if out:
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(text, encoding="utf-8")
        console.print(f"[green]wrote[/green] {out}")
    else:
        console.print(text)


@safe_command()
def obsidian(
    file_id: str,
    vault: Path | None = None,
    folder: str = typer.Option("00. Inbox", help="Subfolder inside vault"),
    dry_run: bool = False,
) -> None:
    """Send a Plaud file to Claude Code with a prompt that imports it into Obsidian.

    Builds a structured prompt containing transcript + summary, then launches
    `claude` in a new Terminal window so the user can watch the assistant
    file the note into the vault using existing skills (obsidian-markdown,
    cmds-format, etc.).
    """
    vault_path = _require_vault(vault)
    cfg = load_config()
    with PlaudClient(cfg) as client:
        content = client.file_content(file_id)

    prompt = build_obsidian_prompt(content=content, vault=vault_path, folder=folder)

    if dry_run:
        console.print(prompt)
        return

    launch_claude(prompt, cwd=vault_path)
    console.print(f"[green]launched Claude Code[/green] for {file_id}")


@safe_command(name="vaults")
def vaults_cmd(json_out: bool = typer.Option(False, "--json")) -> None:
    """List the configured Obsidian vaults that actually exist on disk."""
    from core.vault_compose import vault_choices

    choices = vault_choices()
    if json_out:
        _emit_json(choices)
        return
    if not choices:
        console.print("[yellow]no vault configured[/yellow] — `plaud config-vault <path>`")
        return
    for c in choices:
        console.print(f"  {c['key']:>5}  {c['name']}  [dim]{c['path']}[/dim]")


@safe_command(name="vault-compose")
def vault_compose_cmd(
    file_id: str,
    template: str = typer.Option(..., "--template", help="Template name, e.g. note-meeting."),
    to: str = typer.Option("main", "--to", help="main | wiki | <absolute vault path>"),
    dest: str = typer.Option("", "--dest", help="Subfolder; main vault only."),
    collection_purpose: str = typer.Option(
        "",
        "--collection-purpose",
        help="Why this was collected and how it will be reused. Required for --to wiki.",
    ),
    model: str = typer.Option("", help=MODEL_HELP + " Empty = configured model."),
    model_id: str = typer.Option("", "--id", help="Pin the API model id."),
    dry_run: bool = typer.Option(False, "--dry-run", help="Generate but do not write the note."),
    on_duplicate: str = typer.Option(
        "ask",
        "--on-duplicate",
        help="when this recording already has a note there: ask (report it, write nothing) | "
        "skip | overwrite (main vault only) | new",
    ),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Run a template over a recording and file the result in a vault.

    The main vault gets a note about the recording. The wiki gets an immutable
    raw source: the verbatim transcript under `## Original Content` with the
    summary above it, landed in `10. Raw Sources/`.
    """
    from core.vault_compose import WIKI_OVERWRITE_REFUSAL, compose
    from core.vault_send import ON_DUPLICATE, is_wiki_target, resolve_vault

    if on_duplicate not in ON_DUPLICATE:
        raise typer.BadParameter(f"--on-duplicate must be one of: {', '.join(ON_DUPLICATE)}")
    if on_duplicate == "overwrite" and is_wiki_target(to, resolve_vault(to)):
        raise typer.BadParameter(WIKI_OVERWRITE_REFUSAL)

    result = compose(
        file_id,
        template=template,
        to=to,
        dest=dest,
        collection_purpose=collection_purpose,
        model=model,
        model_id=model_id,
        dry_run=dry_run,
        on_duplicate=on_duplicate,
    )
    if json_out:
        _emit_json(result.as_dict())
        return
    if result.status == "duplicate":
        console.print(
            f"[yellow]already in the vault[/yellow]: {result.path} — "
            "re-run with --on-duplicate skip|overwrite|new"
        )
        raise typer.Exit(1)
    if result.status != "ok":
        console.print(f"[red]{result.status}[/red] — {result.detail}")
        raise typer.Exit(1)
    if result.action == "skipped":
        console.print(f"[yellow]skipped[/yellow] — already in the vault → {result.path}")
        return
    console.print(f"[green]ok[/green] {result.detail}")
    if result.path:
        console.print(f"  {result.path}")


@safe_command(name="vault-send")
def vault_send_cmd(
    file_id: str,
    to: str = typer.Option(
        "main",
        "--to",
        help="main | <absolute vault path>. The wiki takes raw sources: use vault-compose --to wiki.",
    ),
    dest: str = typer.Option(
        "",
        "--dest",
        help="folder inside the vault (default: 00. Inbox; meetings shortcut: 'meetings')",
    ),
    content: str = typer.Option(
        "integrated",
        "--content",
        help="integrated (default; falls back to summary→plaud) | summary | plaud | transcript",
    ),
    model: str = typer.Option("", help="pick the artifact generated by this model id"),
    template: str = typer.Option("", help="pick the artifact generated with this template"),
    via: str = typer.Option(
        "direct",
        "--via",
        help="direct (no AI, instant) | claude (headless `claude -p` reformat) | "
        "claude-window (interactive Terminal filing)",
    ),
    ai_model: str = typer.Option(
        "claude", "--ai-model", help="provider for --via claude: " + MODEL_HELP
    ),
    ai_model_id: str = typer.Option("", "--ai-model-id", help="API model id override"),
    with_transcript: bool = typer.Option(
        False, "--with-transcript", help="append the full transcript to the note"
    ),
    open_note: bool = typer.Option(False, "--open", help="open the note in Obsidian after writing"),
    on_duplicate: str = typer.Option(
        "ask",
        "--on-duplicate",
        help="when this recording already has a note in the vault: ask (report it, write "
        "nothing) | skip | overwrite | new",
    ),
    json_out: bool = typer.Option(
        False, "--json", help="Emit JSON and always exit 0; callers check the status field."
    ),
) -> None:
    """Send generated content (integrated-first) into an Obsidian vault.

    Examples:
      plaud vault-send <id>                          # integrated → main vault 00. Inbox
      plaud vault-send <id> --dest meetings          # → 60. Collections/63. Meetings
      plaud vault-send <id> --via claude             # claude -p가 CMDS 컨벤션으로 정형화
      plaud vault-send <id> --via claude-window      # Terminal의 Claude Code가 직접 파일링

    The wiki is not a target: it takes raw sources, written by
    `plaud vault-compose <id> --to wiki --template <note-...> --collection-purpose "..."`.
    """
    from dataclasses import asdict as _asdict

    from rich.markup import escape

    from core.vault_send import (
        MEETINGS_DEST,
        ON_DUPLICATE,
        WIKI_SEND_REFUSAL,
        VaultSendResult,
        build_filing_prompt,
        early_duplicate_result,
        resolve_content,
        resolve_vault,
        send_destination,
        send_duplicates,
        sends_into_wiki,
        unique_note_path,
        vault_send,
    )

    if on_duplicate not in ON_DUPLICATE:
        raise typer.BadParameter(f"--on-duplicate must be one of: {', '.join(ON_DUPLICATE)}")
    if dest.strip().lower() in ("meetings", "meeting"):
        dest = MEETINGS_DEST

    def report(result: VaultSendResult) -> None:
        if result.status == "ok" and open_note and result.obsidian_url:
            subprocess.run(["open", result.obsidian_url], check=False)
        if json_out:
            _emit_json(_asdict(result))
            return
        if result.status == "ok":
            if result.action == "skipped":
                console.print(f"[yellow]skipped[/yellow] — already in the vault → {result.path}")
            elif result.action == "overwritten":
                console.print(f"[green]overwrote[/green] → {result.path}")
            else:
                console.print(
                    f"[green]sent[/green] ({result.content}, via {result.via}) → {result.path}"
                )
            return
        if result.status == "duplicate":
            console.print(
                f"[yellow]already in the vault[/yellow]: {result.path} — "
                "re-run with --on-duplicate skip|overwrite|new"
            )
            raise typer.Exit(1)
        console.print(f"[red]vault-send failed[/red] ({result.status}) — {result.detail}")
        raise typer.Exit(1)

    if via == "claude-window":
        # Interactive filing: Claude Code in a Terminal window writes the note
        # itself, so there is no deterministic output path to report.
        from core.metadata import build_recording_snapshot, recorded_date

        if on_duplicate == "overwrite":
            raise typer.BadParameter("overwrite is not supported with --via claude-window")
        vault_path = resolve_vault(to)
        # Same refusal as vault_send — target and effective --dest folder —
        # before the database or a Terminal opens.
        if sends_into_wiki(to, vault_path, dest):
            if json_out:
                refused = VaultSendResult("wiki_unsupported", WIKI_SEND_REFUSAL, via=via)
                _emit_json(_asdict(refused))
                return
            console.print(f"[red]wiki_unsupported[/red] — {escape(WIKI_SEND_REFUSAL)}")
            raise typer.Exit(1)
        if vault_path is None:
            console.print("[red]vault not configured[/red] — run: uv run plaud config-vault <path>")
            raise typer.Exit(1)
        storage = Storage()
        snapshot = build_recording_snapshot(storage, file_id)
        resolved = resolve_content(
            storage, file_id, snapshot, content=content, model=model, template=template
        )
        if resolved is None:
            console.print(f"[red]no '{content}' output found[/red] — generate one first")
            raise typer.Exit(1)
        date = recorded_date(snapshot)
        existing = send_duplicates(
            storage,
            file_id,
            vault=vault_path,
            dest=dest,
            title=snapshot["title"],
            date=date,
        )
        early = early_duplicate_result(
            existing, on_duplicate, vault=vault_path, content=resolved.kind, via=via
        )
        if early is not None:
            report(early)
            return
        # Claude writes the file itself, so it gets the exact unused name the
        # direct sender would pick, and — for `new` — the notes to leave alone.
        folder = send_destination(vault_path, dest)
        filename = unique_note_path(folder, date.replace("-", ""), snapshot["title"]).name
        prompt = build_filing_prompt(
            vault=vault_path,
            dest=dest.strip() or "00. Inbox",
            title=snapshot["title"],
            file_id=file_id,
            resolved=resolved,
            with_transcript=with_transcript,
            filename=filename,
            keep=[
                str(Path(e["path"]).resolve().relative_to(vault_path.resolve())) for e in existing
            ],
        )
        launch_claude(prompt, cwd=vault_path)
        if json_out:
            _emit_json({"status": "ok", "via": "claude-window", "detail": "Claude Code launched"})
        else:
            console.print(f"[green]launched Claude Code[/green] for {file_id} → {vault_path}")
        return

    result = vault_send(
        file_id,
        to=to,
        dest=dest,
        content=content,
        model=model,
        template=template,
        via=via,
        with_transcript=with_transcript,
        ai_model=ai_model,
        ai_model_id=ai_model_id,
        on_duplicate=on_duplicate,
    )
    report(result)


@safe_command(name="audio-url")
def audio_url(file_id: str) -> None:
    """Print the (short-lived) signed URL for streaming a file's audio."""
    cfg = load_config()
    with PlaudClient(cfg) as client:
        # temp_url() is mp3-first (AVPlayer-compatible) and raises if absent.
        url = client.temp_url(file_id)
    console.print(url)


@safe_command()
def web(
    file_id: str,
    open_browser: bool = typer.Option(False, "--open", "-o", help="Open in default browser"),
    copy: bool = typer.Option(False, "--copy", "-c", help="Copy URL to clipboard (macOS)"),
) -> None:
    """Print (and optionally open / copy) the web.plaud.ai URL for a session."""
    url = f"https://web.plaud.ai/file/{file_id}"
    console.print(url)
    if open_browser:
        subprocess.run(["open", url], check=False)
    if copy:
        subprocess.run(["pbcopy"], input=url.encode(), check=False)


@safe_command(name="elevenlabs-status")
def elevenlabs_status_cmd(json_out: bool = typer.Option(False, "--json")) -> None:
    """Remaining ElevenLabs STT credits and the next reset date."""
    from core.transcribe import elevenlabs_subscription

    info = elevenlabs_subscription()
    if json_out:
        _emit_json(info)
        return
    if info["status"] != "ok":
        console.print(f"[yellow]{info['status']}[/yellow] — {info.get('detail', '')}")
        raise typer.Exit(1)
    reset = (
        datetime.fromtimestamp(info["reset_at"]).strftime("%Y-%m-%d") if info["reset_at"] else "?"
    )
    console.print(
        f"ElevenLabs [bold]{info['tier']}[/bold]: "
        f"{info['remaining']:,} / {info['limit']:,} credits left · resets {reset}"
    )


@safe_command(name="cmds-transcribe")
def cmds_transcribe(
    file_id: str,
    diarize: bool = typer.Option(True, help="Enable speaker diarization"),
    model: str = typer.Option("scribe_v1", help="ElevenLabs model id"),
    language: str = typer.Option("", help="ISO language hint, e.g. kor / eng"),
    num_speakers: int = typer.Option(0, help="Pin expected speaker count (0 = auto)"),
) -> None:
    """Run ElevenLabs Scribe transcription for a Plaud file (CMDS-side)."""
    import json as _json
    from core.transcribe import transcribe_file

    cfg = load_config()
    storage = Storage()
    console.print(
        f"transcribing {file_id} via ElevenLabs ({model}, num_speakers={num_speakers or 'auto'})…"
    )
    result = transcribe_file(
        cfg,
        file_id,
        diarize=diarize,
        model_id=model,
        language_code=language or None,
        num_speakers=num_speakers or None,
    )
    storage.save_cmds_transcript(
        file_id=file_id,
        model=result["model"],
        language=result.get("language"),
        text=result.get("text") or "",
        segments_json=_json.dumps(result.get("segments") or [], ensure_ascii=False),
        now=int(time.time()),
    )

    # Persist a markdown copy for CLI/Obsidian reference under data/transcripts/.
    from core.paths import transcripts_dir

    tdir = transcripts_dir(file_id)
    md_lines = []
    for s in result.get("segments") or []:
        secs = max(0, int(s.get("start_ms") or 0) // 1000)
        ts = f"{secs // 3600:02d}:{(secs % 3600) // 60:02d}:{secs % 60:02d}"
        md_lines.append(f"[{ts}] {s.get('speaker') or ''}: {s.get('content') or ''}")
    (tdir / "cmds.transcript.md").write_text("\n".join(md_lines), encoding="utf-8")
    (tdir / "cmds.transcript.json").write_text(
        _json.dumps(result.get("segments") or [], ensure_ascii=False, indent=2),
        encoding="utf-8",
    )

    console.print(
        f"[green]done[/green] {len(result.get('segments') or [])} segments, "
        f"language={result.get('language')}"
    )


@safe_command(name="cmds-relabel")
def cmds_relabel(
    file_id: str,
    mappings: list[str] = typer.Argument(
        ...,
        help="Pairs like speaker_0=Alice speaker_1=Bob",
    ),
    start: float = typer.Option(0.0, help="Only relabel from this second onward"),
    end: float = typer.Option(0.0, help="Only relabel up to this second (0 = end)"),
) -> None:
    """Rewrite speaker labels in an existing CMDS transcript.

    Range mode: pass --start / --end (in seconds) to only relabel segments
    inside that window. Useful when a single recording contains multiple
    conversations — each gets its own mapping.
    """
    import json as _json

    storage = Storage()
    row = storage.get_cmds_transcript(file_id)
    if not row:
        console.print(f"[red]no CMDS transcript[/red] for {file_id}")
        raise typer.Exit(1)
    name_map = {}
    for m in mappings:
        if "=" not in m:
            raise typer.BadParameter(f"expected key=value, got {m}")
        k, v = m.split("=", 1)
        name_map[k.strip()] = v.strip()
    start_ms = int(start * 1000)
    end_ms = int(end * 1000) if end > 0 else None
    segs = _json.loads(row["segments"] or "[]")
    touched = 0
    for s in segs:
        sm = int(s.get("start_ms") or 0)
        if sm < start_ms:
            continue
        if end_ms is not None and sm > end_ms:
            continue
        if s.get("speaker") in name_map:
            s["speaker"] = name_map[s["speaker"]]
            touched += 1
    storage.update_cmds_segments(
        file_id,
        row["model"],
        _json.dumps(segs, ensure_ascii=False),
        now=int(time.time()),
    )
    console.print(
        f"[green]relabeled[/green] {touched}/{len(segs)} segments "
        f"in window [{start:.1f}s, {(end if end > 0 else float('inf')):.1f}s] "
        f"with {name_map}"
    )


@safe_command(name="relabel")
def relabel_cmd(
    file_id: str,
    mappings: list[str] = typer.Argument(..., help="Pairs like speaker_0=구요한 speaker_1=홍길동"),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Rename speakers across the whole recording: CMDS transcript + every final.

    No model call — final transcripts are rewritten in place. Pairs apply all
    at once, so `A=B B=A` swaps two speakers. Run it again any time to fix a
    name.
    """
    from dataclasses import asdict as _asdict

    from core.relabel import relabel_recording

    mapping: dict[str, str] = {}
    for pair in mappings:
        if "=" not in pair:
            raise typer.BadParameter(f"expected old=new, got {pair}")
        old, new = pair.split("=", 1)
        mapping[old.strip()] = new.strip()
    report = relabel_recording(Storage(), file_id, mapping)
    if json_out:
        _emit_json({**_asdict(report), "changed": report.changed})
        return
    if not report.mapping:
        console.print("[yellow]nothing to rename[/yellow]")
        return
    console.print(
        f"[green]relabeled[/green] {report.mapping} — "
        f"CMDS {report.cmds_segments} segments, {len(report.files)} final file(s)"
    )


@safe_command(name="glossary-harvest")
def glossary_harvest_cmd(
    file_id: str,
    force: bool = typer.Option(
        False, "--force", help="Run again for a recording already harvested."
    ),
    auto: bool = typer.Option(
        False, "--auto", help="Do nothing when glossary auto-update is off (used by the app)."
    ),
    dry_run: bool = typer.Option(
        False, "--dry-run", help="Show candidates; do not write the note."
    ),
    model: str = typer.Option("", help=MODEL_HELP + " Empty = configured metadata model."),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Add new names/terms from a recording's final transcript to the glossary note.

    Candidates land in the note's "검토 대기" section; confirm them by moving
    the line up into a curated section, or delete it.
    """
    from dataclasses import asdict as _asdict

    from core.glossary import HarvestReport, auto_update_enabled, harvest

    if auto and not auto_update_enabled():
        report = HarvestReport(file_id=file_id, status="disabled")
    else:
        report = harvest(Storage(), file_id, model=model, force=force, dry_run=dry_run)
    if json_out:
        _emit_json(_asdict(report))
        return
    if report.status == "added":
        verb = "would add" if dry_run else "added"
        console.print(f"[green]{verb} {len(report.added)}[/green] → {report.path}")
        for item in report.added:
            console.print(f"  {item['term']} ({item['kind']}) {item.get('note') or ''}")
    else:
        console.print(f"[yellow]{report.status}[/yellow] {report.detail}")


@safe_command(name="config-glossary")
def config_glossary_cmd(
    path: str | None = typer.Option(
        None, "--path", help="Glossary note: absolute, ~/…, or vault-relative. '' = default."
    ),
    context: str | None = typer.Option(
        None, "--context", help="Roster note (transcription context). '' = default."
    ),
    auto: str = typer.Option("", "--auto", help="on | off — append new terms after a final."),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Show or set the glossary/roster notes the final-transcript prompt reads."""
    from core import glossary

    if auto and auto not in ("on", "off"):
        raise typer.BadParameter("--auto must be 'on' or 'off'")
    if path is not None or context is not None or auto:
        app_config.set_glossary(
            path=path, context=context, auto_update=(auto == "on") if auto else None
        )
    gl, ctx = glossary.glossary_path(), glossary.context_path()
    cfg = app_config.load()
    info = {
        "glossary_path": cfg.get("glossary_path", ""),
        "glossary_resolved": str(gl) if gl else "",
        "glossary_exists": bool(gl and gl.is_file()),
        "glossary_default": glossary.DEFAULT_GLOSSARY_RELPATH,
        "context_path": cfg.get("transcription_context_path", ""),
        "context_resolved": str(ctx) if ctx else "",
        "context_exists": bool(ctx and ctx.is_file()),
        "context_default": glossary.DEFAULT_CONTEXT_RELPATH,
        "auto_update": glossary.auto_update_enabled(),
    }
    if json_out:
        _emit_json(info)
        return
    for label, key in (("glossary", "glossary"), ("roster", "context")):
        mark = "[green]ok[/green]" if info[f"{key}_exists"] else "[red]missing[/red]"
        console.print(f"{label:>8}: {info[f'{key}_resolved'] or '(no vault)'}  {mark}")
    console.print(f"    auto: {'on' if info['auto_update'] else 'off'}")


@safe_command(name="speakers")
def speakers_list() -> None:
    """List saved speakers."""
    storage = Storage()
    for s in storage.list_speakers():
        marker = " (self)" if s["is_self"] else ""
        console.print(f"{s['id']:>3}  {s['name']}{marker}")


@safe_command(name="speaker-add")
def speaker_add(
    name: str, is_self: bool = typer.Option(False, "--self", help="Mark this speaker as you")
) -> None:
    """Add a speaker to the saved list."""
    storage = Storage()
    sid = storage.add_speaker(name=name, is_self=is_self, now=int(time.time()))
    console.print(f"[green]added[/green] {sid}  {name}{' (self)' if is_self else ''}")


@safe_command(name="speaker-delete")
def speaker_delete(speaker_id: int) -> None:
    storage = Storage()
    storage.delete_speaker(speaker_id)
    console.print(f"[green]deleted[/green] {speaker_id}")


# ---------- Plaud server-side edits (web parity, captured 2026-05-31) ----------


@safe_command(name="server-speakers")
def server_speakers(json_out: bool = typer.Option(False, "--json")) -> None:
    """List the Plaud SERVER speaker roster (voiceprint profiles) via /speaker/list."""
    cfg = load_config()
    with PlaudClient(cfg) as client:
        speakers = client.list_server_speakers()
    if json_out:
        _emit_json(speakers)
        return
    if not speakers:
        console.print("[yellow]no server speakers (or unrecognized response shape)[/yellow]")
        return
    for s in speakers:
        name = s.get("speaker_name") or s.get("name") or "(unnamed)"
        sid = s.get("speaker_id") or s.get("id") or "?"
        console.print(f"{name}  [dim]{sid}[/dim]")


@safe_command(name="speaker-rename-server")
def speaker_rename_server(old_name: str, new_name: str) -> None:
    """Rename a Plaud SERVER speaker profile (renames that voiceprint everywhere it appears)."""
    cfg = load_config()
    with PlaudClient(cfg) as client:
        roster = client.list_server_speakers()
        targets = [s for s in roster if (s.get("speaker_name") or s.get("name")) == old_name]
        if not targets:
            console.print(f"[red]no server speaker named[/red] {old_name}")
            raise typer.Exit(1)
        for s in targets:
            if "speaker_name" in s:
                s["speaker_name"] = new_name
            else:
                s["name"] = new_name
            s["need_sync"] = True
        client.sync_speakers(targets)
    console.print(f"[green]renamed[/green] {old_name} → {new_name} ({len(targets)} profile)")


@safe_command(name="plaud-relabel")
def plaud_relabel(
    file_id: str,
    mapping: list[str] = typer.Argument(..., help="OLD=NEW pairs, e.g. '화자1=한서진'"),
    at: int = typer.Option(
        None, "--at", help="rename only the segment starting at this ms (one pair)"
    ),
    summary: bool = typer.Option(
        True, "--summary/--no-summary", help="also rewrite the names in Plaud's summary"
    ),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Rename speakers on the Plaud SERVER the way Plaud Web 4.0 does.

    Every segment of each old name (or, with --at, one segment) in the
    transcript and its polished copy, the names inside the summary, and the
    new names join Plaud's name suggestions. Then refreshes the local cache.
    """
    pairs: dict[str, str] = {}
    for raw in mapping:
        old, sep, new = raw.partition("=")
        if not sep or not old.strip() or not new.strip():
            raise typer.BadParameter(f"expected OLD=NEW, got: {raw}")
        pairs[old.strip()] = new.strip()
    cfg = load_config()
    with PlaudClient(cfg) as client:
        result = client.rename_speakers(file_id, pairs, segment_start=at, summary=summary)
        if result["transcript"] or result["polished"]:
            # Refresh the local cache so the app reflects the server transcript.
            content = client.file_content(file_id)
            Storage().save_content(content, now=int(time.time()))
    if json_out:
        _emit_json({"status": "ok" if result["transcript"] else "no_match", **result})
        return
    if not result["transcript"]:
        console.print("[yellow]no segments matched[/yellow] — nothing pushed")
        return
    extra = []
    if result["polished"]:
        extra.append(f"polished {result['polished']}")
    if result["summary"]:
        extra.append("summary")
    if result["names"]:
        extra.append("names " + ", ".join(result["names"]))
    tail = f" ({'; '.join(extra)})" if extra else ""
    console.print(f"[green]relabeled[/green] {result['transcript']} segments in {file_id}{tail}")


@safe_command(name="speaker-names")
def speaker_names_cmd(json_out: bool = typer.Option(False, "--json")) -> None:
    """Names Plaud suggests when you name a speaker (Plaud 4.0), newest first."""
    with PlaudClient(load_config()) as client:
        names = client.speaker_names()
    if json_out:
        _emit_json({"names": names})
        return
    for item in names:
        console.print(item.get("name") or "")


@safe_command(name="speaker-name-delete")
def speaker_name_delete_cmd(name: str, json_out: bool = typer.Option(False, "--json")) -> None:
    """Remove one name from Plaud's speaker suggestions."""
    with PlaudClient(load_config()) as client:
        client.delete_speaker_name(name)
    if json_out:
        _emit_json({"status": "ok", "name": name})
        return
    console.print(f"[green]removed[/green] {name}")


@safe_command(name="trash")
def trash_cmd(file_id: str, json_out: bool = typer.Option(False, "--json")) -> None:
    """Move a recording to Plaud's trash (restorable from the trash)."""
    with PlaudClient(load_config()) as client:
        client.trash_file(file_id)
    Storage().set_trash(file_id, True, now=int(time.time()))
    if json_out:
        _emit_json({"status": "ok", "file_id": file_id})
        return
    console.print(f"[green]moved to trash[/green] {file_id}")


@safe_command(name="restore")
def restore_cmd(file_id: str, json_out: bool = typer.Option(False, "--json")) -> None:
    """Bring a recording back from Plaud's trash to where it was."""
    with PlaudClient(load_config()) as client:
        client.restore_file(file_id)
    Storage().set_trash(file_id, False, now=int(time.time()))
    if json_out:
        _emit_json({"status": "ok", "file_id": file_id})
        return
    console.print(f"[green]restored[/green] {file_id}")


@safe_command(name="purge")
def purge_cmd(
    file_id: str,
    yes: bool = typer.Option(False, "--yes", help="confirm: this cannot be undone"),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Delete a recording in Plaud's trash for good — audio, transcript, summary."""
    if not yes:
        console.print("[red]refused[/red] — deleting for good cannot be undone; pass --yes")
        raise typer.Exit(1)
    with PlaudClient(load_config()) as client:
        client.purge_file(file_id)
    Storage().forget_file(file_id)
    if json_out:
        _emit_json({"status": "ok", "file_id": file_id})
        return
    console.print(f"[green]deleted for good[/green] {file_id}")


@safe_command(name="mark-read")
def mark_read_cmd(
    file_ids: list[str] = typer.Argument(..., help="recordings opened here"),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Clear Plaud's unread marks for recordings (Plaud 4.0)."""
    with PlaudClient(load_config()) as client:
        client.ack_read(file_ids)
    if json_out:
        _emit_json({"status": "ok", "count": len(file_ids)})
        return
    console.print(f"[green]marked read[/green] {len(file_ids)}")


@safe_command(name="hotwords")
def hotwords_cmd(json_out: bool = typer.Option(False, "--json")) -> None:
    """List Plaud's transcription vocabulary (Hotwords, Plaud 4.0)."""
    with PlaudClient(load_config()) as client:
        items = client.hotwords()
    rows = [
        {
            "id": item.get("id") or "",
            "word": item.get("word") or "",
            "replaced_word": item.get("replaced_word") or "",
            "correction_count": int(item.get("correction_count") or 0),
            "created_at": item.get("created_at"),
        }
        for item in items
    ]
    if json_out:
        _emit_json({"items": rows})
        return
    for row in rows:
        pair = f"{row['replaced_word']} → {row['word']}" if row["replaced_word"] else row["word"]
        console.print(f"{pair}  [dim]교정 {row['correction_count']}회 · {row['id']}[/dim]")


@safe_command(name="hotwords-add")
def hotwords_add_cmd(
    word: str,
    replaces: str = typer.Option(
        "", "--replaces", help="the misheard spelling Plaud should rewrite to WORD"
    ),
    language: str = typer.Option("", "--language", help="ko, en, ja… (default: guessed)"),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Add one hotword (optionally a correction pair) to Plaud's vocabulary."""
    with PlaudClient(load_config()) as client:
        result = client.add_hotwords(
            [{"word": word, "replaced_word": replaces, "language": language}]
        )
    if json_out:
        _emit_json({"status": "ok", **result})
        return
    console.print(f"[green]added[/green] {replaces + ' → ' if replaces else ''}{word}")


@safe_command(name="hotwords-delete")
def hotwords_delete_cmd(
    ids: list[str] = typer.Argument(..., help="hotword ids (plaud hotwords)"),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Remove hotwords from Plaud's vocabulary."""
    with PlaudClient(load_config()) as client:
        client.delete_hotwords(ids)
    if json_out:
        _emit_json({"status": "ok", "count": len(ids)})
        return
    console.print(f"[green]removed[/green] {len(ids)}")


@safe_command(name="hotwords-sync")
def hotwords_sync_cmd(
    apply: bool = typer.Option(False, "--apply", help="add them; without it, only show"),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Send confirmed glossary spellings Plaud lacks to its vocabulary.

    Without --apply this is the same preview as `hotwords-diff`. With it, the
    missing spellings (and 오류 → 표기 correction pairs) are added; nothing is
    removed from Plaud.
    """
    from core.glossary import glossary_path, read_glossary
    from core.hotwords import diff, fetch_plaud_hotwords, parse_confirmed_entries

    path = glossary_path()
    if path is None or not path.exists():
        result: dict = {
            "status": "no_glossary",
            "detail": "glossary note not found (설정 › 용어집)",
        }
    else:
        entries = parse_confirmed_entries(read_glossary(path))
        with PlaudClient(load_config()) as client:
            report = diff(entries, fetch_plaud_hotwords(client))
            to_add = [{"word": c.word, "replaced_word": c.replaced_word} for c in report.to_add]
            added = 0
            if apply and to_add:
                added = int(client.add_hotwords(to_add)["requested"])
        result = {
            "status": "ok",
            "applied": apply,
            "added": added,
            "entries": len(entries),
            **report.as_dict(),
        }
    if json_out:
        _emit_json(result)
        return
    if result["status"] != "ok":
        console.print(f"[yellow]{result['status']}[/yellow] — {result['detail']}")
        raise typer.Exit(1)
    verb = "추가함" if apply else "추가할 것"
    console.print(f"[bold]{verb} {len(result['to_add'])}개[/bold]")
    for item in result["to_add"]:
        pair = (
            f"{item['replaced_word']} → {item['word']}" if item["replaced_word"] else item["word"]
        )
        console.print(f"  + {pair}")
    if not apply and result["to_add"]:
        console.print("[dim]--apply 로 Plaud에 보냅니다[/dim]")


@safe_command(name="note-edit")
def note_edit(
    file_id: str,
    note_id: str = typer.Option(..., "--note-id", help="from file detail note_list"),
    title: str = typer.Option(..., "--title"),
    content_file: str = typer.Option(..., "--content-file", help="path to markdown body"),
    note_type: str = typer.Option("auto_sum_note", "--note-type"),
    tab: str = typer.Option("Summary", "--tab"),
) -> None:
    """Edit a note's content + title on the Plaud SERVER (e.g. the AI summary)."""
    body = Path(content_file).read_text(encoding="utf-8")
    cfg = load_config()
    with PlaudClient(cfg) as client:
        client.update_note_info(
            file_id=file_id,
            note_id=note_id,
            note_type=note_type,
            note_content=body,
            note_tab_name=tab,
            note_title=title,
        )
    console.print(f"[green]updated note[/green] {note_id}")


# ---------- summarize / templates / slots ----------


@safe_command(name="cmds-summarize")
def cmds_summarize(
    file_id: str,
    model: str = typer.Option("claude", help=MODEL_HELP),
    model_id: str = typer.Option("", help="Optional provider API model id override."),
    template: str = typer.Option(
        "note-general",
        help="Summary template. Integrate templates (default, integrated) run via cmds-integrate.",
    ),
    use_cmds_transcript: bool = typer.Option(
        True,
        help="Use CMDS (ElevenLabs) transcript when available; falls back to Plaud transcript.",
    ),
) -> None:
    """Run a model+template combo over a file's transcript and save markdown."""
    import json as _json
    from core.summarize import model_available, model_unavailable_message, summarize
    from core.paths import transcripts_dir
    from core.templates import KIND_SUMMARY

    _warn_if_deprecated(_require_template(template, KIND_SUMMARY))
    if not model_available(model):
        console.print(f"[red]{model} unavailable[/red] — {model_unavailable_message(model)}")
        raise typer.Exit(1)

    storage = Storage()
    # Pick transcript source
    transcript_text = ""
    title = ""
    keywords = ""
    speakers = ""

    if use_cmds_transcript:
        row = storage.get_cmds_transcript(file_id)
        if row:
            segs = _json.loads(row["segments"] or "[]")
            speakers_list = sorted({s.get("speaker") for s in segs if s.get("speaker")})
            speakers = ", ".join(filter(None, speakers_list))
            transcript_text = "\n".join(
                f"[{int(s.get('start_ms') or 0) / 1000:.1f}s] "
                f"{s.get('speaker') or ''}: {s.get('content') or ''}"
                for s in segs
            )

    if not transcript_text:
        # Fall back to Plaud's transcript via the cached content row
        row = storage.get_content_row(file_id)
        if row:
            title = row["title"] or ""
            keywords = ", ".join(_json.loads(row["keywords"] or "[]")[:15])
            tr_segs = _json.loads(row["transcript"] or "[]")
            transcript_text = "\n".join(
                f"[{int(s.get('start_time') or 0) / 1000:.1f}s] "
                f"{s.get('speaker') or ''}: {s.get('content') or ''}"
                for s in tr_segs
            )

    if not transcript_text:
        console.print("[red]no transcript available[/red] — fetch detail or transcribe first")
        raise typer.Exit(1)

    # Title and keywords describe the recording, not the transcript source. They
    # were only filled on the Plaud fallback branch, so every template rendered
    # `{title}`/`{keywords}` blank whenever a CMDS transcript existed.
    if not title or not keywords:
        row = storage.get_content_row(file_id)
        if row:
            title = title or (row["title"] or "")
            if not keywords:
                keywords = ", ".join(_json.loads(row["keywords"] or "[]")[:15])
    if not title:
        file_row = storage.get_file_row(file_id)
        if file_row:
            title = file_row["filename"] or ""

    # Also drop the transcript onto disk for CLI reference if not already there
    tdir = transcripts_dir(file_id)
    (tdir / "context.txt").write_text(transcript_text, encoding="utf-8")

    model_label = f"{model}:{model_id}" if model_id else model
    console.print(f"summarizing {file_id} with {model_label} + {template}…")
    out = summarize(
        file_id=file_id,
        model=model,
        template_name=template,
        transcript=transcript_text,
        title=title,
        keywords=keywords,
        speakers=speakers,
        model_id=model_id,
    )
    console.print(f"[green]saved[/green] {out}")


@safe_command(name="cmds-integrate")
def cmds_integrate(
    file_id: str,
    model: str = typer.Option("claude", help=MODEL_HELP),
    model_id: str = typer.Option("", help="Optional provider API model id override."),
    template: str = typer.Option("integrated", help="template name (default: integrated)"),
) -> None:
    """Generate an *integrated* final transcript + comprehensive summary.

    Pulls CMDS (ElevenLabs) transcript, Plaud transcript, and Plaud summaries,
    feeds them all to the chosen CLI model, and saves three files under
    `data/integrated/{file_id}/`:
      - `{model}__{template}.md`             (raw model output, both sections)
      - `{model}__{template}.transcript.md`  (final transcript only)
      - `{model}__{template}.summary.md`     (summary only)
    """
    from core.integrate import integrate
    from core.summarize import model_available, model_unavailable_message
    from core.templates import KIND_INTEGRATED

    _require_template(template, KIND_INTEGRATED)
    if not model_available(model):
        console.print(f"[red]{model} unavailable[/red] — {model_unavailable_message(model)}")
        raise typer.Exit(1)

    from core.dual_speakers import _hint, load_transcription_context
    from core.integrate import collect_inputs

    storage = Storage()
    # Same inputs as the dual pipeline's integrate stage — one kind of final
    # transcript, whichever button made it.
    inputs = collect_inputs(storage, file_id)
    cmds_text = inputs["cmds_transcript"]
    plaud_text = inputs["plaud_transcript"]
    if not cmds_text and not plaud_text:
        console.print("[red]no transcript available[/red] — transcribe or fetch detail first")
        raise typer.Exit(1)

    model_label = f"{model}:{model_id}" if model_id else model
    console.print(
        f"integrating {file_id} with {model_label} + {template} "
        f"(CMDS: {len(cmds_text)} chars, Plaud: {len(plaud_text)} chars)…"
    )
    paths = integrate(
        file_id=file_id,
        model=model,
        template_name=template,
        cmds_transcript=cmds_text or "(없음)",
        plaud_transcript=plaud_text or "(없음)",
        plaud_summaries=inputs["plaud_summaries"] or "(없음)",
        title=inputs["title"],
        keywords=inputs["keywords"],
        speakers=inputs["speakers"],
        model_id=model_id,
        # Glossary + roster, so names and family nicknames come out right.
        transcription_context=load_transcription_context(hint=_hint(storage, file_id)),
        speaker_hints=inputs["speaker_hints"],
    )
    console.print(
        f"[green]saved[/green] all={paths['all'].name}, "
        f"transcript={paths['transcript'].name}, "
        f"summary={paths['summary'].name}"
    )


@safe_command(name="templates")
def templates_list(
    json_out: bool = typer.Option(False, "--json", help="Print the templates as JSON."),
) -> None:
    """List prompt templates: name, kind, deprecation, description."""
    from rich.markup import escape

    from core.templates import list_templates

    items = sorted(list_templates(), key=lambda t: t.name)
    if json_out:
        _emit_json([t.as_dict() for t in items])
        return
    for t in items:
        marker = ""
        if t.deprecated:
            target = f" -> {escape(t.replaced_by)}" if t.replaced_by else ""
            marker = f"[yellow]DEPRECATED{target}[/yellow]  "
        console.print(
            f"  [bold]{escape(t.name)}[/bold]  {escape(t.kind)}  "
            f"{marker}[dim]{escape(t.description)}[/dim]",
            soft_wrap=True,
        )


@safe_command(name="models")
def models_list(
    json_output: bool = typer.Option(False, "--json", help="Print model presets as JSON."),
    api_info_dir: Path | None = typer.Option(
        None,
        help="CMDS API Information directory used as the preset source "
        "(default: from config / PLAUD_API_INFO_DIR, else built-in presets).",
    ),
) -> None:
    """List SOTA model presets sourced from CMDS API Information notes."""
    from core.model_registry import list_model_presets, presets_json

    source = api_info_dir or app_config.api_info_dir()
    if json_output:
        console.print_json(json=presets_json(source))
        return
    for preset in list_model_presets(source):
        marker = "SOTA" if preset.is_sota else preset.status
        console.print(
            f"[bold]{preset.provider}[/bold]  {preset.api_name}  "
            f"[dim]{marker} · {preset.title}[/dim]"
        )


@safe_command(name="template-show")
def template_show(
    name: str,
    json_out: bool = typer.Option(False, "--json", help="Print metadata and body as JSON."),
) -> None:
    """Print a template's body exactly as stored."""
    t = _require_template(name)
    if json_out:
        _emit_json({**t.as_dict(), "body": t.body})
        return
    sys.stdout.write(t.body)


@safe_command(name="template-save")
def template_save(
    name: str,
    description: str | None = typer.Option(None, help="Short description (kept when omitted)"),
    kind: str | None = typer.Option(
        None, help="summary | integrated | internal (kept when omitted)"
    ),
    body_file: Path = typer.Option(None, help="Read body from file (else stdin)"),
) -> None:
    from rich.markup import escape

    from core.templates import save_template, validate_kind

    if kind is not None:
        try:
            validate_kind(kind)
        except ValueError as exc:
            console.print(f"[red]{escape(str(exc))}[/red]")
            raise typer.Exit(1) from None
    if body_file:
        body = body_file.read_text(encoding="utf-8")
    else:
        import sys

        body = sys.stdin.read()
    if not body.strip():
        console.print("[red]empty body[/red]")
        raise typer.Exit(1)
    try:
        path = save_template(name, body, description=description, kind=kind)
    except ValueError as exc:  # a value the front matter cannot hold; nothing written
        console.print(f"[red]{escape(str(exc))}[/red]", soft_wrap=True)
        raise typer.Exit(1) from None
    console.print(f"[green]saved[/green] {path}")


@safe_command(name="template-delete")
def template_delete(name: str) -> None:
    from core.templates import delete_template

    delete_template(name)
    console.print(f"[green]deleted[/green] {name}")


@safe_command(name="slots")
def slots_list() -> None:
    """List configured summary slots."""
    from core.slots import load_slots

    for s in load_slots():
        output_model = s.model_id or s.model
        console.print(f"  [bold]{s.name}[/bold]  {s.model} · {output_model} · {s.template}")


@safe_command(name="slot-add")
def slot_add(
    name: str,
    model: str,
    template: str,
    model_id: str = typer.Option("", help="Optional provider API model id override."),
) -> None:
    from core.slots import load_slots, save_slots, Slot
    from core.templates import KIND_INTEGRATED, KIND_SUMMARY

    _warn_if_deprecated(_require_template(template, KIND_SUMMARY, KIND_INTEGRATED))
    slots = load_slots()
    slots = [s for s in slots if s.name != name]
    slots.append(Slot(name=name, model=model, template=template, model_id=model_id))
    save_slots(slots)
    model_label = f"{model}:{model_id}" if model_id else model
    console.print(f"[green]added[/green] {name}  ({model_label} · {template})")


@safe_command(name="slot-delete")
def slot_delete(name: str) -> None:
    from core.slots import load_slots, save_slots

    slots = [s for s in load_slots() if s.name != name]
    save_slots(slots)
    console.print(f"[green]deleted[/green] {name}")


@safe_command(name="config")
def config_show() -> None:
    """Show the current app config (backends + path overrides)."""
    from core import app_config

    cfg = app_config.load()
    console.print("[bold]Backends[/bold]")
    for k, v in cfg["backends"].items():
        console.print(f"  {k:>8}: {v}")
    console.print("\n[bold]API model ids[/bold] (used when backend=api)")
    for k, v in cfg["models"].items():
        console.print(f"  {k:>8}: {v}")
    console.print(f"\n[bold]Auto-classify model[/bold]: {app_config.classify_model()}")
    console.print(
        f"[bold]Metadata model[/bold]: {app_config.metadata_model()}"
        f" (backend: {app_config.backend_for(app_config.metadata_model())})"
    )
    auto_meta = "on" if app_config.auto_metadata_enabled() else "off"
    console.print(
        f"[bold]Auto metadata[/bold]: {auto_meta} (limit {app_config.auto_metadata_limit()}/batch)"
    )
    console.print("\n[bold]Path overrides[/bold] (empty = default)")
    for k, v in cfg["paths"].items():
        console.print(f"  {k:>11}: {v or '(default)'}")
    console.print("\n[bold]Environment[/bold] (env > config; empty = unset)")
    vault = app_config.obsidian_vault()
    api_info = app_config.api_info_dir()
    console.print(f"  {'obsidian_vault':>14}: {vault or '(unset)'}")
    console.print(f"  {'author':>14}: {app_config.author() or '(unset)'}")
    console.print(f"  {'api_info_dir':>14}: {api_info or '(unset)'}")


@safe_command(name="config-classify")
def config_classify(model: str) -> None:
    """Set which model auto-classify / metadata-generate uses by default."""
    valid = ("claude", "codex", "gemini", "grok")
    if model not in valid:
        raise typer.BadParameter(f"model must be one of: {', '.join(valid)}")
    app_config.set_classify_model(model)
    backend = app_config.backend_for(model)
    console.print(f"[green]ok[/green] classify model -> {model} (backend: {backend})")


@safe_command(name="vault-base")
def vault_base(
    vault: Path | None = None,
    dest: str = typer.Option(
        "00. Inbox/08. Transcripts/08-1. Plaud", help="Folder (inside the vault) to install into."
    ),
    force: bool = typer.Option(False, "--force", help="Overwrite an existing Plaud Lane.base."),
) -> None:
    """Install the `Plaud Lane.base` Obsidian Bases view next to the Plaud inbox lane."""
    from core.paths import TEMPLATES_DIR

    root = _require_vault(vault)
    src = TEMPLATES_DIR / "plaud-lane.base"
    target = root / dest / "Plaud Lane.base"
    if target.exists() and not force:
        console.print(f"[yellow]exists[/yellow] {target} — use --force to overwrite")
        return
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(src.read_text(encoding="utf-8"), encoding="utf-8")
    console.print(f"[green]installed[/green] {target}")


@safe_command(name="vault-lint")
def vault_lint(
    vault: Path | None = None,
    lane: str = typer.Option(
        "00. Inbox/08. Transcripts/08-1. Plaud", help="Folder (inside the vault) to lint."
    ),
    fix: bool = typer.Option(False, "--fix", help="Rewrite frontmatter lines in place."),
) -> None:
    """Check Plaud-lane notes against the vault frontmatter standard (ISO dates,
    aliases, date modified, quoted description/wikilinks, model/effort)."""
    from core.frontmatter import model_label
    from core.vault_lint import lint_lane

    root = _require_vault(vault)
    results = lint_lane(
        root, lane=lane, fix=fix, model_label=model_label(app_config.metadata_model())
    )
    if not results:
        console.print("[dim]no Plaud notes found in the lane[/dim]")
        return
    bad = 0
    for r in results:
        if r.ok and not r.fixed:
            continue
        bad += 1
        console.print(f"[bold]{r.path.name}[/bold]")
        for issue in r.issues:
            console.print(f"  [yellow]•[/yellow] {issue}")
        for done in r.fixed:
            console.print(f"  [green]✓[/green] {done}")
    console.print(
        f"{len(results)} notes checked · {bad} with findings"
        + (" (fixed in place)" if fix else " — rerun with --fix to rewrite")
    )


@safe_command(name="llm-auth")
def llm_auth_status(json_output: bool = typer.Option(False, "--json")) -> None:
    """Show OAuth/subscription login state for Claude · Codex(GPT) · Gemini · Grok CLIs."""
    import json as _json
    from core.llm_auth import inspect_all

    rows = inspect_all()
    if json_output:
        console.print_json(json=_json.dumps([r.to_dict() for r in rows], ensure_ascii=False))
        return
    table = Table(show_header=True, header_style="bold")
    table.add_column("provider")
    table.add_column("backend")
    table.add_column("CLI")
    table.add_column("OAuth login")
    table.add_column("account")
    table.add_column("API key env")
    table.add_column("ready")
    for r in rows:
        login = "-" if r.oauth_logged_in is None else ("yes" if r.oauth_logged_in else "no")
        table.add_row(
            r.label,
            r.backend,
            "installed" if r.cli_installed else "[red]missing[/red]",
            login if r.cli_installed else "-",
            r.account or "-",
            f"{r.api_key_env}={'set' if r.api_key_set else 'unset'}",
            "[green]ok[/green]" if r.ready else "[red]no[/red]",
        )
    console.print(table)
    for r in rows:
        if not r.ready:
            if r.cli_installed:
                console.print(f"  [yellow]{r.label}[/yellow]: run `{r.login_command}` — {r.note}")
            else:
                console.print(
                    f"  [yellow]{r.label}[/yellow]: `{r.provider}` CLI not installed — "
                    f"install it, then `{r.login_command}`. {r.note}"
                )


@safe_command(name="llm-auth-login")
def llm_auth_login(
    provider: str = typer.Argument(..., help="claude | codex | gemini | grok"),
) -> None:
    """Launch the vendor CLI's interactive OAuth login in this terminal."""
    from core.llm_auth import PROVIDERS, launch_login

    if provider not in PROVIDERS:
        raise typer.BadParameter(f"provider must be one of {', '.join(PROVIDERS)}")
    code = launch_login(provider)
    if code == 127:
        console.print(f"[red]{provider} CLI not installed[/red]")
        raise typer.Exit(code=1)
    if code != 0:
        console.print(f"[yellow]{provider} login exited with {code}[/yellow]")
        raise typer.Exit(code=code)
    console.print(f"[green]{provider} login complete[/green] — verify with `plaud llm-auth`")


@safe_command(name="config-classify-assist")
def config_classify_assist(
    enabled: bool | None = typer.Argument(None, help="true/false. Omit to show."),
) -> None:
    """Toggle LLM arbitration for weak folder classifications."""
    if enabled is None:
        state = "on" if app_config.classify_llm_assist() else "off"
        console.print(
            f"classify LLM assist: [bold]{state}[/bold] "
            f"(threshold {app_config.classify_llm_threshold():.2f}, model {app_config.classify_model()})"
        )
        return
    app_config.set_classify_llm_assist(enabled)
    console.print(f"classify LLM assist → [bold]{'on' if enabled else 'off'}[/bold]")


@safe_command(name="config-dual-model")
def config_dual_model(
    model: str,
    backend: str = typer.Option("", help="Optionally also set the provider backend: cli | api."),
    model_id: str = typer.Option("", "--id", help="Optionally pin the API model id."),
) -> None:
    """Set which model the dual transcribe (Plaud x ElevenLabs) cross-analysis uses."""
    valid = ("claude", "codex", "gemini", "grok")
    if model not in valid:
        raise typer.BadParameter(f"model must be one of: {', '.join(valid)}")
    if backend:
        if backend not in ("cli", "api"):
            raise typer.BadParameter("backend must be 'cli' or 'api'")
        app_config.set_backend(model, backend)
    if model_id:
        app_config.set_model_id(model, model_id)
    app_config.set_dual_model(model)
    console.print(
        f"[green]ok[/green] dual model -> {model} (backend: {app_config.backend_for(model)})"
    )


@safe_command(name="config-metadata-model")
def config_metadata_model(
    model: str,
    backend: str = typer.Option("", help="Optionally also set the provider backend: cli | api."),
    model_id: str = typer.Option("", "--id", help="Optionally pin the API model id."),
) -> None:
    """Set which model metadata-generate uses by default (e.g. codex = GPT via subscription)."""
    valid = ("claude", "codex", "gemini", "grok")
    if model not in valid:
        raise typer.BadParameter(f"model must be one of: {', '.join(valid)}")
    if backend:
        if backend not in ("cli", "api"):
            raise typer.BadParameter("backend must be 'cli' or 'api'")
        app_config.set_backend(model, backend)
    if model_id:
        app_config.set_model_id(model, model_id)
    app_config.set_metadata_model(model)
    console.print(
        f"[green]ok[/green] metadata model -> {model} (backend: {app_config.backend_for(model)})"
    )


@safe_command(name="config-auto-metadata")
def config_auto_metadata(
    state: str = typer.Argument(..., help="on | off"),
    limit: int = typer.Option(0, help="Max files per auto batch (0 = keep current)."),
) -> None:
    """Enable/disable automatic metadata generation after sync."""
    if state not in ("on", "off"):
        raise typer.BadParameter("state must be 'on' or 'off'")
    app_config.set_auto_metadata(state == "on")
    if limit > 0:
        cfg = app_config.load()
        cfg["auto_metadata_limit"] = limit
        app_config.save(cfg)
    console.print(
        f"[green]ok[/green] auto metadata -> {state}"
        f" (limit {app_config.auto_metadata_limit()}/batch)"
    )


@safe_command(name="star")
def star_cmd(
    file_id: str,
    off: bool = typer.Option(False, "--off", help="Remove the star."),
) -> None:
    """Star / unstar a recording (local-only flag, shown in the app list)."""
    Storage().set_starred(file_id, not off)
    console.print(f"[green]{'unstarred' if off else 'starred'}[/green] {file_id}")


@safe_command(name="config-vault")
def config_vault(path: str = "") -> None:
    """Set the Obsidian vault path. Pass empty to clear."""
    app_config.set_obsidian_vault(path)
    console.print(f"[green]ok[/green] obsidian_vault -> {path or '(unset)'}")


@safe_command(name="config-wiki-vault")
def config_wiki_vault(path: str = "") -> None:
    """Set the wiki (LLM satellite) vault path for `vault-compose --to wiki`.

    Empty clears the override; the sibling `CMDS_LLM_Wiki` directory next to
    the main vault is then used when it exists.
    """
    from core.vault_send import set_wiki_vault, wiki_vault

    set_wiki_vault(path)
    resolved = wiki_vault()
    console.print(f"[green]ok[/green] wiki_vault -> {path or '(auto)'}  (resolves to: {resolved})")


@safe_command(name="config-author")
def config_author(name: str = "") -> None:
    """Set the author name used in generated notes. Pass empty to clear."""
    app_config.set_author(name)
    console.print(f"[green]ok[/green] author -> {name or '(unset)'}")


@safe_command(name="config-backend")
def config_backend(model: str, backend: str) -> None:
    """Set a model's backend: cli or api."""
    from core import app_config

    if backend not in ("cli", "api"):
        console.print("[red]backend must be 'cli' or 'api'[/red]")
        raise typer.Exit(1)
    if model not in PROVIDER_LABELS:
        console.print(f"[red]model must be {' / '.join(PROVIDER_LABELS)}[/red]")
        raise typer.Exit(1)
    app_config.set_backend(model, backend)
    console.print(f"[green]ok[/green] {model} -> {backend}")


@safe_command(name="config-model")
def config_model(model: str, model_id: str) -> None:
    """Pin the model id for a provider (e.g. claude-fable-5-2, gpt-6.2-sol).

    Both backends use it: the API request's model, and the vendor CLI's
    --model / -m. An empty id lets the CLI pick its own default.
    """
    from core import app_config

    app_config.set_model_id(model, model_id)
    console.print(f"[green]ok[/green] {model} model id -> {model_id or '(CLI default)'}")


@safe_command(name="config-path")
def config_path(kind: str, path: str = "") -> None:
    """Set output path override. kind = transcripts | summaries | integrated.

    Pass empty path to clear the override and fall back to default.
    """
    from core import app_config

    if kind not in ("transcripts", "summaries", "integrated"):
        console.print("[red]kind must be transcripts / summaries / integrated[/red]")
        raise typer.Exit(1)
    app_config.set_path(kind, path)
    console.print(f"[green]ok[/green] {kind} -> {path or '(default)'}")


@safe_command()
def contents(file_id: str) -> None:
    """plfetch-style: fetch transcript + summary together and write to disk."""
    cfg = load_config()
    storage = Storage()
    with PlaudClient(cfg) as client:
        content = client.file_content(file_id)
    storage.save_content(content, now=int(time.time()))

    from core.paths import transcripts_dir

    tdir = transcripts_dir(file_id)
    (tdir / "plaud.transcript.md").write_text(content.transcript_text(), encoding="utf-8")
    if content.summary_md:
        (tdir / "plaud.summary.md").write_text(content.summary_md, encoding="utf-8")
    if content.outline:
        (tdir / "plaud.outline.md").write_text(content.outline_text(), encoding="utf-8")
    console.print(f"[green]wrote[/green] {tdir}")


@safe_command(name="paths")
def paths_show() -> None:
    """Print the canonical project paths (for CLI/reference scripts)."""
    from core.paths import (
        DATA_DIR,
        TRANSCRIPTS_DIR,
        SUMMARIES_DIR,
        TEMPLATES_DIR,
        SLOTS_FILE,
    )

    for name, p in [
        ("data", DATA_DIR),
        ("transcripts", TRANSCRIPTS_DIR),
        ("summaries", SUMMARIES_DIR),
        ("templates", TEMPLATES_DIR),
        ("slots.json", SLOTS_FILE),
    ]:
        console.print(f"{name:12s}  {p}")


@safe_command()
def onboard(env_path: Path = Path(".env")) -> None:
    """Pipe a Plaud cURL on stdin to populate Keychain (headers + cookies)."""
    from cli.onboard import parse_curl, write_env
    import sys

    curl_text = sys.stdin.read()
    if not curl_text.strip():
        console.print("[red]nothing on stdin[/red] — usage: pbpaste | uv run plaud onboard")
        raise typer.Exit(1)
    values = parse_curl(curl_text)
    write_env(values, env_path)
    console.print(f"[green]done[/green]  cookie captured: {'PLAUD_COOKIE' in values}")


def build_obsidian_prompt(*, content, vault: Path, folder: str) -> str:
    """Compose the Claude Code prompt for filing one Plaud note into Obsidian.

    Includes every summary variant Plaud produced (auto_sum_note + each
    template-based sum_multi_note such as Adaptive Summary, Meeting Minutes,
    Lecture Summary, etc.) so the assistant can pick the most relevant or
    merge them.
    """
    title = content.title or content.file_id
    keywords = ", ".join(content.keywords[:15])
    transcript = content.transcript_text()

    summary_sections = []
    for s in content.summaries:
        label = s.title or s.kind
        summary_sections.append(f"### {label}\n\n{s.body_md.strip()}")
    summaries_block = "\n\n".join(summary_sections) or "(no AI summary)"

    return f"""아래 Plaud 녹음을 옵시디언 볼트로 정리해서 보내줘.

## 메타데이터
- file_id: {content.file_id}
- 제목: {title}
- 키워드: {keywords}
- 볼트 경로: {vault}
- 대상 폴더: {folder}

## 작업
1. obsidian-markdown / cmds-format 스킬을 사용해 노트 1개를 만들어.
2. 파일명은 `YYYYMMDD_제목.md` 형태로 (제목은 한글 그대로 OK).
3. 프론트매터에 source: plaud, plaud_id, keywords, created 포함.
4. 본문은 [요약(가장 적절한 템플릿 선택 또는 병합)] → [핵심 인사이트(불릿)] → [토픽 개요(타임스탬프)] → [전체 트랜스크립트] 순으로 구성.
5. 여러 요약 템플릿이 있으면 가장 적합한 것을 선택하거나 병합해. 사용자가 Adaptive Summary나 Meeting Minutes 같은 특정 템플릿을 만들었다면 그걸 우선시해.
6. 저장 후 파일 경로를 출력하고 종료.

## AI Summary 모음 (Plaud의 모든 템플릿 변형)
{summaries_block}

## 토픽 개요
{content.outline_text() or "(없음)"}

## 전체 트랜스크립트
{transcript[:50000]}
"""


_CLAUDE_TASKS = {
    "ask": (
        "Plaud 녹음 {file_id} (제목: {title}) 에 대해 사용자가 질문한다.\n"
        "plaud-shared 스킬 규약대로 진행하되, 이 저장소의 CLI가 가장 빠른 경로다:\n"
        "  uv run plaud brief {file_id}        # L1 개요\n"
        "  uv run plaud contents {file_id}     # 요약/하이라이트\n"
        "  uv run plaud transcript {file_id}   # 전체 전사\n"
        "듀얼 최종본이 있으면 data/integrated/{file_id}/ 의 *.transcript.md 를 우선 사용.\n\n"
        "질문: {prompt}"
    ),
    "followup": (
        "plaud-followup 스킬을 사용해 Plaud 녹음 {file_id} (제목: {title}) 의 "
        "후속 조치를 진행해줘 — 액션 아이템 추출과 필요한 후속 이메일/메시지 초안까지.\n"
        "전사·요약은 이 저장소 CLI(uv run plaud contents/transcript {file_id}) 또는 "
        "data/integrated/{file_id}/ 의 듀얼 최종본을 사용.\n"
        "{prompt}"
    ),
    "digest": (
        "plaud-digest 스킬로 최근 Plaud 녹음들을 롤업 다이제스트해줘. "
        "로컬 캐시가 최신이니 uv run plaud query -n 20 으로 시작하면 빠르다.\n"
        "{prompt}"
    ),
    "custom": "{prompt}",
}


@safe_command(name="claude")
def claude_cmd(
    file_id: str = typer.Argument("", help="Recording id (digest/custom may omit)."),
    task: str = typer.Option(
        "ask", help="ask | followup | digest | custom — which skill chain to drive."
    ),
    prompt: str = typer.Option("", help="Your question / extra instructions."),
) -> None:
    """Open Claude Code preloaded with this recording's context (plaud-* skill chain).

    Bridges the app to the CLI/MCP layer: the launched session has the plaud
    skills, the Plaud MCP server, and this repo's CLI all available.
    """
    if task not in _CLAUDE_TASKS:
        raise typer.BadParameter(f"task must be one of: {', '.join(_CLAUDE_TASKS)}")
    if task in ("ask", "followup") and not file_id:
        raise typer.BadParameter(f"task '{task}' needs a file id")
    if task in ("ask", "custom") and not prompt.strip():
        raise typer.BadParameter(f"task '{task}' needs --prompt")

    title = ""
    if file_id:
        row = Storage().get_file_row(file_id)
        title = (row["filename"] if row else "") or file_id
    text = _CLAUDE_TASKS[task].format(file_id=file_id, title=title, prompt=prompt.strip()).strip()
    from core.config import PROJECT_ROOT

    launch_claude(text, cwd=PROJECT_ROOT)
    console.print(f"[green]launched Claude Code[/green] ({task}) in {PROJECT_ROOT}")


def launch_claude(prompt: str, *, cwd: Path) -> None:
    """Open Terminal.app in `cwd` and run `claude` with the prompt."""
    tmp = Path("/tmp") / f"plaud-prompt-{int(time.time())}.txt"
    tmp.write_text(prompt, encoding="utf-8")

    # AppleScript opens Terminal, cd's to vault, pipes the prompt into `claude`.
    script = f"""
    tell application "Terminal"
        activate
        do script "cd {shlex.quote(str(cwd))} && claude < {shlex.quote(str(tmp))}"
    end tell
    """
    subprocess.run(["osascript", "-e", script], check=False)


from cli.remind import day_recordings_cmd, remind_app  # noqa: E402  (after `app`)

app.add_typer(remind_app, name="remind")
app.command("day-recordings")(day_recordings_cmd)


if __name__ == "__main__":
    app()
