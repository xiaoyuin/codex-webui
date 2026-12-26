import { isDeepStrictEqual } from 'node:util';
import { relative, isAbsolute } from 'node:path';
import { buildApprovalModel } from './public/codex-surfaces.js';
import { uploadedImageSize } from './uploaded-images.mjs';
const id = (value) => {
  if (typeof value !== 'string' || !/^[a-zA-Z0-9_-]{1,100}$/.test(value)) throw Error('Invalid identifier');
  return value;
};
const model = (value) => {
  if (!value) return undefined;
  if (typeof value !== 'string' || !/^[a-z0-9][a-z0-9._-]{0,99}$/i.test(value)) throw Error('Unknown model');
  return value;
};
function turnInput(items) {
  if (!Array.isArray(items) || !items.length) throw Error('Expected text or uploaded images');
  let hasText = false;
  let imageCount = 0;
  let imageBytes = 0;
  const input = [];
  for (const part of items) {
    if (part?.type === 'text') {
      if (hasText || typeof part.text !== 'string' || part.text.length > 24000)
        throw Error('Expected a single text input (maximum 24000 characters)');
      hasText = true;
      input.push({ type: 'text', text: part.text });
    } else if (part?.type === 'localImage') {
      if (Object.keys(part).some((key) => key !== 'type' && key !== 'path'))
        throw Error('Unsupported image field');
      if (++imageCount > 8) throw Error('Expected at most 8 uploaded images');
      const { path } = part;
      imageBytes += uploadedImageSize(path);
      if (imageBytes > 25 * 1024 * 1024) throw Error('Uploaded images exceed 25 MiB');
      input.push({ type: 'localImage', path });
    } else throw Error('Unsupported turn input');
  }
  return input;
}
export function rootMode(path, home, roots) {
  const sub = relative(home, path);
  return sub && !sub.startsWith('.') && !isAbsolute(sub) && roots.has(path) ? 'workspace-write' : 'read-only';
}
export function answer(pending, key, body) {
  const r = pending.get(key);
  if (!r) throw Error('Invalid or expired approval');
  const model = buildApprovalModel(r);
  const offered = [model.primary, model.scoped, model.leading, model.cancel, model.deny].filter(Boolean);
  const choice = offered.find((x) =>
    isDeepStrictEqual(body, model.kind === 'permission' ? x.decision : { decision: x.decision }),
  );
  const allowed = r.params?.availableDecisions;
  const available =
    !Array.isArray(allowed) ||
    allowed.some((value) => {
      if (typeof value === 'string') return value === body?.decision;
      return isDeepStrictEqual(value, body?.decision);
    });
  if (!choice || !available) throw Error('Decision was not offered');
  pending.delete(key);
  return { id: key, result: body };
}
export function policy(method, p, cwd) {
  const opts = {
    cwd,
    approvalPolicy: 'on-request',
    approvalsReviewer: 'user',
    sandbox: 'workspace-write',
    runtimeWorkspaceRoots: [cwd],
  };
  switch (method) {
    case 'model/list':
      return { limit: 200 };
    case 'permissionProfile/list':
      return { cwd, limit: 20 };
    case 'account/logout':
    case 'account/rateLimits/read':
      return {};
    case 'thread/delete':
      return { threadId: id(p.threadId) };
    case 'thread/list':
      return {
        limit: 50,
        sortKey: 'recency_at',
        sortDirection: 'desc',
        sourceKinds: ['cli', 'vscode', 'appServer'],
        modelProviders: [],
        useStateDbOnly: true,
        archived: p.archived === true,
        cursor: typeof p.cursor === 'string' ? p.cursor : undefined,
        searchTerm: typeof p.searchTerm === 'string' ? p.searchTerm.slice(0, 200) : undefined,
      };
    case 'thread/start':
      return { ...opts, model: model(p.model), sessionStartSource: 'startup' };
    case 'thread/resume':
      return { ...opts, threadId: id(p.threadId), excludeTurns: true };
    case 'thread/read':
      return { threadId: id(p.threadId), includeTurns: p.includeTurns === true };
    case 'thread/turns/list':
      return {
        threadId: id(p.threadId),
        cursor: typeof p.cursor === 'string' ? p.cursor : undefined,
        limit: Math.min(50, Math.max(1, Number(p.limit) || 5)),
        sortDirection: 'desc',
        itemsView: 'full',
      };
    case 'host/thread/live':
      return { threadId: id(p.threadId) };
    case 'turn/interrupt':
      return { threadId: id(p.threadId), turnId: id(p.turnId) };
    case 'turn/steer':
      return { threadId: id(p.threadId), expectedTurnId: id(p.expectedTurnId), input: turnInput(p.input) };
    case 'turn/start':
      return {
        threadId: id(p.threadId),
        cwd,
        input: turnInput(p.input),
        model: model(p.model),
        effort: p.effort ? id(p.effort) : undefined,
        approvalPolicy: 'on-request',
        approvalsReviewer: 'user',
        sandboxPolicy: {
          type: 'workspaceWrite',
          writableRoots: [cwd],
          networkAccess: false,
          excludeTmpdirEnvVar: true,
          excludeSlashTmp: true,
        },
      };
    default:
      throw Error('Unsupported browser method');
  }
}
