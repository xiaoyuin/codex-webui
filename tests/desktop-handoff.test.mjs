import { test, expect, afterEach } from 'bun:test';
import { mkdtempSync, mkdirSync, realpathSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { randomUUID } from 'node:crypto';
import { bridge } from '../native.mjs';
import { rpcErrorPayload } from '../public/bridge-errors.js';
const clean = [];
afterEach(() => {
  while (clean.length) clean.pop()();
});
function fixture(settings = {}) {
  const home = realpathSync(mkdtempSync(join(tmpdir(), 'codex-handoff-'))),
    base = join(home, 'Projects'),
    cwd = join(base, 'sample');
  mkdirSync(join(cwd, '.git'), { recursive: true });
  const key = randomUUID(),
    row = { id: key, cwd, status: { type: 'notLoaded' } },
    log = [],
    native = {
      access: 'guardian-approvals',
      mode: 'workspace-write',
      reviewer: 'auto_review',
      revision: 'r1',
      active: false,
      ...settings,
    };
  const cfg = { row, native, log, key, queue: [], busy: false, children: [] };
  const request = async (method, p) => {
    log.push([method, p]);
    if (method === 'project/list') return { data: [] };
    if (method === 'thread/read') return { thread: { ...row } };
    if (method === 'thread/queue/list') {
      cfg.onList?.();
      return { data: cfg.queue };
    }
    if (method === 'thread/list') return { data: cfg.children };
    if (method === 'thread/unsubscribe') return cfg.detach?.() ?? { status: 'unsubscribed' };
    if (method === 'thread/queue/add') {
      if (cfg.lost) throw cfg.lost;
      const queuedSubmission = { id: randomUUID(), ...p };
      cfg.queue.push(queuedSubmission);
      return { queuedSubmission };
    }
    if (method === 'thread/resume') {
      if (cfg.busy) throw Error('thread already has an active writer');
      const id =
        p.permissions ??
        { 'workspace-write': ':workspace', 'read-only': ':read-only', 'full-access': ':danger-full-access' }[
          native.mode
        ];
      return {
        thread: { ...row, status: { type: 'idle' } },
        cwd,
        approvalPolicy: p.approvalPolicy ?? (native.mode === 'full-access' ? 'never' : 'on-request'),
        approvalsReviewer: p.approvalsReviewer ?? native.reviewer,
        activePermissionProfile: { id },
        sandbox: {
          type: {
            ':workspace': 'workspaceWrite',
            ':read-only': 'readOnly',
            ':danger-full-access': 'dangerFullAccess',
          }[id],
        },
      };
    }
    if (method === 'turn/start') return { turn: { id: 'test-turn', status: 'inProgress' } };
    throw Error('Unexpected ' + method);
  };
  const api = bridge(
    request,
    () => {},
    () => {},
    home,
    base,
    { readSettings: async () => cfg.native, releaseMs: 15 },
  );
  clean.push(() => {
    api.reset();
    rmSync(home, { recursive: true, force: true });
  });
  const call = (m, extra = {}) => api.dispatch(m, { threadId: key, ...extra });
  return Object.assign(cfg, {
    api,
    call,
    read: async () => (await call('thread/read')).thread,
    resume: (accessMode = native.access) => call('thread/resume', { accessMode }),
    send: (accessMode = native.access) =>
      call('turn/start', { accessMode, input: [{ type: 'text', text: 'hello' }] }),
    queueText: (clientUserMessageId = randomUUID(), extra = {}) =>
      call('host/queue/add', {
        confirmed: true,
        clientUserMessageId,
        text: 'one follow-up',
        accessMode: native.access,
        ...extra,
      }),
    calls: (m) => log.filter(([k]) => k === m).map(([, p]) => p),
    done: () =>
      api.note({
        method: 'turn/completed',
        params: { threadId: key, turn: { id: 'test-turn', status: 'completed' } },
      }),
  });
}
test('read and inherit the native reviewer without a policy override', async () => {
  const x = fixture();
  expect((await x.read()).webAccessMode).toBe('guardian-approvals');
  expect(x.calls('thread/resume')).toHaveLength(0);
  await x.resume();
  expect(x.calls('thread/resume')).toEqual([{ threadId: x.key, excludeTurns: true }]);
  await x.send();
  expect(x.calls('turn/start')[0]).not.toHaveProperty('permissions');
  expect(x.calls('turn/start')[0]).not.toHaveProperty('approvalPolicy');
});
test('native full is displayed without granting it, explicit confirm remains scoped', async () => {
  const x = fixture({ access: 'full-access', reviewer: 'user', mode: 'full-access' });
  expect(await x.read()).toMatchObject({ webAccessMode: 'full-access', webFullConfirmationRequired: true });
  await expect(x.resume()).rejects.toThrow(/确认/);
  await expect(x.resume('default')).rejects.toThrow();
  expect(x.calls('thread/resume')).toHaveLength(0);
  await x.call('host/access/confirm', { confirmed: true });
  expect((await x.read()).webFullConfirmationRequired).toBe(false);
  await x.resume();
  expect(x.calls('thread/resume')[0].permissions).toBeUndefined();
  x.native.revision = 'r2';
  x.native.mode = 'workspace-write';
  x.native.access = 'default';
  expect((await x.read()).webAccessMode).toBe('default');
  await expect(x.resume('full-access')).rejects.toThrow();
});
test('explicit Ask beats current native auto but a new desktop setting wins later', async () => {
  const x = fixture();
  await x.call('host/reviewer/set', { turnId: null, reviewer: 'user' });
  expect((await x.read()).webAccessMode).toBe('default');
  await x.resume('default');
  expect(x.calls('thread/resume')[0].approvalsReviewer).toBe('user');
  x.native.revision = 'r2';
  expect((await x.read()).webAccessMode).toBe('guardian-approvals');
});
test('pending queue must not execute as a side effect of resume or compact', async () => {
  const x = fixture();
  x.queue.push({ id: 'pending' });
  await expect(x.resume()).rejects.toThrow(/队列/);
  await expect(x.call('thread/compact/start')).rejects.toThrow(/队列/);
  expect(x.calls('thread/resume')).toHaveLength(0);
});
test('read-only desktop profile never silently expands to workspace', async () => {
  const x = fixture({ mode: 'read-only' });
  expect((await x.resume()).mode).toBe('read-only');
  await x.send();
  expect(x.calls('turn/start')[0].sandboxPolicy).toBeUndefined();
});
for (const [from, to, reviewer] of [
  ['guardian-approvals', 'default', 'user'],
  ['default', 'guardian-approvals', 'auto_review'],
]) {
  test(`switching a read-only desktop thread to ${reviewer} preserves its profile`, async () => {
    const x = fixture({ mode: 'read-only', access: from, reviewer: from === 'default' ? 'user' : 'auto_review' });
    await x.call('host/reviewer/set', { turnId: null, reviewer });
    expect((await x.read()).webAccessMode).toBe(to);
    expect((await x.resume(to)).mode).toBe('read-only');
    await x.send(to);
    for (const method of ['thread/resume', 'turn/start']) {
      expect(x.calls(method)[0]).toMatchObject({
        permissions: ':read-only', approvalPolicy: 'on-request', approvalsReviewer: reviewer,
      });
    }
  });
}
test('release promptly after completion, not between resume and send or with a live child or queue', async () => {
  const x = fixture();
  await x.resume();
  await Bun.sleep(45);
  expect(x.calls('thread/unsubscribe')).toHaveLength(0);
  await x.send();
  x.children.push({ id: 'c', parentThreadId: x.key, status: { type: 'active' } });
  x.done();
  await Bun.sleep(70);
  expect(x.calls('thread/unsubscribe')).toHaveLength(0);
  x.children = [];
  x.queue.push({ id: 'pending' });
  await Bun.sleep(60);
  expect(x.calls('thread/unsubscribe')).toHaveLength(0);
  x.queue = [];
  await Bun.sleep(75);
  expect(x.calls('thread/unsubscribe')).toEqual([{ threadId: x.key }]);
});
test('only explicitly confirmed, scoped next-turn text may reach the original external queue', async () => {
  const x = fixture();
  expect((await x.read()).desktopQueueAvailable).toBe(true);
  await expect(x.queueText()).rejects.toThrow();
  x.busy = true;
  await expect(x.resume()).rejects.toThrow(/writer/);
  for (const extra of [
    { confirmed: false },
    { text: '/compact' },
    { text: ' ' },
    { accessMode: 'full-access' },
    { input: [] },
    { text: '!ls' },
  ])
    await expect(x.queueText(randomUUID(), extra)).rejects.toThrow();
  const id = randomUUID(),
    ack = await x.queueText(id);
  expect(ack).toMatchObject({ clientUserMessageId: id, status: 'queued', threadId: x.key });
  expect(await x.queueText(id)).toEqual(ack);
  expect(x.calls('thread/queue/add')).toHaveLength(1);
  expect(x.calls('thread/queue/start')).toHaveLength(0);
  expect(x.calls('thread/resume')).toHaveLength(1);
});
test('queue refused after a reviewer change is not submitted, even with a saved preference', async () => {
  const x = fixture({ active: true, turnId: 'elsewhere', access: 'full-access', mode: 'full-access', reviewer: 'user' });
  await x.call('host/reviewer/set', { turnId: null, reviewer: 'auto_review' });
  const { webAccessMode } = await x.read();
  expect(webAccessMode).toBe('guardian-approvals');
  const rejected = await x.queueText(randomUUID(), { accessMode: webAccessMode }).catch(e => rpcErrorPayload(1, e));
  expect(rejected).toMatchObject({ type: 'rpc/error', code: 'queue_not_submitted' });
  expect(x.calls('thread/queue/add')).toHaveLength(0);
});
test('a finished desktop turn before or during admission never poisons a later explicit attempt', async () => {
  const x = fixture({ active: true, turnId: 'elsewhere' });
  x.onList = () => { x.native = { ...x.native, active: false, turnId: null }; };
  for (let i = 0; i < 2; i++) {
    await expect(x.queueText()).rejects.toMatchObject({ code: 'queue_not_submitted' });
  }
  expect(x.calls('thread/queue/add')).toHaveLength(0);
  x.onList = null;
  x.native = { ...x.native, active: true, turnId: 'next' };
  expect((await x.queueText()).status).toBe('queued');
  expect(x.calls('thread/queue/add')).toHaveLength(1);
});
test('active owner is not writable here; unavailable queue ack never auto-replays', async () => {
  const x = fixture({ active: true, turnId: 'elsewhere' });
  const t = await x.read();
  expect(t.webExternalActive).toBe(true);
  expect(t.webLiveReview).toBeUndefined();
  const id = randomUUID();
  x.lost = Error('timeout');
  for (const key of [id, id, randomUUID()]) {
    const result = await x.queueText(key).catch(e => rpcErrorPayload(1, e));
    expect(result.type).toBe('rpc/error');
    expect(result.code).not.toBe('queue_not_submitted');
  }
  expect(x.calls('thread/queue/add')).toHaveLength(1);
});
test('a failed detach before admission does not turn a draft into an uncertain submission', async () => {
  const x = fixture();
  const pending = Promise.withResolvers(), started = Promise.withResolvers();
  x.detach = () => {
    started.resolve();
    return pending.promise;
  };
  await x.resume();
  await x.send();
  x.done();
  await started.promise;
  const result = x.queueText();
  pending.reject(Error('detach timeout'));
  await expect(result).rejects.toMatchObject({ code: 'queue_not_submitted' });
  expect(x.calls('thread/queue/add')).toHaveLength(0);
});
test('only the adapter can assert non-submission, never an error after queue/add starts', async () => {
  const x = fixture({ active: true, turnId: 'elsewhere' });
  x.lost = Object.assign(Error('untrusted response'), { code: 'queue_not_submitted' });
  const result = await x.queueText().catch(e => rpcErrorPayload(1, e));
  expect(result.type).toBe('rpc/error');
  expect(result.code).not.toBe('queue_not_submitted');
  expect(x.calls('thread/queue/add')).toHaveLength(1);
});
test('queue cannot use unconfirmed native full, mismatched or child thread', async () => {
  const x = fixture({
    active: true,
    turnId: 'elsewhere',
    access: 'full-access',
    mode: 'full-access',
    reviewer: 'user',
  });
  await expect(x.queueText()).rejects.toThrow();
  await x.call('host/access/confirm', { confirmed: true });
  x.row.parentThreadId = 'p';
  await expect(x.queueText()).rejects.toThrow();
  expect(x.calls('thread/queue/add')).toHaveLength(0);
});
test('the browser can only access the confirmed queue adapter', async () => {
  const { isAllowedBrowserRpcMethod } = await import('../server-security.js');
  expect(isAllowedBrowserRpcMethod('host/queue/add')).toBe(true);
  for (const m of ['thread/queue/add', 'thread/queue/start', 'thread/queue/delete'])
    expect(isAllowedBrowserRpcMethod(m)).toBe(false);
});
