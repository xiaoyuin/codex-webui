import { constants } from 'node:fs';
import { lstat, open, realpath } from 'node:fs/promises';
import { isAbsolute, join, resolve, sep } from 'node:path';

const META_BYTES = 256 * 1024;
const TAIL_BYTES = 1024 * 1024;
const LOOKBACK = 16 * TAIL_BYTES;
// Avoid decoding entire tool payloads just to locate the last settings event.
// Usually one page is enough; read further only for long-running threads.
async function tailWindow(file, size, head) {
  if (size <= TAIL_BYTES) return { tail: head, start: 0 };
  const parts = [];
  const floor = Math.max(0, size - LOOKBACK - 1);
  let start = size;
  while (start > floor) {
    const end = start;
    start = Math.max(floor, end - TAIL_BYTES);
    const part = await readRange(file, start, end - start);
    if (!part) return null;
    parts.unshift(part);
    const marker = part.lastIndexOf('"thread_settings_applied"');
    if (marker >= 0 && part.lastIndexOf(10, marker) >= 0) break;
  }
  return { tail: parts.length === 1 ? parts[0] : Buffer.concat(parts), start };
}
const utf8 = new TextDecoder('utf-8', { fatal: true });

async function readRange(file, position, length) {
  const buffer = Buffer.alloc(length);
  const { bytesRead } = await file.read(buffer, 0, length, position);
  return bytesRead === length ? buffer : null;
}

function excluded(info) {
  return (
    info.archived ||
    info.archivedAt ||
    info.archived_at ||
    info.ephemeral ||
    info.parentThreadId ||
    info.parent_thread_id ||
    info.forkedFromId ||
    info.forked_from_id ||
    info.source === 'subagent' ||
    info.source === 'subAgent' ||
    info.source?.subagent ||
    info.source?.subAgent
  );
}

function decode(settings) {
  const reviewer = settings?.approvals_reviewer;
  if (reviewer !== 'user' && reviewer !== 'auto_review') return null;
  const profile = settings.active_permission_profile?.id;
  if (profile === ':danger-full-access' && settings.approval_policy === 'never') {
    return { access: 'full-access', mode: 'full-access', reviewer };
  }
  if (settings.approval_policy !== 'on-request') return null;
  if (profile !== ':workspace' && profile !== ':read-only') return null;
  const mode = profile === ':workspace' ? 'workspace-write' : 'read-only';
  const access = reviewer === 'auto_review' ? 'guardian-approvals' : 'default';
  return { access, mode, reviewer };
}

function updateTurn(current, event, threadId) {
  if (event.type !== 'task_started' && event.type !== 'task_complete' && event.type !== 'turn_aborted') {
    return current;
  }
  const id = event.turn_id;
  if (event.thread_id != null && event.thread_id !== threadId) return null;
  if (typeof id !== 'string' || !/^[a-zA-Z0-9_-]{1,128}$/.test(id)) return null;
  if (event.type === 'task_started') return id;
  return id === current ? null : current;
}

function parseTail(buffer, start, identity, thread) {
  // The first newline ends session_meta or the incomplete row at the window edge.
  let offset = buffer.indexOf(10) + 1;
  if (!offset) return null;
  let hint = null;
  let turnId = null;
  while (offset < buffer.length) {
    const end = buffer.indexOf(10, offset);
    if (end < 0) return null;
    const line = buffer.subarray(offset, end);
    if (
      line.length > 65536 &&
      !line.includes('"thread_settings_applied"') &&
      !line.includes('"task_started"') &&
      !line.includes('"task_complete"') &&
      !line.includes('"turn_aborted"') &&
      !line.includes('"session_meta"') &&
      line[0] === 123 &&
      line[line.length - 1] === 125
    ) {
      offset = end + 1;
      continue;
    }
    const row = JSON.parse(utf8.decode(line));
    if (typeof row.type !== 'string' || row.type === 'session_meta') return null;
    const event = row.type === 'event_msg' ? row.payload : null;
    if (row.type === 'event_msg' && typeof event?.type !== 'string') return null;
    if (event?.type === 'thread_settings_applied') {
      if (event.thread_id !== thread.id) return null;
      const settings = event.thread_settings?.cwd === thread.cwd ? decode(event.thread_settings) : null;
      hint = settings && { ...settings, revision: `${identity}:${start + offset}` };
    } else if (event) {
      turnId = updateTurn(turnId, event, thread.id);
    }
    offset = end + 1;
  }
  return hint && { ...hint, active: turnId !== null, turnId };
}

// Pass only a trusted native thread/read result, never a client-provided path.
// Display hint only. Never use rollout metadata to authorize a request.
export async function readNativeSettings(home, thread) {
  try {
    const { path, cwd, id } = thread;
    if (excluded(thread) || !isAbsolute(cwd) || typeof id !== 'string' || !id || id.trim() !== id)
      return null;
    if (!isAbsolute(home) || !isAbsolute(path) || resolve(path) !== path || !path.endsWith('.jsonl'))
      return null;
    const root = join(home, '.codex', 'sessions') + sep;
    if (!path.startsWith(root) || (await realpath(path)) !== path) return null;
    const before = await lstat(path);
    if (!before.isFile() || before.nlink !== 1) return null;
    const file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    try {
      const stat = await file.stat();
      const { size, dev, ino } = stat;
      if (!stat.isFile() || stat.nlink !== 1 || dev !== before.dev || ino !== before.ino) return null;
      const head = await readRange(file, 0, size <= TAIL_BYTES ? size : META_BYTES);
      if (!head) return null;
      const end = head.indexOf(10);
      if (end < 0 || end >= META_BYTES) return null;
      const meta = JSON.parse(utf8.decode(head.subarray(0, end)));
      if (
        meta.type !== 'session_meta' ||
        meta.payload?.id !== id ||
        meta.payload.cwd !== cwd ||
        excluded(meta.payload)
      )
        return null;

      // Include one byte before the window to recognize an exact line boundary.
      const window = await tailWindow(file, size, head);
      if (!window) return null;
      const { tail, start } = window;
      const after = await lstat(path);
      if (
        after.dev !== dev ||
        after.ino !== ino ||
        after.size !== size ||
        after.ctimeMs !== stat.ctimeMs ||
        (await realpath(path)) !== path
      )
        return null;
      return parseTail(tail, start, `${dev}:${ino}`, { id, cwd });
    } finally {
      await file.close();
    }
  } catch {
    return null;
  }
}
