// bun tests/transcript-media.e2e.mjs — in-memory browser fixture, no host or account.
import assert from 'node:assert/strict';
import { chromium } from 'playwright';
import {launchOptions} from './browser-runtime.mjs';

const build = await Bun.build({ entrypoints: ['public/app.js'], target: 'browser' });
if (!build.success) throw new AggregateError(build.logs);
const js = await build.outputs[0].text();
const config = encodeURIComponent(JSON.stringify({ home: '/fixture', defaultCwd: '/fixture/work', projectless: true }));
const html = (await Bun.file('public/index.html').text())
  .replace('__STARTUP__', `<meta name="webui-config" content="${config}">`)
  .replace('__ENTRY__', '/app.js').replace('__STYLES__', '');
const browser = await chromium.launch(launchOptions());
try {
  const page = await browser.newPage({ viewport: { width: 1200, height: 800 } });
  page.setDefaultTimeout(9000);
  let plays=0,remote=0,direct=0; const errors = [], threads = new Map();

  page.on('pageerror', error => errors.push(error.message));
  await page.addInitScript(() => {
    if (window !== window.top) return;
    window.WebSocket = class { constructor() { throw Error('Offline'); } };
    window.EventSource = class { close() {} };
    localStorage.setItem('codex-webui-locale', 'en');
  });
  await page.route('**/*', async route => {
    const url = new URL(route.request().url());
    if(['data:','blob:'].includes(url.protocol))return route.continue();
    if (url.origin !== 'https://webui.test'){remote++;return route.abort()}
    if(url.pathname==='/api/files/download'){plays++;assert.equal(url.searchParams.get('stream'),'1');assert.equal(url.searchParams.get('cwd'),'/fixture/work');return process.env.TEST_VIDEO?route.fulfill({path:process.env.TEST_VIDEO,contentType:'video/mp4'}):route.fulfill({status:404,body:'unavailable'})}
    if (url.pathname === '/') return route.fulfill({ contentType: 'text/html',headers:{'Content-Security-Policy':"frame-src 'none'; object-src 'none'; base-uri 'none'; connect-src 'self'"}, body: html });
    if (url.pathname === '/app.js') return route.fulfill({ contentType: 'text/javascript', body: js });
    if (url.pathname === '/style.css') return route.fulfill({ path: 'public/style.css' });

    if (url.pathname === '/film.mp4') {direct++;return process.env.TEST_VIDEO?route.fulfill({path:process.env.TEST_VIDEO,contentType:'video/mp4'}):route.fulfill({status:404,body:'missing'})}
    if (url.pathname !== '/api/rpc') return route.fulfill({ json: {} });
    const { method, params } = route.request().postDataJSON();
    const thread = threads.get(params?.threadId);
    const result = method==='thread/read'?{thread}:method==='thread/turns/list'?{data:thread.turns}:{data:[]};
    return route.fulfill({ json: { type: 'rpc/result', result } });
  });
  await page.goto('https://webui.test');
  await page.evaluate(() => { window.__codexWebuiDebug.state.connected = true; });
  async function open(id, metadata) {
    if (metadata) threads.set(id, { id, name: id, cwd: '/fixture/work', projectless: true, turns: [], ...metadata });
    assert.ok(await page.evaluate(id => window.__codexWebuiDebug.openThread(id), id));
    await page.evaluate(() => document.querySelector('#toast').classList.remove('show'));

  }
 const assertion=await page.evaluate(()=>window.__renderAssistantMarkdown('**bold** `foo`\n\n$z^2$\n\n[Video](https://sample.example/player.mp4)'));
 assert.ok(assertion.includes('class="katex"')&&assertion.includes('<code>foo</code>')&&!assertion.includes('CODEX0'));
 const diagram=(lang,src)=>'```'+lang+'\n'+src+'\n```';
 await open('Direct',{turns:[{id:'direct',status:'completed',items:[{id:'refs',type:'agentMessage',text:'![HTTP video](http://example.invalid/film.mp4)\n\n[Same site](https://webui.test/film.mp4)'}]}]});
 assert.equal(await page.locator('.message-text img').count(),0,'unsupported videos never become an image request');
 assert.equal(direct,0);
 await page.locator('.chat-video').click();
 assert.equal(await page.locator('#sidePanel .chat-player video:visible').count(),1,'side-panel native player');
 assert.equal(await page.locator('dialog.chat-player').count(),0);
 await page.waitForFunction(()=>document.querySelector('.chat-player video')?.src==='https://webui.test/film.mp4');
 await page.keyboard.press('Escape');
 await page.waitForFunction(()=>!document.querySelector('.chat-player video'));
 const body=[diagram('mermaid','flowchart LR\n A[Read] --> B{Validate} --> C[Publish]'),diagram('flowchart','st=>start: Start\nop=>operation: Build\ne=>end: Done\nst->op->e'),diagram('flowchart','graph TD\n X-->Y'),diagram('mermaid','broken diagram'),diagram('js','const a = 42;'),'[Build preview](sample.mp4)','![External video](https://media.example.invalid/watch.mov?download=1)'].join('\n\n');
 await open('Media QA',{turns:[{id:'t',status:'completed',items:[{id:'m',type:'agentMessage',text:body}]}]});
 await page.waitForFunction(()=>document.querySelectorAll('.diagram-image').length===3 && [...document.querySelectorAll('.diagram-image')].every(el=>el.naturalWidth>1));
 assert.equal(await page.evaluate(()=>!!(window.flowchart||window.mermaid)),false,'never run chat diagram libraries in the signed-in page');
 const first=page.locator('.diagram-card').first();await first.getByRole('button',{name:'Show source'}).click();assert.match(await first.locator('pre').innerText(),/Validate/);await first.getByRole('button',{name:'Show diagram'}).click();await first.locator('img').click();assert.equal(await page.locator('dialog.diagram-viewer[open]').count(),1);await page.keyboard.press('Escape');
 assert.equal(await page.locator('pre code.language-js').count(),1);assert.ok(await page.getByText('broken diagram',{exact:true}).isVisible());
 const video=page.locator('.chat-video');assert.equal(await video.count(),2);assert.ok((await video.nth(1).innerText()).includes('media.example.invalid'));assert.equal(plays,0);assert.equal(remote,0);
 for(const [width,height] of [[1200,800],[390,844]]){
  await page.setViewportSize({width,height});await video.first().scrollIntoViewIfNeeded();await page.waitForTimeout(320);
  assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth>innerWidth+1),false);
  if(process.env.MEDIA_SHOTS)await page.screenshot({path:`${process.env.MEDIA_SHOTS}/web-${width}.png`});
 }
 await video.first().click();await page.locator('#sidePanel .chat-player video').waitFor();
 assert.equal(await page.locator('#sidePanel .chat-player a[download]').count(),1);
 assert.ok(!new URL(await page.locator('.chat-player a[download]').evaluate(a=>a.href)).searchParams.has('stream'));
 assert.ok(await page.locator('.chat-player video').evaluate(v=>v.controls && v.playsInline && new URL(v.src).searchParams.get('stream')==='1'));
 if(process.env.TEST_VIDEO){await page.waitForFunction(()=>document.querySelector('.chat-player video')?.readyState>=2);await page.locator('.chat-player video').evaluate(v=>v.play());await page.waitForFunction(()=>document.querySelector('.chat-player video').currentTime>.18);if(process.env.MEDIA_SHOTS)await page.screenshot({path:`${process.env.MEDIA_SHOTS}/web-playing.png`})}
 else await page.locator('.chat-player [role=status]:visible').getByText(/unavailable|cannot|failed/i).waitFor();
 assert.ok(plays>=1);await page.keyboard.press('Escape');await page.waitForFunction(()=>!document.querySelector('.chat-player video'));assert.equal(remote,0);assert.deepEqual(errors,[]);console.log('PASS diagram preview, source, flowchart, failure fallback, responsive UI, click-only video, cleanup; playback:',!!process.env.TEST_VIDEO);
} finally {await browser.close()}
