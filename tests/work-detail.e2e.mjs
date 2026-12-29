// bun tests/work-detail.e2e.mjs — browser only, no running host or account.
import assert from 'node:assert/strict';
import { chromium } from 'playwright';
import { launchOptions } from './browser-runtime.mjs';

export async function installFixture() {
  const build = await Bun.build({entrypoints:['public/app.js'],target:'browser'});
  if (!build.success) throw new AggregateError(build.logs);
  const script = await build.outputs[0].text();
  const config = encodeURIComponent(JSON.stringify({home:'/fixture',defaultCwd:'/fixture/work',projectless:true}));
  const html = (await Bun.file('public/index.html').text())
    .replace('__STARTUP__', `<meta name="webui-config" content="${config}">`)
    .replace('__ENTRY__','/app.js').replace('__STYLES__','');
  return async page => {
    await page.addInitScript(() => {
      window.WebSocket = class { static OPEN=1; constructor(){throw Error('Offline')} };
      window.EventSource = class { close(){} };
    });
    await page.route('**/*',route => {
      const url = new URL(route.request().url());
      if (url.origin !== 'https://webui.test') return route.abort();
      if (url.pathname === '/' || url.pathname.startsWith('/settings/')) return route.fulfill({contentType:'text/html',body:html});
      if (url.pathname === '/app.js') return route.fulfill({contentType:'text/javascript',body:script});
      if (url.pathname === '/style.css') return route.fulfill({path:'public/style.css'});
      return route.fulfill({json:{type:'rpc/result',result:{data:[]}}});
    });
    await page.goto('https://webui.test');
  };
}

