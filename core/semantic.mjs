// One offline worker per explicit search or incremental build. Use QMD's local
// GGUF adapter, not its vault store, HTTP server, CLI or remote model settings.
import { DatabaseSync } from 'node:sqlite';
import { createHash } from 'node:crypto';
import { chmodSync, existsSync, readFileSync, statSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { resolve } from 'node:path';

const CHARS = 720;
const VERSION = 'plaud-segments-v1';
const fingerprint = (text) => createHash('sha256').update(text).digest('hex');

// The bounds reference the original segment array, even for very long turns.
export function chunks(doc) {
  const parts = [];
  let speech = '';
  let first = 0;
  function flush(last) {
    if (speech.trim()) parts.push({ kind: 'transcript', first, last, text: speech });
    speech = '';
  }
  const lines = JSON.parse(doc.transcript || '[]');
  for (let i = 0; i < lines.length; ++i) {
    let text = String(lines[i]?.content ?? '').trim();
    if (!text) continue;
    if (speech.length + text.length + 1 > CHARS) flush(i - 1);
    if (!speech) first = i;
    while (text.length > CHARS) {
      parts.push({ kind: 'transcript', first: i, last: i, text: text.slice(0, CHARS) });
      text = text.slice(CHARS);
    }
    speech += (speech ? ' ' : '') + text;
  }
  flush(lines.length - 1);
  const summary = doc.summary_md || '';
  for (let i = 0; i < summary.length; i += CHARS) {
    const text = summary.slice(i, i + CHARS).trim();
    if (text) parts.push({ kind: 'summary', first: null, last: null, text });
  }
  if (!parts.length && doc.title)
    parts.push({ kind: 'title', first: null, last: null, text: doc.title });
  return parts;
}

function unit(values) {
  const length = Math.sqrt(values.reduce((acc, x) => acc + x * x, 0));
  if (!Number.isFinite(length) || !length) throw Error('invalid embedding');
  return Float32Array.from(values, (x) => x / length);
}

function library(db) {
  return db
    .prepare(
      `SELECT fc.file_id AS id, fc.fetched_at, length(cast(fc.transcript AS blob)) AS size,
        length(cast(fc.summary_md AS blob)) AS summarySize, fc.title
        FROM file_content fc JOIN files f ON f.id=fc.file_id WHERE f.is_trash=0
        ORDER BY f.start_time DESC, fc.file_id`,
    )
    .all();
}
const signature = (row) =>
  fingerprint(JSON.stringify([row.fetched_at, row.size, row.summarySize, row.title]));
const digest = (doc) => fingerprint(JSON.stringify([doc.title, doc.transcript, doc.summary_md]));
function readDoc(db) {
  return db.prepare(`SELECT fc.title, fc.transcript, fc.summary_md, f.filename
        FROM file_content fc JOIN files f ON f.id=fc.file_id WHERE f.is_trash=0 AND fc.file_id=?`);
}

export async function build(db, cache, engine, model, progress = () => {}) {
  cache.exec(`PRAGMA busy_timeout=5000; PRAGMA journal_mode=WAL;
        CREATE TABLE IF NOT EXISTS documents(id TEXT PRIMARY KEY, signature TEXT, digest TEXT, model TEXT);
        CREATE TABLE IF NOT EXISTS vectors(id TEXT, ordinal INTEGER, vector BLOB NOT NULL,
            PRIMARY KEY(id, ordinal)) WITHOUT ROWID;`);
  const source = readDoc(db);
  const previous = new Map(
    cache
      .prepare('SELECT * FROM documents')
      .all()
      .map((d) => [d.id, d]),
  );
  const docs = library(db);
  const current = new Set(docs.map((d) => d.id));
  const clear = cache.prepare('DELETE FROM vectors WHERE id=?');
  const remove = cache.prepare('DELETE FROM documents WHERE id=?');
  const save = cache.prepare('INSERT OR REPLACE INTO documents VALUES(?,?,?,?)');
  const insert = cache.prepare('INSERT INTO vectors VALUES(?,?,?)');
  let indexed = 0,
    unchanged = 0,
    removed = 0;
  for (const id of previous.keys()) {
    if (current.has(id)) continue;
    clear.run(id);
    remove.run(id);
    removed++;
  }
  // Commit one complete recording at a time: no DB lock during inference,
  // resumable after interruption, and no half-indexed recording on failure.
  for (const row of docs) {
    const doc = source.get(row.id);
    if (!doc) continue;
    const hash = digest(doc);
    const old = previous.get(row.id);
    if (old?.digest === hash && old.model === model) {
      if (old.signature !== signature(row)) save.run(row.id, signature(row), hash, model);
      unchanged++;
      continue;
    }
    const parts = chunks(doc);
    const vectors = [];
    for (let i = 0; i < parts.length; i += 32) {
      const batch = parts.slice(i, i + 32).map((p) => engine.doc(p.text, doc.title?.slice(0, 160)));
      const embedded = await engine.embed(batch);
      if (embedded.length !== batch.length) throw Error('incomplete batch');
      for (const result of embedded) vectors.push(unit(result.embedding));
    }
    cache.exec('BEGIN IMMEDIATE');
    try {
      clear.run(row.id);
      vectors.forEach((v, i) => insert.run(row.id, i, v));
      save.run(row.id, signature(row), hash, model);
      cache.exec('COMMIT');
    } catch (err) {
      cache.exec('ROLLBACK');
      throw err;
    }
    indexed++;
    if (indexed % 100 === 0) progress(indexed + unchanged, docs.length);
  }
  return {
    indexed,
    unchanged,
    removed,
    total: docs.length,
    chunks: cache.prepare('SELECT count(*) AS n FROM vectors').get().n,
  };
}

export async function retrieve(db, cache, engine, model, request) {
  const source = readDoc(db);
  const scope = request.ids == null ? null : new Set(request.ids);
  const docs = library(db).filter((row) => !scope || scope.has(row.id));
  const ready = new Map(
    cache
      .prepare('SELECT * FROM documents WHERE model=?')
      .all(model)
      .map((d) => [d.id, d]),
  );
  const eligible = docs.filter((row) => ready.get(row.id)?.signature === signature(row));
  const hits = [];
  const status = { total: docs.length, indexed: eligible.length, hits };
  if (!eligible.length) return status;
  const [embedding] = await engine.embed([engine.query(request.query)]);
  const q = unit(embedding.embedding);
  const lookup = cache.prepare('SELECT ordinal, vector FROM vectors WHERE id=? ORDER BY ordinal');
  const ranked = [];
  for (const { id } of eligible) {
    let score = -Infinity,
      best = -1;
    for (const { ordinal, vector } of lookup.iterate(id)) {
      const v = new Float32Array(vector.buffer, vector.byteOffset, vector.byteLength / 4);
      if (v.length !== q.length) throw Error('dimension changed');
      let dot = 0;
      for (let i = 0; i < v.length; ++i) dot += q[i] * v[i];
      if (dot > score) {
        score = dot;
        best = ordinal;
      }
    }
    if (best >= 0) ranked.push({ id, score, best });
  }
  ranked.sort((a, b) => b.score - a.score);
  for (const { id, score, best } of ranked) {
    const doc = source.get(id);
    if (!doc || digest(doc) !== ready.get(id).digest) {
      status.indexed--;
      continue;
    }
    // Quotes and exclusions are hard document-level constraints. A
    // vector score is never permission to undo an explicit filter.
    if (request.required?.length || request.excluded?.length) {
      const speech = JSON.parse(doc.transcript || '[]')
        .map((s) => s.content || '')
        .join(' ');
      const fields = [doc.title || '', speech, doc.summary_md || ''].map((s) =>
        s.normalize('NFC').toLowerCase(),
      );
      const contains = (term) => fields.some((f) => f.includes(term.toLowerCase()));
      if (!request.required.every(contains) || request.excluded.some(contains)) continue;
    }
    const part = chunks(doc)[best];
    if (!part) continue;
    hits.push({
      file_id: id,
      filename: doc.filename,
      match: 'semantic',
      score,
      kind: part.kind,
      first: part.first,
      last: part.last,
      snippet: part.text.slice(0, 160).toWellFormed(),
    });
    if (hits.length >= request.limit) break;
  }
  return status;
}

async function main(request) {
  const path = resolve(request.model);
  const stats = statSync(path);
  const model = fingerprint(JSON.stringify([VERSION, path, stats.size, stats.mtimeMs]));
  const writing = request.action === 'index';
  const db = new DatabaseSync(request.db, { readOnly: true });
  db.exec('PRAGMA busy_timeout=5000');
  if (!writing && !existsSync(request.cache)) {
    const scope = request.ids == null ? null : new Set(request.ids);
    const total = library(db).filter((d) => !scope || scope.has(d.id)).length;
    db.close();
    return { hits: [], indexed: 0, total };
  }
  const cache = new DatabaseSync(request.cache, { readOnly: !writing });
  if (writing) chmodSync(request.cache, 0o600);
  const lib = await import(pathToFileURL(request.adapter).href);
  const llm = new lib.LlamaCpp({ embedModel: path });
  const engine = {
    doc: (text, title) => lib.formatDocForEmbedding(text, title, path),
    query: (text) => lib.formatQueryForEmbedding(text, path),
    embed: async (texts) => {
      await llm.ensureLlama(false);
      return llm.embedBatch(texts);
    },
  };
  try {
    return writing
      ? await build(db, cache, engine, model, (done, total) => console.error(`indexed ${done}/${total}`))
      : await retrieve(db, cache, engine, model, request);
  } finally {
    cache.close();
    db.close();
    await llm.dispose();
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  process.umask(0o077);
  try {
    const output = await main(JSON.parse(readFileSync(0, 'utf8')));
    process.stdout.write(JSON.stringify(output) + '\n');
  } catch {
    // Model diagnostics can contain private text. The parent reports a
    // generic local error; never print a query, embedding or document.
    process.exitCode = 1;
  }
}
