import { test, expect, afterEach } from 'bun:test';
import {
  mkdirSync,
  mkdtempSync,
  realpathSync,
  rmSync,
  symlinkSync,
  linkSync,
  writeFileSync,
  readFileSync,
  closeSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { execFileSync } from 'node:child_process';
import { chatDownloads } from '../chat-downloads.mjs';
const roots = [];
afterEach(() => {
  while (roots.length) rmSync(roots.pop(), { recursive: true, force: true });
});
function fixture() {
  const home = realpathSync(mkdtempSync(join(tmpdir(), 'download-')));
  roots.push(home);
  const cwd = join(home, 'Projects', 'Sample'),
    tree = join(home, '.codex', 'worktrees', 'qa', 'Sample');
  mkdirSync(cwd, { recursive: true });
  const git = (...args) =>
    execFileSync('git', ['-C', cwd, ...args], {
      stdio: 'ignore',
      env: { ...process.env, HOME: home, GIT_CONFIG_NOSYSTEM: '1' },
    });
  git('init', '-q');
  git(
    '-c',
    'user.name=Fixture',
    '-c',
    'user.email=qa@example.invalid',
    'commit',
    '-qm',
    'seed',
    '--allow-empty',
  );
  git('worktree', 'add', '--detach', '-q', tree, 'HEAD');
  const file = join(tree, 'Builds', 'Sample 0.2 内测.zip');
  mkdirSync(join(tree, 'Builds'));
  writeFileSync(file, 'release payload');
  const id = 't1',
    api = chatDownloads(home);
  function open(path = file, root = cwd) {
    const f = api.open(path, root);
    try {
      return readFileSync(f.fd, 'utf8');
    } finally {
      closeSync(f.fd);
    }
  }
  function cite(path = file, threadId = id, role = 'agentMessage') {
    const href = encodeURI(path);
    api.rpc(
      'thread/turns/list',
      { threadId },
      { data: [{ items: [{ type: role, text: `[File](${href})` }] }] },
    );
    return href;
  }
  function metadata(threadId = id, root = cwd) {
    api.rpc('thread/read', { threadId }, { thread: { id: threadId, cwd: root } });
  }
  return { home, cwd, tree, file, api, open, cite, metadata, git };
}
test('legacy download URL: server-bound assistant link, linked checkout, encoded spaces and Unicode', () => {
  const { cwd, file, open, cite, metadata, api } = fixture();
  const href = cite();
  const url = new URL('https://example.invalid/api/files/download');
  url.searchParams.set('path', href);
  url.searchParams.set('cwd', cwd);
  expect(url.href).toContain('%2520');
  expect(() => open(href)).toThrow();
  metadata();
  expect(open(url.searchParams.get('path'), cwd)).toBe('release payload');
  expect(open(file)).toBe('release payload');
  api.reset();
  expect(() => open(href)).toThrow();
});
test('bind references to the project, not a free-form client path, and revalidate membership', () => {
  const { tree, cwd, home, open, cite, metadata, git } = fixture();
  metadata();
  expect(() => open()).toThrow();
  cite(undefined, 't1', 'userMessage');
  expect(() => open()).toThrow();
  cite();
  expect(() => open(undefined, home)).toThrow();
  const spare = join(tree, 'Builds', 'uncited.zip');
  writeFileSync(spare, 'private');
  expect(() => open(spare)).toThrow();
  const other = join(home, '.codex', 'worktrees', 'other', 'Sample', 'Builds', 'out.zip');
  mkdirSync(join(other, '..'), { recursive: true });
  writeFileSync(other, 'not linked');
  cite(other);
  expect(() => open(other)).toThrow();
  expect(open()).toBe('release payload');
  git('worktree', 'remove', '--force', tree);
  mkdirSync(join(tree, 'Builds'), { recursive: true });
  writeFileSync(join(tree, 'Builds', 'Sample 0.2 内测.zip'), 'stale');
  expect(() => open()).toThrow();
});
// A missing checkout distinguishes an allowlist rejection from reaching the filesystem
// without creating a repository or reading a real file.
function checkReference(message) {
  const home = join(tmpdir(), `download-${crypto.randomUUID()}`),
    cwd = join(home, 'Sample'),
    file = join(home, '.codex', 'worktrees', 'qa', 'Sample', 'output.zip'),
    api = chatDownloads(home);
  const text = message(`:codex-file-citation{path="${file}" purpose="output"}`, file);
  api.rpc(
    'thread/read',
    { threadId: 't1' },
    { thread: { id: 't1', cwd, turns: [{ items: [{ type: 'agentMessage', text }] }] } },
  );
  return () => api.open(file, cwd);
}
test('citation parsing ignores Markdown code blocks and spans, including list items', () => {
  expect(checkReference((c) => `\`\`\`text\n${c}\n\`\`\``)).toThrow('File unavailable');
  expect(checkReference((c) => `~~~\n${c}\n~~~`)).toThrow('File unavailable');
  expect(checkReference((c) => `    ${c}`)).toThrow('File unavailable');
  expect(checkReference((c) => `- Example: \`${c}\``)).toThrow('File unavailable');
});
test('citation parsing requires a closing brace on the same directive', () => {
  expect(checkReference((c) => c.slice(0, -1))).toThrow('File unavailable');
  expect(checkReference((c) => `${c.slice(0, -1)} :codex-file-citation{path="other"}`)).toThrow('File unavailable');
});
test('citation parsing keeps complete directives and Markdown links outside code', () => {
  expect(checkReference((c) => `- \`example\` ${c}`)).toThrow(/ENOENT/);
  expect(checkReference((_, file) => `[File](${encodeURI(file)})`)).toThrow(/ENOENT/);
});
test('live completed answer works; hidden and aliased files remain unavailable', () => {
  const { file, tree, open, api, metadata, cite } = fixture();
  metadata();
  api.note({
    method: 'item/completed',
    params: {
      threadId: 't1',
      item: { type: 'agentMessage', text: `:codex-file-citation{path="${file}" purpose="output"}` },
    },
  });
  expect(open()).toBe('release payload');
  const hidden = join(tree, '.data.zip');
  writeFileSync(hidden, 'no');
  cite(hidden);
  expect(() => open(hidden)).toThrow();
  const link = join(tree, 'link.zip');
  symlinkSync(file, link);
  cite(link);
  expect(() => open(link)).toThrow();
  const hard = join(tree, 'hard.zip');
  linkSync(file, hard);
  cite(hard);
  expect(() => open(hard)).toThrow();
});
test('a projectless, archived or cleared chat cannot supply references', () => {
  const { api, cwd, metadata, cite, open, file } = fixture();
  for (const flag of [
    { projectless: true },
    { workspaceKind: 'projectless' },
    { archived: true },
    { parentThreadId: 'parent' },
  ]) {
    api.rpc('thread/read', { threadId: 't1' }, { thread: { id: 't1', cwd, ...flag } });
    cite();
    expect(() => open()).toThrow();
    metadata();
    expect(() => open()).toThrow();
  }
  cite();
  api.note({ method: 'thread/archived', params: { threadId: 't1' } });
  expect(() => open()).toThrow();
  expect(api.isManaged(encodeURI(file), cwd)).toBe(true);
  expect(api.isManaged('Builds/sample.zip', cwd)).toBe(false);
});
test('changing the supplied cwd must not turn a linked download into an ordinary one', () => {
  const { api, file, tree } = fixture();
  expect(api.isManaged(file, tree)).toBe(true);
  expect(api.isManaged(file, join(tree, '..', 'Other'))).toBe(true);
  expect(() => api.open(file, tree)).toThrow();
});