async function check(page, width) {
  page.setDefaultTimeout(3000);
  const errors=[];
  page.on('pageerror', error=>errors.push(error.message));
  async function start(){
    await page.evaluate(()=>{
      const {state,notify}=window.__codexWebuiDebug;
      state.connected=true;
      state.active={id:'fixture',cwd:'/fixture',turns:[]};
      document.querySelector('#conversation').replaceChildren();
      notify('turn/started',{threadId:'fixture',turn:{id:'t',status:'inProgress'}});
    });
  }
  const emit=(method,params)=>page.evaluate(([method,params])=>window.__codexWebuiDebug.notify(method,{threadId:'fixture',turnId:'t',...params}),[method,params]);
  const command=(id,command,status='completed')=>emit(status==='inProgress'?'item/started':'item/completed',{item:{id,type:'commandExecution',command,status,aggregatedOutput:'sample output'}});
  const row=id=>page.locator(`[data-item-id="${id}"]`);
  const visible=selector=>page.locator(`#conversation ${selector}:visible`).count();
  const summary=page.locator('.activity-summary').first();
  await start();
  const shine=page.locator('#conversation .loading-shimmer:visible');
  assert.equal(await visible('.turn-working-spinner'),0);
  assert.equal(await shine.count(),1);
  await command('a','bun test','inProgress');
  assert.equal(await shine.count(),1);
  assert.equal(await visible('.turn-working'),0);
  assert.match(await shine.innerText(),/bun test/);
  assert.equal(await visible('.activity-output'),0);
  await command('b','bun run build','inProgress');
  assert.equal(await visible('.activity-item'),0,'new groups default closed even while active');
  assert.equal(await shine.count(),1);
  assert.match(await shine.innerText(),/bun run build/);
  const style=()=>shine.evaluate(node=>{const s=getComputedStyle(node);return [s.animationName,s.backgroundImage,s.webkitTextFillColor]});
  assert.match((await style())[1],/linear-gradient/);
  await page.emulateMedia({reducedMotion:'reduce'});
  assert.equal((await style())[0],'none');
  assert.notEqual((await style())[2],'rgba(0, 0, 0, 0)');
  await page.emulateMedia({reducedMotion:'no-preference'});
  await page.evaluate(()=>window.__codexWebuiDebug.request({id:'approval',method:'item/commandExecution/requestApproval',params:{threadId:'fixture',turnId:'t',itemId:'b',command:'bun run build'}}));
  assert.equal(await visible('.approval-card'),1);
  assert.equal(await shine.count(),0);
  assert.match(await summary.innerText(),width===390?/等待审批/:/Waiting for approval/);
  await emit('serverRequest/resolved',{requestId:'approval'});
  assert.equal(await visible('.approval-card'),0);
  assert.equal(await shine.count(),1);
  await summary.click();
  assert.equal(await shine.count(),1);
  assert.equal((await page.locator('#conversation').innerText()).split('bun run build').length,2);
  await command('a','bun test');
  await command('b','bun run build');
  assert.equal(await visible('.activity-item'),2,'a user-opened group stays open');
  await summary.click();
  await command('c','ls','inProgress');
  assert.equal(await visible('.activity-item'),0,'a closed group stays closed');
  await command('c','ls');
  assert.match(await summary.innerText(),width===390?/列出 1 次/:/1 listing/);
  await emit('item/completed',{item:{type:'agentMessage',phase:'commentary',id:'note',text:'Checking logs'}});
  await command('d','bun check','inProgress');
  await row('d').click();
  await emit('item/commandExecution/outputDelta',{itemId:'d',delta:' live output'});
  assert.match(await page.locator('.activity-output:visible').innerText(),/live output/);
  await command('d','bun check');
  await command('e','cat README.md');
  assert.equal(await visible('.activity-output'),1,'opening a single row survives completion and promotion to a group');
  await row('d').click();
  await command('f','rg error');
  assert.equal(await visible('.activity-output'),0);
  const zh=width===390,select=page.locator('#workDetailSelect');
  const last=page.locator('.activity-summary').last();
  await last.click();
  await command('g','head hello.md');
  await command('h','bun lint','failed');
  assert.match(await last.textContent(),zh?/读取 2 .*搜索 1 .*失败/:/2 reads.*1 search.*1 failed/);
  const beforeHeight=(await last.boundingBox()).height;
  await command('i','bun run check','inProgress');
  assert.match(await last.textContent(),zh?/失败/:/failed/);
  assert.equal((await last.boundingBox()).height,beforeHeight);
  await command('i','bun run check');
  assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth),true);
  if(process.env.WORK_DETAIL_SHOTS)await page.screenshot({path:`${process.env.WORK_DETAIL_SHOTS}/summary-${width}.png`});
  await page.evaluate(()=>window.__codexWebuiDebug.openSettings('general'));
  assert.equal(await select.isVisible(),true);
  if(process.env.WORK_DETAIL_SHOTS)await page.screenshot({path:`${process.env.WORK_DETAIL_SHOTS}/settings-${width}.png`});
  assert.equal(await select.inputValue(),'standard');
  assert.deepEqual(await select.locator('option').allTextContents(),zh?['简洁','标准','详细']:['Compact','Standard','Detailed']);
  await page.locator('#languageSelect').selectOption(zh?'en':'zh-CN');
  assert.match(await last.textContent(),zh?/2 reads.*1 search.*1 failed/:/读取 2 .*搜索 1 .*失败/);
  await page.locator('#languageSelect').selectOption('system');
  await select.selectOption('detailed');
  assert.equal(await visible('.activity-item'),9);
  assert.equal(await row('c').innerText(),zh?'已列出 文件':'Listed files');
  assert.equal(await row('f').innerText(),zh?'已搜索 error':'Searched for error');
  await page.locator('#languageSelect').selectOption(zh?'en':'zh-CN');
  assert.equal(await row('f').innerText(),zh?'Searched for error':'已搜索 error');
  await page.locator('#languageSelect').selectOption('system');
  assert.ok((await row('b').boundingBox()).y>(await row('a').boundingBox()).y,'detailed puts commands on separate lines');
  assert.equal(await visible('.activity-output'),0);
  assert.equal(await visible('.activity-summary'),0);
  if(process.env.WORK_DETAIL_SHOTS){
    await page.evaluate(()=>window.__codexWebuiDebug.closeSettings());
    await page.locator('#settingsDialog').waitFor({state:'hidden'});
    await page.screenshot({path:`${process.env.WORK_DETAIL_SHOTS}/detailed-${width}.png`});
  }
  await page.reload();
  assert.equal(await select.inputValue(),'detailed');
  await start();
  await command('a','bun test');
  await command('b','bun run build');
  assert.equal(await visible('.activity-item'),2,'detailed overrides closed group, not output');
  await page.evaluate(()=>localStorage.setItem('codex-webui-activity-item:fixture:t:legacy','open'));
  await emit('item/completed',{item:{type:'agentMessage',phase:'commentary',id:'break',text:'Checking files'}});
  await command('legacy','bun check');
  await command('more','head file.txt');
  await page.evaluate(()=>window.__codexWebuiDebug.openSettings('general'));
  await select.selectOption('standard');
  assert.equal(await visible('.activity-output'),1,'a saved standalone expansion remains visible after a history replay');
  await row('legacy').evaluate(el=>el.click());
  await page.locator('.activity-summary').last().evaluate(el=>el.click());
  await select.selectOption('detailed');
  await emit('item/completed',{item:{type:'agentMessage',phase:'commentary',id:'note',text:'Checking logs'}});
  await command('x','cat notes.md');
  await emit('item/agentMessage/delta',{itemId:'answer',delta:'Review'});
  assert.equal(await visible('.worked-for-divider'),0);
  await page.locator('.turn-final-slot').evaluate(slot=>{
    const toolbar=document.createElement('div');toolbar.setAttribute('role','toolbar');toolbar.textContent='Copy';slot.append(toolbar);
  });
  assert.equal(await visible('.turn-final-slot [role=toolbar]'),0);
  assert.equal(await visible('[data-generating]'),1);
  await emit('item/completed',{item:{type:'agentMessage',phase:'final_answer',id:'answer',text:'Review finished'}});
  assert.equal(await visible('.worked-for-divider'),0);
  await emit('turn/completed',{turn:{id:'t',status:'completed',durationMs:1200}});
  assert.equal(await visible('.worked-for-divider'),1);
  assert.equal(await visible('[data-generating]'),0);
  assert.equal(await visible('.turn-final-slot [role=toolbar]'),1);
  await page.locator('.turn-final-slot [role=toolbar]').evaluate(toolbar=>toolbar.remove());
  assert.equal(await shine.count(),0);
  await page.evaluate(()=>window.__codexWebuiDebug.openSettings('general'));
  await select.selectOption('compact');
  assert.equal(await visible('.activity-item'),0);
  assert.equal(await visible('.activity-summary'),3,'compact summarizes even isolated tools');
  await select.selectOption('standard');
  assert.equal(await visible('.activity-item'),1);
  assert.equal(await visible('.activity-summary'),2);
  assert.deepEqual(await page.locator('.assistant-commentary').allInnerTexts(),['Checking files','Checking logs']);
  assert.equal(await page.locator('.turn-final-slot').innerText(),'Review finished');
  await page.emulateMedia({reducedMotion:'reduce'});
  await emit('turn/started',{turn:{id:'reasoning',status:'inProgress'}});
  await emit('item/started',{turnId:'reasoning',item:{id:'search',type:'webSearch',query:'test'}});
  assert.equal(await shine.count(),1);
  assert.equal(await row('search').evaluate(el=>el.getAnimations({subtree:true}).length),0);
  const thought={turnId:'reasoning',itemId:'r',summaryIndex:0};
  await emit('item/reasoning/summaryTextDelta',{...thought,delta:'Investigating'});
  await row('r').evaluate(el=>el.click());
  await emit('item/reasoning/summaryTextDelta',{...thought,delta:' logs'});
  await emit('item/completed',{turnId:'reasoning',item:{id:'r',type:'reasoning',summary:[]}});
  assert.equal(await row('r').getAttribute('aria-expanded'),'true');
  assert.equal(await page.locator('.reasoning-output').innerText(),'Investigating logs');
  await emit('item/completed',{turnId:'reasoning',item:{id:'img',type:'imageView',imagePaths:[]}});
  assert.equal(await row('img').getAttribute('aria-expanded'),'false');
  await emit('item/completed',{turnId:'reasoning',item:{type:'commandExecution',id:'nonzero',command:'bun test',status:'completed',exitCode:1}});
  assert.match(await row('nonzero').innerText(),zh?/失败/:/failed/);
  await emit('item/completed',{turnId:'reasoning',item:{id:'n',type:'agentMessage',phase:'commentary',text:'Checking results'}});
  await page.evaluate(()=>window.__codexWebuiDebug.request({id:'early',method:'item/commandExecution/requestApproval',params:{threadId:'fixture',turnId:'reasoning',itemId:'early-command',command:'bun check'}}));
  await emit('serverRequest/resolved',{requestId:'early'});
  assert.equal(await visible('.waiting-approval'),0);
  assert.equal(await shine.count(),1,'working state resumes when an early approval resolves');
  assert.deepEqual(errors,[]);
  console.log(width, 'work detail passed');
}

if (import.meta.main) {
  const browser=await chromium.launch(launchOptions());
  try {
    const setup=await installFixture();
    for (const [width,height,locale,colorScheme] of [[1200,800,'en-US','light'],[390,844,'zh-CN','dark']]) {
      const page=await browser.newPage({viewport:{width,height},locale,colorScheme});
      await setup(page);
      await check(page,width);
      await page.close();
    }
  } finally { await browser.close(); }
}
