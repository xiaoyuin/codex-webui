import { test } from 'node:test';
import assert from 'node:assert/strict';
import { appendFile, link, mkdir, mkdtemp, realpath, rename, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { readNativeSettings } from '../native-settings.mjs';

const id = '0192f26a-1111-7777-8888-111111111111';
const cwd = '/synthetic/project';
const meta = { type: 'session_meta', payload: { id, cwd, source: 'cli' } };
const event = (type, fields) => ({ type: 'event_msg', payload: { type, ...fields } });
const settings = (fields = {}) =>
  event('thread_settings_applied', {
    thread_id: id,
    thread_settings: {
      cwd,
      approval_policy: 'on-request',
      approvals_reviewer: 'user',
      active_permission_profile: { id: ':workspace' },
      ...fields,
    },
  });
const lines = (...rows) => rows.map((row) => JSON.stringify(row) + '\n').join('');

async function fixture(t, ...rows) {
  const home = await realpath(await mkdtemp(join(tmpdir(), 'native-settings-')));
  t.after(() => rm(home, { recursive: true, force: true }));
  const dir = join(home, '.codex/sessions/2026/01/02');
  await mkdir(dir, { recursive: true });
  const path = join(dir, `rollout-2026-01-02T03-04-05-${id}.jsonl`);
  await writeFile(path, lines(meta, ...rows));
  return { home, path, read: (overrides) => readNativeSettings(home, { id, cwd, path, ...overrides }) };
}

test('exposes only the last native settings hint, without rollout content', async (t) => {
  const { read } = await fixture(
    t,
    settings({ private: 'not returned' }),
    event('agent_message', { message: 'hidden' }),
  );
  const result = await read();
  assert.equal(typeof result?.revision, 'string');
  assert.ok(result.revision.length > 0);
  assert.deepEqual(result, {
    access: 'default',
    mode: 'workspace-write',
    reviewer: 'user',
    revision: result.revision,
    active: false,
    turnId: null,
  });
});

test('maps supported native profiles and reviewers without combining previous settings', async (t) => {
  const { path, read } = await fixture(t, settings());
  for (const [profile, policy, reviewer, access, mode] of [
    [':workspace', 'on-request', 'auto_review', 'guardian-approvals', 'workspace-write'],
    [':danger-full-access', 'never', 'user', 'full-access', 'full-access'],
    [':read-only', 'on-request', 'user', 'default', 'read-only'],
  ]) {
    await appendFile(
      path,
      lines(
        settings({
          active_permission_profile: { id: profile },
          approval_policy: policy,
          approvals_reviewer: reviewer,
        }),
      ),
    );
    const result = await read();
    assert.deepEqual(result, {
      access,
      mode,
      reviewer,
      revision: result?.revision,
      active: false,
      turnId: null,
    });
  }
});

test('unsupported latest settings invalidate, rather than revive, earlier hints', async (t) => {
  const { path, read } = await fixture(t);
  assert.equal(await read(), null);
  for (const fields of [
    { approval_policy: 'untrusted' },
    { approval_policy: 'never' },
    { approvals_reviewer: 'unknown' },
    { approvals_reviewer: undefined },
    { active_permission_profile: null },
    { active_permission_profile: { id: 'custom' } },
    { active_permission_profile: { id: ':danger-full-access' } },
  ]) {
    await appendFile(path, lines(settings(), settings(fields)));
    assert.equal(await read(), null);
  }
});

test('never discovers a path or follows files outside the current sessions root', async (t) => {
  const { home, path, read } = await fixture(t, settings());
  for (const invalid of [undefined, null, '', path.slice(home.length + 1), path + '.missing', home]) {
    assert.equal(await read({ path: invalid }), null);
  }
  for (const folder of ['archived_sessions', 'sessions-old']) {
    const dir = join(home, '.codex', folder);
    await mkdir(dir);
    const outside = join(dir, 'rollout.jsonl');
    await writeFile(outside, lines(meta, settings()));
    assert.equal(await read({ path: outside }), null);
    assert.equal(await read({ path: `${home}/.codex/sessions/../${folder}/rollout.jsonl` }), null);
  }
  assert.equal(await read({ path: path.replace('2026/', '2026/../2026/') }), null);
});

test('rejects aliases, including symlinks pointing inside sessions and a redirected sessions root', async (t) => {
  const { home, path, read } = await fixture(t, settings());
  const sessions = join(home, '.codex/sessions');
  await symlink(path, path + '.alias.jsonl');
  await symlink(join(sessions, '2026'), join(sessions, 'alias'));
  assert.equal(await read({ path: path + '.alias.jsonl' }), null);
  assert.equal(await read({ path: path.replace('/2026/', '/alias/') }), null);
  await link(path, path + '.hard.jsonl');
  assert.equal(await read(), null);
  await rm(path + '.hard.jsonl');
  await rename(sessions, sessions + '-moved');
  await symlink(sessions + '-moved', sessions);
  assert.equal(await read(), null);
});

test('requires the first record to identify this exact thread and working directory', async (t) => {
  const { read, path } = await fixture(t, settings());
  for (const overrides of [{ id: id + ' ' }, { cwd: cwd + '/' }, { cwd: null }, { id: undefined }]) {
    assert.equal(await read(overrides), null);
  }
  for (const first of [
    event('user_message'),
    { ...meta, payload: { id, cwd: cwd + '/' } },
    { ...meta, payload: { id: id.toUpperCase(), cwd } },
  ]) {
    await writeFile(path, lines(first, settings()));
    assert.equal(await read(), null);
  }
  await writeFile(path, lines(meta, settings(), meta));
  assert.equal(await read(), null);
});

test('requires sibling thread_id and settings cwd even after an earlier valid event', async (t) => {
  const { read, path } = await fixture(t);
  for (const invalid of [
    settings({ cwd: undefined }),
    settings({ cwd: cwd + '/' }),
    event('thread_settings_applied', { ...settings().payload, thread_id: 'other' }),
    event('thread_settings_applied', {
      thread_settings: { ...settings().payload.thread_settings, thread_id: id },
    }),
  ]) {
    await writeFile(path, lines(meta, settings(), invalid));
    assert.equal(await read(), null);
  }
});

test('excludes children and archived or ephemeral rollouts at either identity boundary', async (t) => {
  const { path, read } = await fixture(t, settings());
  for (const flags of [
    { archived: true },
    { ephemeral: true },
    { parentThreadId: 'parent' },
    { parent_thread_id: 'parent' },
    { source: { subagent: { thread_spawn: {} } } },
    { source: 'subagent' },
  ]) {
    await writeFile(path, lines(meta, settings()));
    assert.equal(await read(flags), null);
    await writeFile(path, lines({ ...meta, payload: { ...meta.payload, ...flags } }, settings()));
    assert.equal(await read(), null);
  }
});

test('tracks the current turn independently of the settings event, matching terminal IDs', async (t) => {
  const started = (turn_id) => event('task_started', { turn_id });
  const { read, path } = await fixture(t, started('first'), settings());
  const initial = await read();
  assert.equal(initial.active, true);
  assert.equal(initial.turnId, 'first');
  for (const [row, expected] of [
    [event('task_complete', { turn_id: 'other' }), 'first'],
    [event('turn_aborted', { turn_id: 'first' }), null],
    [started('next'), 'next'],
    [started('newer'), 'newer'],
    [event('turn_aborted', { turn_id: 'next' }), 'newer'],
    [event('task_complete', { turn_id: 'newer' }), null],
    [started('third'), 'third'],
    [event('task_complete'), null],
    [started('fourth'), 'fourth'],
    [started(''), null],
    [started('   '), null],
    [started(123), null],
    [event('task_started', { turn_id: 'foreign', thread_id: 'unrelated' }), null],
  ]) {
    await appendFile(path, lines(row));
    assert.deepEqual(await read(), { ...initial, active: expected !== null, turnId: expected });
  }
});

test('long tool output does not hide the previously applied native access', async (t) => {
  const { path, read } = await fixture(t, settings({ approvals_reviewer: 'auto_review' }));
  const before = await read();
  await appendFile(path, lines(event('agent_message', { message: '界'.repeat(1_800_000) })));
  const after = await read();
  assert.equal(after?.access, 'guardian-approvals');
  assert.equal(after?.revision, before.revision);
});

test('tail is bounded; a partial first row is skipped, not the identity check', async (t) => {
  const large = event('agent_message', { message: '界'.repeat(5_700_000) });
  const { path, read } = await fixture(t, settings(), event('task_started', { turn_id: 'old' }), large);
  assert.equal(await read(), null);
  await appendFile(path, lines(settings()));
  const latest = await read();
  assert.equal(latest?.access, 'default');
  assert.equal(latest.active, false);
  assert.equal(latest.turnId, null);
  await writeFile(path, lines({ ...meta, payload: { ...meta.payload, id: 'other' } }, large, settings()));
  assert.equal(await read(), null);
  await writeFile(
    path,
    lines({ ...meta, payload: { ...meta.payload, instructions: 'x'.repeat(300_000) } }, settings()),
  );
  assert.equal(await read(), null);
});

test('revision follows the exact settings record, not tail position or file mtime', async (t) => {
  const { path, read } = await fixture(
    t,
    event('agent_message', { message: '🗣'.repeat(270_000) }),
    settings(),
  );
  const first = await read();
  assert.ok(first);
  await appendFile(path, lines(event('agent_message', { message: '無關' })));
  assert.deepEqual(await read(), first);
  await appendFile(path, lines(settings()));
  const second = await read();
  assert.notEqual(first.revision, second.revision);
  await rename(path, path + '.old');
  await writeFile(path, lines(meta, event('agent_message', { message: '🗣'.repeat(270_000) }), settings()));
  assert.notEqual((await read()).revision, first.revision);
});

test('malformed, incomplete or ambiguous newer records cannot leave a stale hint', async (t) => {
  const { path, read } = await fixture(t);
  for (const suffix of [
    '{',
    '{bad json}\n',
    '{}\n',
    lines({ type: 'event_msg', payload: {} }),
    lines(event('thread_settings_applied', { thread_id: id })),
  ]) {
    await writeFile(path, lines(meta, settings()) + suffix);
    assert.equal(await read(), null);
  }
});

test('a newer exact match supersedes an earlier working directory, never legacy context', async (t) => {
  const { path, read } = await fixture(
    t,
    { type: 'turn_context', payload: settings().payload.thread_settings },
    event('agent_message', { message: JSON.stringify(settings()) }),
    { type: 'response_item', payload: settings().payload },
  );
  assert.equal(await read(), null);
  await appendFile(path, lines(settings({ cwd: '/previous' }), settings()));
  assert.equal((await read())?.mode, 'workspace-write');
});

test('rejects fork and subagent markers before returning a parent hint', async (t) => {
  const { read, path } = await fixture(t, settings());
  for (const flags of [
    { forkedFromId: 'origin' },
    { forked_from_id: 'origin' },
    { source: 'subAgent' },
    { source: { subAgent: { threadSpawn: {} } } },
  ]) {
    await writeFile(path, lines(meta, settings()));
    assert.equal(await read(flags), null);
    await writeFile(path, lines({ ...meta, payload: { ...meta.payload, ...flags } }, settings()));
    assert.equal(await read(), null);
  }
});
