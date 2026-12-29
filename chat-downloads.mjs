import { execFileSync } from 'node:child_process';
import { constants, openSync, closeSync, fstatSync, lstatSync, realpathSync } from 'node:fs';
import { basename, isAbsolute, join, relative, resolve, sep } from 'node:path';
import { marked } from 'marked';
import { LOCAL_FILE_MAX_BYTES } from './file-service.js';
import { videoType } from './video-stream.mjs';

const inside = (path, root) => path.startsWith(root + sep);
function requireMatch(ok) {
  if (!ok) throw Error('File unavailable');
}
// An authenticated chat link carries a project cwd and a URL-encoded Markdown
// target. Only native thread metadata and actual assistant items populate the
// additional allowlist. A client-supplied path or an arbitrary Git root cannot.
export function chatDownloads(home) {
  const base = resolve(home, '.codex', 'worktrees'),
    threads = new Map();
  function entry(id) {
    if (typeof id !== 'string' || !id || id.length > 160) return null;
    const record = threads.get(id) ?? { refs: new Set() };
    threads.delete(id);
    threads.set(id, record);
    if (threads.size > 128) threads.delete(threads.keys().next().value);
    return record;
  }
  function normalized(raw) {
    if (typeof raw !== 'string' || raw.length > 8192) return null;
    let path;
    try {
      path = decodeURIComponent(raw.replace(/^(?:file:\/\/|sandbox:)/i, '').replace(/:\d+(?:-\d+)?$/, ''));
    } catch {
      return null;
    }
    if (
      !inside(path, base) ||
      resolve(path) !== path ||
      /[\\\x00-\x1f]/.test(path) ||
      relative(base, path)
        .split(sep)
        .some((p) => p.startsWith('.'))
    )
      return null;
    return path;
  }
  function remember(row, item) {
    if (!row || item?.type !== 'agentMessage') return;
    const text =
      typeof item.text === 'string'
        ? item.text
        : Array.isArray(item.content)
          ? item.content.map((p) => (typeof p === 'string' ? p : (p?.text ?? ''))).join('')
          : '';
    if (!text || text.length > 1000000 || !text.includes('worktrees')) return;
    function add(target) {
      const path = normalized(target);
      if (!path) return;
      row.refs.add(path);
      if (row.refs.size > 256) row.refs.delete(row.refs.values().next().value);
    }
    try {
      marked.walkTokens(marked.lexer(text), (token) => {
        if (token.type === 'link' || token.type === 'image') add(token.href);
        // List items can have a parent text token whose raw source still includes code spans.
        if (token.type !== 'text' || token.tokens) return;
        for (const [, attrs] of token.raw.matchAll(/:codex-file-citation\{([^{}\r\n]*)\}/gi)) {
          const path = attrs.match(/(?:^|\s)path\s*=\s*(["'])([^"']+)\1(?=\s|$)/i);
          if (path) add(path[2]);
        }
      });
    } catch {
      /* A malformed answer does not block other messages. */
    }
  }
  function collect(row, turns) {
    if (Array.isArray(turns))
      for (const t of turns) if (Array.isArray(t?.items)) for (const item of t.items) remember(row, item);
  }
  function metadata(thread) {
    if (!thread?.id) return null;
    const row = entry(thread.id);
    if (!row) return null;
    if ('cwd' in row && row.cwd !== thread.cwd) row.refs.clear();
    row.cwd =
      thread.archived ||
      thread.archivedAt ||
      thread.parentThreadId ||
      thread.ephemeral ||
      thread.projectless ||
      thread.workspaceKind === 'projectless'
        ? null
        : thread.cwd;
    return row;
  }
  return {
    isManaged(raw, cwd) {
      if (typeof raw !== 'string') return false;
      let value;
      try {
        value = decodeURIComponent(raw.replace(/^(?:file:\/\/|sandbox:)/i, ''));
      } catch {
        value = raw;
      }
      const file = value.startsWith('~/') ? resolve(home, value.slice(2)) : resolve(cwd, value);
      return inside(file, base);
    },
    reset() {
      threads.clear();
    },
    rpc(method, params, result) {
      if (method === 'thread/turns/list') {
        collect(entry(params?.threadId), result?.data);
        return;
      }
      if (method === 'thread/delete') {
        threads.delete(params?.threadId);
        return;
      }
      if (!['thread/read', 'thread/start', 'thread/resume'].includes(method) || !result?.thread) return;
      collect(metadata(result.thread), result.thread.turns);
    },
    note({ method, params: p }) {
      if (method === 'thread/started') {
        metadata(p?.thread);
        return;
      }
      if (method === 'thread/archived') {
        threads.delete(p?.threadId);
        return;
      }
      if (method === 'item/completed') remember(entry(p?.threadId), p?.item);
      if (method === 'turn/completed') collect(entry(p?.threadId), [p?.turn]);
    },
    open(raw, cwd) {
      const path = normalized(raw);
      requireMatch(path && typeof cwd === 'string' && isAbsolute(cwd) && cwd !== home && cwd !== base);
      requireMatch([...threads.values()].some((row) => row.cwd === cwd && row.refs.has(path)));
      requireMatch(realpathSync(cwd) === cwd && realpathSync(path) === path);
      const git = (dir, ...args) =>
        execFileSync(
          process.platform === 'darwin' ? '/usr/bin/git' : 'git',
          ['--no-optional-locks', '-C', dir, ...args],
          {
            encoding: 'utf8',
            timeout: 1400,
            stdio: ['ignore', 'pipe', 'ignore'],
            env: {
              PATH: process.env.PATH,
              HOME: home,
              GIT_CONFIG_NOSYSTEM: '1',
              GIT_CONFIG_GLOBAL: process.platform === 'win32' ? 'NUL' : '/dev/null',
              GIT_TERMINAL_PROMPT: '0',
            },
          },
        );
      const listed = git(cwd, 'worktree', 'list', '--porcelain', '-z')
        .split('\0')
        .filter((v) => v.startsWith('worktree '))
        .map((v) => v.slice(9));
      const tree = listed.find((dir) => inside(dir, base) && inside(path, dir));
      if (inside(cwd, base)) requireMatch(tree === cwd);
      requireMatch(
        tree && listed.includes(cwd) && realpathSync(tree) === tree && lstatSync(join(tree, '.git')).isFile(),
      );
      const common = (dir) => git(dir, 'rev-parse', '--path-format=absolute', '--git-common-dir').trimEnd();
      requireMatch(common(cwd) === common(tree));
      const st = lstatSync(path);
      requireMatch(
        st.isFile() &&
          st.nlink === 1 &&
          (st.size <= LOCAL_FILE_MAX_BYTES || videoType(path)) &&
          (!process.getuid || st.uid === process.getuid()),
      );
      const fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
      try {
        const held = fstatSync(fd);
        requireMatch(
          held.isFile() &&
            held.dev === st.dev &&
            held.ino === st.ino &&
            held.nlink === 1 &&
            held.size === st.size &&
            realpathSync(path) === path,
        );
        return { path, fd, size: held.size, filename: basename(path) };
      } catch (error) {
        closeSync(fd);
        throw error;
      }
    },
  };
}
