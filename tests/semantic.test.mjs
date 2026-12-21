// node --test tests/semantic.test.mjs — no model, downloads or user data.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import { build, chunks, retrieve } from '../core/semantic.mjs';

function library() {
  const db = new DatabaseSync(':memory:');
  const cache = new DatabaseSync(':memory:');
  db.exec(`CREATE TABLE files(id TEXT, filename TEXT, start_time INTEGER, is_trash INTEGER);
        CREATE TABLE file_content(file_id TEXT, title TEXT, transcript TEXT, summary_md TEXT, fetched_at INTEGER);`);
  function add(id, lines, summary = '', trash = 0) {
    db.prepare('INSERT INTO files VALUES(?,?,1,?)').run(id, id, trash);
    db.prepare('INSERT INTO file_content VALUES(?,?,?,?,1)').run(
      id,
      id,
      JSON.stringify(lines.map((content) => ({ content }))),
      summary,
    );
  }
  const engine = {
    doc: (t) => t,
    query: (t) => t,
    embed: async (inputs) =>
      inputs.map((t) => ({
        embedding: t.includes('대금') || t.includes('환불') ? [1, 0] : [1, 10],
      })),
  };
  const query = (opts) =>
    retrieve(db, cache, engine, 'demo', {
      query: '환불',
      limit: 10,
      required: [],
      excluded: [],
      ...opts,
    });
  return { db, cache, add, engine, query };
}

test('semantic results carry original segment bounds, honor scope and hard filters', async () => {
  const { db, cache, add, engine, query } = library();
  add('a', ['긴'.repeat(719), '고객에게 대금을', '돌려주었다']);
  add('b', ['다른 이야기'], '승인된 대금');
  add('c', ['보류']);
  add('trash', ['대금'], '', 1);
  const result = await build(db, cache, engine, 'demo');
  assert.equal(result.total, 3);
  assert.equal(result.chunks, 5);
  const r = await query({ ids: ['a', 'c', 'trash'] });
  assert.equal(r.hits[0].file_id, 'a');
  assert.equal(r.hits[0].first, 1);
  assert.equal(r.hits[0].last, 2);
  assert.equal(r.hits[0].score, 1);
  assert.equal(r.hits.length, 2);
  assert.equal((await query({ ids: [] })).hits.length, 0);
  assert.equal(
    (await query({ required: ['대금'], excluded: ['고객'], limit: 1 })).hits[0].kind,
    'summary',
  );
  assert.equal((await query({ required: ['없는 말'] })).hits.length, 0);
  assert.equal((await query({ excluded: ['대금'], limit: 1 })).hits[0].file_id, 'c');
  assert.deepEqual(
    cache
      .prepare('PRAGMA table_info(vectors)')
      .all()
      .map((c) => c.name),
    ['id', 'ordinal', 'vector'],
  );
});

test('unchanged skip, edits including same-length changes invalidate, stale and trash never surface', async () => {
  const { db, cache, add, engine, query } = library();
  add('a', ['대금']);
  add('b', ['음악']);
  await build(db, cache, engine, 'demo');
  const again = await build(
    db,
    cache,
    { ...engine, embed: () => assert.fail('should not embed') },
    'demo',
  );
  assert.equal(again.unchanged, 2);
  db.exec(
    `UPDATE files SET is_trash=1 WHERE id='b'; UPDATE file_content SET transcript=replace(transcript,'대금','공원') WHERE file_id='a'`,
  );
  assert.equal((await query({})).hits.length, 0);
  const refreshed = await build(db, cache, engine, 'demo');
  assert.equal(refreshed.indexed, 1);
  assert.equal(refreshed.removed, 1);
  assert.equal(cache.prepare('SELECT count(*) n FROM vectors').get().n, 1);
  assert.equal((await query({})).hits[0].snippet, '공원');
  assert.equal((await retrieve(db, cache, engine, 'different', {})).indexed, 0);
});

test('failed re-index does not publish partial results, and resumes', async () => {
  const { db, cache, add, engine, query } = library();
  add('a', ['대금'.repeat(15000)]);
  let calls = 0;
  await assert.rejects(
    build(
      db,
      cache,
      { ...engine, embed: async (texts) => (++calls === 1 ? engine.embed(texts) : []) },
      'demo',
    ),
  );
  assert.equal((await query({})).indexed, 0);
  await build(db, cache, engine, 'demo');
  assert.equal((await query({})).indexed, 1);
  const segments = chunks({ transcript: JSON.stringify([{ content: '나'.repeat(1500) }]) });
  assert.equal(segments.length, 3);
  assert.equal(segments[2].first, 0);
});
