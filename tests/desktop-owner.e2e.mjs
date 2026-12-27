// bun tests/desktop-owner.e2e.mjs — in-memory browser fixture, no host or account.
import assert from 'node:assert/strict';
import { chromium } from 'playwright';

const build = await Bun.build({ entrypoints: ['public/app.js'], target: 'browser' });
if (!build.success) throw new AggregateError(build.logs);
const js = await build.outputs[0].text();
const config = encodeURIComponent(JSON.stringify({ home: '/fixture', defaultCwd: '/fixture/work', projectless: true }));
const html = (await Bun.file('public/index.html').text())
  .replace('__STARTUP__', `<meta name="webui-config" content="${config}">`)
  .replace('__ENTRY__', '/app.js').replace('__STYLES__', '');
const browser = await chromium.launch({ channel: 'chrome', headless: true });
try {
  const page = await browser.newPage({ viewport: { width: 1200, height: 800 } });
  page.setDefaultTimeout(3500);
  const errors = [], calls = [], threads = new Map();
  const replies = new Map();
  page.on('pageerror', error => errors.push(error.message));
  await page.addInitScript(() => {
    if (window !== window.top) return;
    window.WebSocket = class { constructor() { throw Error('Offline'); } };
    window.EventSource = class { close() {} };
    localStorage.setItem('codex-webui-locale', 'en');
  });
  await page.route('**/*', async route => {
    const url = new URL(route.request().url());
    if (url.origin !== 'https://webui.test') return route.abort();
    if (url.pathname === '/') return route.fulfill({ contentType: 'text/html', body: html });
    if (url.pathname === '/app.js') return route.fulfill({ contentType: 'text/javascript', body: js });
    if (url.pathname === '/style.css') return route.fulfill({ path: 'public/style.css' });
    if (url.pathname === '/api/files/upload') return route.fulfill({ json: { path: '/fixture/tmp/attachment-abc123/note.txt' } });
    if (url.pathname !== '/api/rpc') return route.fulfill({ json: {} });
    const { method, params } = route.request().postDataJSON();
    const { threadId, accessMode, reviewer } = params;
    const thread = threads.get(threadId);
    if (/^(turn\/|host\/(access|reviewer|queue)\/|thread\/resume)/.test(method)) calls.push({ method, params });
    if (replies.has(method)) return route.fulfill({ json: await replies.get(method)(params) });
    if (method === 'host/reviewer/set' || method === 'host/access/confirm') {
      thread.webAccessMode = method === 'host/access/confirm' ? 'full-access' : reviewer === 'auto_review' ? 'guardian-approvals' : 'default';
      thread.webFullConfirmationRequired = false;
    }
    const result = method === 'thread/read' ? { thread } :
      method === 'thread/turns/list' ? { data: thread.turns } :
      method === 'thread/resume' ? { thread: { id: threadId }, mode: accessMode === 'full-access' ? accessMode : 'workspace-write', reviewer: accessMode === 'guardian-approvals' ? 'auto_review' : 'user' } :
      method === 'host/access/confirm' ? { threadId, mode: 'full-access', status: 'saved' } :
      method === 'host/reviewer/set' ? { threadId, reviewer, status: 'saved' } : { data: [] };
    return route.fulfill({ json: { type: 'rpc/result', result } });
  });
  await page.goto('https://webui.test');
  await page.evaluate(() => { window.__codexWebuiDebug.state.connected = true; });
  const prompt = page.locator('#prompt'), send = page.locator('#sendButton');
  const mode = page.locator('#modeButton .control-label'), dialog = page.locator('#fullAccessDialog');
  const methods = () => calls.map(call => call.method);
  async function open(id, metadata) {
    if (metadata) threads.set(id, { id, name: id, cwd: '/fixture/work', projectless: true, turns: [], ...metadata });
    assert.ok(await page.evaluate(id => window.__codexWebuiDebug.openThread(id), id));
    await page.evaluate(() => document.querySelector('#toast').classList.remove('show'));
    calls.length = 0;
  }
  const nativeFull = { webAccessMode: 'full-access', webFullConfirmationRequired: true };
  await open('native', nativeFull);
  assert.equal(await mode.innerText(), 'Full access');
  await prompt.fill('Keep this draft');
  await send.click();
  assert.ok(await dialog.isVisible());
  await dialog.locator('[value=cancel]').click();
  await page.waitForFunction(() => !document.querySelector('#sendButton').disabled);
  assert.equal(await prompt.inputValue(), 'Keep this draft');
  assert.deepEqual(calls, []);
  replies.set('host/access/confirm', () => ({ type: 'rpc/result', result: { threadId: 'other', mode: 'full-access', status: 'saved' } }));
  await prompt.press('Enter');
  await page.click('#confirmFullAccess');
  await page.getByText(/Full access not confirmed/).waitFor();
  assert.equal(await prompt.inputValue(), 'Keep this draft');
  assert.deepEqual(calls, [{ method: 'host/access/confirm', params: { threadId: 'native', confirmed: true } }]);
  replies.delete('host/access/confirm');
  await send.click();
  await page.click('#confirmFullAccess');
  await page.waitForFunction(() => !document.querySelector('[data-composer-control=add]').disabled && !document.querySelector('#prompt').value);
  assert.deepEqual(methods(), ['host/access/confirm', 'host/access/confirm', 'thread/resume', 'turn/start']);
  assert.ok(calls.slice(-2).every(({ params }) => params.threadId === 'native' && params.accessMode === 'full-access'));
  assert.equal(calls.at(-1).params.input[0].text, 'Keep this draft');
  assert.ok(!await page.evaluate(() => window.__codexWebuiDebug.state.active.webFullConfirmationRequired));

  await open('manual', { ...nativeFull, webReviewer: 'auto_review' });
  await page.click('#modeButton');
  await page.click('[data-permission-mode="full-access"]');
  assert.ok(await dialog.isVisible());
  await page.keyboard.press('Escape');
  await page.click('#modeButton');
  await page.click('[data-permission-mode="default"]');
  await page.waitForFunction(() => window.__codexWebuiDebug.state.permissionMode === 'default');
  assert.equal(await page.evaluate(() => window.__codexWebuiDebug.state.active.webFullConfirmationRequired), false);
  await prompt.fill('Ask instead');
  await send.click();
  await page.waitForFunction(() => !document.querySelector('[data-composer-control=add]').disabled);
  assert.deepEqual(methods(), ['host/reviewer/set', 'thread/resume', 'turn/start']);
  assert.equal(calls.at(-1).params.accessMode, 'default');

  await page.evaluate(() => window.__codexWebuiDebug.setPermissionVisibility('fullAccess', false));
  await open('hidden', nativeFull);
  assert.equal(await mode.innerText(), 'Full access');
  await page.evaluate(() => window.__codexWebuiDebug.setPermissionVisibility('fullAccess', true));

  const confirmations = [];
  let acceptQueue = false;
  page.on('dialog', async question => {
    confirmations.push(question.message());
    if (acceptQueue) await question.accept(); else await question.dismiss();
  });
  const activeTurn = { id: 'running', status: 'inProgress', items: [], itemsView: 'full' };
  const external = { turns: [activeTurn], desktopQueueAvailable: true, webExternalActive: true, webAccessMode: 'guardian-approvals' };
  const waitDone = () => page.waitForFunction(() => !document.querySelector('[data-composer-control=add]').disabled);
  const ack = ({ threadId, clientUserMessageId }) => ({ type: 'rpc/result', result: {
    threadId, clientUserMessageId, status: 'queued', queuedSubmissionId: 'q1',
  } });
  replies.set('host/queue/add', ack);
  await open('external', external);
  assert.equal(await mode.innerText(), 'Approve for me');
  assert.notEqual(await send.getAttribute('data-submit-mode'), 'stop');
  await page.keyboard.press('Escape');
  await prompt.fill('Next please');
  assert.notEqual(await send.getAttribute('data-submit-mode'), 'steer');
  await send.click();
  await waitDone();
  assert.deepEqual(calls, []);
  assert.equal(confirmations.length, 1);
  assert.match(confirmations[0], /next turn/i);
  assert.equal(await prompt.inputValue(), 'Next please');
  acceptQueue = true;
  await prompt.press('Enter');
  await waitDone();
  assert.equal(confirmations.length, 2);
  const clientUserMessageId = calls[0]?.params.clientUserMessageId;
  assert.match(clientUserMessageId, /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/);
  assert.deepEqual(calls, [{ method: 'host/queue/add', params: {
    threadId: 'external', text: 'Next please', accessMode: 'guardian-approvals', clientUserMessageId, confirmed: true,
  } }]);
  assert.match(await page.locator('#toast').innerText(), /queued.*not sent/i);
  assert.equal(await prompt.inputValue(), '');
  assert.equal(await page.locator('#conversation').getByText('Next please').count(), 0);

  await open('owned', { ...external, webLiveReview: { turnId: 'running', reviewer: 'auto_review' } });
  assert.equal(await send.getAttribute('data-submit-mode'), 'stop');
  await prompt.fill('Steer this turn');
  assert.equal(await send.getAttribute('data-submit-mode'), 'steer');
  await send.click();
  await waitDone();
  const interrupt = page.waitForResponse(response => response.request().postDataJSON()?.method === 'turn/interrupt');
  await send.click();
  await interrupt;
  assert.deepEqual(methods(), ['turn/steer', 'turn/interrupt']);
  assert.equal(confirmations.length, 2);

  const conflict = { type: 'rpc/error', code: 'thread_active_writer', error: 'Conflict' };
  const capable = { desktopQueueAvailable: true, webAccessMode: 'default' };
  async function attempt(text) {
    await prompt.fill(text);
    await send.click();
    await waitDone();
  }
  // No visibility change, reconnect or reopen: only the regular polling loop runs.
  async function submitMode(value) {
    try {
      await page.waitForFunction(mode => document.querySelector('#sendButton').dataset.submitMode === mode, value, { timeout: 5000 });
    } catch (error) {
      assert.equal(await send.getAttribute('data-submit-mode'), value, await page.evaluate(() => window.__codexWebuiDebug.state.active.id));
      throw error;
    }
  }
  const finished = { ...activeTurn, status: 'completed' };
  await open('poll', { ...external, status: { type: 'notLoaded' } });
  const poll = threads.get('poll');
  await prompt.fill('After desktop');
  assert.equal(await send.getAttribute('data-submit-mode'), 'queue');
  Object.assign(poll, { webExternalActive: false, turns: [finished] });
  await submitMode('send');
  assert.deepEqual(calls, []);
  await send.click();
  await waitDone();
  assert.deepEqual(methods(), ['thread/resume', 'turn/start']);
  assert.equal(calls.at(-1).params.input[0].text, 'After desktop');

  await open('poll-start', { ...capable, webExternalActive: false, turns: [finished] });
  const started = threads.get('poll-start');
  await prompt.fill('New desktop turn');
  assert.equal(await send.getAttribute('data-submit-mode'), 'send');
  const desktopTurn = { ...activeTurn, id: 'desktop-started' };
  Object.assign(started, { webExternalActive: true, turns: [desktopTurn] });
  await submitMode('queue');
  await page.keyboard.press('Escape');
  await send.click();
  await waitDone();
  assert.deepEqual(methods(), ['host/queue/add']);
  // A metadata-only change must be noticed even if the history signature is identical.
  Object.assign(started, { webExternalActive: false, webLiveReview: { turnId: desktopTurn.id, reviewer: 'user' } });
  await submitMode('stop');
  await prompt.fill('Now owned');
  await submitMode('steer');
  await send.click();
  await waitDone();
  assert.deepEqual(methods(), ['host/queue/add', 'turn/steer']);
  assert.equal(calls.at(-1).params.expectedTurnId, desktopTurn.id);

  // The live read races desktop completion: the later metadata is already idle.
  await open('stale-live', { ...external, status: { type: 'notLoaded' } });
  const stale = threads.get('stale-live');
  await prompt.fill('After stale live snapshot');
  replies.set('host/thread/live', () => ({ type: 'rpc/result', result: {
    active: true, turn: { ...activeTurn, items: [], startedAt: 3 },
  } }));
  Object.assign(stale, { webExternalActive: false, turns: [finished] });
  await submitMode('send');
  await send.click();
  await waitDone();
  assert.deepEqual(methods(), ['thread/resume', 'turn/start']);
  replies.delete('host/thread/live');

  // Ownership can move to a newer local turn before the live snapshot catches up.
  await open('poll-owned', { ...external, status: { type: 'notLoaded' } });
  await prompt.fill('Newest local turn');
  Object.assign(threads.get('poll-owned'), {
    status: { type: 'active' }, webExternalActive: false,
    webLiveReview: { turnId: 'new-owner', reviewer: 'auto_review' },
  });
  await submitMode('steer');
  assert.equal(await send.getAttribute('data-turn-id'), 'new-owner');
  await send.click();
  await waitDone();
  assert.deepEqual(methods(), ['turn/steer']);
  assert.equal(calls[0].params.expectedTurnId, 'new-owner');

  // A late metadata reply must not take control away from a newer local turn.
  async function holdNextPoll() {
    const gate = Promise.withResolvers();
    const requested = page.waitForRequest(request => request.postDataJSON()?.method === 'thread/read');
    replies.set('thread/read', () => gate.promise);
    await requested;
    return thread => {
      replies.delete('thread/read');
      gate.resolve({ type: 'rpc/result', result: { thread } });
    };
  }
  await open('stale-read', { ...capable, webExternalActive: false });
  const releaseRead = await holdNextPoll();
  const local = { ...activeTurn, id: 'local-started' };
  await page.evaluate(turn => window.__codexWebuiDebug.notify('turn/started', { threadId: 'stale-read', turn }), local);
  const localThread = threads.get('stale-read');
  Object.assign(localThread, { turns: [local], webLiveReview: { turnId: local.id, reviewer: 'user' } });
  releaseRead({ ...localThread, ...external, webLiveReview: null });
  await page.waitForFunction(() => window.__codexWebuiDebug.state.active.webLiveReview?.turnId === 'local-started');
  assert.equal(await send.getAttribute('data-submit-mode'), 'stop');
  assert.equal(await send.getAttribute('data-turn-id'), local.id);

  // A stale steer recovery must not redirect text to an external replacement turn.
  replies.set('turn/steer', () => {
    Object.assign(localThread, { ...external, turns: [desktopTurn], webLiveReview: null });
    return { type: 'rpc/error', code: 'no_active_turn', error: 'No active turn' };
  });
  await attempt('Do not steer desktop');
  await submitMode('queue');
  assert.deepEqual(methods(), ['turn/steer']);
  assert.equal(await prompt.inputValue(), 'Do not steer desktop');
  replies.delete('turn/steer');

  // A poll already in flight when steer is rejected is not a fresh ownership check.
  await open('poll-during-steer', { ...capable, turns: [local], webExternalActive: false, webLiveReview: { turnId: local.id, reviewer: 'user' } });
  const beforeSteer = threads.get('poll-during-steer');
  const releaseSteerRead = await holdNextPoll();
  replies.set('turn/steer', () => ({ type: 'rpc/error', code: 'no_active_turn', error: 'No active turn' }));
  await prompt.fill('Wait for current ownership');
  await send.click();
  await page.waitForFunction(() => !document.querySelector('#sendButton').dataset.turnId);
  threads.set(beforeSteer.id, { ...beforeSteer, webExternalActive: true, webLiveReview: null, turns: [desktopTurn] });
  releaseSteerRead(beforeSteer);
  await waitDone();
  await submitMode('queue');
  assert.deepEqual(methods(), ['turn/steer']);
  assert.equal(await prompt.inputValue(), 'Wait for current ownership');
  replies.delete('turn/steer');

  for (const [id, metadata, failure, allowed] of [
    ['legacy', {}, conflict, false],
    ['conflict', capable, conflict, true],
    ['writer-text', capable, { type: 'rpc/error', error: 'thread abc already has an active writer' }, true],
    ['writer-code', {}, { ...conflict, code: 'desktop_writer' }, true],
    ['writer-token', capable, { type: 'rpc/error', error: 'thread_active_writer' }, true],
    ['timeout', capable, { type: 'rpc/error', error: 'Connection lost' }, false],
    ['generic', capable, { type: 'rpc/error', error: 'thread-store conflict: unrelated revision' }, false],
  ]) {
    await open(id, metadata);
    replies.set('thread/resume', () => failure);
    const before = confirmations.length;
    await attempt(id);
    assert.equal(confirmations.length, before + Number(allowed), id);
    assert.deepEqual(methods(), allowed ? ['thread/resume', 'host/queue/add'] : ['thread/resume'], id);
    assert.equal(await prompt.inputValue(), allowed ? '' : id);
  }
  await open('steer-missing', { ...capable, turns: [activeTurn] });
  replies.set('turn/steer', () => ({ ...conflict, code: 'thread_not_found' }));
  replies.set('thread/resume', () => conflict);
  await attempt('Writer after rejected steer');
  assert.deepEqual(methods(), ['turn/steer', 'thread/resume', 'host/queue/add']);
  replies.delete('thread/resume');
  for (const method of ['turn/start', 'turn/steer']) {
    await open(method, { ...capable, turns: method === 'turn/start' ? [] : [activeTurn] });
    replies.set(method, () => conflict);
    const before = confirmations.length;
    await attempt('Do not duplicate');
    assert.equal(confirmations.length, before);
    assert.deepEqual(methods(), method === 'turn/start' ? ['thread/resume', 'turn/start'] : ['turn/steer']);
    assert.equal(await prompt.inputValue(), 'Do not duplicate');
    replies.delete(method);
  }

  for (const [key, value] of [['threadId', 'different'], ['status', 'sent'], ['clientUserMessageId', 'other'], ['queuedSubmissionId', ' '], ['error', 'offline']]) {
    replies.set('host/queue/add', params => {
      if (key === 'error') return { type: 'rpc/error', error: value };
      const response = ack(params);
      response.result[key] = value;
      return response;
    });
    await open(key, external);
    await attempt('Possibly queued');
    assert.match(await page.locator('#toast').innerText(), /queue status unknown/i);
    assert.equal(await prompt.inputValue(), 'Possibly queued');
    const before = confirmations.length;
    await prompt.press('Enter');
    await waitDone();
    assert.deepEqual(methods(), ['host/queue/add']);
    assert.equal(confirmations.length, before);
  }
  replies.set('host/queue/add', ack);
  await open('different-thread', external);
  await attempt('Possibly queued');
  assert.deepEqual(methods(), ['host/queue/add']);
  await open('error', capable);
  assert.equal(await prompt.inputValue(), 'Possibly queued');
  await prompt.press('Enter');
  await waitDone();
  assert.deepEqual(calls, []);

  await open('external-full', { ...external, ...nativeFull });
  const notSubmitted = { type: 'rpc/error', code: 'queue_not_submitted', error: '请先在 Codex 确认此会话和权限' };
  replies.set('host/queue/add', () => notSubmitted);
  await page.click('#modeButton');
  await page.click('[data-permission-mode="guardian-approvals"]');
  await page.locator('#toast.show').waitFor();
  assert.deepEqual(calls, [{ method: 'host/reviewer/set', params: {
    threadId: 'external-full', turnId: null, reviewer: 'auto_review',
  } }]);
  await attempt('Lower privileges');
  assert.deepEqual(methods(), ['host/reviewer/set', 'host/queue/add']);
  assert.equal(calls.at(-1).params.accessMode, 'guardian-approvals');
  assert.equal(await prompt.inputValue(), 'Lower privileges');
  assert.match(await page.locator('#toast').innerText(), /not queued/i);
  // The saved choice is pending until resume; it cannot override desktop queue permissions.
  await open('external-full', { desktopQueueAvailable: true, webExternalActive: false, webAccessMode: 'guardian-approvals' });
  assert.equal(await prompt.inputValue(), 'Lower privileges');
  await prompt.press('Enter');
  await waitDone();
  assert.deepEqual(methods(), ['thread/resume', 'turn/start']);
  assert.equal(calls.at(-1).params.input[0].text, 'Lower privileges');
  await open('finish-at-queue', { ...external, status: { type: 'notLoaded' } });
  replies.set('host/queue/add', ({ threadId }) => {
    Object.assign(threads.get(threadId), { webExternalActive: false, turns: [finished] });
    return notSubmitted;
  });
  await attempt('I can retry');
  await submitMode('send');
  assert.deepEqual(methods(), ['host/queue/add']);
  assert.equal(await prompt.inputValue(), 'I can retry');
  await prompt.press('Enter');
  await waitDone();
  assert.deepEqual(methods(), ['host/queue/add', 'thread/resume', 'turn/start']);
  assert.equal(calls.at(-1).params.input[0].text, 'I can retry');
  replies.set('host/queue/add', ack);

  await open('no-history', { ...external, ...nativeFull, turns: [] });
  await prompt.fill('Full next');
  await send.click();
  assert.deepEqual(calls, []);
  await page.click('#confirmFullAccess');
  await waitDone();
  assert.deepEqual(methods(), ['host/access/confirm', 'host/queue/add']);
  assert.equal(calls.at(-1).params.accessMode, 'full-access');
  const beforeInvalid = confirmations.length;
  await open('text-only', external);
  for (const command of ['/init', '!pwd', 'Attached file: "/fixture/tmp/attachment-abc123/note.txt"']) {
    await attempt(command);
    assert.equal(await prompt.inputValue(), command);
  }
  await page.locator('#composerFileInput').setInputFiles({ name: 'note.txt', mimeType: 'text/plain', buffer: Buffer.from('fixture') });
  await attempt('Text and a file');
  assert.equal(await prompt.inputValue(), 'Text and a file');
  assert.ok(await page.locator('.attachment-card').isVisible());
  assert.equal(confirmations.length, beforeInvalid);
  assert.deepEqual(calls, []);

  const beforeSwitch = confirmations.length;
  for (const method of ['thread/resume', 'host/access/confirm', 'host/queue/add']) {
    const gate = Promise.withResolvers();
    const pending = page.waitForRequest(request => request.postDataJSON()?.method === method);
    replies.set(method, () => gate.promise);
    const id = `from-${method}`;
    await open(id, method === 'thread/resume' ? capable : method === 'host/queue/add' ? external : nativeFull);
    await prompt.fill('Original');
    await send.click();
    if (method === 'host/access/confirm') await page.click('#confirmFullAccess');
    const request = await pending;
    await open(`to-${method}`, capable);
    await prompt.fill('Other draft');
    gate.resolve(method === 'thread/resume' ? conflict : { type: 'rpc/result', result: { threadId: id, mode: 'full-access', status: 'saved' } });
    await (await request.response()).finished();
    await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
    assert.deepEqual(calls, []);
    assert.equal(await prompt.inputValue(), 'Other draft');
    assert.equal(await mode.innerText(), 'Ask for approval');
    await open(id);
    assert.equal(await prompt.inputValue(), 'Original');
    replies.delete(method);
  }
  assert.equal(confirmations.length, beforeSwitch + 1);

  await open('broadcast', nativeFull);
  await page.evaluate(() => {
    const { state } = window.__codexWebuiDebug;
    state.events.onmessage({ data: JSON.stringify({ type: 'host/access/changed', threadId: 'broadcast', mode: 'full-access' }) });
  });
  await prompt.fill('Still needs confirmation');
  await send.click();
  assert.ok(await dialog.isVisible(), 'a broadcast is not local consent');
  await page.keyboard.press('Escape');
  await waitDone();
  assert.deepEqual(calls, []);

  const readGate = Promise.withResolvers();
  const loading = { id: 'loading', projectless: true, name: 'Loading', cwd: '/fixture/work', turns: [] };
  threads.set('loading', loading);
  replies.set('thread/read', () => readGate.promise);
  await page.evaluate(thread => {
    const api = window.__codexWebuiDebug;
    api.state.threads.push(thread);
    window.opened = api.openThread(thread.id);
  }, loading);
  await attempt('Pending read');
  assert.deepEqual(calls, [], 'do not send using provisional access');
  readGate.resolve({ type: 'rpc/result', result: { thread: { ...loading, ...nativeFull } } });
  assert.ok(await page.evaluate(() => window.opened));
  assert.equal(await prompt.inputValue(), 'Pending read');
  assert.equal(await mode.innerText(), 'Full access');
  replies.delete('thread/read');

  await open('loading', { ...loading, ...external, turns: [] });
  assert.equal(await send.getAttribute('data-submit-mode'), 'queue');
  await open('mismatch', capable);
  replies.set('thread/resume', () => ({ type: 'rpc/result', result: { thread: { id: 'other' } } }));
  await attempt('Stay here');
  assert.equal(await prompt.inputValue(), 'Stay here');
  assert.deepEqual(methods(), ['thread/resume']);
  assert.equal(await page.evaluate(() => window.__codexWebuiDebug.state.active.id), 'mismatch');
  replies.delete('thread/resume');

  await open('edited', nativeFull);
  await page.locator('#composerFileInput').setInputFiles({ name: 'note.txt', mimeType: 'text/plain', buffer: Buffer.from('fixture') });
  await prompt.fill('Keep this edit');
  await send.click();
  const confirmGate = Promise.withResolvers();
  replies.set('host/access/confirm', () => confirmGate.promise);
  await page.click('#confirmFullAccess');
  await page.click('.attachment-remove');
  confirmGate.resolve({ type: 'rpc/result', result: { threadId: 'edited', mode: 'full-access', status: 'saved' } });
  await waitDone();
  assert.deepEqual(methods(), ['host/access/confirm']);
  assert.equal(await prompt.inputValue(), 'Keep this edit');

  assert.deepEqual(errors, []);
  console.log('Desktop owner browser checks passed');
} finally {
  await browser.close();
}
