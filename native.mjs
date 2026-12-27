import { realpathSync, lstatSync, statSync, readdirSync, existsSync, mkdirSync, rmdirSync } from 'node:fs';
import { basename, join, resolve, parse, isAbsolute, sep, relative } from 'node:path';
// Bun realpathSync opens directories on macOS and may block the event loop.
// Only accept absolute, normalized directory chains without symlinks.
function plainDirectory(path) {
  if (typeof path !== 'string' || !isAbsolute(path) || resolve(path) !== path || path.includes('\0'))
    return false;
  let current = parse(path).root;
  for (const name of path.slice(current.length).split(sep)) {
    current = join(current, name);
    if (!lstatSync(current).isDirectory()) return false;
  }
  return true;
}
import { readFileSync, writeFileSync, renameSync, unlinkSync } from 'node:fs';
import { createHash, randomUUID } from 'node:crypto';
import { policy, rootMode, answer } from './policy.mjs';
import { readNativeSettings } from './native-settings.mjs';
import { displayAttachmentPreview } from './public/attachments.js';
const nativePermissions = {
  'workspace-write': { id: ':workspace', type: 'workspaceWrite' },
  'read-only': { id: ':read-only', type: 'readOnly' },
  'full-access': { id: ':danger-full-access', type: 'dangerFullAccess' },
};
export function bridge(request, send, broadcast, home, base, options = {}) {
  const readSettings = options.readSettings ?? readNativeSettings;
  const joining = new Set(),
    conflicts = new Map(),
    queued = new Map();
  const quickMs = options.releaseMs ?? 350;
  const detach = new Map();
  let generation = 0;
  const owned = new Map(),
    approvals = new Map(),
    active = new Set(),
    timers = new Map();
  let roots = new Set(),
    expires = 0,
    projectInfo = new Map(),
    choices = [],
    revision = 0;
  // Metadata is a display hint, not authority to grant unrestricted access.
  const store = join(home, '.codex-webui-reviewers');
  const reviewLocks = new Set(),
    compactions = new Map(),
    compactOnly = new Set();
  function busy(id) {
    return (
      active.has(id) || reviewLocks.has(id) || [...approvals.values()].some((x) => x.params.threadId === id)
    );
  }
  async function compactThread(p) {
    const id = p?.threadId;
    if (!validId(id) || Object.keys(p).length !== 1) throw Error('请选择有效会话');
    if (busy(id) || compactions.has(id)) throw Error('本轮尚未结束，请稍后再压缩');
    const job = { turnId: null };
    compactions.set(id, job);
    clearTimeout(timers.get(id));
    function check(thread) {
      if (
        !thread ||
        thread.id !== id ||
        thread.parentThreadId ||
        thread.archivedAt ||
        thread.archived ||
        thread.path?.includes('/archived_sessions/')
      )
        throw Error('此会话不可压缩');
      if (compactions.get(id) !== job || busy(id) || thread.status?.type === 'active')
        throw Error('本轮尚未结束，请稍后再压缩');
    }
    try {
      const { thread } = await request('thread/read', { threadId: id, includeTurns: false });
      check(thread);
      if (!owned.has(id) && !compactOnly.has(id)) {
        // Rejoin by original ID only; never override the saved model, workspace or access.
        await checkQueue(id);
        check(thread);
        const resumed = await request('thread/resume', { threadId: id, excludeTurns: true });
        if (resumed.thread?.id === id) compactOnly.add(id);
        check(resumed.thread);
      }
      await request('thread/compact/start', { threadId: id });
      // The RPC result is an acknowledgement, not a completed summary.
      if (compactions.get(id) === job && !job.turnId) {
        job.timer = setTimeout(() => {
          if (compactions.get(id) === job && !job.turnId) {
            compactions.delete(id);
            release(id);
          }
        }, 30000);
        job.timer.unref?.();
      }
      return {};
    } catch (e) {
      if (compactions.get(id) === job && !job.turnId) {
        compactions.delete(id);
        release(id);
      }
      throw e;
    }
  }
  const validId = (id) => typeof id === 'string' && /^[A-Za-z0-9_-]{1,100}$/.test(id);
  function savedChoice(id, cwd) {
    if (!validId(id)) return 'user';
    try {
      if (realpathSync(store) !== store) return 'user';
      const file = join(store, id + '.json');
      if (realpathSync(file) !== file) return 'user';
      const row = JSON.parse(readFileSync(file, 'utf8'));
      if (row.threadId === id && row.reviewer === 'auto_review') return 'auto_review';
      if (
        row.threadId === id &&
        row.access === 'full-access' &&
        row.confirmed === true &&
        cwd &&
        row.cwd === cwd &&
        (statSync(store).mode & 0o077) === 0 &&
        (statSync(file).mode & 0o077) === 0 &&
        plainDirectory(cwd)
      ) {
        const stat = statSync(cwd);
        if (stat.ino === row.ino && stat.dev === row.dev) return 'full-access';
      }
    } catch {
      /* Missing or invalid choices default to manual. */
    }
    return 'user';
  }
  function pendingChoice(id, cwd, hint) {
    try {
      const file = join(store, id + '.json');
      if (!validId(id) || realpathSync(store) !== store || realpathSync(file) !== file) return null;
      const row = JSON.parse(readFileSync(file, 'utf8'));
      if (row.threadId !== id || !row.pending || row.revision !== (hint?.revision ?? null) || row.cwd !== cwd)
        return null;
      if (row.reviewer === 'user') return 'default';
      const saved = savedChoice(id, cwd);
      return saved === 'full-access' ? saved : saved === 'auto_review' ? 'guardian-approvals' : null;
    } catch {
      return null;
    }
  }
  async function preference(thread) {
    const { id, cwd } = thread;
    const hint = await readSettings(home, thread);
    const pending = pendingChoice(id, cwd, hint);
    const saved = savedChoice(id, cwd);
    const fallback =
      saved === 'auto_review' ? 'guardian-approvals' : saved === 'full-access' ? saved : 'default';
    const access = pending ?? hint?.access ?? fallback;
    return { hint, access, confirmed: saved === 'full-access', inherit: hint?.access === access };
  }
  async function checkQueue(id) {
    const q = await request('thread/queue/list', { threadId: id, limit: 1 });
    if (!Array.isArray(q?.data) || q.data.length || q.nextCursor)
      throw Error('此会话有待处理队列，请先在 Codex 核对');
  }
  async function rememberNext(thread, choice) {
    const hint = await readSettings(home, thread);
    rememberReviewer(thread.id, choice, thread.cwd, hint?.revision ?? null);
  }
  function rememberReviewer(id, reviewer, cwd, pendingRevision) {
    if (!validId(id) || !['auto_review', 'user', 'full-access'].includes(reviewer))
      throw Error('无效的审批选项');
    if (reviewer === 'user' && pendingRevision === undefined && !existsSync(store)) return;
    mkdirSync(store, { recursive: true, mode: 0o700 });
    if (realpathSync(store) !== store || (statSync(store).mode & 0o077) !== 0)
      throw Error('审批偏好存储不可用');
    const file = join(store, id + '.json');
    if (reviewer === 'user' && pendingRevision === undefined) {
      try {
        unlinkSync(file);
      } catch (e) {
        if (e.code !== 'ENOENT') throw e;
      }
    } else {
      const tmp = join(store, randomUUID() + '.tmp');
      let row = { threadId: id, reviewer };
      if (reviewer === 'full-access') {
        if (!plainDirectory(cwd)) throw Error('原目录不可用');
        const { dev, ino } = statSync(cwd);
        row = { threadId: id, access: reviewer, confirmed: true, cwd, dev, ino };
      }
      if (pendingRevision !== undefined)
        Object.assign(row, { cwd, pending: true, revision: pendingRevision });
      writeFileSync(tmp, JSON.stringify(row), { flag: 'wx', mode: 0o600 });
      try {
        renameSync(tmp, file);
      } catch (e) {
        try {
          unlinkSync(tmp);
        } catch {}
        throw e;
      }
    }
  }
  async function confirmFullAccess(p) {
    const id = p?.threadId;
    if (!validId(id) || p.confirmed !== true || Object.keys(p).length !== 2)
      throw Error('需要确认本会话的完全访问权限');
    if (reviewLocks.has(id) || compactions.has(id)) throw Error('会话状态正在变化，请重试');
    reviewLocks.add(id);
    try {
      const { thread } = await request('thread/read', { threadId: id, includeTurns: false });
      if (
        thread.id !== id ||
        thread.parentThreadId ||
        thread.archived ||
        thread.archivedAt ||
        thread.path?.includes('/archived_sessions/') ||
        (owned.has(id) && owned.get(id).cwd !== thread.cwd)
      )
        throw Error('会话状态已变化，请重新打开');
      await rememberNext(thread, 'full-access');
      const data = {
        threadId: id,
        mode: 'full-access',
        status: active.has(id) || thread.status?.type === 'active' ? 'deferred' : 'saved',
      };
      broadcast({ type: 'host/access/changed', ...data });
      return data;
    } finally {
      reviewLocks.delete(id);
    }
  }
  function publishReviewer(threadId, reviewer, turnId, status) {
    const data = { threadId, reviewer, turnId, status };
    broadcast({ type: 'host/reviewer/changed', ...data });
    return data;
  }
  async function selectReviewer(p) {
    const { threadId: id, turnId, reviewer } = p;
    if (
      !validId(id) ||
      (turnId !== null && !validId(turnId)) ||
      !['user', 'auto_review'].includes(reviewer) ||
      Object.keys(p).some((k) => !['threadId', 'turnId', 'reviewer'].includes(k))
    )
      throw Error('无效的审批选项');
    if (compactions.has(id)) throw Error('压缩期间不能切换审核方式');
    if (reviewLocks.has(id)) throw Error('正在切换审批方式');
    reviewLocks.add(id);
    try {
      const session = owned.get(id);
      if (turnId === null) {
        if (active.has(id)) throw Error('任务状态已变化，请重试');
        const { thread } = await request('thread/read', { threadId: id, includeTurns: false });
        if (
          thread.id !== id ||
          thread.parentThreadId ||
          thread.archivedAt ||
          thread.path?.includes('/archived_sessions/') ||
          active.has(id) ||
          thread.status?.type === 'active'
        )
          throw Error('会话状态已变化，请重新打开');
        await rememberNext(thread, reviewer);
        return publishReviewer(id, reviewer, null, 'saved');
      }
      const stillCurrent = () => owned.get(id) === session && session?.turnId === turnId && active.has(id);
      if (!stillCurrent()) throw Error('当前轮已结束或不属于此服务');
      // Reviewer changes cannot remove an existing unrestricted sandbox.
      if (session.mode === 'full-access') {
        const { thread } = await request('thread/read', { threadId: id, includeTurns: false });
        if (thread.id !== id || !stillCurrent()) throw Error('当前轮已变化');
        await rememberNext(thread, reviewer);
        return publishReviewer(id, reviewer, turnId, 'deferred');
      }
      const r = await request('turn/settings/update', { threadId: id, turnId, approvalsReviewer: reviewer });
      if (r?.status !== 'applied' || !stillCurrent()) throw Error('当前轮未确认切换');
      session.liveReviewer = reviewer;
      try {
        rememberReviewer(id, reviewer);
      } catch {
        return publishReviewer(id, reviewer, turnId, 'appliedUnsaved');
      }
      return publishReviewer(id, reviewer, turnId, 'applied');
    } finally {
      reviewLocks.delete(id);
    }
  }
  async function projects() {
    if (Date.now() < expires) return roots;
    const info = new Map(),
      byId = new Map(),
      version = revision;
    const next = new Set();
    function add(p) {
      try {
        const sub = relative(home, p);
        if (sub && !isAbsolute(sub) && !sub.startsWith('.') && p !== base && plainDirectory(p)) next.add(p);
      } catch {
        /* A stale project must not hide the others. */
      }
    }
    for (const d of readdirSync(base, { withFileTypes: true }))
      if (d.isDirectory() && !d.name.startsWith('.') && existsSync(join(base, d.name, '.git')))
        add(join(base, d.name));
    let cursor;
    do {
      const r = await request('project/list', { cursor, limit: 100 });
      for (const p of r.data)
        for (const x of p.roots) {
          add(x.path);
          if (!next.has(x.path) || !p.id) continue;
          const label = String(p.name || '').trim();
          const name = label && !/[\\/]/.test(label) ? label : basename(x.path);
          if (!byId.has(p.id)) byId.set(p.id, { id: p.id, name, path: x.path, roots: [] });
          const entry = byId.get(p.id);
          if (!entry.roots.includes(x.path)) entry.roots.push(x.path);
          info.set(x.path, info.has(x.path) ? null : { id: p.id, name });
        }
      cursor = r.nextCursor;
    } while (cursor);
    if (revision !== version) return projects();
    roots = next;
    projectInfo = info;
    choices = [...byId.values()];
    expires = Date.now() + 30000;
    return roots;
  }
  async function createProject(p) {
    const name = typeof p?.name === 'string' ? p.name.trim().normalize('NFC') : '';
    if (
      !name ||
      name.startsWith('.') ||
      name.length > 80 ||
      Buffer.byteLength(name) > 220 ||
      /[\x00-\x1f\x7f/\\:]/.test(name)
    )
      throw Error('请输入有效的项目名称');
    if (!plainDirectory(base) || base === home || base === parse(base).root) throw Error('项目目录不可用');
    const path = join(base, name);
    if (typeof p.key !== 'string' || !/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(p.key))
      throw Error('创建请求无效');
    await projects();
    const same = (s) => s.normalize('NFC').toLowerCase() === name.toLowerCase();
    if (choices.some((x) => same(x.name)) || [...roots].some((x) => same(basename(x))))
      throw Error('同名项目已存在');
    try {
      mkdirSync(path, { mode: 0o700 });
    } catch (error) {
      throw Error(error.code === 'EEXIST' ? '同名目录已存在，请换个名称' : '无法创建项目目录');
    }
    const created = statSync(path);
    try {
      const { project } = await request('project/create', { name, roots: [{ path }], idempotencyKey: p.key });
      if (!project?.id || !project.roots?.some((r) => r.path === path)) throw Error('Unexpected project');
      revision++;
      expires = 0;
      return { name: project.name, path, id: project.id };
    } catch {
      revision++;
      expires = 0;
      // A lost acknowledgement must not remove a registered or populated workspace.
      try {
        const registered = await projects();
        const current = statSync(path);
        if (registered.has(path) && projectInfo.get(path)?.name === name)
          return { name, path, id: projectInfo.get(path).id };
        if (
          !registered.has(path) &&
          current.ino === created.ino &&
          current.dev === created.dev &&
          realpathSync(path) === path
        )
          rmdirSync(path);
      } catch {}
      throw Error('创建项目失败，请重新打开项目列表确认');
    }
  }
  // The start/resume response still needs to reach the client before turn/start.
  // Release quickly only after the turn has actually reached a terminal event.
  function release(id, delay = 30000) {
    clearTimeout(timers.get(id));
    timers.delete(id);
    if ((!owned.has(id) && !compactOnly.has(id)) || active.has(id) || compactions.has(id)) return;
    const epoch = generation;
    const timer = setTimeout(async () => {
      const current = () =>
        epoch === generation && timers.get(id) === timer && !active.has(id) && !compactions.has(id);
      const blocked = () => busy(id) || joining.has(id) || detach.has(id);
      const retry = () => {
        if (current()) release(id, options.releaseMs ?? 2500);
      };
      if (!current()) return;
      if (blocked()) return retry();
      try {
        const { thread } = await request('thread/read', { threadId: id, includeTurns: false });
        if (!current()) return;
        if (thread?.id !== id || !['idle', 'notLoaded'].includes(thread.status?.type)) return retry();
        await checkQueue(id);
        let cursor;
        const seen = new Set();
        do {
          if (!current()) return;
          const page = await request('thread/list', {
            parentThreadId: id,
            sourceKinds: ['subAgentThreadSpawn', 'subAgent'],
            limit: 50,
            archived: false,
            modelProviders: [],
            useStateDbOnly: true,
            cursor,
          });
          if (
            !Array.isArray(page?.data) ||
            page.data.some((t) => t.parentThreadId === id && (t.status?.type === 'active' || busy(t.id)))
          )
            return retry();
          cursor = page.nextCursor;
          if (cursor && seen.has(cursor)) return retry();
          seen.add(cursor);
        } while (cursor);
        if (!current()) return;
        if (blocked()) return retry();
        const pending = request('thread/unsubscribe', { threadId: id });
        detach.set(id, pending);
        try {
          const result = await pending;
          if (!current()) return;
          if (!['unsubscribed', 'notSubscribed', 'notLoaded'].includes(result?.status)) return retry();
          timers.delete(id);
          owned.delete(id);
          compactOnly.delete(id);
        } finally {
          if (detach.get(id) === pending) detach.delete(id);
        }
      } catch {
        retry();
      }
    }, delay);
    timer.unref?.();
    timers.set(id, timer);
  }
  function queueNotSubmitted(message) {
    return Object.assign(Error(message), { code: 'queue_not_submitted' });
  }
  // Queue admission is NOT steer or delivery. Never start/drain a different
  // owner's queue. Reconcile by client id; a timeout must not cause replay.
  async function queueNext(p) {
    const { threadId: id, text, clientUserMessageId, accessMode, confirmed } = p ?? {};
    if (
      !validId(id) ||
      confirmed !== true ||
      typeof text !== 'string' ||
      !text.trim() ||
      text.length > 24000 ||
      /^[!/]/.test(text.trimStart()) ||
      typeof clientUserMessageId !== 'string' ||
      !/^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/i.test(clientUserMessageId) ||
      Object.keys(p).some(
        (k) => !['threadId', 'confirmed', 'text', 'clientUserMessageId', 'accessMode'].includes(k),
      )
    )
      throw queueNotSubmitted('请确认只将文字加入此会话的下一轮');
    const digest = createHash('sha256')
      .update(JSON.stringify([id, accessMode, text]))
      .digest('hex');
    const previous = queued.get(clientUserMessageId);
    if (previous) {
      if (previous.digest === digest && previous.ack) return previous.ack;
      throw Error('请核对原队列，勿重复提交');
    }
    if ([...queued.values()].some((v) => v.digest === digest && !v.ack))
      throw Error('排队结果未知，请先核对原队列');
    // Only read-only preflight failures prove that this message wasn't submitted.
    const epoch = generation;
    try {
      await checkQueueTarget(id, accessMode, clientUserMessageId, text);
    } catch (error) {
      throw queueNotSubmitted(error?.message || '未加入队列');
    }
    if (epoch !== generation || owned.has(id) || compactOnly.has(id) || busy(id) || compactions.has(id))
      throw queueNotSubmitted('会话已变化，未加入队列');
    if (queued.has(clientUserMessageId) || [...queued.values()].some((v) => v.digest === digest && !v.ack))
      throw Error('请先核对原队列');
    if (queued.size >= 512) {
      const expired = [...queued].find(([, v]) => v.ack);
      if (!expired) throw queueNotSubmitted('请先核对原队列');
      queued.delete(expired[0]);
    }
    const attempt = { digest };
    queued.set(clientUserMessageId, attempt);
    let receipt;
    try {
      receipt = await request('thread/queue/add', {
        threadId: id,
        clientUserMessageId,
        input: [{ type: 'text', text }],
      });
    } catch {
      throw Error('排队结果未知');
    }
    const q = receipt?.queuedSubmission;
    if (typeof q?.id !== 'string' || !q.id.trim() || q.clientUserMessageId !== clientUserMessageId)
      throw Error('排队结果未知');
    return (attempt.ack = { threadId: id, clientUserMessageId, status: 'queued', queuedSubmissionId: q.id });
  }
  async function checkQueueTarget(id, accessMode, clientUserMessageId, text) {
    const { thread } = await request('thread/read', { threadId: id, includeTurns: false });
    if (
      thread?.id !== id ||
      thread.parentThreadId ||
      thread.archived ||
      thread.archivedAt ||
      thread.path?.includes('/archived_sessions/') ||
      !plainDirectory(thread.cwd)
    )
      throw Error('会话不可用');
    const { hint, access, confirmed: full } = await preference(thread);
    const external = hint?.active || conflicts.get(id) > Date.now();
    if (
      !external ||
      !hint ||
      access !== accessMode ||
      hint.access !== accessMode ||
      (access === 'full-access' && !full)
    )
      throw Error('请先在 Codex 确认此会话和权限');
    if (hint.mode === 'workspace-write' && rootMode(thread.cwd, home, await projects()) !== 'workspace-write')
      throw Error('项目已变化');
    const list = await request('thread/queue/list', { threadId: id, limit: 100 });
    if (
      !Array.isArray(list?.data) ||
      list.nextCursor ||
      list.data.some(
        (q) =>
          q.clientUserMessageId === clientUserMessageId ||
          q.input?.some((i) => i.type === 'text' && i.text === text),
      )
    )
      throw Error('请先核对已有队列');
    const last = await preference(thread);
    if (
      last.hint?.revision !== hint.revision ||
      last.access !== accessMode ||
      last.confirmed !== full ||
      (!last.hint?.active && !(conflicts.get(id) > Date.now()))
    )
      throw Error('会话已变化，未加入队列');
  }
  function note(m) {
    if (m.method === 'project/changed') {
      revision++;
      expires = 0;
    }
    const id = m.params?.threadId;
    if (m.method === 'turn/started') {
      active.add(id);
      const session = owned.get(id);
      const job = compactions.get(id);
      if (job) {
        clearTimeout(job.timer);
        job.turnId = m.params.turn?.id;
      }
      if (session && session.turnId !== m.params.turn?.id) {
        session.turnId = m.params.turn?.id;
        session.liveReviewer = session.reviewer;
      }
    }
    if (m.method === 'turn/completed' || m.method === 'thread/closed') {
      const session = owned.get(id);
      if (
        m.method === 'turn/completed' &&
        session?.turnId &&
        m.params.turn?.id &&
        session.turnId !== m.params.turn.id
      )
        return;
      const job = compactions.get(id);
      if (m.method === 'turn/completed' && job?.turnId && job.turnId !== m.params.turn?.id) return;
      if (job) {
        clearTimeout(job.timer);
        compactions.delete(id);
      }
      if (m.method === 'thread/closed') compactOnly.delete(id);
      if (session) session.turnId = null;
      active.delete(id);
      if (m.method === 'thread/closed') owned.delete(id);
      release(id, quickMs);
      for (const [k, r] of approvals) if (r.params.threadId === id) approvals.delete(k);
    }
    if (m.method === 'serverRequest/resolved') approvals.delete(m.params.requestId);
  }
  function ask(m) {
    if (
      !owned.has(m.params?.threadId) ||
      ![
        'item/commandExecution/requestApproval',
        'item/fileChange/requestApproval',
        'item/permissions/requestApproval',
      ].includes(m.method) ||
      !Number.isSafeInteger(m.id)
    )
      return send({ id: m.id, error: { code: -32601, message: 'Unsupported request' } });
    approvals.set(m.id, m);
    broadcast({ type: 'codex/request', payload: m });
  }
  const respond = (key, result) => send(answer(approvals, key, result));
  function reject(key) {
    if (!approvals.delete(key)) throw Error('Invalid or expired approval');
    send({ id: key, error: { code: -32603, message: 'Client could not handle approval' } });
  }
  async function dispatch(method, p) {
    const id = p?.threadId;
    const queue = method === 'host/queue/add';
    if (!queue && (!validId(id) || !['thread/resume', 'thread/compact/start'].includes(method)))
      return perform(method, p);
    if (!validId(id) || joining.has(id) || reviewLocks.has(id)) {
      if (queue) throw queueNotSubmitted('会话不可用或正在切换，请稍后重试');
      throw Error('会话正在切换，请稍后重试');
    }
    const epoch = generation;
    joining.add(id);
    try {
      try {
        if (detach.has(id)) await detach.get(id);
        if (generation !== epoch) throw Error('服务已切换，请刷新');
      } catch (error) {
        if (queue) throw queueNotSubmitted('会话已变化，未加入队列');
        throw error;
      }
      if (queue) return await queueNext(p);
      return await perform(method, p);
    } catch (e) {
      if (
        epoch === generation &&
        method === 'thread/resume' &&
        /already has an active writer|thread-store conflict/i.test(e.message)
      ) {
        for (const [key, until] of conflicts) if (until <= Date.now()) conflicts.delete(key);
        conflicts.set(id, Date.now() + 60000);
      }
      throw e;
    } finally {
      if (epoch === generation) joining.delete(id);
    }
  }
  async function perform(method, p) {
    if (method === 'host/agents') {
      const { parentThreadId, cursor } = p || {};
      if (
        !validId(parentThreadId) ||
        (cursor != null && (typeof cursor !== 'string' || cursor.length > 8192))
      )
        throw Error('Invalid parent or cursor');
      const page = await request('thread/list', {
        parentThreadId,
        cursor: cursor || undefined,
        limit: 50,
        archived: false,
        modelProviders: [],
        useStateDbOnly: true,
        sortKey: 'recency_at',
        sourceKinds: ['subAgentThreadSpawn', 'subAgent'],
      });
      const data = page.data
        .filter((t) => t.parentThreadId === parentThreadId && t.id !== parentThreadId)
        .map((t) => ({
          id: t.id,
          parentThreadId,
          agentNickname: t.agentNickname,
          agentRole: t.agentRole,
          agentPath: t.source?.subAgent?.thread_spawn?.agent_path,
          status: t.status,
        }));
      return { data, nextCursor: page.nextCursor };
    }
    if (method === 'thread/delete') {
      if (!validId(p?.threadId) || busy(p.threadId)) throw Error('Invalid or busy thread');
      const { thread } = await request('thread/read', { threadId: p.threadId, includeTurns: false });
      if (thread?.id !== p.threadId || thread.parentThreadId || thread.status?.type === 'active')
        throw Error('Thread unavailable');
    }
    if (method === 'thread/readState/update') {
      const { threadId, operation, expectedRevision } = p || {};
      if (
        !validId(threadId) ||
        operation?.type !== 'read' ||
        typeof expectedRevision !== 'string' ||
        !expectedRevision.trim() ||
        expectedRevision.length > 512
      )
        throw Error('Invalid read receipt');
      return request(method, { threadId, operation: { type: 'read' }, expectedRevision });
    }
    if (method === 'thread/compact/start') return compactThread(p);
    if (
      joining.has(p?.threadId) &&
      ['host/access/confirm', 'host/reviewer/set', 'thread/delete'].includes(method)
    )
      throw Error('会话正在切换');
    if (method === 'host/access/confirm') return confirmFullAccess(p);
    if (method === 'host/reviewer/set') return selectReviewer(p);
    if (method === 'host/project/create') return createProject(p);
    if (method === 'host/projects') {
      const all = await projects();
      const data = [...all]
        .sort()
        .map((path) => ({ path, name: projectInfo.get(path)?.name || basename(path) }));
      return {
        data,
        choices: [
          ...choices,
          ...data.filter((row) => !projectInfo.has(row.path)).map((row) => ({ ...row, roots: [row.path] })),
        ],
      };
    }
    if (method === 'host/pending')
      return { data: [...approvals.values()].filter((r) => r.params.threadId === p.threadId) };
    let params = policy(method, p, base);
    const id = params.threadId;
    if (method === 'thread/turns/list' && p.itemsView === 'summary' && p.deferImages === true) {
      params.itemsView = 'summary';
      params.deferImages = true;
    }
    if (method === 'permissionProfile/list') {
      // Named profiles are not selectable unless the bridge can verify their effective policy.
      const result = await request(method, params);
      return { ...result, data: (result.data || []).map((profile) => ({ ...profile, allowed: false })) };
    }
    if (method === 'thread/start' || method === 'thread/resume') {
      let pref;
      const epoch = generation;
      if (id && compactions.has(id)) throw Error('正在压缩上下文');
      if (id && reviewLocks.has(id)) throw Error('正在切换审批方式');
      let cwd = p.cwd;
      const list = await projects();
      if (id) {
        const { thread } = await request('thread/read', { threadId: id, includeTurns: false });
        cwd = thread.cwd;
        if (thread.parentThreadId) throw Error('Child threads are read-only');
        if (
          thread.id !== id ||
          thread.archived ||
          thread.archivedAt ||
          thread.path?.includes('/archived_sessions/')
        )
          throw Error('归档对话仅供查看');
        pref = await preference(thread);
        if (pref.access !== (p.accessMode ?? 'default')) throw Error('Codex 权限已变化，请刷新确认后发送');
        await checkQueue(id);
        if (epoch !== generation || reviewLocks.has(id)) throw Error('会话状态已变化');
      } else if (!list.has(cwd) && cwd !== home && cwd !== base) throw Error('请从项目列表选择工作目录');
      if (!plainDirectory(cwd)) throw Error('原目录不可用');
      if (
        id &&
        (compactions.has(id) ||
          active.has(id) ||
          [...approvals.values()].some((x) => x.params.threadId === id))
      )
        throw Error('当前任务尚未结束，不能切换权限');
      const allowed =
        p.accessMode === 'full-access'
          ? 'full-access'
          : cwd === base && cwd !== home && cwd !== parse(cwd).root
            ? 'workspace-write'
            : rootMode(cwd, home, list);
      const inherit = pref?.inherit === true;
      // Changing reviewer overrides the approval settings, not a read-only sandbox.
      const keepReadOnly = pref?.hint?.mode === 'read-only' && allowed !== 'full-access';
      const mode = inherit || keepReadOnly ? pref.hint.mode : allowed;
      if (mode === 'workspace-write' && allowed !== mode) throw Error('工作区权限与当前目录不一致');
      params = policy(method, p, cwd);
      delete params.sandbox;
      if (!id && p.selectedProjectId) {
        const choice = choices.find((x) => x.id === p.selectedProjectId && x.roots.includes(cwd));
        if (!choice) throw Error('项目已变化，请重新选择');
        params.projectId = choice.id;
      } else if (!id && projectInfo.get(cwd)?.id) params.projectId = projectInfo.get(cwd).id;
      const full = mode === 'full-access';
      if (full && (id ? savedChoice(id, cwd) !== 'full-access' : p.confirmedFullAccess !== true))
        throw Error('请重新确认此会话的完全访问权限');
      const reviewer = p.accessMode === 'guardian-approvals' ? 'auto_review' : 'user';

      params.approvalsReviewer = reviewer;
      params.permissions = nativePermissions[mode].id;
      params.approvalPolicy = full ? 'never' : 'on-request';
      const resume = inherit ? { threadId: id, excludeTurns: true } : params;
      let r = await request(method, resume);
      const k = r.thread.id;
      // A warm resume after compact may ignore overrides. Reconcile only on the
      // same idle thread and workspace, then verify the effective profile again.
      const same = () =>
        r.thread?.id === k && (!id || k === id) && r.cwd === cwd && (!r.thread.cwd || r.thread.cwd === cwd);
      const idle = () =>
        epoch === generation && !busy(k) && !compactions.has(k) && r.thread.status?.type !== 'active';
      const matches = () =>
        r.approvalPolicy === params.approvalPolicy &&
        r.approvalsReviewer === reviewer &&
        r.activePermissionProfile?.id === params.permissions &&
        r.sandbox?.type === nativePermissions[mode].type &&
        (full || r.sandbox?.networkAccess !== true);
      const authorized = () => !full || !id || savedChoice(id, cwd) === 'full-access';
      try {
        if (id && !inherit && same() && idle() && authorized() && !matches()) {
          await request('thread/settings/update', {
            threadId: id,
            permissions: params.permissions,
            approvalPolicy: params.approvalPolicy,
            approvalsReviewer: reviewer,
          });
          if (!idle() || !authorized()) throw Error('会话状态已变化，未发送');
          r = await request(method, params);
        }
        if (!same() || !idle() || !authorized() || !matches()) throw Error('会话权限与工作区不一致，未发送');
      } catch (error) {
        if (
          k &&
          (!id || id === k) &&
          !active.has(k) &&
          !compactions.has(k) &&
          r.thread?.status?.type !== 'active'
        ) {
          owned.delete(k);
          compactOnly.delete(k);
          await request('thread/unsubscribe', { threadId: k }).catch(() => {});
        }
        throw error;
      }
      conflicts.delete(k);
      compactOnly.delete(k);
      owned.set(k, { cwd, mode, reviewer, liveReviewer: reviewer, turnId: null, inherit });
      release(k);
      if (!id && full) rememberReviewer(k, 'full-access', cwd);
      else if (!id && reviewer === 'auto_review') rememberReviewer(k, reviewer);
      return { thread: r.thread, model: r.model, reasoningEffort: r.reasoningEffort, mode, reviewer };
    }
    if (method.startsWith('turn/') && compactions.has(id)) {
      const job = compactions.get(id);
      if (method === 'turn/interrupt' && job.turnId && job.turnId === params.turnId)
        return request(method, params);
      throw Error('正在压缩上下文，请稍后再发送');
    }
    if (method.startsWith('turn/')) {
      const session = owned.get(id);
      if (!session || joining.has(id) || detach.has(id)) throw Error('请重新打开对话再发送');
      const { cwd, mode } = session;
      if (!plainDirectory(cwd)) throw Error('工作目录已变化');
      params = policy(method, p, cwd);
      if (method === 'turn/start') {
        const full = mode === 'full-access';
        if ((p.accessMode === 'full-access') !== full || (full && savedChoice(id, cwd) !== 'full-access'))
          throw Error('权限已变化，请重新发送');
        if (active.has(id) || reviewLocks.has(id)) throw Error('任务状态已变化，请重试');
        const reviewer = p.accessMode === 'guardian-approvals' ? 'auto_review' : 'user';
        if (session.reviewer !== reviewer) throw Error('审批偏好已变化，请重新选择');
        params.approvalsReviewer = reviewer;
        delete params.sandboxPolicy;
        params.permissions = nativePermissions[mode].id;
        params.approvalPolicy = full ? 'never' : 'on-request';
        if (session.inherit) {
          delete params.approvalsReviewer;
          delete params.approvalPolicy;
          delete params.permissions;
        }
        clearTimeout(timers.get(id));
        active.add(id);
        try {
          const result = await request(method, params);
          if (active.has(id) && !session.turnId) session.turnId = result.turn?.id;
          return result;
        } catch (e) {
          active.delete(id);
          release(id);
          throw e;
        }
      }
    }
    const r = await request(method, params);
    if (method === 'thread/read' && r.thread?.id === id) {
      const { access, confirmed, hint } = await preference(r.thread);
      r.thread.webReviewer = access === 'guardian-approvals' ? 'auto_review' : 'user';
      r.thread.webAccessMode = access;
      r.thread.webFullConfirmationRequired = access === 'full-access' && !confirmed;
      r.thread.desktopQueueAvailable = Boolean(
        hint && !r.thread.parentThreadId && !r.thread.archived && !r.thread.archivedAt,
      );
      r.thread.webExternalActive = Boolean(hint?.active && !owned.has(id) && !compactOnly.has(id));
      const live = owned.get(id);
      if (live?.turnId && active.has(id))
        r.thread.webLiveReview = {
          turnId: live.turnId,
          reviewer: live.liveReviewer,
          full: live.mode === 'full-access',
        };
    }
    if (method === 'thread/list')
      r.data = r.data.map(
        ({
          id,
          name,
          preview,
          cwd,
          projectId,
          projectless,
          workspaceKind,
          source,
          recencyAt,
          updatedAt,
          createdAt,
          status,
          model,
        }) => ({
          id,
          name,
          preview: preview == null ? undefined : displayAttachmentPreview(preview).slice(0, 180),
          cwd,
          projectId,
          projectless,
          workspaceKind,
          source,
          recencyAt,
          updatedAt,
          createdAt,
          status,
          model,
          archived: params.archived,
        }),
      );
    return r;
  }
  return {
    dispatch,
    respond,
    reject,
    note,
    ask,
    reset() {
      generation++;
      joining.clear();
      detach.clear();
      conflicts.clear();
      for (const v of timers.values()) clearTimeout(v);
      timers.clear();
      for (const job of compactions.values()) clearTimeout(job.timer);
      compactions.clear();
      compactOnly.clear();
      owned.clear();
      active.clear();
      approvals.clear();
      expires = 0;
    },
  };
}
