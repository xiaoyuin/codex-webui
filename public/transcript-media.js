import workerZip from './diagram-worker.gz.b64' with {type:'text'};
import notices from './diagram-notices.txt' with {type:'text'};
import {videoReference,videoExtension} from './video-reference.js';
import styles from './transcript-media.css' with {type:'text'};

const text=(zh,en)=>document.documentElement.lang?.startsWith('zh')?zh:en;
const element=(tag,cls='',label='')=>{const e=document.createElement(tag);e.className=cls;e.textContent=label;return e};
function button(label,run,face=label){const b=element('button','media-action',face);b.type='button';b.title=label;b.setAttribute('aria-label',label);b.onclick=run;return b}
function viewer(kind,title){
 const modal=element('dialog',kind),head=element('div','media-head'),body=element('div','media-body');
 modal.setAttribute('aria-label',title);head.append(element('strong','',title),button(text('关闭','Close'),()=>modal.close(),'×'));modal.append(head,body);document.body.append(modal);
 modal.addEventListener('close',()=>modal.remove(),{once:true});modal.onclick=e=>{if(e.target===modal)modal.close()};modal.showModal();return {modal,head,body};
}
function zoom(src,title){
 const {body,head}=viewer('diagram-viewer',title);const img=element('img');img.src=src;img.alt=title;let scale=1;
 const resize=k=>{scale=Math.max(1,Math.min(8,scale*k));img.style.width=scale*100+'%';img.style.height=scale*100+'%'};
 head.insertBefore(button(text('缩小','Zoom out'),()=>resize(.67),'−'),head.lastChild);
 head.insertBefore(button(text('放大','Zoom in'),()=>resize(1.5),'+'),head.lastChild);
 img.ondblclick=()=>resize(scale>1?0:2);body.append(img);
}
let openPanel;
export function connectVideoPanel(open){openPanel=open}
export function clearVideoPanel(){
 const panel=document.getElementById('videoPanel');
 const video=panel?.querySelector('video');
 if(video){video.onerror=null;video.pause();video.removeAttribute('src');video.load()}
 panel?.replaceChildren();panel?.classList.remove('chat-player');
 const tab=document.getElementById('videoTab');if(tab)tab.hidden=true;
}
function play(url,title){
 if(!openPanel)return;
 clearVideoPanel();
 const panel=document.getElementById('videoPanel');
 const head=element('div','media-head'),body=element('div','media-body');
 panel.classList.add('chat-player');
 const label=element('strong','',title);label.title=title;head.append(label);
 const video=element('video'),status=element('span');
 video.playsInline=true;video.controls=true;video.preload='none';video.setAttribute('aria-label',title);
 status.setAttribute('role','status');status.textContent=text('正在加载视频…','Loading video…');body.append(status,video);
 const speed=element('select','media-action');speed.setAttribute('aria-label',text('播放速度','Playback speed'));
 for(const rate of [.5,.75,1,1.25,1.5,2])speed.add(new Option(`${rate}×`,String(rate),false,rate===1));
 speed.onchange=()=>{video.playbackRate=Number(speed.value)};
 video.onratechange=()=>{if([...speed.options].some(o=>Number(o.value)===video.playbackRate))speed.value=String(video.playbackRate)};
 const download=element('a','media-action',text('下载','Download'));
 download.href=url.href;download.download='';download.rel='noopener noreferrer';
 const local=url.origin===location.origin && url.pathname==='/api/files/download';
 if(local)url.searchParams.set('stream','1');
 else if(url.origin!==location.origin){video.crossOrigin='anonymous';download.target='_blank'}
 head.append(speed,download);panel.append(head,body);openPanel();
 video.onerror=()=>{status.hidden=false;status.textContent=text('无法播放此视频','Video unavailable');video.hidden=true};
 video.onloadedmetadata=()=>{status.hidden=true;if(video.videoHeight)body.style.aspectRatio=`${video.videoWidth}/${video.videoHeight}`};
 video.src=url.href;
 video.play().catch(()=>{if(!video.error)status.hidden=true});
}
function mediaClick(event){
 const e=event.target.closest?.('button.chat-video,a.files-tree-file[download]');if(!e)return;
 const value=e.dataset.playUrl||e.getAttribute('href');if(!value)return;
 let url;try{url=new URL(value,location.origin)}catch{return}
 if(url.origin===location.origin&&url.pathname==='/api/files/download'){
   if(!url.searchParams.get('cwd'))return;
   try{if(!videoExtension(decodeURIComponent(url.searchParams.get('path')||'')))return}catch{return}
 }else if(!videoReference(value)?.host)return;
 event.preventDefault();event.stopPropagation();play(url,e.getAttribute('download')||e.querySelector('span:last-child')?.firstChild?.textContent||text('视频','Video'));
}
// Use a DOM-free parser: neither its layout nor SVG output is installed in
// the signed-in page. The only output is an inert image, or the original code.
let chain=Promise.resolve(),engineSource;
function classicFlow(source){
 const nodes=new Map(), paths=[];
 for(const line of source.split('\n').map(s=>s.trim()).filter(Boolean)){
  const def=line.match(/^([\w.-]+)\s*=>\s*(start|end|operation|inputoutput|subroutine|condition|input|output)\s*:\s*(.+)$/i);
  if(!def){paths.push(line);continue}
  const [,id,kind,label]=def;
  if(nodes.has(id)||/[\[\]{}"<>]/.test(label))throw Error();
  const shape=kind==='condition'?['{','}']:['start','end'].includes(kind)?['([','])']:['[',']'];
  nodes.set(id,`N${nodes.size}${shape[0]}"${label.split('|')[0]}"${shape[1]}`);
 }
 if(!paths.length)throw Error();
 const rows=['flowchart TD',...nodes.values()];
 const ordered=[...nodes.keys()];
 for(const path of paths){
  const steps=path.split('->').map(v=>v.trim().match(/^([\w.-]+)(?:\((yes|no|right|left|top|bottom)(?:,\s*\w+)?\))?$/i));
  if(steps.length<2||steps.some(m=>!m||!nodes.has(m[1])))throw Error();
  for(let i=1;i<steps.length;i++){
   const [,from,label]=steps[i-1];
   rows.push(`N${ordered.indexOf(from)} -->${/^(yes|no)$/i.test(label)?`|${label}|`:''} N${ordered.indexOf(steps[i][1])}`);
  }
 }
 return rows.join('\n');
}
async function draw(kind,source,dark){
 if(kind==='classic')source=classicFlow(source);
 if(!/^(graph|flowchart|stateDiagram(?:-v2)?|sequenceDiagram|classDiagram|erDiagram|xychart(?:-beta)?)\b/i.test(source))throw Error();
 if(!engineSource){
  const bytes=Uint8Array.from(atob(workerZip),c=>c.charCodeAt(0));
  const js=await new Response(new Blob([bytes]).stream().pipeThrough(new DecompressionStream('gzip'))).text();
  engineSource=new Blob([`for(const k of ['fetch','XMLHttpRequest','WebSocket','WebTransport','EventSource','importScripts','Worker'])Object.defineProperty(self,k,{value:undefined});\n`,js,'\n/*\n',notices.replaceAll('*/','* /'),'\n*/'],{type:'text/javascript'});
 }
 const src=URL.createObjectURL(engineSource);let worker,timer;
 try{
  worker=new Worker(src);
  const svg=await new Promise((resolve,reject)=>{
   timer=setTimeout(()=>reject(Error('Diagram timed out')),6000);
   worker.onmessage=e=>resolve(e.data);worker.onerror=()=>reject(Error('Diagram unavailable'));
   worker.postMessage({source,dark});
  });
  if(typeof svg!=='string'||svg.length>3000000||!svg.startsWith('<svg ')||/<(?:script|image|iframe|foreignObject|use|object|embed|a)\b|\son\w+=|\bhref\s*=|@import|url\(\s*[^#]/i.test(svg))throw Error();
  return 'data:image/svg+xml;charset=utf-8,'+encodeURIComponent(svg);
 }finally{clearTimeout(timer);worker?.terminate();URL.revokeObjectURL(src)}
}
const rendered=new Map(),sourceOpen=new WeakMap();
function preview(pre){
 const code=pre.firstElementChild;if(!code||code.tagName!=='CODE'||pre.closest('.diagram-card'))return;
 const language=code.className.replace(/^language-/,'').toLowerCase();if(!['flow','flowchart','flowchart.js','mermaid','mmd'].includes(language))return;
 const source=code.textContent.trim();if(!source||source.length>24000||source.split('\n').length>500||/(^\s*---|%%\s*\{|\b(?:click|href|callback|javascript|url|linkStyle|classDef)\b|<\s*\/?[a-z][^>]*>|:\/\/|:>|\x00|__proto__|\bprototype\b|\bconstructor\b)/im.test(source.replace(/<br\s*\/?>/gi,' ')))return;
 const kind=language.startsWith('flow')&&/^\s*[\w.-]+\s*=>/m.test(source)?'classic':'mermaid';
 const name=kind==='classic'?'Flowchart':'Mermaid';const dark=matchMedia('(prefers-color-scheme:dark)').matches;
 const token=kind+dark+source,root=pre.closest('.message-text')||pre.parentElement;
 const run=async()=>{
  if(!pre.isConnected||pre.closest('.diagram-card'))return;
  try{
   const src=rendered.get(token)||await draw(kind,source,dark);if(!src)return;
   if(rendered.size>=12)rendered.delete(rendered.keys().next().value);rendered.set(token,src);
   if(!pre.isConnected||!pre.contains(code)||code.textContent.trim()!==source)return;
   const card=element('div','diagram-card'),head=element('div','media-head'),img=element('img','diagram-image');img.src=src;img.alt=name;img.tabIndex=0;img.setAttribute('role','button');img.onclick=()=>zoom(src,name);img.onkeydown=e=>{if(e.key==='Enter')zoom(src,name)};
   const toggle=button('',()=>{sourceOpen.set(root,pre.hidden?source:null);update()});
   function update(){const show=sourceOpen.get(root)===source;toggle.textContent=show?text('图表','Diagram'):text('源码','Source');toggle.setAttribute('aria-label',show?text('查看图表','Show diagram'):text('查看源码','Show source'));pre.hidden=!show;img.hidden=show}
   head.append(element('strong','',name),toggle,button(text('放大图表','Expand diagram'),()=>zoom(src,name),'⤢'));
   pre.replaceWith(card);card.append(head,img,pre);update();
  }catch{rendered.set(token,null);if(rendered.size>12)rendered.delete(rendered.keys().next().value)}
 };
 if(rendered.has(token)&&!rendered.get(token))return;
 chain=chain.then(run,run);
}
export function installTranscriptMedia(){
 const style=element('style','',styles);document.head.append(style);document.addEventListener('click',mediaClick,true);
 const scan=node=>{if(node.nodeType!==1||node.closest('.diagram-card'))return;if(node.matches('pre'))preview(node);else node.querySelectorAll('pre').forEach(preview)};
 const observer=new MutationObserver(records=>{for(const rec of records)for(const node of rec.addedNodes)scan(node)});
 observer.observe(document.body,{childList:true,subtree:true});scan(document.body);
}
