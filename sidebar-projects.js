import { execFile } from 'node:child_process';
import { readFile } from 'node:fs/promises';
import { basename, relative, resolve, sep } from 'node:path';
import { promisify } from 'node:util';

const run = promisify(execFile);

async function repository(cwd) {
  try {
    // Never open every registered directory in Bun. Let a bounded child do the lookup.
    const path = resolve(cwd);
    const git = async (...args) => (await run('git', ['-C', path, ...args],
      {timeout: 550, killSignal: 'SIGKILL', env: {...process.env, GIT_OPTIONAL_LOCKS: '0'}})).stdout.trim();
    const [root, common] = (await git('rev-parse', '--path-format=absolute', '--show-toplevel', '--git-common-dir')).split(/\r?\n/);
    if (!root || !common) return null;
    const origin = await git('config', '--get', 'remote.origin.url').catch(() => '');
    return {common, origin, folder: basename(root), subdir: relative(root, path)};
  } catch {
    return null;
  }
}

function matchProject(repo, candidates, hint) {
  if (!repo) return null;
  const shared = candidates.filter(({git}) => git?.common === repo.common);
  const regular = shared.filter(candidate => !candidate.managed);
  let matches = regular.length ? regular : shared;
  if (!matches.length && repo.origin) {
    matches = candidates.filter(({git, managed}) => !managed && git?.origin === repo.origin);
  }
  let best = null, score = Infinity;
  for (const {project, git, managed} of matches) {
    const sameFolder = repo.folder === git.folder;
    let rank = 5;
    if (git.subdir === repo.subdir) rank = sameFolder ? 0 : 1;
    else if (project.id === hint) rank = 2;
    else if (!git.subdir) rank = sameFolder ? 3 : 4;
    if (rank < score) {
      best = project;
      score = rank;
    } else if (managed && rank === score && project.id !== best?.id) {
      best = null;
    }
  }
  return best;
}

// Desktop membership is separate from the working directory on older threads.
// Keep only the resolved IDs here, never send the state file to a client.
async function readMembership(home, projects) {
  const result = new Map();
  try {
    const state = JSON.parse(await readFile(resolve(home, '.codex-global-state.json'), 'utf8'));
    const maps = Object.values(state['app-server-project-id-by-legacy-project-id-by-host'] || {});
    for (const [id, entry] of Object.entries(state['thread-project-assignments'] || {})) {
      const key = entry?.projectId;
      if (!key || entry.projectKind !== 'local') continue;
      const matches = new Set([key, ...maps.map(map => map?.[key])].filter(k => projects.has(k)));
      result.set(id, matches.size === 1 ? matches.values().next().value : null);
    }
    for (const id of state['projectless-thread-ids'] || []) result.set(id, null);
  } catch { /* Optional desktop metadata; CLI-only hosts have none. */ }
  return result;
}

// Git metadata is optional. A delayed worktree must never hold the entire sidebar.
function bounded(read, ms, fallback) {
  let timer;
  const deadline = new Promise(resolve => {timer = setTimeout(resolve, ms, fallback)});
  return Promise.race([Promise.resolve().then(read).catch(() => fallback), deadline])
    .finally(() => clearTimeout(timer));
}

export function createSidebarProjects(request, readRepo = repository) {
  let listing, expires = 0;
  const cache = new Map(), hints = new Map();

  async function listProjects() {
    const projects = [];
    let cursor;
    do {
      const page = await request('project/list', {limit: 100, cursor});
      projects.push(...page.data);
      cursor = page.nextCursor;
    } while (cursor);
    return projects;
  }

  async function group(threads, codexHome) {
    if (!threads.length) return threads;
    const now = Date.now();
    if (now >= expires) {
      expires = now + 30000;
      listing = listProjects().catch(() => []);
      for (const [path, entry] of cache) if (entry.expires <= now) cache.delete(path);
    }
    const projects = await bounded(() => listing, 1500, []);
    if (!projects.length) return threads;
    const byId = new Map(projects.map(project => [project.id, project]));
    const membership = await bounded(() => readMembership(codexHome, byId), 650, new Map());
    const byPath = new Map();
    for (const project of projects) {
      for (const {path} of project.roots) {
        const key = resolve(path);
        if (!byPath.has(key)) byPath.set(key, project);
        else if (byPath.get(key)?.id !== project.id) byPath.set(key, null);
      }
    }
    const worktrees = resolve(codexHome, 'worktrees') + sep;
    const pending = new Set();
    const rows = threads.map(thread => {
      const path = thread.cwd && resolve(thread.cwd);
      const projectless = thread.projectless || thread.workspaceKind === 'projectless';
      const known = projectless || membership.has(thread.id) || Boolean(thread.projectId);
      const project = projectless ? null : byId.get(thread.projectId) ||
        (known ? byId.get(membership.get(thread.id)) : byPath.get(path));
      const lookup = !known && !project && !byPath.has(path) && path?.startsWith(worktrees);
      if (lookup) pending.add(path);
      return {thread, path, project, lookup};
    });
    const candidates = [];
    if (pending.size) {
      const paths = [...pending];
      const deadline = Date.now() + 750;
      const metadata = new Map();
      async function worker() {
        while (paths.length && Date.now() < deadline) {
          const path = paths.shift();
          if (!cache.has(path) || cache.get(path).expires <= now) {
            cache.set(path, {expires: now + 60000, value: bounded(() => readRepo(path), 650, null)});
          }
          metadata.set(path, await bounded(() => cache.get(path).value, Math.max(1, deadline - Date.now()), null));
        }
      }
      await Promise.all(Array.from({length: 4}, worker));
      // A normal worktree's common git directory points straight to its project.
      // Only fall back to scanning other roots for an unresolved checkout.
      for (const row of rows) {
        if (!row.lookup) continue;
        const git = metadata.get(row.path);
        if (!git?.common || basename(git.common) !== '.git') continue;
        const direct = byPath.get(resolve(git.common, '..', git.subdir || ''));
        if (direct) {row.project = direct; row.lookup = false; hints.set(row.thread.id, direct.id)}
      }
      if (rows.some(row => row.lookup && metadata.get(row.path))) {
        paths.push(...byPath.keys());
        await Promise.all(Array.from({length: 4}, worker));
      }
      for (const [path, project] of byPath) {
        if (!project) continue;
        candidates.push({project, git: metadata.get(path), managed: path.startsWith(worktrees)});
      }
      for (const row of rows) {
        if (!row.lookup) continue;
        const hint = hints.get(row.thread.id);
        const git = metadata.get(row.path);
        row.project = (git && matchProject(git, candidates, hint)) || byId.get(hint);
        if (row.project) hints.set(row.thread.id, row.project.id);
      }
    }
    return rows.map(({thread, project}) => project
      ? {...thread, sidebarProject: {id: project.id, name: project.name}}
      : thread);
  }

  return {group, invalidate() { expires = 0; hints.clear(); cache.clear(); }};
}
