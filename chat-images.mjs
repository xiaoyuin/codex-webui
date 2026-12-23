import { constants, openSync, fstatSync, readSync, closeSync, realpathSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { resolve, relative, isAbsolute, extname, sep } from 'node:path';
import { marked } from 'marked';
import {
  agentMessageText,
  itemImageReferences,
  parseFileReference,
  isImageReference,
} from './public/rendering.js';
import { resolveLocalImage } from './image-service.js';

function worktrees(cwd) {
  try {
    return execFileSync('git', ['--no-optional-locks', '-C', cwd, 'worktree', 'list', '--porcelain', '-z'], {
      encoding: 'utf8',
      timeout: 1200,
      stdio: ['ignore', 'pipe', 'ignore'],
    })
      .split('\0')
      .filter((x) => x.startsWith('worktree '))
      .map((x) => x.slice(9));
  } catch {
    return [];
  }
}
function check(ok) {
  if (!ok) throw Error('Image unavailable');
}
function signature(b, type) {
  const magic = {
    'image/jpeg': 'ffd8ff',
    'image/png': '89504e470d0a1a0a',
    'image/gif': '47494638',
    'image/bmp': '424d',
  }[type];
  if (magic) return b.subarray(0, 8).toString('hex').startsWith(magic);
  if (type === 'image/webp')
    return b.toString('ascii', 0, 4) === 'RIFF' && b.toString('ascii', 8, 12) === 'WEBP';
  return type === 'image/avif' && /^ftypavi[fs]/.test(b.toString('ascii', 4, 12));
}
function within(file, root) {
  const sub = relative(root, file);
  return (
    sub &&
    sub !== '..' &&
    !sub.startsWith('..' + sep) &&
    !isAbsolute(sub) &&
    !sub.split(sep).some((v) => v.startsWith('.'))
  );
}
export function chatImages(
  home,
  linked = worktrees,
  uploads = fileURLToPath(new URL('./tmp', import.meta.url)),
) {
  uploads = resolve(uploads);
  const threads = new Map(),
    trees = new Map();
  function entry(id, cwd) {
    if (!id) return null;
    let row = threads.get(id);
    if (!row || (cwd && row.cwd && row.cwd !== cwd)) row = { refs: new Set(), uploads: new Set() };
    if (typeof cwd === 'string' && isAbsolute(cwd)) row.cwd = cwd;
    threads.delete(id);
    threads.set(id, row);
    if (threads.size > 128) threads.delete(threads.keys().next().value);
    return row;
  }
  function remember(row, item) {
    if (!row || !item) return;
    function add(s) {
      if (typeof s !== 'string' || s.length > 8192 || !isImageReference(s)) return;
      const p = parseFileReference(s)?.path;
      if (!p) return;
      if (
        item.type === 'userMessage' &&
        p.startsWith(uploads + sep) &&
        /^attachment-[\w-]+\/[^/]+$/.test(relative(uploads, p))
      )
        row.uploads.add(p);
      row.refs.add(p);
      if (row.refs.size > 1024) {
        const oldest = row.refs.values().next().value;
        row.refs.delete(oldest);
        row.uploads.delete(oldest);
      }
    }
    try {
      for (const r of itemImageReferences(item)) add(r.source);
      if (item.type === 'imageGeneration') add(item.savedPath);
      if (item.type !== 'agentMessage') return;
      const text = agentMessageText(item);
      if (!text || text.length > 1000000 || !/[.](?:png|jpe?g|avif|bmp|gif|webp)/i.test(text)) return;
      marked.walkTokens(marked.lexer(text), (t) => {
        if (t.type === 'image' || t.type === 'link') {
          add(t.href);
          try {
            add(decodeURIComponent(t.href));
          } catch {}
        }
      });
      for (const m of text.matchAll(/:codex-file-citation\{[^}\r\n]*?\bpath="([^"]+)"/g)) add(m[1]);
    } catch {
      /* Invalid image metadata must not prevent opening a conversation. */
    }
  }
  function turns(row, list) {
    if (Array.isArray(list))
      for (const turn of list)
        if (Array.isArray(turn?.items)) for (const item of turn.items) remember(row, item);
  }
  return {
    rpc(method, p, r) {
      if (!['thread/read', 'thread/start', 'thread/resume', 'thread/turns/list'].includes(method)) return;
      const row = entry(r?.thread?.id || p.threadId, r?.thread?.cwd);
      turns(row, r?.thread?.turns || r?.data);
    },
    note({ method, params: p }) {
      if (!p?.threadId) return;
      if (method === 'item/completed' || method === 'item/started') remember(entry(p.threadId), p.item);
      if (method === 'turn/completed') turns(entry(p.threadId), [p.turn]);
    },
    read(q) {
      const cwd = q.get('cwd'),
        path = q.get('path');
      check(q.getAll('cwd').length === 1 && q.getAll('path').length === 1 && cwd && path);
      const id = q.get('threadId'),
        row = threads.get(id);
      check(q.getAll('threadId').length === 1 && row?.cwd === cwd && row.refs.has(path));
      let file = resolve(cwd, path.startsWith('~/') ? resolve(home, path.slice(2)) : path);
      const roots = [resolve(home, '.codex/generated_images'), resolve(home, '.codex/visualizations')];
      const upload = row.uploads.has(path) && file === path && within(file, uploads);
      if (upload) roots.push(uploads);
      // macOS /tmp is a system alias. Do not follow arbitrary symlinks below it.
      const temp =
        process.platform === 'darwin' &&
        path === file &&
        within(file, '/tmp') &&
        file.startsWith('/tmp/') &&
        realpathSync('/tmp') === '/private/tmp';
      if (temp) {
        file = '/private' + file;
        roots.push('/private/tmp');
      }
      if (!temp && !upload && !roots.some((r) => within(file, r))) {
        check(realpathSync(cwd) === cwd && cwd !== home && within(cwd, home));
        roots.push(cwd);
      }
      try {
        check(realpathSync(file) === file);
      } catch (err) {
        if (
          err.code !== 'ENOENT' ||
          !within(file, resolve(home, '.codex/worktrees')) ||
          !/^\.(?:jpe?g|png)$/i.test(extname(file))
        )
          throw err;
        const archive = resolve(home, '.codex-webui', 'chat-image-recovery');
        const key = createHash('sha256').update([id, cwd, path].join('\0')).digest('hex');
        file = resolve(archive, key + (extname(file).toLowerCase() === '.png' ? '.png' : '.jpg'));
        check(realpathSync(file) === file);
        roots.push(archive);
      }
      if (file.startsWith(resolve(home, '.codex/worktrees') + sep)) {
        let cache = trees.get(cwd);
        if (!cache || cache.until < Date.now()) {
          cache = {
            until: Date.now() + 15000,
            paths: linked(cwd).filter((p) => within(p, resolve(home, '.codex/worktrees'))),
          };
          if (trees.size >= 128) trees.clear();
          trees.set(cwd, cache);
        }
        roots.push(...cache.paths);
      }
      const allowedRoots = roots.filter((r) => within(file, r) && realpathSync(r) === r);
      check(allowedRoots.length);
      const info = resolveLocalImage(file, { home, cwd, allowedRoots });
      const fd = openSync(file, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
      try {
        const st = fstatSync(fd);
        if (temp || upload || within(file, resolve(home, '.codex/visualizations')))
          check(typeof process.getuid === 'function' && st.uid === process.getuid());
        check(
          st.isFile() &&
            st.size === info.size &&
            st.size > 0 &&
            st.nlink === 1 &&
            realpathSync(file) === file,
        );
        const bytes = Buffer.alloc(st.size);
        for (let n = 0; n < bytes.length; ) {
          const got = readSync(fd, bytes, n, bytes.length - n, n);
          check(got > 0);
          n += got;
        }
        check(signature(bytes, info.contentType));
        return { ...info, bytes };
      } finally {
        closeSync(fd);
      }
    },
  };
}
