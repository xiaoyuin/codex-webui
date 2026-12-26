// Run with bun tests/composer-attachments.e2e.mjs. No server, account or on-disk bundle.
import assert from 'node:assert/strict';
import { chromium } from 'playwright';

const build = await Bun.build({entrypoints:['public/app.js'], target:'browser'});
if (!build.success) throw new AggregateError(build.logs);
const js = await build.outputs[0].text();
const config = encodeURIComponent(JSON.stringify({home:'/fixture',defaultCwd:'/fixture/work',projectless:true}));
const html = (await Bun.file('public/index.html').text())
  .replace('__STARTUP__', `<meta name="webui-config" content="${config}">`)
  .replace('__ENTRY__','/app.js').replace('__STYLES__','');
const { launchOptions } = await import('./browser-runtime.mjs');
const browser = await chromium.launch(launchOptions());
const errors = [], calls = [], uploads = [];
let png, failUpload=false, failSend=false, staleSteer=false, holdUpload, holdSend;
const thread = id => ({id, cwd:'/fixture/work', name:id, turns:[], projectless:true});
async function fixture(mobile) {
  const page = await browser.newPage({viewport:mobile ? {width:390,height:844} : {width:1200,height:800},
    isMobile:mobile,hasTouch:mobile,locale:mobile?'zh-CN':'en-US',colorScheme:'light'});
  page.setDefaultTimeout(3500);
  page.on('pageerror', error => errors.push(error.message));
  await page.addInitScript(() => {
    if(window!==window.top)return;
    window.WebSocket = class { constructor(){ throw Error('Offline test'); } };
    window.EventSource = class {close(){}};
    localStorage.setItem('codex-webui-locale',navigator.language.startsWith('zh')?'zh-CN':'en');
  });
  await page.route('**/*', async route => {
    const url = new URL(route.request().url());
    if(url.origin!=='https://webui.test') return route.abort();
    if(url.pathname==='/') return route.fulfill({contentType:'text/html',body:html});
    if(url.pathname==='/app.js') return route.fulfill({contentType:'text/javascript',body:js});
    if(url.pathname==='/style.css') return route.fulfill({path:'public/style.css'});
    if(url.pathname==='/api/rpc') {
      const {method,params}=route.request().postDataJSON();
      calls.push({method,params});
      if(method.startsWith('turn/')) {
        if(holdSend)await holdSend.promise;
        if(staleSteer && method==='turn/steer')return route.fulfill({json:{type:'rpc/error',code:'no_active_turn',error:'No active turn'}});
        if(failSend)return route.fulfill({json:{type:'rpc/error',error:'Failed to send'}});
      }
      const result=method==='thread/start' ? {thread:thread('first')} :
        ['thread/resume','thread/read'].includes(method) ? {thread:thread(params.threadId)} : {data:[]};
      return route.fulfill({json:{type:'rpc/result',result}});
    }
    if(url.pathname==='/api/images/local')return route.fulfill({contentType:'image/png',body:png});
    if(url.pathname==='/api/files/upload') {
      const name=url.searchParams.get('name');
      uploads.push(name);
      if(holdUpload)await holdUpload.promise;
      if(failUpload)return route.fulfill({status:500,json:{error:'Upload unavailable'}});
      assert.equal(route.request().method(),'POST');
      assert.equal(route.request().headers()['content-type'],'application/octet-stream');
      return route.fulfill({status:201,json:{path:`/fixture/tmp/attachment-abc123/${name}`}});
    }
    return route.fulfill({json:{}});
  });
  await page.goto('https://webui.test');
  await page.evaluate(()=>{
    const api=window.__codexWebuiDebug;
    api.state.connected=true;
    api.startNewTask();
  });
  return page;
}
try {
  for(const mobile of [false,true]){
    const page=await fixture(mobile);
    const name=`report "draft" ${'x'.repeat(190)}.pdf`;
    const preview=`Attached file: ${JSON.stringify(`/fixture/tmp/attachment-abc123/${name}`)}`.slice(0,180);
    const title=await page.evaluate(preview=>{
      const api=window.__codexWebuiDebug;
      api.state.active={id:'legacy',projectless:true,preview};
      api.renderHeader();
      const title=document.querySelector('#threadTitle').textContent;
      api.startNewTask();
      return title;
    },preview);
    assert.equal(title,`📎 ${name}`.slice(0,110));
    const plus=page.locator('[data-composer-control=add]'),menu=page.locator('#attachmentMenu');
    await plus.click();
    assert.ok(await menu.isVisible(),'plus opens an attachment menu');
    assert.deepEqual(await menu.locator('button:visible').allTextContents(),mobile?['照片','拍照','文件']:['Photos','Files']);
    const box=await menu.boundingBox(),anchor=await plus.boundingBox();
    assert.ok(box.y>=0 && box.y+box.height<=anchor.y && Math.abs(box.x-anchor.x)<12);
    if(process.env.ATTACHMENT_SCREENSHOTS)await page.screenshot({path:`${process.env.TMPDIR}/attachment-menu-${mobile?'mobile':'desktop'}.png`});
    await page.keyboard.press('Escape');
    assert.ok(await menu.isHidden());
    await plus.click();
    const chosen=page.waitForEvent('filechooser');
    await menu.locator('button').nth(mobile?1:0).click();
    const picker=await chosen;
    assert.equal(await picker.element().getAttribute('capture'),mobile?'environment':null);
    assert.match(await picker.element().getAttribute('accept'),/image\/(png|\*)/);
    assert.ok(await menu.isHidden());
    if (mobile) {
      png=Buffer.from(await page.evaluate(()=>{
        const c=document.createElement('canvas');c.width=400;c.height=400;
        const ctx=c.getContext('2d');ctx.fillStyle='#a9dcf2';ctx.fillRect(0,0,400,400);
        ctx.fillStyle='#087761';ctx.fillRect(0,255,400,145);return c.toDataURL().split(',')[1];
      }),'base64');
      await picker.setFiles({name:'photo.png',mimeType:'image/png',buffer:png});
      await page.waitForFunction(()=>!document.querySelector('#sendButton').disabled);
      await page.locator('#composerFileInput').setInputFiles({name:'需求说明.pdf',mimeType:'application/pdf',buffer:Buffer.alloc(248*1024)});
      await page.waitForFunction(()=>!document.querySelector('#sendButton').disabled);
      await page.locator('#prompt').fill('帮我对照这张图看看');
      const cards=page.locator('#composerAttachments .attachment-card');
      assert.equal(await cards.count(),2);
      assert.ok((await cards.last().boundingBox()).x>=(await cards.first().boundingBox()).width);
      if(process.env.ATTACHMENT_SCREENSHOTS)await page.screenshot({path:`${process.env.TMPDIR}/attachment-mobile.png`});
      await cards.first().locator('img').tap();
      await page.locator('#imageViewer').waitFor();
      await page.keyboard.press('Escape');
    } else await picker.setFiles([]);
    await page.close();
  }
  const page=await fixture(false);
  const prompt=page.locator('#prompt'),send=page.locator('#sendButton');
  const cards=page.locator('#composerAttachments .attachment-card');
  assert.ok(png?.length);
  const photo={name:'photo.png',mimeType:'image/png',buffer:png};
  const note={name:'需求说明.txt',mimeType:'text/plain',buffer:Buffer.from('notes')};
  assert.ok(await send.isDisabled(),'empty composer cannot send');
  await prompt.fill('My draft');
  await page.locator('#composerFileInput').setInputFiles([photo,note]);
  await cards.nth(1).waitFor();
  await page.waitForFunction(()=>!document.querySelector('#sendButton').disabled);
  assert.equal(await prompt.inputValue(),'My draft');
  assert.ok(await cards.nth(0).locator('img').evaluate(img=>img.naturalWidth>0));
  assert.match(await cards.nth(1).textContent(),/需求说明.txt.*TXT · 5 B/);
  const top=await cards.first().boundingBox(),second=await cards.last().boundingBox();
  assert.equal(top.y,second.y);
  assert.ok(top.y+top.height<=(await prompt.boundingBox()).y);
  if(process.env.ATTACHMENT_SCREENSHOTS)await page.screenshot({path:`${process.env.TMPDIR}/attachment-desktop.png`});
  await cards.first().locator('img').click();
  assert.ok(await page.locator('#imageViewer').isVisible());
  await page.keyboard.press('Escape');
  await cards.last().locator('.attachment-preview').click();
  await page.getByText('notes',{exact:true}).waitFor();
  await page.keyboard.press('Escape');
  await cards.first().locator('.attachment-remove').click();
  assert.equal(await cards.count(),1);
  await cards.last().locator('.attachment-remove').click();
  assert.equal(await cards.count(),0);
  assert.equal(await prompt.inputValue(),'My draft');
  const ready = ()=>page.waitForFunction(()=>!document.querySelector('#sendButton').disabled && !document.querySelector('[data-composer-control=add]').disabled);
  const pick = async files=>{
    await page.locator('#composerFileInput').setInputFiles(files);
    await ready();
  };
  const imagePart={type:'localImage',path:'/fixture/tmp/attachment-abc123/photo.png'};
  const mark='Attached file: "/fixture/tmp/attachment-abc123/需求说明.txt"';
  const turns=()=>calls.filter(call=>call.method.startsWith('turn/'));
  await prompt.fill('');
  await pick([photo]);
  const waitRpc=method=>page.waitForResponse(res=>res.url().endsWith('/api/rpc')&&res.request().postDataJSON().method===method);
  const firstSent=waitRpc('turn/start');
  await send.click();
  await firstSent;
  await page.locator('.user-message img').waitFor();
  assert.deepEqual(turns().map(c=>[c.method,c.params.input]),[['turn/start',[imagePart]]]);
  assert.equal(await cards.count(),0);
  await prompt.fill('Read this');
  await pick([note,photo]);
  const mixedSent=waitRpc('turn/start');
  await prompt.press('Enter');
  await mixedSent;
  await page.getByText('Read this',{exact:false}).first().waitFor();
  assert.deepEqual(turns().at(-1).params.input,[{type:'text',text:`Read this\n${mark}`},imagePart]);
  assert.doesNotMatch(await page.locator('#conversation').innerText(),/attachment-|Attached file:/);
  assert.match(await page.locator('#conversation').innerText(),/需求说明.txt/);
  await page.evaluate(()=>window.__codexWebuiDebug.syncTurnSnapshot({id:'active',status:'inProgress',items:[],itemsView:'full'}));
  await pick([photo]);
  assert.equal(await send.getAttribute('data-submit-mode'),'steer');
  const steer=waitRpc('turn/steer');
  await send.click();
  await steer;
  assert.deepEqual(turns().at(-1),{method:'turn/steer',params:{threadId:'first',expectedTurnId:'active',input:[imagePart]}});
  assert.equal(await cards.count(),0);
  // Echoed/history messages and their enlarged images should not print upload paths.
  await page.evaluate(({imagePart,mark})=>window.__codexWebuiDebug.syncTurnSnapshot({
    id:'active',status:'completed',itemsView:'full',items:[{id:'echo',type:'userMessage',content:[
      {type:'text',text:`legacy\n${mark}\nAttached file: "/work/notes.txt"\ncode ${mark}`},imagePart]}]
  }),{imagePart,mark});
  const echoed=page.locator('.user-message').filter({hasText:'legacy'});
  const shown=await echoed.innerText();
  assert.ok(shown.includes('需求说明.txt'));
  assert.ok(shown.includes('Attached file: "/work/notes.txt"'));
  assert.ok(shown.includes(`code ${mark}`));
  assert.equal(shown.split('attachment-').length,2);
  await echoed.locator('img').click();
  assert.doesNotMatch(await page.locator('#imageViewer').innerText(),/attachment-|tmp\//);
  await page.keyboard.press('Escape');
  const before=uploads.length;
  const invalid=[
    {...photo,name:'fake.png',buffer:Buffer.from('bad')},
    {...photo,name:'broken.png',buffer:png.subarray(0,12)},
    {...photo,name:'wrong.jpg',mimeType:'image/jpeg'},
    {...photo,name:'photo.svg',mimeType:'image/svg+xml'},
    {...photo,name:'bad.webp',mimeType:'application/octet-stream',buffer:Buffer.from('bad')},
  ];
  const clearToast=()=>page.evaluate(()=>document.querySelector('#toast').classList.remove('show'));
  for(const bad of invalid){
    await clearToast();
    await page.locator('#composerFileInput').setInputFiles([bad]);
    await page.locator('#toast.show').waitFor();
    assert.equal(await cards.count(),0);
  }
  assert.equal(uploads.length,before);
  // Exercise cumulative caps without writing large files on disk.
  const rejectSizes=async sizes=>{
    await clearToast();
    await page.evaluate(sizes=>{
      const dt=new DataTransfer();
      for(const size of sizes)dt.items.add(new File([new Uint8Array(size)],'cap.bin'));
      const el=document.querySelector('#composerFileInput');el.files=dt.files;el.dispatchEvent(new Event('change'));
    },sizes);
    await page.locator('#toast.show').waitFor();
    assert.equal(await cards.count(),0);
  };
  await rejectSizes([25*1024*1024+1]);
  await rejectSizes([25*1024*1024,1]);
  await rejectSizes(Array(9).fill(1));
  assert.equal(uploads.length,before);
  await pick(Array(8).fill(note));
  await clearToast();
  await page.locator('#composerFileInput').setInputFiles([photo]);
  await page.locator('#toast.show').waitFor();
  assert.equal(await cards.count(),8);
  assert.ok(await page.locator('#composerAttachments').evaluate(el=>el.scrollWidth>el.clientWidth));
  while(await cards.count())await cards.first().locator('.attachment-remove').click();
  await prompt.fill('Keep this text');
  failUpload=true;
  await page.locator('#composerPhotoInput').setInputFiles(photo);
  await cards.first().locator('.attachment-retry').waitFor();
  assert.ok(await send.isDisabled());
  assert.equal(await prompt.inputValue(),'Keep this text');
  const beforeRetry=turns().length;
  await prompt.press('Enter');
  assert.equal(turns().length,beforeRetry);
  failUpload=false;
  await cards.first().locator('.attachment-retry').click();
  await ready();
  failSend=true;
  await send.click();
  await ready();
  await cards.first().waitFor();
  assert.equal(await prompt.inputValue(),'Keep this text');
  assert.equal(await cards.count(),1);
  assert.deepEqual(turns().at(-1).params.input,[{type:'text',text:'Keep this text'},imagePart]);
  assert.ok(await cards.first().locator('img').evaluate(img=>img.naturalWidth>0));
  const open=id=>page.evaluate(id=>window.__codexWebuiDebug.openThread(id),id);
  assert.ok(await open('second'));
  assert.equal(await cards.count(),0);
  assert.equal(await prompt.inputValue(),'');
  await prompt.fill('Second thread');
  await pick([note]);
  assert.ok(await open('first'));
  assert.equal(await prompt.inputValue(),'Keep this text');
  assert.equal(await cards.locator('img').count(),1);
  holdSend=Promise.withResolvers();
  const pending=page.waitForRequest(req=>req.url().endsWith('/api/rpc')&&req.postDataJSON().method==='turn/start');
  await send.click();
  await pending;
  assert.ok(await open('second'));
  holdSend.resolve();holdSend=null;
  await ready();
  assert.equal(await prompt.inputValue(),'Second thread');
  assert.equal(await cards.count(),1);
  assert.match(await cards.first().innerText(),/需求说明.txt/);
  assert.ok(await open('first'));
  assert.equal(await prompt.inputValue(),'Keep this text');
  assert.equal(await cards.locator('img').count(),1);
  failSend=false;
  await send.click();
  await page.locator('.user-message').filter({hasText:'Keep this text'}).waitFor();
  assert.equal(await cards.count(),0);
  assert.equal(await prompt.inputValue(),'');
  const transfer=(kind,files)=>page.evaluate(({kind,files})=>{
    const data=new DataTransfer();
    for(const file of files)data.items.add(new File([Uint8Array.from(file.bytes)],file.name,{type:file.type}));
    const event=kind==='paste'?new ClipboardEvent(kind,{clipboardData:data,bubbles:true,cancelable:true})
      :new DragEvent(kind,{dataTransfer:data,bubbles:true,cancelable:true});
    document.querySelector('#prompt').dispatchEvent(event);
    return event.defaultPrevented;
  },{kind,files:files.map(({buffer,name,mimeType})=>({name,type:mimeType,bytes:[...buffer]}))});
  await page.waitForFunction(()=>!document.querySelector('[data-composer-control=add]').disabled);
  holdUpload=Promise.withResolvers();
  const uploading=page.waitForRequest('**/api/files/upload?*');
  assert.ok(await transfer('drop',[photo]),'desktop file drops are handled');
  await uploading;
  assert.ok(await send.isDisabled());
  assert.ok(await open('second'));
  assert.equal(await cards.locator('img').count(),0);
  await ready();
  assert.ok(await transfer('paste',[note,photo]));
  assert.equal(await prompt.inputValue(),'Second thread');
  holdUpload.resolve();holdUpload=null;
  await ready();
  assert.equal(await cards.count(),3);
  assert.equal(await cards.locator('img').count(),1);
  assert.ok(await open('first'));
  await ready();
  assert.equal(await cards.count(),1);
  assert.equal(await cards.locator('img').count(),1);
  assert.equal(await prompt.inputValue(),'');
  await cards.first().locator('.attachment-remove').click();
  const active = (id,status)=>page.evaluate(({id,status})=>window.__codexWebuiDebug.syncTurnSnapshot({id,status,items:[],itemsView:'full'}),{id,status});
  await active('upload-turn','inProgress');
  holdUpload=Promise.withResolvers();
  await transfer('paste',[photo]);
  await cards.first().waitFor();
  assert.equal(await send.getAttribute('data-submit-mode'),'stop');
  assert.ok(await send.isEnabled(),'interrupt stays available during upload');
  await prompt.fill('wait');
  assert.ok(await send.isDisabled());
  await prompt.fill('');
  const interrupted=waitRpc('turn/interrupt');
  await send.click();
  await interrupted;
  await active('upload-turn','completed');
  holdUpload.resolve();holdUpload=null;
  await ready();
  assert.equal(await cards.count(),1);
  await cards.first().locator('.attachment-remove').click();
  await pick([note]);
  const fileSent=waitRpc('turn/start');
  await send.click();
  await fileSent;
  assert.deepEqual(turns().at(-1).params.input,[{type:'text',text:mark}]);
  assert.doesNotMatch(await page.locator('#conversation').innerText(),/attachment-|Attached file:/);
  await page.waitForFunction(()=>!document.querySelector('[data-composer-control=add]').disabled);
  const plus=page.locator('[data-composer-control=add]');
  await plus.click();
  const lateChooser=page.waitForEvent('filechooser');
  await page.locator('[data-picker=composerPhotoInput]').click();
  const late=await lateChooser;
  assert.ok(await open('third'));
  const previousUploads=uploads.length;
  await late.setFiles([photo]);
  await page.waitForFunction(()=>!document.querySelector('[data-composer-control=add]').disabled);
  assert.equal(await cards.count(),0,'late picker result must not move to another thread');
  assert.equal(uploads.length,previousUploads);
  const encoded=await page.evaluate(()=>['jpeg','webp'].map(ext=>document.createElement('canvas').toDataURL(`image/${ext}`).split(',')[1]));
  const images=[{name:'sample.jpg',mimeType:'image/jpeg',buffer:Buffer.from(encoded[0],'base64')},
    {name:'sample.webp',mimeType:'image/webp',buffer:Buffer.from(encoded[1],'base64')},
    {name:'sample.gif',mimeType:'image/gif',buffer:Buffer.from('R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==','base64')}];
  await active('stale-turn','inProgress');
  await pick([...images,note]);
  await prompt.fill('Mixed');
  const expected=[{type:'text',text:`Mixed\n${mark}`},...images.map(file=>({type:'localImage',path:`/fixture/tmp/attachment-abc123/${file.name}`}))];
  const refused=waitRpc('turn/steer');
  failSend=true;
  await send.click();
  await refused;
  await ready();
  assert.deepEqual(turns().at(-1).params.input,expected);
  assert.equal(await prompt.inputValue(),'Mixed');
  assert.equal(await cards.count(),4);
  failSend=false;staleSteer=true;
  const restarted=waitRpc('turn/start');
  await send.click();
  await restarted;
  assert.deepEqual(turns().slice(-2).map(call=>call.method),['turn/steer','turn/start']);
  assert.deepEqual(turns().at(-1).params.input,expected);
  assert.equal(await cards.count(),0);
  assert.deepEqual(errors,[]);
  console.log('Composer attachment checks passed');
} finally {await browser.close()}
