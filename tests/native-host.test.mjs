import { expect, test } from 'bun:test';
import { mkdtempSync, mkdirSync, rmSync, realpathSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { bridge } from '../native.mjs';
import { answer } from '../policy.mjs';

function fixture(request) {
  const home = realpathSync(mkdtempSync(join(tmpdir(), 'webui-host-')));
  const base = join(home, 'Projects');
  mkdirSync(base);
  const api = bridge(
    request,
    () => {},
    () => {},
    home,
    base,
  );
  return {
    api,
    base,
    dispose() {
      api.reset();
      rmSync(home, { recursive: true, force: true });
    },
  };
}

test('empty workspaces load; archived and standalone chats remain readable without a writer', async () => {
  const calls = [];
  const { api, dispose } = fixture(async (method, params) => {
    calls.push(method);
    if (method === 'thread/read') return { thread: { id: 'a', turns: [] } };
    if (method === 'thread/list') expect(params.archived).toBe(true);
    return { data: [] };
  });
  try {
    expect((await api.dispatch('host/projects', {})).choices).toEqual([]);
    await api.dispatch('thread/list', { archived: true });
    await api.dispatch('thread/read', { threadId: 'a' });
    expect(calls).not.toContain('thread/resume');
  } finally {
    dispose();
  }
});

test('thread/list shortens file previews only after removing upload paths', async () => {
  const name = `report "draft" ${'a'.repeat(190)}.pdf`;
  const marker = `Attached file: ${JSON.stringify(`/fixture/tmp/attachment-abc123/${name}`)}`;
  const prose = `Example: ${marker}`;
  const { api, dispose } = fixture(async (method) => {
    if (method === 'thread/read') return { thread: { id: 'a', turns: [{ text: marker }] } };
    const previews = [marker, prose, `Review\n${marker}`, marker.slice(0, 180)];
    return { data: previews.map((preview) => ({ preview })) };
  });
  try {
    const { data } = await api.dispatch('thread/list', {});
    expect(data.map((row) => row.preview)).toEqual([
      `📎 ${name}`.slice(0, 180),
      prose.slice(0, 180),
      `Review\n📎 ${name}`.slice(0, 180),
      expect.stringMatching(/^📎 report "draft" a+…$/),
    ]);
    const { thread } = await api.dispatch('thread/read', { threadId: 'a' });
    expect(thread.turns[0].text).toBe(marker);
  } finally {
    dispose();
  }
});

test('agent directory filters siblings and summary reads do not resume or return full items', async () => {
  const { api, dispose } = fixture(async (method, params) => {
    if (method === 'thread/list') {
      expect(params.parentThreadId).toBe('p');
      return {
        data: [
          { parentThreadId: 'p', id: 'a' },
          { parentThreadId: 'q', id: 'b' },
        ],
        nextCursor: 'more',
      };
    }
    expect(method).toBe('thread/turns/list');
    expect(params.itemsView).toBe('summary');
    expect(params.deferImages).toBe(true);
    return { data: [] };
  });
  try {
    const r = await api.dispatch('host/agents', { parentThreadId: 'p' });
    expect(r.data.map((t) => t.id)).toEqual(['a']);
    expect(r.nextCursor).toBe('more');
    await api.dispatch('thread/turns/list', { threadId: 'a', itemsView: 'summary', deferImages: true });
    await expect(api.dispatch('host/agents', { parentThreadId: '../' })).rejects.toThrow();
  } finally {
    dispose();
  }
});

test('read receipts require a revision and only support marking as read', async () => {
  const calls = [];
  const { api, dispose } = fixture(async (m, p) => {
    calls.push([m, p]);
    return {};
  });
  try {
    const m = 'thread/readState/update';
    const p = { threadId: 'a', operation: { type: 'read' }, expectedRevision: 'r1' };
    await expect(api.dispatch(m, { ...p, expectedRevision: '' })).rejects.toThrow();
    await expect(api.dispatch(m, { ...p, operation: { type: 'unread' } })).rejects.toThrow();
    await api.dispatch(m, p);
    expect(calls).toEqual([[m, p]]);
  } finally {
    dispose();
  }
});

test('full access is never inferred and new project names stay within the project root', async () => {
  const { api, base, dispose } = fixture(async (method) => {
    if (method !== 'project/list') throw Error('unexpected call');
    return { data: [] };
  });
  try {
    await expect(api.dispatch('host/project/create', { name: '../bad' })).rejects.toThrow();
    await expect(api.dispatch('host/access/confirm', { threadId: 'x' })).rejects.toThrow();
    await expect(api.dispatch('thread/start', { cwd: base, accessMode: 'full-access' })).rejects.toThrow(
      /确认/,
    );
  } finally {
    dispose();
  }
});

test('decisions are bound to the pending request and cannot be replayed', () => {
  const pending = new Map([
    [3, { method: 'item/commandExecution/requestApproval', params: { availableDecisions: ['decline'] } }],
  ]);
  expect(() => answer(pending, 3, { decision: 'accept' })).toThrow();
  expect(answer(pending, 3, { decision: 'decline' })).toEqual({ id: 3, result: { decision: 'decline' } });
  expect(() => answer(pending, 3, { decision: 'decline' })).toThrow();
});

test('a child cannot become a writable main thread', async () => {
  const { api, dispose } = fixture(async (method) => {
    if (method === 'project/list') return { data: [] };
    if (method === 'thread/read') return { thread: { id: 'child', parentThreadId: 'parent' } };
    throw Error('Unexpected write');
  });
  try {
    await expect(api.dispatch('thread/resume', { threadId: 'child' })).rejects.toThrow(/read-only/);
  } finally {
    dispose();
  }
});
