import { DEFAULT_TURN_PAGE_SIZE, applyComposerSuggestion, createLatestRequestGate, filterAppModels, getComposerAutocomplete, resolveComposerPlaceholder, selectModelState } from './ui-core.js';
import { setImageThreadProvider, agentMessageText, localDownloadUrl, renderAssistantMarkdown, renderFileMarkdown, renderItemImages } from './rendering.js';
import { attachmentLimit, prepareAttachment, describeFile, uploadAttachment, turnInput, displayAttachmentText, displayAttachmentPreview, uploadName } from './attachments.js';
import { connectVideoPanel, clearVideoPanel } from './transcript-media.js';
import { codexIcon, hydrateCodexIcons } from './codex-icons.js';
import { codexInterfaceMark } from './codex-brand.js';
import { createDomI18n, createI18n } from './i18n.js';
import { buildApprovalModel, createReviewPreferences, parseUnifiedDiff, permissionRows, splitDiffHunk, summarizeActivity, unifiedDiffFromFileChanges } from './codex-surfaces.js';
import { browserSandboxFor, normalizeBrowserUrl } from './browser-panel.js';
import { NO_ACTIVE_TURN, THREAD_ACTIVE_WRITER, THREAD_NOT_FOUND, bridgeErrorCode, createBridgeError, threadInputErrorMessage } from './bridge-errors.js';
import { beginPending, endPending, reducedMotion, revealScene } from './ui-motion.js';
import lottie from 'lottie-web/build/player/lottie_light.js';
import { Terminal } from '@xterm/xterm';
import { FitAddon } from '@xterm/addon-fit';
globalThis.__renderAssistantMarkdown = renderAssistantMarkdown;
const $ = (s) => document.querySelector(s);
const i18n=globalThis.__codexWebuiI18n||createI18n();
globalThis.__codexWebuiI18n=i18n;
globalThis.__codexWebuiDomI18n=globalThis.__codexWebuiDomI18n||createDomI18n(i18n);
const t=(message,values)=>i18n.t(message,values);
const state = { ws:null, events:null, transport:'connecting', wsFallbackTimer:null, rpcId:1, pending:new Map(), threads:[], active:null, models:[], selectedModel:'', workspaceContext:null, projectless:false, composerMode:'local', planMode:false, permissionMode:'default', permissionProfiles:[], permissionVisibility:{autoReview:true,fullAccess:localStorage.getItem('codex-webui-permission-full-access')!=='false'}, goalMode:false, backgroundAgentsVisible:false, cloudStartingState:null, placeholderText:null, composerMentions:[], turnWindow:null, tokenUsage:new Map(), items:new Map(), turns:new Map(), activities:new Map(), activityItems:new Map(), sideTasks:new Map(), dividers:new Map(), changes:new Map(), requestCards:new Map(), motion:new Map(), turnDiffs:new Map(), activeReview:null, account:null, connected:false, config:{home:'',defaultCwd:'',projectless:false} };
let projectRows=[],projectRequest=0,projectAnchor=null,selectedProjectId=null,knownProjects=[];
const reviewPreferences=createReviewPreferences(JSON.parse(localStorage.getItem('codex-webui-review-preferences')||'{}'));
let reviewPatchState='undo';
let sidePanelReturnFocus=null,summaryPanelReturnFocus=null,imageViewerReturnFocus=null;

function confirmFullAccess(){
  const dialog=$('#fullAccessDialog');
  if(dialog.open)return Promise.resolve(false);
  dialog.returnValue='';
  return new Promise(resolve=>{
    dialog.addEventListener('close',()=>resolve(dialog.returnValue==='confirm'),{once:true});
    dialog.showModal();
  });
}
const settingsCompact=matchMedia('(max-width:480px), (pointer:coarse) and (max-width:960px) and (max-height:540px)');
let settingsMobileLayout=settingsCompact.matches;
const createTerminalState=(hostId,panelId)=>({hostId,panelId,term:null,fit:null,ws:null,resizeObserver:null,reconnectTimer:null});
const terminalStates={side:createTerminalState('sideTerminalHost','sidePanel')};
const browserState={history:[],index:-1,loadTimer:null,loadRequest:0};
const accountRequestGate=createLatestRequestGate();
const accountUsageRequestGate=createLatestRequestGate();
let accountUsage=null;
let accountUsageRefreshTimer;
const workspaceContextRequestGate=createLatestRequestGate();
const permissionProfileRequestGate=createLatestRequestGate();
const threadNavigationRequestGate=createLatestRequestGate();
const autocompleteState={match:null,items:[],selected:0,requestId:0,message:''};
const ACTIVE_THREAD_STORAGE_KEY='codex-webui-active-thread';
const SIDEBAR_PROJECT_EXPANSION_KEY='codex-webui-sidebar-project-expansion';
const sidebarActiveTurns=new Map();
const sidebarProjectExpansion=(()=>{try{return JSON.parse(localStorage.getItem(SIDEBAR_PROJECT_EXPANSION_KEY)||'{}')}catch{return{}}})();
const ACTIVE_THREAD_SYNC_ACTIVE_MS=800,ACTIVE_THREAD_SYNC_IDLE_MS=2400,THREAD_LIST_POLL_MS=15000;
let activeThreadSyncTimer=null,activeThreadSyncGeneration=0,activeThreadSyncPromise=null,activeThreadSyncPromiseGeneration=-1,activeThreadSyncSignature='',threadListTimer=null,threadListInFlight=false,threadListSignature='';

const icons = {
  chevron:codexIcon('chevronRight','activity-chevron'),
  terminal:codexIcon('terminal'),
  file:codexIcon('file'),
  search:codexIcon('search'),
  tool:codexIcon('wrench'),
  check:codexIcon('check'),
};
hydrateCodexIcons();
$('#emptyCodexMark').innerHTML=codexInterfaceMark('empty-codex-mark');

const WS_CONNECT_TIMEOUT_MS=5000;
function transportSwitchError(){const error=new Error('Bridge transport changed');error.silentTransportSwitch=true;return error}
function clearWsFallbackTimer(){clearTimeout(state.wsFallbackTimer);state.wsFallbackTimer=null}
function rejectWebSocketPending(){for(const pending of state.pending.values())pending.reject(transportSwitchError());state.pending.clear()}
function rpcError({error,code}){
  const failure=createBridgeError(error||'Codex bridge request failed',code);
  // The legacy display classifier also maps generic store conflicts to active writer.
  failure.serverCode=code||error?.code;
  return failure;
}
async function postBridge(path,payload){const response=await fetch(path,{method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify(payload),cache:'no-store'}),data=await response.json().catch(()=>({}));if(!response.ok)throw rpcError(data);return data}
function connectSse(){
  if(state.events)return;
  state.transport='sse';state.connected=false;setStatus('connecting','Connecting to Codex');syncTurnWorkingIndicator();
  const events=new EventSource('/api/events');state.events=events;
  events.onmessage=event=>{try{handle(JSON.parse(event.data))}catch{}};
  events.onerror=()=>{
    if(state.events!==events)return;
    state.connected=false;setStatus('connecting','Connecting to Codex');syncTurnWorkingIndicator();
    if(events.readyState===EventSource.CLOSED){
      events.close();state.events=null;
      setTimeout(()=>{if(!state.events&&!state.ws)connectSse()},3500);
    }
  };
}
function fallbackToSse(ws){
  if(state.transport==='sse'||(ws&&state.ws!==ws))return;
  clearWsFallbackTimer();rejectWebSocketPending();state.connected=false;
  if(ws){ws.onopen=ws.onmessage=ws.onerror=ws.onclose=null;try{ws.close()}catch{}}
  state.ws=null;connectSse();
}
function connect(bridge){
  if(state.transport==='sse'||state.ws)return;
  const proto=location.protocol==='https:'?'wss:':'ws:';
  let ws;
  try{ws=bridge?.socket??new WebSocket(`${proto}//${location.host}/ws`)}catch{fallbackToSse();return}
  state.transport='ws';state.ws=ws;
  const fallback=()=>fallbackToSse(ws);
  state.wsFallbackTimer=setTimeout(fallback,WS_CONNECT_TIMEOUT_MS);
  ws.onopen=()=>{if(state.ws===ws)setStatus('connecting','Connecting to Codex')};
  ws.onmessage=(event)=>{if(state.ws!==ws)return;try{const message=JSON.parse(event.data);clearWsFallbackTimer();handle(message)}catch{fallback()}};
  ws.onerror=fallback;ws.onclose=fallback;
  if(ws.readyState>=WebSocket.CLOSING){fallback();return}
  for(const event of bridge?.pending??[])ws.onmessage?.(event);
}
function rpc(method,params={}){
  const id=state.rpcId++;
  if(state.transport==='sse')return postBridge('/api/rpc',{id,method,params}).then(message=>{if(message.type!=='rpc/result')throw rpcError(message);return message.result});
  if(state.ws?.readyState===WebSocket.OPEN){try{state.ws.send(JSON.stringify({type:'rpc',id,method,params}));return new Promise((resolve,reject)=>state.pending.set(id,{resolve,reject}))}catch{fallbackToSse(state.ws);return Promise.reject(transportSwitchError())}}
  return Promise.reject(transportSwitchError());
}
function respondToCodex(requestId,result,error){
  if(state.transport==='sse')return postBridge('/api/codex/respond',{requestId,result,error});
  if(state.ws?.readyState===WebSocket.OPEN){try{state.ws.send(JSON.stringify(error?{type:'codex/error',requestId,error}:{type:'codex/response',requestId,result}));return Promise.resolve()}catch{fallbackToSse(state.ws);return Promise.reject(transportSwitchError())}}
  return Promise.reject(transportSwitchError());
}
function handle(message){
  if(message.type==='host/access/changed'){
    if(message.mode==='full-access'&&message.threadId&&!reviewerRequests.has(message.threadId)){
      const needsConfirmation=message.webFullConfirmationRequired===true||state.active?.webFullConfirmationRequired===true||state.permissionMode!=='full-access';
      applyThreadAccess(message.threadId,'full-access',needsConfirmation);
    }
    return;
  }
  if(message.type==='host/reviewer/changed'){
    if(message.threadId&&!reviewerRequests.has(message.threadId)&&['auto_review','user'].includes(message.reviewer)){
      applyThreadAccess(message.threadId,message.reviewer==='auto_review'?'guardian-approvals':'default');
    }
    return;
  }
  if(message.type==='pong'){clearTimeout(wakeTimer);return}
  if(message.type==='bridge/status'){
    if(message.status!=='connected')for(const [id,job] of compactionRequests)dropCompaction(id,job);
    if(message.status==='connected'){const shouldLoad=!state.connected;state.connected=true;setStatus('connected','Codex connected');if(shouldLoad){syncTurnWorkingIndicator();loadInitial();if(state.active)refreshVisibleTask();requestTaskNotifyPermission()}}
    else{state.connected=false;setStatus('connecting','Connecting to Codex');syncTurnWorkingIndicator()}
    return;
  }
  if(message.type==='rpc/result'||message.type==='rpc/error'){
    const p=state.pending.get(message.id);if(!p)return;state.pending.delete(message.id);
    message.type==='rpc/result'?p.resolve(message.result):p.reject(rpcError(message));return;
  }
  if(message.type==='codex/notification') onNotification(message.payload.method,message.payload.params||{});
  if(message.type==='codex/request'){pendingRevision++;onServerRequest(message.payload)}
}
function setStatus(kind,text){
  const hint=$('#bridgeStatus');
  if(kind==='connecting'){
    if(hint.getAttribute('aria-busy')!=='true')beginPending(hint);
  }else endPending(hint);
  hint.textContent=kind==='connected'?'':t(text||kind);
  $('#statusDot').className='status-dot'+(kind==='connected'?' connected':kind==='error'?' error':'');
  $('#statusText').textContent=t(text||kind);
}
async function loadInitial(refreshAccount=false){
  loadAccount(refreshAccount);
  rpc('host/projects',{}).then(({choices})=>{
    if(!Array.isArray(choices))return;
    knownProjects=choices;
    if(!state.active&&!state.projectless){
      const found=choices.find(x=>x.roots.includes(currentComposerCwd()));
      if(found){selectedProjectId=found.id;$('#projectName').textContent=found.name;syncProjectControl()}
    }
  }).catch(()=>{});
  const remembered=localStorage.getItem(ACTIVE_THREAD_STORAGE_KEY);
  const restore=!state.active&&remembered&&!$('#prompt').value&&!attachments.length?openThread(remembered):null;
  const list=$('#threadList'),modelButton=$('#modelButton');
  const finishList=beginPending(list),finishModels=beginPending(modelButton);
  if(!state.models.length)$('#modelLabel').textContent=t('Loading models…');
  try{
    await Promise.all([
      restore,
      nativeHistory().then(()=>{
        scheduleThreadListRefresh();
      }).catch(error=>{
        const placeholder=list.querySelector('.startup-pending');
        if(placeholder&&!error?.silentTransportSwitch){placeholder.classList.remove('startup-pending');placeholder.textContent=t('Could not load chats')}
        throw error;
      }).finally(finishList),
      rpc('model/list',{limit:200}).then(result=>{
        state.models=filterAppModels(result.data||[]);
        renderModels();
      }).finally(()=>{finishModels();if(!state.models.length)syncModelLabel()}),
      loadPermissionProfiles()
    ]);
  }catch(e){if(!e?.silentTransportSwitch)toast(e.message);}
}
async function loadAccount(refresh=false){
  const requestId=accountRequestGate.next();
  accountUsageRequestGate.next();
  clearTimeout(accountUsageRefreshTimer);
  accountUsage=null;
  renderAccountUsage();
  try{const response=await fetch(`/api/account${refresh?'?refresh=1':''}`,{cache:'no-store'}),account=await response.json();if(!response.ok)throw new Error(account.error||'Cannot load account');if(!accountRequestGate.isCurrent(requestId))return;renderAccount(account);loadAccountUsage()}catch{if(accountRequestGate.isCurrent(requestId))renderAccount({displayName:null,avatarUrl:null,planType:null,initials:'?'})}
}
async function loadAccountUsage(){
  if(!state.connected||state.account?.type!=='chatgpt')return;
  const requestId=accountUsageRequestGate.next();
  try{
    const usage=await rpc('account/rateLimits/read');
    if(!accountUsageRequestGate.isCurrent(requestId)||state.account?.type!=='chatgpt')return;
    accountUsage=usage?.rateLimitsByLimitId?.codex??usage?.rateLimits;
    renderAccountUsage();
  }catch{/* Usage may be unavailable for this account or app-server version. */}
}
function scheduleAccountUsageRefresh(){
  clearTimeout(accountUsageRefreshTimer);
  accountUsageRefreshTimer=setTimeout(loadAccountUsage,500);
}
function renderAccountUsage(){
  const usage=$('#sidebarUsage');
  const windows=state.account?.type==='chatgpt'?[accountUsage?.primary,accountUsage?.secondary]:[];
  let hasUsage=false;
  for(const row of usage.children){
    const window=windows.find(item=>item?.windowDurationMins===Number(row.dataset.duration));
    row.hidden=!Number.isFinite(window?.usedPercent);
    if(row.hidden)continue;
    hasUsage=true;
    const remaining=Math.max(0,Math.min(100,100-window.usedPercent));
    const value=new Intl.NumberFormat(document.documentElement.lang,{style:'percent',maximumFractionDigits:1}).format(remaining/100);
    row.querySelector('.sidebar-usage-value').textContent=value;
    row.title=t('{window}: {percent} remaining',{window:t(row.dataset.label),percent:value});
  }
  usage.hidden=!hasUsage;
}
function renderAccount(account){
  state.account=account;
  const displayName=account?.displayName?.trim()||t('Settings'),initials=account?.initials?.trim()||'?',type=account?.type||'unknown',plan=account?.planType?`${account.planType.charAt(0).toUpperCase()}${account.planType.slice(1)} plan`:type==='apiKey'?t('API key mode'):type==='amazonBedrock'?'Amazon Bedrock':'';
  const profileMenuAvailable=type==='chatgpt';
  $('#accountName').textContent=displayName;$('#accountMenuName').textContent=displayName;$('#settingsAccountName').textContent=displayName;$('#accountFooterMeta').textContent='';$('#accountMenuSubtitle').textContent=plan;$('#settingsAccountMeta').textContent=plan||t('Codex account');
  $('#accountButton').setAttribute('aria-label',profileMenuAvailable?'Open profile menu':'Open settings');
  const avatarUrl=profileMenuAvailable&&typeof account?.avatarUrl==='string'&&account.avatarUrl.startsWith('/api/account/avatar')?account.avatarUrl:'',profileAvatars=[$('#accountMenuAvatar'),$('#settingsAccountAvatar')],footerAvatar=$('#accountAvatar'),profileAvatarClass=avatar=>`account-avatar${avatar.id==='accountMenuAvatar'?' account-menu-avatar':''}`;for(const avatar of profileAvatars){avatar.dataset.imageUrl=avatarUrl;avatar.className=`${profileAvatarClass(avatar)} account-initials`;avatar.textContent=initials}
  if(profileMenuAvailable){footerAvatar.dataset.imageUrl=avatarUrl;footerAvatar.className='account-avatar account-initials';footerAvatar.textContent=initials;profileAvatars.unshift(footerAvatar)}else{footerAvatar.dataset.imageUrl='';footerAvatar.className='account-avatar account-settings-icon';footerAvatar.innerHTML=codexIcon('wrench')}
  if(avatarUrl){const image=new Image;image.alt='';image.src=`${avatarUrl}?v=${Date.now()}`;image.onload=()=>{for(const avatar of profileAvatars){if(avatar.dataset.imageUrl!==avatarUrl)continue;avatar.className=profileAvatarClass(avatar);avatar.replaceChildren(image.cloneNode())}};image.onerror=()=>{for(const avatar of profileAvatars){if(avatar.dataset.imageUrl!==avatarUrl)continue;avatar.className=`${profileAvatarClass(avatar)} account-initials`;avatar.textContent=initials}}}
  if(!profileMenuAvailable)toggleAccountMenu(false);
  const apiMode=!profileMenuAvailable;$('#accountProfile').hidden=apiMode;$('#accountUsage').hidden=apiMode;$('#accountLogout').hidden=apiMode;
  const accountSettingsPage=$('[data-settings-page="profile"]');if(accountSettingsPage){accountSettingsPage.dataset.settingsAvailable=String(!apiMode);if(apiMode&&accountSettingsPage.classList.contains('active'))setSettingsPage('general-settings');filterSettingsNavigation($('#settingsSearch')?.value||'')}
  syncPermissionSettings();syncPermissionControl();
}
function toggleAccountMenu(force){const menu=$('#accountMenu'),open=force??menu.hidden;menu.hidden=!open;$('#accountButton').setAttribute('aria-expanded',String(open))}
const settingsPageAliases={general:'general-settings',account:'profile',keyboard:'keyboard-shortcuts'};
const settingsPages={
  'general-settings':{title:'General'},appearance:{title:'Appearance',rows:[['Theme','System'],['Language','System default'],['Interface scale','Default']]},agent:{title:'Configuration'},profile:{title:'Profile'},'keyboard-shortcuts':{title:'Keyboard shortcuts'},
  'plugins-settings':{title:'Plugins',rows:[['Installed plugins','None'],['Plugin sources','Not configured']]},'skills-settings':{title:'Skills',rows:[['Installed skills','Not configured']]},'browser-use':{title:'Browser',rows:[['Browser access','Not configured'],['Network access','Inherited from permissions']]},'computer-use':{title:'Computer use',rows:[['Computer use','Not configured']]},
  connections:{title:'Connections',rows:[['Connected services','None']]},'cloud-settings':{title:'Cloud preferences',rows:[['Diff view','Unified'],['Branch format','Default']]},'cloud-environments':{title:'Cloud environments',rows:[['Environments','None']]},'code-review':{title:'Code review',rows:[['Review instructions','Not configured']]},'git-settings':{title:'Git',rows:[['Git integration','System default']]},'hooks-settings':{title:'Hooks',rows:[['Configured hooks','None']]},worktrees:{title:'Worktrees',rows:[['Worktree behavior','Default']]},'data-controls':{title:'Archived chats',rows:[['Archived chats','None']]},
};
function normalizeSettingsPage(page='general-settings'){const candidate=settingsPageAliases[page]||page;return settingsPages[candidate]?candidate:'general-settings'}
function settingsRoutePage(pathname=location.pathname){const match=pathname.match(/^\/settings(?:\/([^/]+))?\/?$/);return match?(match[1]?normalizeSettingsPage(match[1]):'index'):null}
function settingsPlaceholderRows(page){if(page==='agent')return[['Model',modelDisplay(selectedModel())],['Reasoning effort',reasoningLabel($('#effortSelect').value)],['Approval',selectedPermission().label],['Web search','Automatic']];return settingsPages[page]?.rows||[]}
function renderSettingsPlaceholder(page){const definition=settingsPages[page],title=$('#settingsPlaceholderTitle'),description=$('#settingsPlaceholderDescription'),rows=$('#settingsPlaceholderRows');title.textContent=t(definition.title);description.hidden=true;description.textContent='';rows.replaceChildren();for(const [label,value] of settingsPlaceholderRows(page)){const row=document.createElement('div');row.className='settings-row settings-readonly-row';const copy=document.createElement('span'),strong=document.createElement('strong'),status=document.createElement('span');strong.textContent=t(label);copy.append(strong);status.textContent=t(value);row.append(copy,status);rows.append(row)}}
function setSettingsPage(page='general-settings',{updateRoute=true}={}){const previous=$('#settingsContent').dataset.page;const selected=normalizeSettingsPage(page),contentPage=['general-settings','profile','keyboard-shortcuts'].includes(selected)?selected:'placeholder';for(const button of document.querySelectorAll('[data-settings-page]'))button.classList.toggle('active',button.dataset.settingsPage===selected);for(const content of document.querySelectorAll('[data-settings-content]'))content.hidden=content.dataset.settingsContent!==contentPage;if(contentPage==='placeholder')renderSettingsPlaceholder(selected);$('#settingsPageTitle').textContent=t(settingsPages[selected].title);$('#settingsContent').dataset.page=selected;if(previous!==selected)revealScene(document.querySelector(`[data-settings-content="${contentPage}"]`),'forward');$('#settingsContent')?.scrollTo({top:0});if(updateRoute&&settingsRoutePage())history.replaceState({...history.state,codexWebuiSettings:true},'',`/settings/${selected}`)}
function filterSettingsNavigation(query=''){const normalized=query.trim().toLocaleLowerCase(),clear=$('#clearSettingsSearch');let visible=0;if(clear)clear.hidden=!normalized;for(const group of document.querySelectorAll('[data-settings-group]')){let groupVisible=0;for(const button of group.querySelectorAll('[data-settings-page]')){const available=button.dataset.settingsAvailable!=='false',matches=!normalized||button.textContent.toLocaleLowerCase().includes(normalized);button.hidden=!available||!matches;if(!button.hidden){groupVisible++;visible++}}group.hidden=groupVisible===0}$('#settingsNavEmpty').hidden=visible!==0}
function clearSettingsSearch(){const input=$('#settingsSearch');input.value='';filterSettingsNavigation();input.focus()}
function showSettingsMobileNavigation(){
  if(history.state?.settingsFromList){history.back();return}
  history.replaceState({...history.state,codexWebuiSettings:true},'','/settings');
  showSettings('index',{updateRoute:false});
}
function syncSettingsResponsiveLayout(){
  const mobile=settingsCompact.matches;if(mobile===settingsMobileLayout)return;
  settingsMobileLayout=mobile;const dialog=$('#settingsDialog');
  if(dialog.open)dialog.dataset.mobilePage=String(mobile&&settingsRoutePage()!=='index');
}
function hideSettings(){const dialog=$('#settingsDialog');if(dialog.open)dialog.close();document.body.classList.remove('settings-open')}
function closeSettings(){if(history.state?.settingsFromList){history.go(settingsCompact.matches?-1:-2);return}if(settingsRoutePage()){if(typeof history.state?.codexSettingsReturnPath==='string'){history.back();return}history.replaceState({},'','/');hideSettings();return}hideSettings()}
$('#closeSettingsNav').onclick=closeSettings;$('#settingsMobileBack').onclick=showSettingsMobileNavigation;for(const button of document.querySelectorAll('.settings-page .settings-mobile-back'))button.onclick=showSettingsMobileNavigation;$('#settingsSearch').oninput=event=>filterSettingsNavigation(event.currentTarget.value);$('#clearSettingsSearch').onclick=clearSettingsSearch;$('#settingsSearch').onkeydown=event=>{if(event.key==='Escape'&&event.currentTarget.value){event.preventDefault();clearSettingsSearch()}};addEventListener('resize',syncSettingsResponsiveLayout);addEventListener('popstate',()=>{const page=settingsRoutePage();if(page){showSettings(page,{updateRoute:false});return}hideSettings()});
function showSettings(page='general-settings',{updateRoute=true}={}){toggleAccountMenu(false);syncPermissionSettings();$('#settingsPermissionValue').textContent=t(selectedPermission().label);$('#settingsProjectValue').textContent=state.projectless?t('No project'):shortPath(state.active?.cwd||$('#projectPath').textContent);const dialog=$('#settingsDialog'),mobile=settingsCompact.matches;
  const listing=page==='index',back=dialog.open&&listing&&mobile;
  if(!back){$('#settingsSearch').value='';$('#settingsNavScroll').scrollTop=0}
  filterSettingsNavigation($('#settingsSearch').value);
  if(!back)setSettingsPage(listing?'general-settings':page,{updateRoute:updateRoute&&!listing});
  settingsMobileLayout=mobile;dialog.dataset.mobilePage=String(mobile&&!listing);
  if(!dialog.open)dialog.show();document.body.classList.add('settings-open');
  if(back)revealScene(dialog.querySelector('.settings-nav'),'back');
  requestAnimationFrame(()=>{
    if(!dialog.open)return;
    const target=mobile&&!listing?dialog.querySelector('[data-settings-content]:not([hidden]) .settings-mobile-back'):$('#closeSettingsNav');
    target?.focus({preventScroll:true});
  });
}
function openSettings(page){
  const selected=!page&&settingsCompact.matches?'index':normalizeSettingsPage(page),current=settingsRoutePage();
  const path=selected==='index'?'/settings':`/settings/${selected}`;
  if(!current)history.pushState({codexWebuiSettings:true,codexSettingsReturnPath:location.pathname+location.search+location.hash},'',path);
  else if(current!==selected)history.replaceState({...history.state,codexWebuiSettings:true},'',path);
  showSettings(selected,{updateRoute:false});
}
function reasoningLabel(value){return String(value??'')}
function modelDisplay(model,stripPrefix=false){const value=String(model?.displayName||model?.model||state.selectedModel||'Select model').trim();if(!stripPrefix)return value;return value.replace(/^GPT-/i,'').trim()||value}
function selectedModel(){return state.models.find(x=>x.model===state.selectedModel)}
function renderModels(){
  const thread=state.active;
  const draftModel=thread?null:localStorage.getItem('codex-webui-native-model');
  const selection=selectModelState(state.models,draftModel);
  const previous=$('#effortSelect').value;
  const keepChoice=modelOverride&&state.selectedModel;
  state.selectedModel=keepChoice||thread?.model||selection.model;
  const preferred=(effortOverride||keepChoice)?previous:thread?thread.reasoningEffort:selection.effort;
  updateEfforts(preferred,Boolean(thread));
  syncModelLabel();
  if($('#modelMenu').hidden)renderModelMenuMain();
}
function chooseModel(model,keepOpen=false){modelOverride=true;const previous=$('#effortSelect').value;state.selectedModel=model;if(!state.active)localStorage.setItem('codex-webui-native-model',model);updateEfforts(previous,Boolean(state.active));syncModelLabel();if(keepOpen)renderModelMenuMain();else closeModelMenu();toast(`Model: ${modelDisplay(selectedModel())}`)}
function syncEffortLabel(){
  const label=$('#effortLabel');
  label.setAttribute('data-i18n-ignore','');
  label.textContent=reasoningLabel($('#effortSelect').value);
}
function syncModelLabel(){const model=selectedModel();$('#modelLabel').textContent=modelDisplay(model,!compactWidth.matches);$('#modelButton').title=[state.selectedModel,$('#effortSelect').value].filter(Boolean).join(' · ');syncEffortLabel()}
function updateEfforts(preferred,session=false){
  const model=selectedModel(),effort=$('#effortSelect');effort.innerHTML='';
  const supported=model?.supportedReasoningEfforts||[{reasoningEffort:'medium'}],values=supported.map(item=>item.reasoningEffort).filter(Boolean),saved=session?null:localStorage.getItem(`codex-webui-effort:${state.selectedModel}`);
  if(session&&!modelOverride&&preferred&&!values.includes(preferred))values.push(preferred);
  const selected=[saved,preferred,model?.defaultReasoningEffort,values[0],'medium'].find(value=>values.includes(value))||'medium';
  for(const value of values.length?values:['medium']){const option=document.createElement('option');option.value=value;option.textContent=value;option.selected=value===selected;effort.append(option)}
  syncEffortLabel();
}
function contextUsageValue(tokenUsage){const contextWindow=Number(tokenUsage?.modelContextWindow),totalTokens=Number(tokenUsage?.last?.totalTokens);if(!Number.isFinite(contextWindow)||contextWindow<=0||!Number.isFinite(totalTokens)||totalTokens<0)return null;const usedTokens=Math.min(totalTokens,contextWindow),percent=usedTokens/contextWindow*100;return Number.isFinite(percent)?{percent,usedTokens,contextWindow,remainingTokens:Math.max(contextWindow-usedTokens,0)}:null}
function renderContextUsage(){const indicator=$('#contextUsage'),usage=state.active?.id?contextUsageValue(state.tokenUsage.get(state.active.id)):null;if(!indicator)return;if(!usage){indicator.hidden=true;indicator.removeAttribute('data-tooltip');return}const percent=Math.max(0,Math.min(usage.percent,100)),rounded=Math.round(percent),remaining=Math.max(0,100-rounded),usedThousands=Math.round(usage.usedTokens/1000),windowThousands=Math.round(usage.contextWindow/1000),status=rounded>=50?`${rounded}% full`:`${rounded}% used (${remaining}% left)`;indicator.hidden=false;indicator.style.setProperty('--context-percent',String(percent));indicator.setAttribute('aria-label',`Context usage: ${rounded}%`);indicator.dataset.tooltip=`Context window:\n${status}\n${usedThousands}k / ${windowThousands}k tokens used`}
function menuTitle(text,back=false){return `<div class="model-menu-title-row">${back?`<button type="button" class="model-menu-back" id="modelMenuBack" aria-label="Back">${codexIcon('chevronLeft')}</button>`:''}<div class="model-menu-title">${escapeHtml(text)}</div></div>`}
function renderModelMenuMain(){const menu=$('#modelMenu'),model=selectedModel(),effort=$('#effortSelect');menu.innerHTML=`<div class="model-menu-view model-menu-view-main">${menuTitle('Reasoning')}<div class="model-menu-list" data-model-menu-efforts></div><div class="model-menu-separator"></div><button type="button" class="model-submenu-button" id="modelSubmenuButton"><span>Model</span><span class="model-submenu-value">${escapeHtml(modelDisplay(model))}</span>${codexIcon('chevronRight')}</button></div>`;const list=menu.querySelector('[data-model-menu-efforts]');for(const option of effort.options){const button=document.createElement('button');button.type='button';button.className='model-effort-row';button.dataset.value=option.value;button.setAttribute('aria-checked',String(option.selected));button.innerHTML=`<span data-i18n-ignore>${escapeHtml(option.value)}</span><span class="model-check">${option.selected?codexIcon('check'):''}</span>`;button.onclick=()=>chooseEffort(option.value);list.append(button)}menu.querySelector('#modelSubmenuButton').onclick=renderModelSubmenu}
function renderModelSubmenu(){const menu=$('#modelMenu');menu.innerHTML=`<div class="model-menu-view model-menu-view-models">${menuTitle('Model',true)}<div class="model-menu-list model-list"></div></div>`;menu.querySelector('#modelMenuBack').onclick=renderModelMenuMain;const list=menu.querySelector('.model-list');for(const model of state.models){const button=document.createElement('button');button.type='button';button.className='model-option';button.role='menuitemradio';button.dataset.model=model.model;button.setAttribute('aria-checked',String(model.model===state.selectedModel));button.innerHTML=`<span class="model-option-copy"><strong>${escapeHtml(modelDisplay(model))}</strong>${model.description?`<small>${escapeHtml(model.description)}</small>`:''}</span><span class="model-check">${model.model===state.selectedModel?codexIcon('check'):''}</span>`;button.onclick=()=>chooseModel(model.model);list.append(button)}}
function chooseEffort(value){effortOverride=true;const effort=$('#effortSelect');if(![...effort.options].some(option=>option.value===value))return;effort.value=value;syncModelLabel();if(!state.active)localStorage.setItem(`codex-webui-effort:${state.selectedModel}`,value);closeModelMenu();toast(`Reasoning: ${reasoningLabel(value)}`)}
function openModelMenu(view='main'){if(view==='models')renderModelSubmenu();else renderModelMenuMain();$('#modelMenu').hidden=false;$('#modelButton').setAttribute('aria-expanded','true')}
function toggleModelMenu(){const menu=$('#modelMenu');if(menu.hidden)openModelMenu();else closeModelMenu()}
function closeModelMenu(){const menu=$('#modelMenu');menu.hidden=true;$('#modelButton').setAttribute('aria-expanded','false')}
const permissionModes={
  default:{kind:'legacy',label:'Ask for approval',description:'Always ask for permission before editing external files or using the internet',icon:'shield',approvalPolicy:'on-request',approvalsReviewer:'user',sandbox:'workspace-write'},
  'guardian-approvals':{kind:'legacy',label:'Approve for me',description:'Only ask for actions detected as potentially unsafe',icon:'shield',approvalPolicy:'on-request',approvalsReviewer:'auto_review',sandbox:'workspace-write'},
  'full-access':{kind:'legacy',label:'Full access',description:'Unrestricted access to the internet and any file on your computer',icon:'terminal',approvalPolicy:'never',approvalsReviewer:'user',sandbox:'danger-full-access'},
};
const PERMISSION_PROFILE_PREFIX='profile:';
const RESERVED_PERMISSION_PROFILE_IDS=new Set(['default','guardian-approvals','full-access','custom']);
function permissionProfileCwd(){if(state.projectless)return null;const path=state.active?.cwd||state.workspaceContext?.cwd||localStorage.getItem('codex-webui-project')||state.config.defaultCwd||null;return typeof path==='string'&&path.startsWith('~')?state.config.home+path.slice(1):path}
function permissionProfileId(mode=state.permissionMode){return String(mode||'').startsWith(PERMISSION_PROFILE_PREFIX)?String(mode).slice(PERMISSION_PROFILE_PREFIX.length):null}
function autoReviewSupported(){return state.permissionVisibility.autoReview}
function permissionModeDefinition(mode=state.permissionMode){if(permissionModes[mode])return{mode,...permissionModes[mode]};const profileId=permissionProfileId(mode),profile=profileId&&state.permissionProfiles.find(item=>item.id===profileId);return profile?{kind:'profile',mode,profileId,label:profile.id,description:profile.description||'Custom permission profile',icon:'file',allowed:profile.allowed!==false}:null}
function permissionModeAvailable(mode=state.permissionMode){const selected=permissionModeDefinition(mode);if(!selected||selected.allowed===false)return false;if(mode==='guardian-approvals')return autoReviewSupported();if(mode==='full-access')return state.permissionVisibility.fullAccess;return true}
function normalizePermissionMode(){if(permissionModeAvailable()||state.active?.webAccessMode===state.permissionMode)return;state.permissionMode='default';localStorage.setItem('codex-webui-permission-mode','default')}
function selectedPermission(){normalizePermissionMode();return permissionModeDefinition()||{mode:'default',...permissionModes.default}}
function setPermissionProfiles(profiles=[]){const seen=new Set;state.permissionProfiles=(Array.isArray(profiles)?profiles:[]).flatMap(profile=>{if(!profile||typeof profile.id!=='string')return[];const id=profile.id.trim(),key=id.toLocaleLowerCase();if(!id||id.startsWith(':')||RESERVED_PERMISSION_PROFILE_IDS.has(key)||seen.has(key))return[];seen.add(key);return[{id,description:typeof profile.description==='string'?profile.description:'',allowed:profile.allowed!==false}]});normalizePermissionMode();syncPermissionControl()}
async function loadPermissionProfiles(){if(!state.connected)return;const requestId=permissionProfileRequestGate.next();try{const result=await rpc('permissionProfile/list',{cwd:permissionProfileCwd(),limit:100});if(permissionProfileRequestGate.isCurrent(requestId))setPermissionProfiles(result.data||[])}catch{if(permissionProfileRequestGate.isCurrent(requestId))setPermissionProfiles([])}}
function permissionThreadPolicy(){const selected=selectedPermission();if(selected.kind==='profile')return{permissions:selected.profileId};return{approvalPolicy:selected.approvalPolicy,approvalsReviewer:selected.approvalsReviewer,sandbox:selected.sandbox}}
function permissionTurnPolicy(cwd){const selected=selectedPermission();if(selected.kind==='profile')return{permissions:selected.profileId,approvalPolicy:null,approvalsReviewer:null};const sandboxPolicy=selected.sandbox==='danger-full-access'?{type:'dangerFullAccess'}:{type:'workspaceWrite',writableRoots:cwd?[cwd]:[],networkAccess:false,excludeTmpdirEnvVar:false,excludeSlashTmp:false};return{permissions:null,approvalPolicy:selected.approvalPolicy,approvalsReviewer:selected.approvalsReviewer,sandboxPolicy}}
function renderPermissionMenu(){const list=$('#permissionOptions');if(!list)return;list.innerHTML='';const modes=['default'];if(autoReviewSupported())modes.push('guardian-approvals');if(state.permissionVisibility.fullAccess)modes.push('full-access');for(const profile of state.permissionProfiles)modes.push(`${PERMISSION_PROFILE_PREFIX}${profile.id}`);for(const mode of modes){const option=permissionModeDefinition(mode);if(!option)continue;const checked=mode===state.permissionMode,button=document.createElement('button');button.type='button';button.className='permission-option';button.dataset.permissionMode=mode;button.role='menuitemradio';button.disabled=option.allowed===false||reviewerRequests.has(state.active?.id);button.setAttribute('aria-checked',String(checked));const description=option.allowed===false?'Not allowed by managed settings':option.description;button.innerHTML=`<span class="permission-option-icon">${codexIcon(option.icon)}</span><span class="permission-option-copy"><strong>${escapeHtml(option.optionLabel||option.label)}</strong><small>${escapeHtml(description)}</small></span><span class="permission-option-check">${checked?codexIcon('check'):''}</span>`;button.onclick=()=>choosePermissionMode(mode);list.append(button)}}
function syncPermissionSettings(){const autoRow=$('#settingsAutoReviewRow'),autoToggle=$('#settingsAutoReviewToggle'),fullToggle=$('#settingsFullAccessToggle');if(autoRow)autoRow.hidden=true;if(autoToggle)autoToggle.checked=autoReviewSupported();if(fullToggle)fullToggle.checked=state.permissionVisibility.fullAccess;syncTaskNotifySettings()}
const TASK_NOTIFY_STORAGE_KEY='codex-webui-task-notify';
function taskNotifyEnabled(){return localStorage.getItem(TASK_NOTIFY_STORAGE_KEY)!=='false'}
// Browser notifications are optional, including inside iOS browser tabs.
function taskNotifyPermission(){
  try{return window.Notification?.permission ?? null}catch{return null}
}
function syncTaskNotifySettings(){
  const toggle=$('#settingsTaskNotifyToggle'),permission=taskNotifyPermission();
  if(!toggle)return;
  toggle.disabled=permission===null;
  toggle.checked=!toggle.disabled&&permission!=='denied'&&taskNotifyEnabled();
}
async function setTaskNotifyEnabled(enabled){
  if(taskNotifyPermission()===null){syncTaskNotifySettings();return}
  const on=Boolean(enabled);
  localStorage.setItem(TASK_NOTIFY_STORAGE_KEY,String(on));
  if(on)await requestTaskNotifyPermission();
  syncTaskNotifySettings();
  if(on&&taskNotifyPermission()==='denied')toast(t('Browser notifications are blocked'));
}
function maybeNotifyTaskCompleted(p){if(p.turn?.error||p.turn?.status==='failed'||p.turn?.status==='interrupted')return;if(!taskNotifyEnabled()||taskNotifyPermission()!=='granted')return;if(document.hasFocus()&&!document.hidden)return;const thread=state.threads.find(x=>x.id===p.threadId),title=thread?.name||t('Task completed');try{new window.Notification(t('Task completed'),{body:title,tag:`codex-turn-${p.turn?.id||Date.now()}`})}catch{}}
async function requestTaskNotifyPermission(){
  if(!taskNotifyEnabled()||taskNotifyPermission()!=='default')return;
  try{await window.Notification.requestPermission?.()}catch{}
}
function syncPermissionControl(){normalizePermissionMode();const selected=selectedPermission();$('#modeButton .control-label').textContent=t(state.planMode?'Plan mode':selected.label);$('#modeButton').classList.toggle('active',state.planMode||state.permissionMode!=='default');if($('#settingsPermissionValue'))$('#settingsPermissionValue').textContent=t(selected.label);syncPermissionSettings();renderPermissionMenu()}
const fullSessions=new Set(),reviewerRequests=new Set(),reviewerChoices=new Map();
let reviewerVersion=0;
function loadThreadAccess(id){
  state.permissionMode=id&&fullSessions.has(id)?'full-access':id&&reviewerChoices.get(id)==='auto_review'?'guardian-approvals':'default';
  syncPermissionControl();
}
function acceptReviewer(id,reviewer){
  if(!id||!['auto_review','user'].includes(reviewer))return;
  reviewerChoices.set(id,reviewer);
  if(state.active?.id===id){reviewerVersion++;loadThreadAccess(id)}
}
function applyThreadAccess(id,mode,needsConfirmation=false){
  if(state.active?.id===id){
    state.active.webFullConfirmationRequired=needsConfirmation;
    state.active.webAccessMode=mode;
  }
  if(mode==='full-access')fullSessions.add(id);else fullSessions.delete(id);
  acceptReviewer(id,mode==='guardian-approvals'?'auto_review':'user');
}
function restoreReviewer(thread){
  if(!thread||thread.id!==state.active?.id||reviewerRequests.has(thread.id))return;
  const mode=thread.webAccessMode;
  if(mode)return applyThreadAccess(thread.id,mode,mode==='full-access'&&thread.webFullConfirmationRequired===true);
  const live=thread.webLiveReview;
  acceptReviewer(thread.id,live&&!live.full&&live.turnId===activeTurnId()?live.reviewer:thread.webReviewer);
}
async function changeReviewer(threadId,turnId,mode){
  if(reviewerRequests.has(threadId))return;
  reviewerRequests.add(threadId);
  const reviewer=mode==='guardian-approvals'?'auto_review':'user';
  const current=()=>state.active?.id===threadId;
  try{
    const result=await rpc('host/reviewer/set',{threadId,turnId,reviewer});
    if(result.threadId!==threadId||result.reviewer!==reviewer||!(turnId?['applied','appliedUnsaved','deferred']:['saved']).includes(result.status))throw Error('Unconfirmed reviewer');
    applyThreadAccess(threadId,mode);
    if(!current())return;
    if(result.status==='appliedUnsaved')toast(projectText('当前轮已切换，保存失败','Applied for this turn; not saved'),4200);
    else if(result.status==='deferred')toast(projectText('本轮仍为完全访问，新设置下一轮生效','Full access remains active until the next turn.'),4200);
    else if(turnId&&turnId===activeTurnId())toast(reviewer==='auto_review'?projectText('本轮后续请求由 Codex 审核','Codex will review new requests this turn.'):projectText('本轮后续请求由你审批','You will review new requests this turn.'));
    else toast(t(permissionModeDefinition(mode).label));
  }catch{
    if(current())toast(projectText('未确认切换，请重新打开会话核对','Switch not confirmed. Reopen this chat to check.'),4000);
  }finally{
    reviewerRequests.delete(threadId);
    if(current())syncPermissionControl();
  }
}
async function saveConfirmedAccess(threadId){
  reviewerRequests.add(threadId);
  try{
    const r=await rpc('host/access/confirm',{threadId,confirmed:true});
    if(r?.threadId!==threadId||r.mode!=='full-access'||!['saved','deferred'].includes(r.status))throw Error('Unconfirmed access');
    applyThreadAccess(threadId,'full-access');
    if(state.active?.id===threadId)toast(r.status==='deferred'?projectText('权限将在下一轮生效','Permission changes apply to the next turn.'):t('Full access'));
    return true;
  }catch{
    if(state.active?.id===threadId)toast(projectText('未确认完全访问，请重新打开会话核对','Full access not confirmed. Reopen the chat to check.'),4000);
  }finally{
    reviewerRequests.delete(threadId);if(state.active?.id===threadId)syncPermissionControl();
  }
}
function setPermissionMode(mode){
  if(!permissionModeAvailable(mode)||reviewerRequests.has(state.active?.id))return;
  if(state.active?.id&&mode==='full-access')return saveConfirmedAccess(state.active.id);
  if(state.active?.id&&(mode==='default'||mode==='guardian-approvals')){
    closePermissionMenu();
    return changeReviewer(state.active.id,externalWriter()?null:activeTurnId()||null,mode);
  }
  const selected=permissionModeDefinition(mode);
  const deferred=mode!==state.permissionMode&&Boolean(activeTurnId());
  state.permissionMode=mode;
  if(state.active?.id){fullSessions.delete(state.active.id);state.active.webFullConfirmationRequired=false}
  syncPermissionControl();closePermissionMenu();
  toast(deferred?(t('Tasks')==='任务'?'权限将在下一轮生效':'Permission changes apply to the next turn.'):selected.label);
}
function setPermissionVisibility(kind,enabled){state.permissionVisibility[kind]=Boolean(enabled);localStorage.setItem(kind==='autoReview'?'codex-webui-permission-auto-review':'codex-webui-permission-full-access',String(Boolean(enabled)));normalizePermissionMode();syncPermissionControl()}
function openPermissionMenu(){closeModelMenu();syncPermissionControl();$('#permissionMenu').hidden=false;$('#modeButton').setAttribute('aria-expanded','true')}
function closePermissionMenu(){const menu=$('#permissionMenu');menu.hidden=true;$('#modeButton').setAttribute('aria-expanded','false')}
function togglePermissionMenu(){if($('#permissionMenu').hidden)openPermissionMenu();else closePermissionMenu()}
async function choosePermissionMode(mode){
  closePermissionMenu();
  const threadId=state.active?.id,generation=composerDraftId;
  if(reviewerRequests.has(threadId))return;
  if(mode==='full-access'&&(state.permissionMode!=='full-access'||state.active?.webFullConfirmationRequired)){
    if(!await confirmFullAccess()||state.active?.id!==threadId||generation!==composerDraftId)return;
  }
  setPermissionMode(mode);
}

function projectText(zh,en){return t('Tasks')==='任务'?zh:en}
function initProjectPicker(){
  // Keep old cached HTML compatible, but never mount a directory browser.

  const strip=document.createElement('div');strip.id='projectStrip';strip.hidden=true;
  strip.innerHTML=`<span class="project-host">${codexIcon('monitor')}<span id="projectHostLabel"></span></span>`;
  const trigger=$('#composerProjectButton');
  trigger.className='project-trigger';trigger.innerHTML=`${codexIcon('folderOpen')}<span id="composerProjectLabel"></span>`;
  trigger.setAttribute('aria-haspopup','dialog');trigger.setAttribute('aria-expanded','false');trigger.setAttribute('aria-controls','projectPopup');
  strip.append(trigger);$('#composer').before(strip);
  const popup=document.createElement('section');popup.id='projectPopup';popup.hidden=true;popup.setAttribute('role','dialog');
  popup.innerHTML=`<label class="project-find">${codexIcon('search')}<input id="projectSearch" type="search" autocomplete="off" spellcheck="false"></label><div id="projectChoices" role="radiogroup"></div><button type="button" role="radio" id="projectlessOption">${codexIcon('x')}<span class="project-title"></span>${codexIcon('check','project-tick')}</button>`;
  const create=document.createElement('button');create.type='button';create.id='projectNew';
  create.innerHTML=`${codexIcon('plus')}<span></span>`;popup.querySelector('#projectlessOption').before(create);
  const editor=document.createElement('form');editor.id='projectEditor';editor.hidden=true;
  editor.innerHTML=`<input type="text" id="newProjectName" maxlength="80" autocomplete="off" spellcheck="false" required><div id="projectError" role="alert" hidden></div><div class="project-editor-actions"><button type="button" id="projectBack"></button><button type="submit" id="projectCreate" disabled></button></div>`;
  popup.append(editor);document.body.append(popup);
  create.onclick=()=>editProject(true);$('#projectBack').onclick=()=>{projectRequest++;editProject(false)};
  $('#newProjectName').oninput=validateProjectName;editor.onsubmit=createWorkspace;
  const search=$('#projectSearch');
  search.oninput=()=>renderProjectOptions();
  $('#projectlessOption').onclick=()=>chooseWorkspace(null);
  popup.onkeydown=e=>{
    if(e.isComposing||!editor.hidden)return;
    const rows=[...popup.querySelectorAll('button:not([hidden])')],idx=rows.indexOf(document.activeElement);
    if(e.key==='Enter'&&document.activeElement===search){e.preventDefault();$('#projectChoices .project-option')?.click()}
    if(e.key==='ArrowDown'||e.key==='ArrowUp'){
      e.preventDefault();const dir=e.key==='ArrowDown'?1:-1;
      (idx===-1?(dir>0?rows[0]:rows.at(-1)):rows[idx+dir]||search)?.focus();
    }
  };
  const outside=e=>{if(!popup.hidden&&!popup.contains(e.target)&&!projectAnchor?.contains(e.target))closeProjectPicker()};
  document.addEventListener('pointerdown',outside,true);document.addEventListener('focusin',outside,true);
  document.addEventListener('keydown',e=>{if(e.key==='Escape'&&!popup.hidden){e.preventDefault();e.stopPropagation();closeProjectPicker(true)}},true);
  const reposition=()=>{if(!popup.hidden)requestAnimationFrame(positionProjectPicker)};
  window.addEventListener('resize',reposition);window.visualViewport?.addEventListener('resize',reposition);window.visualViewport?.addEventListener('scroll',reposition);
  new ResizeObserver(reposition).observe($('.composer-dock'));
}
function closeProjectPicker(restore=false){
  const popup=$('#projectPopup');if(!popup||popup.hidden)return;
  const anchor=projectAnchor;projectAnchor=null;projectRequest++;popup.hidden=true;anchor?.setAttribute('aria-expanded','false');
  if(restore&&anchor?.isConnected)anchor.focus({preventScroll:true});
}
function positionProjectPicker(){
  const popup=$('#projectPopup');if(popup.hidden||!projectAnchor)return;
  const b=projectAnchor.getBoundingClientRect();if(!b.width)return closeProjectPicker();
  const v=window.visualViewport,lo=(v?.offsetTop||0)+8,hi=lo+(v?.height||innerHeight)-16;
  const left=(v?.offsetLeft||0)+8,width=Math.min(270,(v?.width||innerWidth)-16);
  popup.style.width=width+'px';popup.style.left=Math.max(left,Math.min(b.left,left+(v?.width||innerWidth)-width-16))+'px';
  const above=b.top-lo-6,below=hi-b.bottom-6,up=above>=172||above>=below;
  const room=up?above:below,small=room<205;
  popup.style.maxHeight=Math.min(388,small?hi-lo:room)+'px';
  const height=popup.getBoundingClientRect().height;
  popup.style.top=Math.max(lo,Math.min(hi-height,up?b.top-height-6:b.bottom+6))+'px';
}
function validateProjectName(){
  const value=$('#newProjectName').value.trim();
  $('#projectError').hidden=true;
  $('#projectCreate').disabled=!value||value.startsWith('.')||/[\x00-\x1f\x7f/\\:]/.test(value)||new TextEncoder().encode(value).length>220;
}
function editProject(edit){
  const popup=$('#projectPopup');
  for(const el of popup.children)el.hidden=(el.id==='projectEditor')!==edit;
  const input=$('#newProjectName');input.value='';input.disabled=false;validateProjectName();
  if(edit){positionProjectPicker();input.focus({preventScroll:true})}
  else if(!popup.hidden){renderProjectOptions();$('#projectNew').focus({preventScroll:true})}
}
async function createWorkspace(event){
  event.preventDefault();const input=$('#newProjectName'),error=$('#projectError');
  if(input.disabled||$('#projectCreate').disabled)return;
  const name=input.value.trim(),id=++projectRequest;input.disabled=true;$('#projectCreate').disabled=true;
  try{
    const made=await rpc('host/project/create',{name,key:crypto.randomUUID()});
    if(id!==projectRequest)return;
    if(!made?.path)throw Error('Create failed');
    chooseWorkspace(made.path,made.name,made.id);
  }catch(e){
    if(id!==projectRequest)return;
    input.disabled=false;validateProjectName();error.hidden=false;
    error.textContent=/同名|already exists/i.test(e.message)?projectText('名称已占用，请换一个','Name already in use'):projectText('创建未确认，请重新打开列表查看','Reopen the list to check whether it was created');
    positionProjectPicker();
  }
}
function chooseWorkspace(path,name,id){
  const fromThread=Boolean(state.active);closeProjectPicker();
  if(fromThread)startNewTask();
  if(path===null)setProjectless();else setWorkspace(path,name,id);
  setMobileSidebarOpen(false);
}
function renderProjectOptions(){
  const list=$('#projectChoices'),query=$('#projectSearch').value.trim().toLocaleLowerCase();
  list.replaceChildren();
  const cwd=currentComposerCwd().replace(/\/+$/,'');
  for(const {path,name,id,roots} of projectRows){
    if(!name.toLocaleLowerCase().includes(query))continue;
    const row=document.createElement('button');row.type='button';row.className='project-option';row.setAttribute('role','radio');
    row.setAttribute('aria-checked',String(!state.projectless&&(selectedProjectId&&id?selectedProjectId===id:roots.includes(cwd))));
    row.innerHTML=`${codexIcon('folderOpen')}<span class="project-title"></span>${codexIcon('check','project-tick')}`;
    row.querySelector('.project-title').textContent=name;row.onclick=()=>chooseWorkspace(roots.includes(cwd)?cwd:path,name,id);list.append(row);
  }
  if(!list.childElementCount)list.textContent=projectText('没有匹配的项目','No matching projects');
  list.scrollTop=0;positionProjectPicker();
}
async function openProjectPicker(event){
  const popup=$('#projectPopup');if(!popup.hidden){closeProjectPicker(true);return}
  const fromSidebar=event?.currentTarget===$('#projectButton');
  const anchor=fromSidebar?$('#projectButton'):state.active?$('#prompt'):$('#composerProjectButton');
  closeModelMenu();closePermissionMenu();closeComposerAutocomplete();
  const id=++projectRequest;projectRows=[];projectAnchor=anchor;
  editProject(false);const search=$('#projectSearch');search.value='';$('#projectChoices').textContent=projectText('载入中…','Loading…');
  $('#projectlessOption').setAttribute('aria-checked',String(state.projectless));
  popup.hidden=false;anchor.setAttribute('aria-expanded','true');positionProjectPicker();
  if(matchMedia('(pointer:fine)').matches)search.focus({preventScroll:true});
  try{
    const {data,choices}=await rpc('host/projects',{});if(id!==projectRequest)return;
    knownProjects=projectRows=(choices||data).filter(x=>typeof x.path==='string'&&x.path).map(x=>({...x,roots:x.roots||[x.path],name:String(x.name||x.path).split(/[\\/]/).filter(Boolean).at(-1)||''})).filter(x=>x.name);
    renderProjectOptions();
    const selected=$('#projectChoices [aria-checked=true]');if(selected)$('#projectChoices').scrollTop=Math.max(0,selected.offsetTop-$('#projectChoices').clientHeight/2);
  }catch{if(id===projectRequest){$('#projectChoices').textContent=projectText('项目加载失败，请重新打开','Could not load projects. Reopen to retry.');positionProjectPicker()}}
}

async function syncWorkspaceContext(path){const requestId=workspaceContextRequestGate.next();try{const response=await fetch(`/api/workspace/context?cwd=${encodeURIComponent(path)}`,{cache:'no-store'}),context=await response.json();if(!response.ok)throw new Error(context.error||'Workspace context unavailable');if(!workspaceContextRequestGate.isCurrent(requestId)||state.projectless)return;state.workspaceContext=context;if(!state.active)showEmpty()}catch{if(workspaceContextRequestGate.isCurrent(requestId)&&!state.projectless){state.workspaceContext={cwd:path,project:path.split('/').filter(Boolean).at(-1)||path,environment:'Local',branch:'No branch'};if(!state.active)showEmpty()}}}
function syncProjectControl(){
  const strip=$('#projectStrip');if(!strip)return;
  strip.hidden=Boolean(state.active);if(state.active)closeProjectPicker();
  const none=projectText('不在项目中',"Don't work in a project"),search=projectText('搜索项目','Search projects');
  const label=state.projectless?none:($('#projectName').textContent||projectText('选择项目','Select project'));
  $('#projectHostLabel').textContent=projectText('这台电脑','This computer');$('#composerProjectLabel').textContent=label;
  $('#composerProjectButton').setAttribute('aria-label',projectText('项目：','Project: ')+label);
  $('#projectPopup').setAttribute('aria-label',search);$('#projectSearch').placeholder=search;$('#projectSearch').setAttribute('aria-label',search);
  $('#projectlessOption .project-title').textContent=none;
  $('#projectNew span:last-child').textContent=projectText('新建项目','New project');
  const name=projectText('项目名称','Project name');$('#newProjectName').placeholder=name;$('#newProjectName').setAttribute('aria-label',name);
  $('#projectCreate').textContent=projectText('创建','Create');$('#projectBack').textContent=projectText('返回','Back');
}
function refreshComposerPlaceholder(){const followUpType=state.active?(state.active.source==='cloud'?'cloud':'local'):undefined;$('#prompt').placeholder=resolveComposerPlaceholder({followUpType,composerMode:state.composerMode,cloudStartingState:state.cloudStartingState,isBackgroundSubagentsPanelVisible:state.backgroundAgentsVisible,isGoalModeActive:state.goalMode,isPlanModeActive:state.planMode,placeholderText:state.placeholderText,isHome:!state.active})}
function setWorkspace(path,displayName,projectId){
  if(!state.active)setHeadingPath('');
  const resolved=path.replace(/^~/,state.config.home),match=knownProjects.find(x=>x.roots?.includes(resolved));
  selectedProjectId=projectId||state.active?.sidebarProject?.id||match?.id||null;
  const name=displayName||state.active?.sidebarProject?.name||match?.name||path.split('/').filter(Boolean).at(-1)||path;
  workspaceContextRequestGate.next();state.projectless=false;state.workspaceContext={cwd:resolved,project:name,environment:'Local',branch:null};$('#projectPath').textContent=shortPath(path);$('#projectName').textContent=name;localStorage.setItem('codex-webui-project',path);syncProjectControl();if(!state.active)showEmpty();if(!$('#summaryPanel').hidden)syncSummaryPanel();syncWorkspaceContext(resolved);if(state.connected)loadPermissionProfiles();renderSideFiles()}
function setProjectless(){selectedProjectId=null;if(!state.active)setHeadingPath('');workspaceContextRequestGate.next();state.projectless=true;state.workspaceContext=null;$('#projectPath').textContent='~';$('#projectName').textContent=t('Tasks');localStorage.setItem('codex-webui-project','~');syncProjectControl();if(!state.active){$('#threadPath').textContent='';showEmpty()}if(!$('#summaryPanel').hidden)syncSummaryPanel();if(state.connected)loadPermissionProfiles();renderSideFiles()}
function resetReviewState(){state.turnDiffs.clear();state.activeReview=null;reviewPatchState='undo';$('#reviewTab').hidden=true;if(!$('#reviewPanelContent').hidden)setSidePanelView('launcher','New tab');renderChanges()}
function releaseOptimisticImages(el){
  for(const image of el?.querySelectorAll('.user-message img[src^="blob:"]')||[])URL.revokeObjectURL(image.src);
}
function clearConversationRuntime(){
  releaseOptimisticImages($('#conversation'));
  stopHistoryAnchor();
  clearHistoryControls();
  cancelEndRepair();gestureUntil=0;historyScrollTop=0;
  readingHistory=false;
  for(const animation of state.motion.values())animation?.destroy?.();state.items.clear();state.turns.clear();state.activities.clear();state.activityItems.clear();state.sideTasks.clear();state.dividers.clear();state.motion.clear();state.requestCards.clear();renderSideTasks()}
function rememberActiveThread(id){if(id)localStorage.setItem(ACTIVE_THREAD_STORAGE_KEY,String(id));else localStorage.removeItem(ACTIVE_THREAD_STORAGE_KEY)}
function startNewTask(){leaveVideoThread();modelOverride=effortOverride=false;closeAgentReader();
  const wasReading=Boolean(state.active||$('#conversation').getAttribute('aria-busy')==='true');
  setMobileSidebarOpen(false);
  resetActiveThreadSync();beginComposerDraft(null);setActiveTurnId('');rememberActiveThread(null);state.active=null;loadThreadAccess(null);renderModels();state.composerMentions=[];state.turnWindow=null;clearConversationRuntime();state.changes.clear();resetReviewState();closeComposerAutocomplete();$('#threadTitle').textContent=t('New task');setHeadingPath('');restoreDraft(null);setPlanMode(false);syncProjectControl();renderContextTray();renderContextUsage();resizePrompt();if(!$('#summaryPanel').hidden)syncSummaryPanel();showEmpty();if(wasReading)revealScene($('#conversation'),'back');renderThreads();renderSideFiles();$('#prompt').focus()
}

function titleOf(t){
  const title=t.name?displayAttachmentText(t.name):displayAttachmentPreview(t.preview||'Untitled task');
  return (t.archived?'[已归档] ':'')+title.replace(/\s+/g,' ').trim().slice(0,110);
}
function shortPath(path=''){const home=state.config.home;return home&&path.startsWith(home)?'~'+path.slice(home.length):path}
function withSidebarProject(thread){
  if(!thread.projectId&&(thread.projectless||thread.workspaceKind==='projectless'))return {...thread,sidebarProject:undefined};
  if(thread.sidebarProject)return thread;
  const match=state.threads.find(item=>item.sidebarProject&&(thread.projectId
    ? item.sidebarProject.id===thread.projectId
    : item.id===thread.id));
  return match?{...thread,sidebarProject:match.sidebarProject}:thread;
}
function addStartedThread(thread){
  const index=state.threads.findIndex(item=>item.id===thread.id);
  const existing=index<0?null:state.threads.splice(index,1)[0];
  const started=withSidebarProject({...existing,...thread});
  state.threads.unshift(started);
  threadListSignature='';
  return started;
}
function sidebarProjectKey(thread={}){
  if(thread.sidebarProject)return 'project:'+thread.sidebarProject.id;
  return '__tasks__';
}
function sidebarProjectName(key){if(key==='__tasks__')return'Tasks';if(key===state.config.home)return'Home';return key.split('/').filter(Boolean).at(-1)||key}
function currentSidebarProjectKey(){
  if(state.active)return sidebarProjectKey(state.active);
  if(state.projectless)return '__tasks__';
  const cwd=String(state.workspaceContext?.cwd||$('#projectPath').textContent||'').replace(/^~/,state.config.home).replace(/\/+$/,'');
  const current=state.threads.find(thread=>thread.cwd===cwd&&thread.sidebarProject);
  return current?sidebarProjectKey(current):cwd;
}
function saveSidebarProjectExpansion(){localStorage.setItem(SIDEBAR_PROJECT_EXPANSION_KEY,JSON.stringify(sidebarProjectExpansion))}
async function deleteThread(thread){
  if(!thread?.id)return;
  const title=titleOf(thread);
  if(!confirm(t('Delete “{title}”? This permanently deletes the thread and its descendants.',{title})))return;
  try{
    await rpc('thread/delete',{threadId:thread.id});
    const wasActive=state.active?.id===thread.id;
    state.threads=state.threads.filter(item=>item.id!==thread.id);
    await refreshThreadList();
    if(wasActive)startNewTask();else renderThreads();
    toast(t('Thread deleted'));
  }catch(error){console.error('Could not delete thread',error);toast(t('Could not delete thread'))}
}
// Native receipts are opaque. Never advance a receipt using an unrendered revision.
const receipts=new Map(),readInFlight=new Set(),readConflicts=new Map();
let readTimer=0,readClock=0,paintedReceipt=null;
function updateReceipt(id,value,since=Infinity){
  if(!id||!value?.revision)return false;
  const old=receipts.get(id);
  if(old?.clock>since||old?.revision===value.revision)return false;
  receipts.set(id,{...value,clock:++readClock});return true;
}
// Keep only turn IDs and outcomes locally. Reasons come from the real event/history.
const outcomeKey='webui.thread.outcomes.v1';
const outcomes=new Map(),retryTurns=new Map(),outcomeChecks=new Set();
const latestByThread=new Map(),pastTurns=new Set();
function trackLatest(id,turnId){
  if(!id||!turnId)return;
  const prior=latestByThread.get(id);
  if(prior&&prior!==turnId){
    pastTurns.add(id+':'+prior);
    if(pastTurns.size>512)pastTurns.delete(pastTurns.values().next().value);
  }
  latestByThread.set(id,turnId);
}
try{
  const rows=JSON.parse(localStorage.getItem(outcomeKey)||'[]');
  for(const [id,r] of rows.slice(-300))if(typeof id==='string'&&typeof r?.turn==='string'&&['running','failed'].includes(r.kind))outcomes.set(id,r);
}catch{}
function rememberOutcome(id,record){
  const old=outcomes.get(id);
  if(old?.kind===record?.kind&&old?.turn===record?.turn&&old?.failed===record?.failed)return;
  outcomes.delete(id);if(record)outcomes.set(id,record);
  try{localStorage.setItem(outcomeKey,JSON.stringify([...outcomes].slice(-300)))}catch{}
  syncUnreadDots();
}
function turnFailed(turn){return turn?.status==='failed'||(!!turn?.error&&turn.status!=='inProgress')}
function observeOutcome(id,turn){
  if(!id||!turn?.id||pastTurns.has(id+':'+turn.id))return;
  const prior=outcomes.get(id);
  if(prior?.kind==='running'&&turn.id!==prior.turn&&sidebarActiveTurns.get(id)===prior.turn&&turn.status!=='inProgress')return;
  trackLatest(id,turn.id);
  if(turn.status==='inProgress'){
    if(prior?.turn===turn.id&&prior.kind==='failed')return;
    rememberOutcome(id,{turn:turn.id,kind:'running',failed:prior?.failed});return;
  }
  retryTurns.delete(id);
  if(turnFailed(turn))rememberOutcome(id,{turn:turn.id,kind:'failed',failed:turn.id});
  else if(turn.status==='completed')rememberOutcome(id,null);
  else if(turn.status==='interrupted')rememberOutcome(id,prior?.failed?{turn:prior.failed,kind:'failed',failed:prior.failed}:null);
}
function failedThread(thread){return !!outcomes.get(thread.id)?.failed||thread.status?.type==='systemError'}
function failureReason(error){
  const message=typeof error==='string'?error:error?.message||'';
  if(error?.codexErrorInfo==='contextWindowExceeded'||/context window|context_length_exceeded/i.test(message))return projectText('请求超过上下文或大小限制。请先用 /compact 压缩会话，或减少图片后重试。','Request exceeds the context or size limit. Run /compact or retry with fewer images.');
  return String(message||projectText('服务未返回具体原因。','No details were provided.')).replace(/Bearer\s+[^\s,]+/ig,'Bearer [redacted]').replace(/(https?:\/\/[^\s?]+)\?\S+/ig,'$1').slice(0,600);
}
function showTurnFailure(turn,root=$('#conversation')){
  if(!turn?.id)return;
  const existing=state.turns.get(turn.id)?.querySelector('.turn-failure');
  if(!turnFailed(turn)){if(turn.status==='completed')existing?.remove();return}
  const timeline=ensureTurnTimeline(turn.id,root);
  const note=existing||document.createElement('div');
  if(!existing){note.className='turn-failure';note.setAttribute('role','status');timeline.append(note)}
  if(existing&&!turn.error)return;
  const text=projectText('本轮失败：','Turn failed: ')+failureReason(turn.error);
  if(note.textContent!==text)note.textContent=text;
}
function failureBadge(el,show){
  const mark=el.querySelector(':scope > .failure-badge');
  const label=projectText('执行失败','Task failed');
  if(!show){if(mark){mark.remove();delete el.dataset.failed;if(el.getAttribute('aria-description')===label)el.removeAttribute('aria-description')}return}
  if(!mark){const node=document.createElement('span');node.className='failure-badge';node.textContent='!';node.title=label;node.setAttribute('aria-hidden','true');el.append(node)}
  el.dataset.failed='true';el.setAttribute('aria-description',label);
}
// A tab may sleep through turn/completed. Only reconcile threads known to be running or failed.
function checkMissedOutcomes(threads){
  for(const thread of threads){
    const id=thread.id,entry=outcomes.get(id);
    if(!entry||thread.status?.type==='active'||id===state.active?.id||outcomeChecks.has(id))continue;
    const stamp=thread.updatedAt||thread.recencyAt||0;
    if(entry.kind==='failed'&&entry.checked===stamp)continue;
    if(entry.kind==='running'&&entry.nextCheck>Date.now())continue;
    if(outcomeChecks.size>=2)break;
    outcomeChecks.add(id);entry.nextCheck=Date.now()+12000;
    rpc('thread/turns/list',{threadId:id,limit:1,sortDirection:'desc',itemsView:'summary'}).then(r=>{
      if(outcomes.get(id)!==entry||!r.data?.[0])return;
      const latest=r.data[0];
      if(entry.kind==='running'&&latest.id!==entry.turn&&sidebarActiveTurns.has(id))return;
      if(latest.status==='inProgress')return;
      if(sidebarActiveTurns.get(id)===latest.id)updateSidebarThreadActivity('turn/completed',{threadId:id,turn:latest});
      observeOutcome(id,latest);
      const current=outcomes.get(id);if(current?.kind==='failed')current.checked=stamp;
    }).catch(()=>{}).finally(()=>outcomeChecks.delete(id));
  }
}
function unreadThread(t){
  return !t.archived&&!!receipts.get(t.id)?.firstUnread&&t.status?.type!=='active'&&!sidebarActiveTurns.has(t.id);
}
function dotFor(el,visible){
  let dot=el.querySelector(':scope > .unread-dot');
  if(!visible){dot?.remove();if(el.dataset.unread){delete el.dataset.unread;if(el.getAttribute('aria-description')===projectText('未读','Unread'))el.removeAttribute('aria-description')}return}
  if(!dot){dot=document.createElement('span');dot.className='unread-dot';dot.setAttribute('aria-hidden','true');el.append(dot)}
  el.dataset.unread='true';el.setAttribute('aria-description',projectText('未读','Unread'));
}
function syncUnreadDots(){
  const ids=new Set(),groups=new Set(),failed=new Set(),failedGroups=new Set();
  for(const thread of state.threads){
    if(!thread.archived&&failedThread(thread)&&thread.status?.type!=='active'&&!sidebarActiveTurns.has(thread.id)){
      failed.add(thread.id);failedGroups.add(sidebarProjectKey(thread));continue;
    }
    if(!unreadThread(thread))continue;ids.add(thread.id);groups.add(sidebarProjectKey(thread));
  }
  for(const row of document.querySelectorAll('#threadList .thread-item')){
    failureBadge(row,failed.has(row.dataset.id));dotFor(row,ids.has(row.dataset.id));
  }
  for(const group of document.querySelectorAll('#threadList .sidebar-project-group')){
    const heading=group.querySelector('.sidebar-project-row');
    if(heading){
      const closed=heading.getAttribute('aria-expanded')==='false',bad=closed&&failedGroups.has(group.dataset.project);
      failureBadge(heading,bad);dotFor(heading,closed&&!bad&&groups.has(group.dataset.project));
    }
  }
  const toggle=$('#toggleSidebar');
  const closed=document.documentElement.classList.contains('mobile-device')&&toggle.getAttribute('aria-expanded')==='false';
  failureBadge(toggle,closed&&failed.size>0);dotFor(toggle,closed&&!failed.size&&ids.size>0);
}
function visibleReceipt(id,revision){
  if(!id||!revision||state.active?.id!==id||!state.connected||document.visibilityState!=='visible'||!document.hasFocus())return false;
  const r=receipts.get(id),root=$('#conversation');
  if(!r?.firstUnread||r.revision!==revision||activeTurnId()||sidebarActiveTurns.has(id)||state.active.archived||root.closest('[inert]')||root.getAttribute('aria-busy')==='true')return false;
  if(document.querySelector('dialog[open]')||document.body.classList.contains('mobile-sidebar-open')||!$('#modelMenu').hidden||!$('#permissionMenu').hidden)return false;
  if(!root.clientHeight||root.scrollHeight-root.clientHeight-root.scrollTop>10)return false;
  const last=state.active.turns?.at(-1);if(!last||last.status==='inProgress'||state.threads.find(t=>t.id===id)?.status?.type==='active')return false;
  const current=state.turns.get(last.id);
  const messages=current?.querySelectorAll('.message-text,.assistant-generated-image,[data-compact-boundary],.activity-item,.turn-failure');
  const final=messages?.[messages.length-1]||[...root.querySelectorAll('.user-turn')].reverse().find(e=>e.dataset.userTurnId===last.id);
  if(!final?.isConnected)return false;
  const box=final.getBoundingClientRect(),panel=root.getBoundingClientRect();
  if(!box.height||box.bottom<=panel.top||box.bottom>panel.bottom+3||box.top>=panel.bottom)return false;
  const hit=document.elementFromPoint(Math.min(panel.right-4,Math.max(panel.left+4,box.left+box.width/2)),Math.max(panel.top+1,Math.min(panel.bottom-2,box.bottom-3)));
  return !!hit&&root.contains(hit);
}
function scheduleSeen(){
  clearTimeout(readTimer);
  const id=state.active?.id,revision=receipts.get(id)?.revision;
  if(!revision||readConflicts.get(id)===revision||readInFlight.has(id)||!visibleReceipt(id,revision))return;
  const generation=activeThreadSyncGeneration;
  readTimer=setTimeout(async()=>{
    if(generation!==activeThreadSyncGeneration||readInFlight.has(id)||!visibleReceipt(id,revision))return;
    readInFlight.add(id);
    try{
      // A list event may refer to a later turn than the one on screen.
      if(paintedReceipt?.id!==id||paintedReceipt.revision!==revision){
        const latest=await rpc('thread/turns/list',{threadId:id,limit:1,sortDirection:'desc',itemsView:'full'});
        if(generation!==activeThreadSyncGeneration||!visibleReceipt(id,revision))return;
        const turn=latest.data?.[0];if(!turn||turn.status==='inProgress')return;
        if(JSON.stringify(turn)!==JSON.stringify(state.active.turns?.at(-1))){
          syncTurnSnapshot(turn,id);requestAnimationFrame(scheduleSeen);return;
        }
      }
      const {readState}=await rpc('thread/readState/update',{threadId:id,operation:{type:'read'},expectedRevision:revision});
      if(receipts.get(id)?.revision===revision&&readState?.firstUnread===null){updateReceipt(id,readState);syncUnreadDots()}
    }catch{readConflicts.set(id,revision);refreshThreadsSoon()}
    finally{readInFlight.delete(id);if(receipts.get(id)?.revision!==revision)requestAnimationFrame(scheduleSeen)}
  },480);
}
function readPageStates(page,since){
  let changed=false;
  for(const row of page.data)if(updateReceipt(row.id,page.readStates?.[row.id],since))changed=true;
  if(changed){syncUnreadDots();scheduleSeen()}
}
window.addEventListener('focus',scheduleSeen);window.addEventListener('blur',()=>clearTimeout(readTimer));
document.addEventListener('visibilitychange',scheduleSeen);
document.addEventListener('close',()=>requestAnimationFrame(scheduleSeen),true);
document.addEventListener('click',()=>requestAnimationFrame(scheduleSeen));
$('#conversation').addEventListener('scroll',scheduleSeen,{passive:true});
function syncThreadWorkingRow(row,status){
  if(!row)return;
  const waiting=status?.activeFlags?.some(flag=>flag==='waitingOnApproval'||flag==='waitingOnUserInput');
  const working=status?.type==='active'&&!waiting;
  row.querySelector('.thread-working-spinner').hidden=!working;
  if(working)row.setAttribute('aria-description',t('Working'));
  else row.removeAttribute('aria-description');
}
function updateSidebarThreadActivity(method,params){
  const threadId=params.threadId||state.active?.id;
  if(!threadId)return;
  const turnId=params.turn?.id;
  let status=params.status;
  if(method==='turn/started'){
    if(turnId)sidebarActiveTurns.set(threadId,turnId);
    status={type:'active'};
  }else if(method==='turn/completed'){
    const active=sidebarActiveTurns.get(threadId);
    if(turnId&&active&&turnId!==active)return;
    sidebarActiveTurns.delete(threadId);
    status={type:'idle'};
  }else if(status?.type!=='active'){
    sidebarActiveTurns.delete(threadId);
  }
  if(!status)return;
  let index=state.threads.findIndex(item=>item.id===threadId);
  if(index<0&&state.active?.id===threadId&&!state.active?.parentThreadId){
    const {turns,...summary}=state.active;state.threads.unshift({...summary,status});index=0;renderThreads();
  }
  if(index>=0)state.threads[index]={...state.threads[index],status};
  syncThreadWorkingRow(document.querySelector(`.thread-item[data-id="${CSS.escape(threadId)}"]`),status);
  threadListSignature='';syncUnreadDots();
}
let modelOverride=false,effortOverride=false,historyPageCount=1,historyEpoch=0;
let historySearchTimer;
async function searchHistoryPages(){
 const epoch=++historyEpoch,rows=new Map();let cursor;
 for(const filter of [{archived:false},{archived:true}]){
  do{
   const since=readClock,page=await rpc('thread/list',{...filter,limit:50,cursor});
   if(epoch!==historyEpoch)return;
   readPageStates(page,since);for(const t of page.data)rows.set(t.id,t);
   cursor=page.nextCursor;
  }while(cursor);
 }
 state.hasNext=false;applyThreadSummaries([...rows.values()]);renderThreads();
}
function searchChanged(){
 clearTimeout(historySearchTimer);historyEpoch++;renderThreads();
 historySearchTimer=setTimeout(()=>($('#threadSearch').value.trim()?searchHistoryPages():nativeHistory()).catch(e=>toast(e.message)),220);
}
async function nativeHistory(more=false){
 const epoch=++historyEpoch, rows=new Map(); let cursor;
 const target=historyPageCount+(more?1:0);
 for(let i=0;i<target;i++){
  const since=readClock,page=await rpc('thread/list',{cursor,limit:50});
  if(epoch!==historyEpoch)return;
  readPageStates(page,since);for(const row of page.data)rows.set(row.id,row);
  cursor=page.nextCursor;if(!cursor)break;
 }
 historyPageCount=target;state.hasNext=!!cursor;
 // Preserve any extra visible rows until their background metadata refresh finishes.
 const retained=cursor?state.threads.filter(t=>!t.archived&&!rows.has(t.id)&&(unreadThread(t)||failedThread(t)||t.id===state.active?.id)):[];
 applyThreadSummaries([...rows.values(),...retained]);
 if(more)renderThreads();
 // Paint page one immediately. Include older unread conversations without fetching their transcripts.
 if(cursor){
  const cursors=new Set();
  while(cursor&&epoch===historyEpoch&&!cursors.has(cursor)){
   cursors.add(cursor);const since=readClock;
   const page=await rpc('thread/list',{cursor,limit:50});if(epoch!==historyEpoch)return;
   readPageStates(page,since);
   for(const row of page.data)if(unreadThread(row)||failedThread(row)||row.id===state.active?.id)rows.set(row.id,row);
   cursor=page.nextCursor;
  }
  applyThreadSummaries([...rows.values()]);
 }
}

function renderThreads(){
  const list=$('#threadList'),q=$('#threadSearch').value.trim().toLowerCase(),groups=new Map;
  const focused=list.contains(document.activeElement)?document.activeElement:null;
  const rowId=focused?.closest('.thread-item')?.dataset.id,wasDelete=focused?.classList.contains('thread-delete');
  const groupKey=focused?.closest('.sidebar-project-row')?.parentElement?.dataset.project;
  list.innerHTML='';
  for(const thread of state.threads){if(q&&!titleOf(thread).toLowerCase().includes(q)&&!thread.cwd?.toLowerCase().includes(q)&&!thread.sidebarProject?.name?.toLowerCase().includes(q))continue;const key=sidebarProjectKey(thread),group=groups.get(key)||{key,name:thread.sidebarProject?.name,threads:[],recency:0};group.threads.push(thread);group.recency=Math.max(group.recency,Number(thread.recencyAt||thread.updatedAt)||0);groups.set(key,group)}
  const standalone=groups.get('__tasks__');
  groups.delete('__tasks__');
  const currentKey=currentSidebarProjectKey(),ordered=[...groups.values()].sort((a,b)=>(a.key===currentKey?-1:b.key===currentKey?1:b.recency-a.recency));
  for(const group of ordered){const containsActive=group.threads.some(thread=>thread.id===state.active?.id),expanded=Boolean(q)||(Object.hasOwn(sidebarProjectExpansion,group.key)?sidebarProjectExpansion[group.key]:containsActive||group.key===currentKey),section=document.createElement('section');section.className='sidebar-project-group';section.dataset.project=group.key;const heading=document.createElement('button');heading.type='button';heading.className='sidebar-project-row';heading.setAttribute('aria-expanded',String(expanded));heading.title=group.name||(group.key==='__tasks__'?t('Tasks'):shortPath(group.key));heading.innerHTML=`${codexIcon(group.key==='__tasks__'?'messageSquare':'folderOpen')}<span>${escapeHtml(group.name||sidebarProjectName(group.key))}</span>${codexIcon('chevronRight','sidebar-project-chevron')}`;section.append(heading);const threads=document.createElement('div');threads.className='sidebar-project-threads'+(expanded?' expanded':'');threads.setAttribute('aria-hidden',String(!expanded));threads.style.setProperty('--sidebar-thread-count',String(group.threads.length));heading.onclick=()=>{const next=heading.getAttribute('aria-expanded')!=='true';sidebarProjectExpansion[group.key]=next;saveSidebarProjectExpansion();heading.setAttribute('aria-expanded',String(next));threads.setAttribute('aria-hidden',String(!next));threads.classList.toggle('expanded',next);syncUnreadDots()};for(const thread of group.threads)threads.append(chatRow(thread));
    section.append(threads);list.append(section);
  }
  if(standalone){
    const block=document.createElement('section'), label=document.createElement('h3');
    block.className='standalone-chats';
    label.textContent=document.documentElement.lang?.toLowerCase().startsWith('zh')||t('Tasks')==='任务'?'对话':'Chats';
    label.style.cssText='margin:14px 8px 4px;font-size:13px;font-weight:500;color:var(--app-text-secondary)';
    block.append(label);
    standalone.threads.sort((a,b)=>(b.recencyAt||b.updatedAt||0)-(a.recencyAt||a.updatedAt||0));
    for(const chat of standalone.threads)block.append(chatRow(chat));
    list.append(block);
  }
  function chatRow(thread){const row=document.createElement('div');row.className='thread-item'+(state.active?.id===thread.id?' active':'');if(state.active?.id===thread.id)row.setAttribute('aria-current','true');row.dataset.id=thread.id;row.title=[titleOf(thread),shortPath(thread.cwd)].filter(Boolean).join(' — ');row.setAttribute('role','button');row.tabIndex=0;const name=document.createElement('span');name.className='thread-name';name.textContent=titleOf(thread);const meta=document.createElement('span');meta.className='thread-meta';const time=document.createElement('time');time.textContent=formatAge(thread.recencyAt||thread.updatedAt);meta.append(time);const remove=document.createElement('button');remove.type='button';remove.className='thread-delete';remove.title=t('Delete thread');remove.setAttribute('aria-label',t('Delete thread “{title}”',{title:titleOf(thread)}));remove.innerHTML=codexIcon('trash');remove.onkeydown=event=>event.stopPropagation();remove.onclick=event=>{event.stopPropagation();deleteThread(thread)};const spinner=document.createElement('span');spinner.className='turn-working-spinner thread-working-spinner';spinner.setAttribute('aria-hidden','true');row.append(spinner,name,meta,remove);syncThreadWorkingRow(row,thread.status);const open=()=>{openThread(thread.id)};row.onclick=event=>{if(event.target.closest('.thread-delete'))return;open()};row.onkeydown=event=>{if(event.target.closest('.thread-delete'))return;if(event.key==='Enter'||event.key===' '){event.preventDefault();open()}};return row;}
  if(!list.children.length)list.innerHTML='<div class="list-state">No matching tasks</div>';
  if(state.hasNext){const more=document.createElement('button');more.className='sidebar-project-row';more.type='button';more.textContent='加载更早的对话';more.onclick=()=>{more.disabled=true;nativeHistory(true).catch(e=>{more.disabled=false;toast(e.message)})};list.append(more)}
  // List refresh and the navigation paint replace rows. Keep keyboard focus on its logical target.
  const restore=rowId?list.querySelector(`.thread-item[data-id="${CSS.escape(rowId)}"]${wasDelete?' .thread-delete':''}`):
    groupKey?list.querySelector(`[data-project="${CSS.escape(groupKey)}"] > .sidebar-project-row`):null;
  syncUnreadDots();
  restore?.focus({preventScroll:true});
}
// History reads must not acquire the single writer. Resume only on explicit submission.
function conversationNotice(message, kind) {
  const node=document.createElement('div');
  node.className='list-state conversation-loading conversation-notice';
  node.dataset.notice=kind;
  node.setAttribute('role','status');
  const label=document.createElement('span');
  label.dataset.i18nUi='';
  label.textContent=message;
  if(kind==='pending'){
    const shape=document.createElement('span');
    shape.className='conversation-skeleton';
    shape.setAttribute('aria-hidden','true');
    shape.innerHTML='<i></i><i></i><i></i>';
    node.append(shape);
  }
  node.append(label);
  return node;
}
function finishConversationRead() {
  const root=$('#conversation');
  endPending(root);
  root.querySelector(':scope > [data-notice=pending]')?.remove();
  $('#threadReadHint').hidden=true;
}
function prepareThread(summary) {
  if(summary.id!==state.active?.id)leaveVideoThread();
  modelOverride=effortOverride=false;
  beginComposerDraft(summary.id);
  setActiveTurnId('');
  state.active=summary;
  loadThreadAccess(summary.id);
  renderModels();
  restoreDraft(summary.id);
  state.turnWindow=null;
  clearConversationRuntime();
  state.changes.clear();
  resetReviewState();
  closeComposerAutocomplete();
  renderContextTray();
  renderContextUsage();
  $('#conversation').replaceChildren();
}
function paintReadHistory(thread,root){
  // When a live update beats the snapshot, keep its DOM, latest text and approvals.
  // Fill missing history, then put historical turns before newer, live-only turns.
  const alreadyLive=root.querySelector('.turn')?new Set(state.items.keys()):null;
  for(const turn of thread.turns||[])renderTurn(turn,root,alreadyLive);
  if(alreadyLive){
    const order=new Map((thread.turns||[]).map((turn,index)=>[turn.id,index]));
    const rank=node=>order.get(node.dataset.userTurnId||node.dataset.turnId)??Infinity;
    const nodes=[...root.children],sorted=[...nodes].sort((a,b)=>rank(a)-rank(b));
    let cursor=root.firstElementChild;
    for(const node of sorted){if(node===cursor)cursor=cursor.nextElementSibling;else root.insertBefore(node,cursor)}
  }
  if(!root.children.length)root.append(conversationNotice('No conversation history loaded. Send a message to continue.','empty'));
  if(!alreadyLive)syncTurnRuntime(thread.turns?.at(-1));
}

async function historyPage(threadId, cursor = null) {
  const page = await rpc('thread/turns/list', {
    threadId, cursor, limit: DEFAULT_TURN_PAGE_SIZE, sortDirection: 'desc', itemsView: 'full'
  });
  if (!Array.isArray(page.data) || (page.nextCursor && page.nextCursor === cursor)) {
    throw new Error('Invalid conversation page');
  }
  return { turns: page.data.slice().reverse(), nextCursor: page.nextCursor };
}

async function readOpeningPage(threadId) {
  const [metadata, page] = await Promise.all([
    rpc('thread/read', {threadId, includeTurns: false}),
    historyPage(threadId).catch(error => {
      if (error.silentTransportSwitch) throw error;
      return null;
    })
  ]);
  if (!page?.turns.length && metadata.thread.turns?.length) return metadata;
  if (!page) return rpc('thread/read', {threadId, includeTurns: true});
  // A compaction is its own turn. It and failed/empty turns can fill a page.
  const turns=page.turns.slice(),seen=new Set(turns.map(t=>t.id)),cursors=new Set();
  let cursor=page.nextCursor;
  while(cursor&&!cursors.has(cursor)&&cursors.size<4&&!turns.some(t=>t.items?.some(i=>i.type==='userMessage'||i.type==='agentMessage'))){
    cursors.add(cursor);
    let older;
    try{older=await historyPage(threadId,cursor)}catch{break}
    turns.unshift(...older.turns.filter(t=>{if(seen.has(t.id))return false;seen.add(t.id);return true}));
    cursor=older.nextCursor;
  }
  return {thread: {...metadata.thread, turns}, readState:metadata.readState, nextCursor:cursor};
}

function addHistoryControl(threadId, cursor) {
  if (!cursor) return;
  const button = document.createElement('button');
  button.className = 'load-older';
  button.type = 'button';
  const history = {threadId, cursor, button, controls: [button], retryRequired: false};
  state.turnWindow = history;
  $('#conversation').prepend(button);
  for (const target of ['#changeList']) {
    const notice = document.createElement('div');
    notice.className = 'history-scope';
    notice.innerHTML = '<span>Only loaded messages are included.</span><button type="button"></button>';
    history.controls.push(notice.querySelector('button'));
    $(target).before(notice);
  }
  for (const control of history.controls) control.onclick = () => loadOlderTurns(history);
  setHistoryLoading(history, false);
}

function setHistoryLoading(history, loading) {
  for (const control of history.controls) {
    control.disabled = loading;
    control.textContent = loading ? 'Loading earlier messages…' : 'Load earlier messages';
  }
}

function clearHistoryControls() {
  document.querySelectorAll('.history-scope').forEach(node => node.remove());
}

let historyAnchor = null;
function stopHistoryAnchor() {
  historyAnchor?.observer.disconnect();
  historyAnchor = null;
}

function preserveHistoryAnchor(root, anchor, images) {
  if (historyAnchor && root.scrollTop === historyAnchor.scrollTop) {
    for (const image of images) historyAnchor.observer.observe(image);
    return historyAnchor.restore;
  }
  stopHistoryAnchor();
  if (!anchor) return;
  const offset = () => anchor.getBoundingClientRect().top - root.getBoundingClientRect().top;
  const top = offset();
  const restore = () => {
    root.scrollTop += offset() - top;
    if (historyAnchor) historyAnchor.scrollTop = root.scrollTop;
  };
  if (images.length) {
    const observer = new ResizeObserver(() => {
      if (historyAnchor?.observer === observer && root.scrollTop === historyAnchor.scrollTop) restore();
    });
    historyAnchor = {observer, restore, scrollTop: root.scrollTop};
    for (const image of images) observer.observe(image);
  }
  return restore;
}

function prependHistory(turns, history, nextCursor) {
  const {button} = history;
  const root = $('#conversation'), anchor = button.nextElementSibling;
  const staging = document.createElement('div');
  staging.hidden = true;
  root.prepend(staging);
  const review = state.activeReview, newerReviews = state.turnDiffs;
  state.turnDiffs = new Map();
  const changes = new Map(state.changes), newerTasks = state.sideTasks;
  state.sideTasks = new Map();
  try {
    for (const turn of turns) renderTurn(turn, staging);
    const restore = preserveHistoryAnchor(root, anchor, staging.querySelectorAll('img'));
    button.after(...staging.childNodes);
    state.active.turns.unshift(...turns);
    history.cursor = nextCursor;
    if (!nextCursor) {
      button.remove();
      clearHistoryControls();
      state.turnWindow = null;
    }
    restore?.();
  } finally {
    staging.remove();
    for (const [path, change] of changes) state.changes.set(path, change);
    for (const [id, newer] of newerTasks) {
      const task = state.sideTasks.get(id);
      if (!task) state.sideTasks.set(id, newer);
      else {
        for (const [key, value] of Object.entries(newer)) {
          if (value !== '' && value != null) task[key] = value;
        }
      }
    }
    if (newerTasks.size) scheduleAgentPaint();
    for (const [id, diff] of newerReviews) state.turnDiffs.set(id, diff);
    if (review) state.activeReview = review;
    renderChanges();
  }
}

async function loadOlderTurns(history) {
  const {threadId, cursor, button} = history;
  const current = () => state.turnWindow === history && threadId === state.active?.id;
  if (button.disabled || !current()) return;
  setHistoryLoading(history, true);
  try {
    const page = await historyPage(threadId, cursor);
    if (!current()) return;
    const known = new Set(state.active.turns.map(turn => turn.id));
    const older = page.turns.filter(turn => !known.has(turn.id) && !state.turns.has(turn.id));
    prependHistory(older, history, page.nextCursor);
    history.retryRequired = false;
  } catch (error) {
    if (!current()) return;
    history.retryRequired = true;
    if (!error.silentTransportSwitch) toast(t('Could not load earlier messages'));
  } finally {
    setHistoryLoading(history, false);
  }
}

let historyScrollTop = 0, readingHistory = false;
// A temporary height collapse clamps scrollTop even when the reader didn't move.
// Keep the same bottom anchor across a redraw, but yield immediately to a gesture.
let settlingEnd=false,settleFrame=0,gestureUntil=0;
function cancelEndRepair(){
  settlingEnd=false;cancelAnimationFrame(settleFrame);settleFrame=0;
}
function protectReader(){gestureUntil=performance.now()+350;cancelEndRepair()}
for(const type of ['touchstart','touchmove','wheel','pointerdown','keydown']){
  $('#conversation').addEventListener(type,protectReader,{passive:true});
}
function repairRedraw(){
  if(!compactWidth.matches||readingHistory||historyAnchor||!state.active?.id||performance.now()<gestureUntil)return;
  settlingEnd=true;
  if(settleFrame)return;
  const generation=activeThreadSyncGeneration;
  const fix=()=>{
    if(generation!==activeThreadSyncGeneration||readingHistory||historyAnchor||!compactWidth.matches){cancelEndRepair();return false}
    const root=$('#conversation');
    if(!nearConversationBottom(root))root.scrollTop=root.scrollHeight;
    historyScrollTop=root.scrollTop;
    return true;
  };
  settleFrame=requestAnimationFrame(()=>{
    if(fix())settleFrame=requestAnimationFrame(()=>{fix();cancelEndRepair()});
  });
}
function nearConversationBottom(root) {
  return root.scrollHeight - root.scrollTop - root.clientHeight < (compactWidth.matches?4:80);
}

function resumeFollowingBeforeUpdate() {
  if (readingHistory && nearConversationBottom($('#conversation'))) readingHistory = false;
}

$('#conversation').addEventListener('scroll', event => {
  const root = event.currentTarget, top = root.scrollTop;
  if (historyAnchor && top !== historyAnchor.scrollTop) stopHistoryAnchor();
  if (nearConversationBottom(root)) readingHistory = false;
  else if (top < historyScrollTop-1 && !settlingEnd) readingHistory = true;
  const history = state.turnWindow;
  if (readingHistory && top < historyScrollTop && top < 240 && history && !history.retryRequired) void loadOlderTurns(history);
  historyScrollTop = top;
}, {passive: true});

async function openThread(id,fallbackSummary=null,ancestors=new Set()){
  closeAgentReader();closeProjectPicker();
  finishConversationRead();
  const navigationRequest=threadNavigationRequestGate.next(),accessRevision=reviewerVersion,readSince=readClock;
  readConflicts.delete(id);paintedReceipt=null;clearTimeout(readTimer);
  setMobileSidebarOpen(false);
  const listedSummary=state.threads.find(x=>x.id===id),summary=listedSummary||fallbackSummary;
  const deferred=Boolean(fallbackSummary&&!listedSummary),provisional=Boolean(!deferred&&summary);
  const root=$('#conversation');
  if(!deferred){
    resetActiveThreadSync();
    rememberActiveThread(id);
    if(provisional){prepareThread(summary);renderHeader();renderThreads()}
    else {beginComposerDraft();setActiveTurnId('')}
  }
  const generation=activeThreadSyncGeneration;
  const isCurrent=()=>generation===activeThreadSyncGeneration&&threadNavigationRequestGate.isCurrent(navigationRequest);
  beginPending(root,()=>{
    // This timer may add a hint, never erase live messages, optimistic input or approvals.
    if(!provisional||root.childElementCount){$('#threadReadHint').hidden=false;return}
    root.append(conversationNotice('Loading conversation…','pending'));
  });
  try{
    const result=await readOpeningPage(id);
    if(!isCurrent())return false;
    // Previous releases remembered the child as the writable chat. Restore its owner instead.
    const parent=result.thread?.parentThreadId;
    if(parent){
      finishConversationRead();rememberAgentMeta(result.thread);
      if(ancestors.has(parent)||parent===id||ancestors.size>=12){rememberActiveThread(null);return false}
      ancestors.add(id);rememberActiveThread(parent);
      const restored=await openThread(parent,null,ancestors);
      if(restored&&state.active?.id===parent)showAgentReader({threadId:id,status:'unknown'},parent);
      return restored;
    }
    const latest=state.threads.find(item=>item.id===id);
    const thread=withSidebarProject({...(latest??summary),...result.thread});
    if(latest&&latest!==listedSummary){
      thread.sidebarProject=latest.sidebarProject;
      thread.projectId=latest.projectId;
    }
    resetActiveThreadSync();
    if(!provisional)prepareThread(thread);
    state.active=thread;rememberAgentMeta(thread);
    renderModels();
    rememberActiveThread(thread.id);
    renderHeader();
    renderThreads();
    paintReadHistory(thread,root);scheduleAgentPaint();
    updateReceipt(id,result.readState,readSince);syncUnreadDots();
    if(result.readState?.revision)paintedReceipt={id,revision:result.readState.revision};
    requestAnimationFrame(()=>requestAnimationFrame(scheduleSeen));
    if(accessRevision===reviewerVersion)restoreReviewer(thread);
    syncComposerSubmitState();
    addHistoryControl(id,result.nextCursor);
    revealScene(root);
    scrollOpenedThreadToBottom();
    scheduleActiveThreadSync(0);
    void syncPendingApprovals(id);
    return true;
  }catch(e){
    if(!isCurrent())return false;
    if(deferred){toast(e?.message||'Could not load side task');return false}
    if(!summary||state.active?.id!==id){if(!state.active)showEmpty();return false}
    if(root.querySelector('.turn'))toast('Could not load history. Send a message to start fresh.');
    else root.replaceChildren(conversationNotice('Could not load history. Send a message to start fresh.','error'));
    return false;
  }finally{
    if(isCurrent())finishConversationRead();
  }
}

function renderHeader(){const t=state.active;if(!t)return;$('#threadTitle').textContent=titleOf(t);if(t.projectless){state.projectless=true;state.workspaceContext=null;$('#projectName').textContent='Tasks';$('#projectPath').textContent='~';setHeadingPath('');renderSideFiles()}else{setHeadingPath(t.cwd);setWorkspace(t.cwd||state.config.home)}syncProjectControl();refreshComposerPlaceholder();$('#threadSource').textContent=t.source||'local'}
function showEmpty(){const root=$('#conversation');if(root.querySelector('[data-notice=pending]')&&root.getAttribute('aria-busy')==='true')return;const project=state.projectless?null:(state.workspaceContext?.project||$('#projectName').textContent?.trim());root.innerHTML=`<div class="empty-state" id="emptyState">${codexInterfaceMark('empty-codex-mark')}<h1>${project?`What can I help with in ${escapeHtml(project)}?`:'What can I help?'}</h1></div>`}
function ensureTurnTimeline(turnId,root=$('#conversation')){let turn=state.turns.get(turnId);if(turn?.isConnected)return turn;turn=document.createElement('article');turn.className='turn assistant-turn native-turn-timeline';turn.dataset.turnId=turnId;turn.innerHTML='<div class="assistant-body"><div class="turn-event-stream"></div></div><div class="worked-for-divider" data-worked-for-divider hidden><span>Worked</span><div></div></div><div class="turn-final-slot"></div>';root.append(turn);state.turns.set(turnId,turn);state.dividers.set(turnId,turn.querySelector('[data-worked-for-divider]'));return turn}
function formatWorkedDuration(durationMs){if(!Number.isFinite(durationMs)||durationMs<1000)return null;const seconds=Math.max(1,Math.round(durationMs/1000));if(seconds<60)return`${seconds}s`;const minutes=Math.floor(seconds/60),rest=seconds%60;return rest?`${minutes}m ${rest}s`:`${minutes}m`}
function turnDurationMs(turn={}){if(Number.isFinite(turn.durationMs))return turn.durationMs;if(Number.isFinite(turn.startedAt)&&Number.isFinite(turn.completedAt))return Math.max(0,(turn.completedAt-turn.startedAt)*1000);if(Number.isFinite(turn.startedAtMs)&&Number.isFinite(turn.completedAtMs))return Math.max(0,turn.completedAtMs-turn.startedAtMs);return undefined}
function syncWorkedForDivider(turnId,durationMs){const turn=state.turns.get(turnId),divider=state.dividers.get(turnId);if(!turn||!divider)return;if(Number.isFinite(durationMs))turn.dataset.durationMs=String(durationMs);const hasActivity=Boolean(turn.querySelector('[data-agent-activity-group]')),hasFinal=Boolean(turn.querySelector('[data-local-conversation-final-assistant]'));divider.hidden=turn.hasAttribute('data-generating')||!(hasActivity&&hasFinal);const duration=formatWorkedDuration(Number(turn.dataset.durationMs));divider.querySelector('span').textContent=duration?`Worked for ${duration}`:'Worked'}
function orderChildren(parent,nodes,paired=false){
  let cursor=parent.firstElementChild;
  for(const node of nodes){
    while(cursor&&!nodes.has(cursor))cursor=cursor.nextElementSibling;
    if(cursor===node)cursor=cursor.nextElementSibling;
    else if(cursor)cursor.before(...(paired?[node,node.nextElementSibling]:[node]));
  }
}
function reconcileTurnStream(turnId,stream,events){
  const blocks=new Set(),groups=new Map(),changed=new Set();
  let previous,group;
  for(const el of events){
    if(el.parentElement===stream){
      blocks.add(el);
      previous=null;
      continue;
    }
    const source=el.closest('[data-agent-activity-group]');
    if(!source||source.parentElement!==stream)continue;
    if(source!==previous){
      group=blocks.has(source)?createActivityGroup(stream,el.dataset.itemId):source;
      blocks.add(group);
      groups.set(group,new Set());
      previous=source;
    }
    if(group!==source){
      group.querySelector('.activity-items').append(el,el.nextElementSibling);
      changed.add(source);
      changed.add(group);
    }
    groups.get(group).add(el);
  }
  for(const [activity,rows] of groups)orderChildren(activity.querySelector('.activity-items'),rows,true);
  for(const activity of changed)updateActivitySummary(activity);
  orderChildren(stream,blocks);
  if(stream.lastElementChild?.matches('[data-agent-activity-group]'))state.activities.set(turnId,stream.lastElementChild);
}
function showCompactBoundary(turnId,root=$('#conversation')){
  if(!turnId)return;
  const timeline=ensureTurnTimeline(turnId,root);
  if(timeline.querySelector('[data-compact-boundary]'))return;
  const mark=document.createElement('div');mark.className='worked-for-divider';
  mark.dataset.compactBoundary='';mark.innerHTML='<span></span><div></div>';
  mark.firstElementChild.textContent=projectText('上下文已压缩','Context compacted');
  timeline.append(mark);
}
function renderTurn(turn,root=$('#conversation'),preserveItems=null){
  if(turn.status==='completed'&&turn.items?.some(i=>i.type==='contextCompaction'))showCompactBoundary(turn.id,root);
  const stream=state.turns.get(turn.id)?.querySelector('.turn-event-stream');
  const events=stream?new Set():null;
  for(const [index,item] of (turn.items||[]).entries()){
    if(preserveItems?.has(item.id))continue;
    const steering=index>0||String(item.legacyId??item.id).startsWith('host-user-');
    const el=upsertItem(item,turn.id,root,false,steering);
    if(el)events?.add(el);
  }
  if(stream&&!preserveItems)reconcileTurnStream(turn.id,stream,events);
  syncWorkedForDivider(turn.id,turnDurationMs(turn));
  showTurnFailure(turn,root);
}
function textFromInput(content=[]){return displayAttachmentText(content.filter(x=>x.type==='text').map(x=>x.text).join('\n'))}
function claimOptimisticUser(item,root){if(String(item.id).startsWith('local-'))return null;const text=textFromInput(item.content),candidates=[...root.querySelectorAll('.user-turn[data-optimistic-user="true"]')];const el=candidates.find(node=>node.querySelector('.user-message')?.textContent===text);if(!el)return null;for(const[id,node]of state.items)if(node===el)state.items.delete(id);delete el.dataset.optimisticUser;state.items.set(item.id,el);return el}
function placeUserMessage(el,turnId,root,steering){
  const timeline=state.turns.get(turnId);
  const inStream=steering??Boolean(root.querySelector(`.user-turn[data-user-turn-id="${CSS.escape(turnId)}"]`)
    ||timeline?.querySelector('.turn-event-stream > *, .turn-final-slot > *'));
  el.dataset.userTurnId=turnId;
  if(inStream){
    ensureTurnTimeline(turnId,root).querySelector('.turn-event-stream').append(el);
  }else if(timeline?.isConnected){
    root.insertBefore(el,timeline);
  }else{
    root.append(el);
  }
}
function agentMessageIdFamily(id){const value=String(id||'');return /^item[-_]/.test(value)?'app':/^(?:msg_|host-message-)/.test(value)?'rollout':''}
function claimEquivalentAgentMessage(item,turnId){const family=agentMessageIdFamily(item.id);if(!family)return null;const text=agentMessageText(item,''),commentary=item.phase==='commentary';for(const[id,node]of state.items){if(agentMessageIdFamily(id)===family||node.closest('[data-turn-id]')?.dataset.turnId!==turnId)continue;const body=node.querySelector('.message-text'),existingCommentary=node.dataset.localConversationCommentary!==undefined;if(existingCommentary===commentary&&body?.dataset.raw===text){state.items.set(item.id,node);return node}}return null}
function placeAgentMessage(el,item,timeline){const commentary=item.phase==='commentary',slot=timeline.querySelector(commentary?'.turn-event-stream':'.turn-final-slot');el.className=commentary?'assistant-response assistant-commentary':'assistant-response';if(commentary){delete el.dataset.localConversationFinalAssistant;el.dataset.localConversationCommentary=''}else{delete el.dataset.localConversationCommentary;el.dataset.localConversationFinalAssistant=''}if(el.parentElement!==slot)slot.append(el)}
setImageThreadProvider(()=>state.active?.id);
function imageCwd(item={}){return item.cwd||state.active?.cwd||state.config.defaultCwd||'.'}
// The tool reports the call's outcome, not necessarily the worker's outcome.
const agentFamilies=new Map(),agentMeta=new Map(),agentOpenGroups=new Set();
let agentPaint=0,agentLoads=0;
const agentQueue=new Map(),agentPending=new Set();
function agentName(task){
  const meta=agentMeta.get(task.threadId);
  for(const value of [meta?.agentNickname,task.nickname,task.agentPath,meta?.agentRole]){
    const leaf=String(value||'').split('/').filter(Boolean).at(-1)?.trim();
    if(leaf&&leaf!==task.threadId&&!/^(?:root|[\da-f-]{24,})$/i.test(leaf))return leaf.replace(/_/g,' ').slice(0,65);
  }
  return `Agent ${task.number||1}`;
}
function taskStatusLabel(status){
  const pair={completed:['已完成','Completed'],interrupted:['已中断','Interrupted'],errored:['失败','Failed'],shutdown:['已关闭','Closed'],notFound:['不可用','Unavailable'],pendingInit:['启动中','Starting'],running:['运行中','Running']}[status];
  return pair?projectText(...pair):projectText('状态未知','Unknown');
}
function taskText(text){return typeof text==='string'?text.replace(/\s+/g,' ').trim().replace(/\/root\/[\w./-]+/g,s=>s.split('/').at(-1)).slice(0,480):''}
function mergeAgentEvent(tasks,item){
  const activity=item.type==='subAgentActivity';
  const ids=activity?[item.agentThreadId]:[...new Set([...(item.receiverThreadIds||[]),...Object.keys(item.agentsStates||{})])];
  for(const id of ids){
    if(!id||id===item.senderThreadId)continue;
    const task=tasks.get(id)||{threadId:id,number:tasks.size+1,status:'unknown'};
    const reported=item.agentsStates?.[id];
    if(item.agentPath)task.agentPath=item.agentPath;
    if(item.prompt)task.prompt=taskText(item.prompt);
    if(item.model)task.model=item.model;
    if(item.reasoningEffort)task.reasoningEffort=item.reasoningEffort;
    if(reported?.message)task.message=taskText(reported.message);
    if(reported?.status)task.status=reported.status;
    else if(activity){
      if(item.kind==='completed')task.status='completed';
      else if(item.kind==='interrupted')task.status='interrupted';
      else if(item.kind==='started'||item.kind==='interacted')task.status='running';
    }else if(item.status==='failed'&&item.tool==='spawnAgent')task.status='errored';
    else if(item.tool==='spawnAgent'&&task.status==='unknown')task.status='pendingInit';
    else if(item.status==='completed'&&item.tool==='closeAgent')task.status='shutdown';
    else if(item.status==='completed'&&item.tool==='interruptAgent')task.status='interrupted';
    else if(['resumeAgent','followupTask'].includes(item.tool)&&item.status!=='failed')task.status='running';
    tasks.set(id,task);
  }
  return ids.filter(id=>tasks.has(id));
}
function rememberAgentMeta(t){
  if(!t?.id)return;
  const {id,agentNickname,agentRole,parentThreadId}=t;
  agentMeta.set(id,{id,agentNickname,agentRole,parentThreadId});
  if(agentMeta.size>400)agentMeta.delete(agentMeta.keys().next().value);
}
function readAgentNames(){
  while(agentLoads<3&&agentQueue.size){
    const [id,parent]=agentQueue.entries().next().value;agentQueue.delete(id);
    if(agentMeta.has(id)||agentPending.has(id)||![state.active?.id,state.active?.parentThreadId].includes(parent))continue;
    agentLoads++;agentPending.add(id);
    rpc('thread/read',{threadId:id,includeTurns:false}).then(({thread})=>{
      if(thread?.id!==id||thread.parentThreadId&&thread.parentThreadId!==parent)return;
      rememberAgentMeta(thread);if(state.active?.id===parent||state.active?.parentThreadId===parent)scheduleAgentPaint();
    }).catch(()=>{}).finally(()=>{agentPending.delete(id);agentLoads--;readAgentNames()});
  }
}
function scheduleAgentPaint(){
  if(agentPaint)return;
  agentPaint=requestAnimationFrame(()=>{
    agentPaint=0;
    for(const section of document.querySelectorAll('#conversation .agent-group'))paintAgentGroup(section);
    renderSideTasks();readAgentNames();
  });
}
// Read child summaries only when the user expands a group or opens its list.
const agentDetails=new Map(),detailQueue=new Map(),inFlightAgents=new Set();
const detailKey=(parent,id)=>parent+'|'+id;
function extractAgentDetail(turn){
  const items=turn.items||[],reply=[...items].reverse().find(i=>i.type==='agentMessage'&&i.phase!=='commentary');
  const user=items.find(i=>i.type==='userMessage'),status={completed:'completed',inProgress:'running',failed:'errored',interrupted:'interrupted'}[turn.status];
  return {status,prompt:taskText(user&&textFromInput(user.content)),message:taskText(reply?.text||turn.error?.message),at:Date.now()};
}
function requestAgentDetail(parent,id){
  const key=detailKey(parent,id),prior=agentDetails.get(key);
  if(inFlightAgents.has(key)||prior&&Date.now()-prior.at<30000)return;
  detailQueue.set(key,{parent,id});pumpDetails();
}
function pumpDetails(){
  while(inFlightAgents.size<2&&detailQueue.size){
    const [key,{parent,id}]=detailQueue.entries().next().value;detailQueue.delete(key);
    if(![state.active?.id,state.active?.parentThreadId].includes(parent))continue;
    inFlightAgents.add(key);
    rpc('thread/turns/list',{threadId:id,limit:1,sortDirection:'desc',itemsView:'summary',deferImages:true}).then(r=>{
      if(!r?.data?.[0])return;
      const prev=agentDetails.get(key);if(prev?.live)return;
      agentDetails.set(key,extractAgentDetail(r.data[0]));
      if(agentDetails.size>160)agentDetails.delete(agentDetails.keys().next().value);
      if([state.active?.id,state.active?.parentThreadId].includes(parent))scheduleAgentPaint();
    }).catch(()=>{}).finally(()=>{inFlightAgents.delete(key);pumpDetails()});
  }
}
function enrichedAgent(task,parent){
  const details=agentDetails.get(detailKey(parent,task.threadId));
  if(!details)return task;
  return {...task,status:details.status||task.status,prompt:task.prompt||details.prompt,message:details.message||task.message};
}
function noteWorker(id,turn){
  if(!id||!turn?.id)return;
  const parent=agentMeta.get(id)?.parentThreadId||(state.sideTasks.has(id)?state.active?.id:null);
  if(!parent)return;
  const key=detailKey(parent,id),detail=extractAgentDetail(turn),previous=agentDetails.get(key);
  if(!detail.prompt)detail.prompt=previous?.prompt;
  if(!detail.message&&turn.status==='completed')detail.message=previous?.message;
  agentDetails.set(key,{...detail,live:true});
  scheduleAgentPaint();
}

function agentRow(task,parent,inline=false){
  task=enrichedAgent(task,parent);
  const button=document.createElement('button');button.type='button';button.className='side-task-card'+(inline?' agent-inline':'');button.dataset.threadId=task.threadId;
  const status=taskStatusLabel(task.status),name=agentName(task);
  button.innerHTML=`<span class="agent-state" aria-hidden="true"></span><span class="side-task-copy"><strong></strong></span><span class="side-task-status"></span>${codexIcon('chevronRight')}`;
  button.dataset.status=task.status;
  if(inline&&agentReader?.id===task.threadId&&agentPaneVisible())button.setAttribute('aria-current','true');
  button.querySelector('strong').textContent=name;button.querySelector('.side-task-status').textContent=status;
  const copy=button.querySelector('.side-task-copy');
  const hint=String(task.agentPath||'').split('/').at(-1).replace(/_/g,' ');
  const purpose=task.prompt||((hint&&hint!==name&&hint!==task.threadId&&!/^[a-f0-9-]{20,}$/i.test(hint))?hint:'');
  for(const text of [purpose,task.message])if(text){const line=document.createElement('small');line.textContent=text;copy.append(line)}
  button.onclick=()=>showAgentReader(task,parent);return button;
}
function paintAgentGroup(section){
  const tasks=[...section.workers.values()].map(t=>enrichedAgent(t,section.ownerId));if(!tasks.length)return;
  const busy=tasks.filter(t=>['running','pendingInit'].includes(t.status)).length;
  const failed=tasks.filter(t=>t.status==='errored').length;
  const done=tasks.filter(t=>t.status==='completed').length;
  const parts=[projectText(`${tasks.length} 个子 Agent`,`${tasks.length} subagents`)];
  if(busy)parts.push(projectText(`${busy} 运行中`,`${busy} running`));
  if(done)parts.push(projectText(`${done} 已完成`,`${done} completed`));
  if(failed)parts.push(projectText(`${failed} 失败`,`${failed} failed`));
  const stopped=tasks.filter(t=>['shutdown','interrupted','notFound'].includes(t.status)).length;
  if(stopped)parts.push(projectText(`${stopped} 停止`,`${stopped} stopped`));
  section.querySelector('summary').textContent=parts.join(' · ');
  section.querySelector('.agent-rows').replaceChildren(...tasks.map(t=>agentRow(t,section.ownerId,true)));
}
function updateSideTasks(item,turnId,root,live){
  const parent=state.active?.id;
  const ids=mergeAgentEvent(state.sideTasks,item);
  if(!parent||!ids.length)return null;
  const timeline=ensureTurnTimeline(turnId,root),stream=timeline.querySelector('.turn-event-stream');
  let group=stream.querySelector(':scope > .agent-group');
  if(!group){
    group=document.createElement('details');group.className='agent-group';group.ownerId=parent;group.workers=new Map();
    const key=parent+':'+turnId;group.open=agentOpenGroups.has(key);
    group.innerHTML='<summary></summary><div class="agent-rows"></div>';
    group.ontoggle=()=>{
      if(group.open){agentOpenGroups.add(key);for(const id of group.workers.keys())requestAgentDetail(parent,id)}
      else agentOpenGroups.delete(key);
    };stream.append(group);
  }
  mergeAgentEvent(group.workers,item);
  for(const id of ids){
    if(live&&(item.type==='subAgentActivity'||item.agentsStates?.[id]?.status)){
      const key=detailKey(parent,id),prior=agentDetails.get(key),latest=state.sideTasks.get(id);
      // A fresh progress event supersedes a previously fetched snapshot, not vice versa.
      if(!(prior?.status==='errored'&&item.kind==='completed')){
        const message=item.agentsStates?.[id]?.message;
        agentDetails.set(key,{prompt:latest.prompt||prior?.prompt,status:latest.status,
          message:message?taskText(message):latest.status==='completed'?prior?.message:undefined,at:Date.now(),live:true});
      }
    }
    if(!agentMeta.has(id)&&!agentPending.has(id))agentQueue.set(id,parent);
    const task=group.workers.get(id);if(task)task.number=state.sideTasks.get(id).number;
  }
  scheduleAgentPaint();return group;
}
const agentDirectories=new Map(),directoryRequests=new Set();
async function loadDirectory(parent){
  const cached=agentDirectories.get(parent);
  if(!parent||directoryRequests.has(parent)||cached&&Date.now()-cached.at<30000)return;
  directoryRequests.add(parent);
  try{
    const tasks=new Map(),seen=new Set();let cursor;
    do{
      const page=await rpc('host/agents',{parentThreadId:parent,cursor});
      for(const t of page.data||[]){
        if(t.parentThreadId!==parent||!t.id||t.id===parent)continue;
        rememberAgentMeta(t);
        tasks.set(t.id,{threadId:t.id,number:tasks.size+1,agentPath:t.agentPath,status:t.status?.type==='active'?'running':'unknown'});
      }
      cursor=page.nextCursor;
      if(!cursor||seen.has(cursor))break;seen.add(cursor);
    }while(true);
    agentDirectories.set(parent,{tasks,at:Date.now()});
    if(agentDirectories.size>30)agentDirectories.delete(agentDirectories.keys().next().value);
  }catch{agentDirectories.set(parent,{tasks:cached?.tasks||new Map(),at:Date.now()})}
  finally{
    directoryRequests.delete(parent);
    if(state.active?.id===parent)scheduleAgentPaint();
  }
}
function fullFamily(family){
  if(!family)return null;
  const tasks=new Map(family.tasks);
  for(const [id,entry] of agentDirectories.get(family.id)?.tasks||[])if(!tasks.has(id))tasks.set(id,{...entry,number:tasks.size+1});
  return {...family,tasks};
}
function currentFamily(){
  const thread=state.active;if(!thread)return null;
  if(state.sideTasks.size){
    agentFamilies.set(thread.id,{id:thread.id,title:thread.agentNickname||titleOf(thread),parent:thread.parentThreadId,tasks:new Map(state.sideTasks)});
    if(agentFamilies.size>30)agentFamilies.delete(agentFamilies.keys().next().value);
  }
  return agentFamilies.get(thread.id)||{id:thread.id,title:thread.agentNickname||titleOf(thread),parent:thread.parentThreadId,tasks:new Map()};
}
function renderSideTasks(){
  const list=$('#sideTaskList');if(!list)return;
    const own=fullFamily(currentFamily());
  const show=agentPaneVisible();
  if(show&&state.active?.id)void loadDirectory(state.active.id);
  const savedTop=$('#sideTaskPanel').scrollTop;
  list.replaceChildren();
  if(own)for(const task of own.tasks.values()){
    list.append(agentRow(task,own.id));
    if(show&&!agentReader)requestAgentDetail(own.id,task.threadId);
  }
  if(!agentReader)$('#sideTaskPanel').scrollTop=savedTop;
  if(!list.childElementCount){
    const empty=document.createElement('div');empty.className='side-task-empty';
    empty.textContent=directoryRequests.has(state.active?.parentThreadId||state.active?.id)?projectText('正在加载子 Agent…','Loading subagents…'):projectText('暂无子 Agent','No subagents');list.append(empty);
  }
  const summary=$('#summarySideTasks'),count=own?.tasks.size||0;
  if(show&&$('#utilityTab').dataset.sidePanelTab==='side-task')$('#utilityTab').textContent=projectText('子 Agent','Subagents');
  if(summary){summary.replaceChildren();if(count){const link=document.createElement('button');link.type='button';link.className='agent-link';link.textContent=projectText(`查看 ${count} 个子 Agent`,`View ${count} subagents`);link.onclick=()=>openUtilityPanel('side-task');summary.append(link)}else summary.textContent=projectText('暂无子 Agent','No subagents')}
}
// The Subagents tab owns its own navigation and DOM. Never enter the worker in the composer.
let agentReader=null;
function agentPaneVisible(){return !$('#sidePanel').hidden&&!$('#sideTaskPanel').hidden}
function closeAgentReader(restore=false){
  const view=agentReader;if(!view)return;
  agentReader=null;clearTimeout(view.timer);cancelAnimationFrame(view.frame||0);view.root.remove();
  for(const row of document.querySelectorAll('.agent-inline[aria-current]'))row.removeAttribute('aria-current');
  const list=$('#sideTaskList');list.hidden=false;$('#sideTaskPanel').classList.remove('reading-agent');
  if(restore){
    renderSideTasks();$('#sideTaskPanel').scrollTop=view.listTop;
    const target=[...list.children].find(el=>el.dataset.threadId===view.id);
    target?.focus({preventScroll:true});
  }
}
function readerNode(tag,cls,text){
  const node=document.createElement(tag);node.className=cls;if(text)node.textContent=text;return node;
}
function readerTurn(turn,view){
  const block=readerNode('article','agent-read-turn');
  let tools=null;
  for(const item of turn.items||[]){
    if(item.type==='userMessage'){
      tools=null;
      const prompt=readerNode('div','agent-read-prompt',textFromInput(item.content||[]));
      prompt.insertAdjacentHTML('beforeend',renderItemImages(item,{cwd:view.cwd}));block.append(prompt);
    }else if(item.type==='agentMessage'){
      tools=null;
      const body=readerNode('div','message-text'),text=agentMessageText(item);
      body.innerHTML=renderAssistantMarkdown(text,{cwd:view.cwd})+renderItemImages(item,{cwd:view.cwd,excludeText:text});block.append(body);
    }else if(item.type==='imageView'||item.type==='imageGeneration'){
      const images=renderItemImages(item,{cwd:view.cwd});if(images)block.insertAdjacentHTML('beforeend',images);
    }else if(['commandExecution','fileChange','mcpToolCall','dynamicToolCall','webSearch','plan'].includes(item.type)){
      if(!tools){tools=readerNode('details','agent-read-tools');tools.append(readerNode('summary',''));block.append(tools)}
      const data=summarizeActivity(item),title=[t(data.label),data.detail].filter(Boolean).join(' · ');
      tools.append(readerNode('div','agent-read-action',title));
      tools.firstChild.textContent=projectText(`处理过程 · ${tools.childElementCount-1}`,`Activity · ${tools.childElementCount-1}`);
    }else if(item.type==='contextCompaction')block.append(readerNode('div','agent-read-meta',projectText('上下文已压缩','Context compacted')));
  }
  if(turnFailed(turn))block.append(readerNode('div','turn-failure',failureReason(turn.error)));
  // Local image links belong to this child. Keep the main chat's global renderer untouched.
  for(const el of block.querySelectorAll('[data-image-src],img[src]')){
    const value=el.dataset.imageSrc||el.getAttribute('src');if(!value?.startsWith('/api/images/local?'))continue;
    const url=new URL(value,location.origin);url.searchParams.set('threadId',view.id);
    const target=url.pathname+url.search;
    if(el.dataset.imageSrc)el.dataset.imageSrc=target;else el.setAttribute('src',target);
  }
  for(const el of block.querySelectorAll('[data-file-reference]:not([data-image-src])'))el.replaceWith(document.createTextNode(el.textContent));
  return block;
}
function paintReader(view,prepend=false){
  if(view!==agentReader)return;
  const {body,turns}=view,oldTop=body.scrollTop,height=body.scrollHeight;
  const follow=height-body.clientHeight-oldTop<20;
  const opened=[...body.querySelectorAll('details')].map(el=>el.open);
  const fragment=document.createDocumentFragment();
  if(view.cursor){
    const older=readerNode('button','agent-older',projectText('加载更早的记录','Load earlier messages'));older.type='button';
    older.onclick=()=>{if(!view.busy){older.disabled=true;void readAgentPane(view,'older')}};fragment.append(older);
  }
  let visible=false;
  for(const turn of turns){const block=readerTurn(turn,view);if(block.childElementCount){visible=true;fragment.append(block)}}
  if(!visible)fragment.append(readerNode('p','agent-read-meta',projectText('暂无消息','No messages yet')));
  body.replaceChildren(fragment);
  const next=[...body.querySelectorAll('details')];
  if(view.painted)opened.forEach((open,i)=>{const el=next[i+(prepend?next.length-opened.length:0)];if(el)el.open=open});
  body.scrollTop=prepend?oldTop+body.scrollHeight-height:!view.painted||follow?body.scrollHeight:oldTop;
  view.painted=true;
  const status=turns.length?extractAgentDetail(turns.at(-1)).status:null;
  if(status){view.status.textContent=taskStatusLabel(status);view.root.dataset.status=status}
}
function scheduleReader(view,delay){
  if(!view||agentReader!==view)return;
  clearTimeout(view.timer);
  if(!agentPaneVisible()||document.hidden)return;
  view.timer=setTimeout(()=>readAgentPane(view,'update'),delay);
}
async function readAgentPane(view,mode){
  if(view!==agentReader||view.parent!==state.active?.id||!agentPaneVisible())return;
  if(view.busy){view.again=true;return}
  view.busy=true;clearTimeout(view.timer);
  try{
    if(!view.cwd){
      const {thread}=await rpc('thread/read',{threadId:view.id,includeTurns:false});
      if(view!==agentReader)return;
      if(thread?.id!==view.id||thread.parentThreadId&&thread.parentThreadId!==view.parent)throw Error('Agent mismatch');
      rememberAgentMeta(thread);view.name.textContent=agentName(view.task);
      view.cwd=thread.cwd||state.active?.cwd||'.';
    }
    const older=mode==='older';
    const page=await historyPage(view.id,older?view.cursor:null);
    if(view!==agentReader||state.active?.id!==view.parent)return;
    const fresh=page.turns,latest=fresh.at(-1);
    if(older){
      const ids=new Set(view.turns.map(t=>t.id));view.turns.unshift(...fresh.filter(t=>!ids.has(t.id)));view.cursor=page.nextCursor;
    }else{
      const ids=new Set(fresh.map(t=>t.id));
      if(!view.painted)view.cursor=page.nextCursor;
      view.turns=[...view.turns.filter(t=>!ids.has(t.id)),...fresh];
    }
    view.warning.hidden=true;
    if(!older&&latest){
      const key=detailKey(view.parent,view.id),prior=agentDetails.get(key),detail=extractAgentDetail(latest);
      detail.prompt=detail.prompt||prior?.prompt;agentDetails.set(key,detail);
      if(!view.painted||prior?.status!==detail.status||prior?.message!==detail.message)scheduleAgentPaint();
    }
    paintReader(view,older);
  }catch{
    if(view!==agentReader)return;
    if(!view.painted)view.body.replaceChildren();
    view.warning.hidden=false;view.warning.textContent=projectText('无法读取子 Agent 记录','Could not load subagent history');
    const more=view.body.querySelector('.agent-older');if(more)more.disabled=false;
  }finally{
    view.busy=false;
    if(view===agentReader){
      const again=view.again;view.again=false;
      if(again||!view.warning.hidden||['running','pendingInit','unknown'].includes(view.root.dataset.status))scheduleReader(view,again?160:view.warning.hidden?7000:3500);
    }
  }
}
function watchReader(method,p){
  const view=agentReader;
  if(!view||p.threadId!==view.id||!agentPaneVisible())return;
  if(method==='turn/started'||method==='turn/completed'||method==='error'||method==='thread/status/changed')scheduleReader(view,120);
  else if(method==='item/agentMessage/delta'&&p.delta&&p.itemId&&view.painted){
    const turn=view.turns.find(t=>t.id===p.turnId);
    if(!turn||turn.status!=='inProgress')return;
    let item=turn.items.find(t=>t.id===p.itemId);
    if(!item){item={type:'agentMessage',id:p.itemId,text:''};turn.items.push(item)}
    if(item.type!=='agentMessage')return;
    item.text=(item.text||'')+p.delta;
    if(!view.frame)view.frame=requestAnimationFrame(()=>{view.frame=0;paintReader(view)});
  }else if(method==='item/completed'&&!view.queued){
    view.queued=true;setTimeout(()=>{view.queued=false;if(agentReader===view&&agentPaneVisible())scheduleReader(view,80)},900);
  }
}
function showAgentReader(task,parent){
  if(!task?.threadId||state.active?.id!==parent||task.threadId===parent)return;
  closeAgentReader();
  const panel=$('#sideTaskPanel'),list=$('#sideTaskList'),listTop=panel.scrollTop;
  openUtilityPanel('side-task');
  const root=readerNode('section','agent-reader'),head=readerNode('div','agent-reader-head');
  const back=readerNode('button','agent-back');back.type='button';back.innerHTML=codexIcon('chevronLeft');
  back.setAttribute('aria-label',projectText('返回子 Agent 列表','Back to Subagents'));back.title=back.getAttribute('aria-label');
  const name=readerNode('strong','agent-read-name',agentName(task)),status=readerNode('span','agent-read-status',taskStatusLabel(task.status));
  const body=readerNode('div','agent-read-body',projectText('加载中…','Loading…')),warning=readerNode('div','turn-failure');
  warning.hidden=true;body.tabIndex=0;body.setAttribute('role','region');body.setAttribute('aria-label',projectText('子 Agent 记录，只读','Subagent history, read only'));
  root.dataset.status=task.status;head.append(back,name,readerNode('span','agent-state'),status);root.append(head,warning,body);
  list.hidden=true;panel.classList.add('reading-agent');panel.append(root);panel.scrollTop=0;
  const view=agentReader={root,body,warning,name,status,parent,id:task.threadId,task,listTop,turns:[],cursor:null};
  for(const row of document.querySelectorAll('.agent-inline'))if(row.dataset.threadId===view.id)row.setAttribute('aria-current','true');
  back.onclick=()=>closeAgentReader(true);requestAnimationFrame(()=>{if(agentReader===view)back.focus({preventScroll:true})});
  void readAgentPane(view,'open');
}
document.addEventListener('visibilitychange',()=>{if(!document.hidden&&agentReader)scheduleReader(agentReader,0)});


function upsertItem(item,turnId,root=$('#conversation'),live=true,steering){
  if(item.type==='contextCompaction')return;
  if(item.type==='collabAgentToolCall'||item.type==='subAgentActivity')return updateSideTasks(item,turnId,root,live);
  if(item.type==='reasoning'){
    const previous=state.activityItems.get(turnId)?.get(String(item.id));
    item={...item,
      summary:joinActivityText(item.summary).trim()?item.summary:previous?.summary,
      content:joinActivityText(item.content).trim()?item.content:previous?.content,
    };
    if(!summarizeActivity(item).active&&!activityOutput(item)){
      const group=state.turns.get(turnId)?.querySelector(`[data-item-id="${CSS.escape(String(item.id))}"]`)?.closest('[data-agent-activity-group]');
      group?.remove();
      if(turnId===activeTurnId())syncTurnWorkingIndicator();
      state.activityItems.get(turnId)?.delete(String(item.id));
      syncWorkedForDivider(turnId);
      return;
    }
  }
  root.querySelector('#emptyState')?.remove();
  root.querySelector(':scope > [data-notice]')?.remove();
  let el=state.items.get(item.id),row;
  if(item.type==='userMessage'&&item.legacyId){
    const legacy=state.items.get(item.legacyId);
    if(legacy?.dataset.userTurnId===turnId){
      if(el&&el!==legacy)el.remove();
      state.items.delete(item.legacyId);
      state.items.set(item.id,legacy);
      el=legacy;
    }
  }
  if(!el&&item.type==='userMessage'){
    el=claimOptimisticUser(item,root);
    if(el)el.dataset.userTurnId=turnId;
  }
  if(!el&&item.type==='agentMessage')el=claimEquivalentAgentMessage(item,turnId);if(!el){
    if(item.type==='userMessage'){el=document.createElement('article');el.className='turn user-turn';if(String(item.id).startsWith('local-'))el.dataset.optimisticUser='true';el.innerHTML='<div class="user-message"></div>';placeUserMessage(el,turnId,root,steering)}
    else if(item.type==='agentMessage'){const timeline=ensureTurnTimeline(turnId,root);el=document.createElement('div');el.innerHTML='<div class="message-text"></div>';placeAgentMessage(el,item,timeline)}
    else if(item.type==='imageGeneration'){const timeline=ensureTurnTimeline(turnId,root);el=document.createElement('div');el.className='assistant-generated-image';timeline.querySelector('.turn-event-stream').append(el)}
    else if(['commandExecution','fileChange','mcpToolCall','dynamicToolCall','webSearch','reasoning','plan','imageView'].includes(item.type)){const id=activityItemId(item);el=ensureActivity(turnId,root,id,item.type==='imageView'||item.type==='reasoning');row=addActivity(item,el,id)}
    else return;
    if(item.type==='userMessage'||item.type==='agentMessage'||item.type==='imageGeneration')state.items.set(item.id,el);
  }
  if(item.type==='userMessage'){
    if(steering!==undefined&&steering!==(el.parentElement!==root))placeUserMessage(el,turnId,root,steering);
    releaseOptimisticImages(el);
    const bubble=el.querySelector('.user-message');
    bubble.textContent=textFromInput(item.content);
    const gallery=renderItemImages(item,{cwd:state.active?.cwd||imageCwd(item)});
    if(gallery)bubble.insertAdjacentHTML('beforeend',gallery);
  }
  if(item.type==='agentMessage'){const timeline=ensureTurnTimeline(turnId,root),body=el.querySelector('.message-text'),text=agentMessageText(item,body.dataset.raw??''),cwd=imageCwd(item);placeAgentMessage(el,item,timeline);body.dataset.raw=text;body.innerHTML=renderAssistantMarkdown(text,{cwd})+renderItemImages(item,{cwd,className:'message-image-grid structured-message-images',excludeText:text});syncWorkedForDivider(turnId)}
  if(item.type==='imageGeneration'){const html=renderItemImages(item,{cwd:imageCwd(item),className:'generated-image-grid'});el.innerHTML=html||`<div class="generated-image-pending ${item.status==='inProgress'?'active':''}">${item.status==='failed'?'Image generation failed':'Generating image'}</div>`}
  if(item.type==='fileChange'){for(const ch of item.changes||[]){const path=ch.path||ch.filePath||'Changed file';state.changes.set(path,ch)}syncTurnReviewFromItems(turnId);renderChanges()}
  if(item.type==='imageGeneration'&&turnId===activeTurnId())syncTurnWorkingIndicator();
  if(live)scrollBottom();
  return row||el;
}
function activityGroupExpansionKey(activity){const threadId=state.active?.id,turnId=activity.closest('[data-turn-id]')?.dataset.turnId,anchor=activity.dataset.activityGroupAnchor;return threadId&&turnId&&anchor?`codex-webui-activity-group:${threadId}:${turnId}:${anchor}`:null}
function savedActivityGroupExpansion(activity){if(activity.dataset.manualOpen!==undefined)return activity.dataset.manualOpen==='true';const key=activityGroupExpansionKey(activity),saved=key&&localStorage.getItem(key);return saved==='open'?true:saved==='closed'?false:null}
function rememberActivityGroup(activity,open){
  const key=activityGroupExpansionKey(activity);
  if(key)localStorage.setItem(key,open?'open':'closed');
  if(!key)activity.dataset.manualOpen=String(open);
}
function createActivityGroup(stream,itemId,standalone=false){
  const activity=document.createElement('div');
  activity.className='activity-group active';
  activity.dataset.agentActivityGroup='';
  activity.dataset.activityGroupAnchor=String(itemId||'activity');
  if(standalone)activity.dataset.standalone='true';
  activity.innerHTML=`<button class="activity-summary" aria-expanded="false"><span class="activity-summary-icon" aria-hidden="true"></span><span class="activity-summary-copy"></span><span class="activity-failures"></span>${icons.chevron}</button><div class="activity-items"></div>`;
  activity.querySelector('.activity-summary').onclick=event=>{
    const open=!event.currentTarget.classList.contains('open');
    rememberActivityGroup(activity,open);
    updateActivitySummary(activity);
    if(open)revealScene(activity.querySelector('.activity-items'));
  };
  stream.append(activity);
  return activity;
}
function ensureActivity(turnId,root,itemId,standalone=false){const turn=ensureTurnTimeline(turnId,root),stream=turn.querySelector('.turn-event-stream'),existing=itemId?turn.querySelector(`[data-item-id="${CSS.escape(String(itemId))}"]`)?.closest('[data-agent-activity-group]'):null;if(existing)return existing;let activity=standalone?null:state.activities.get(turnId);if(!activity?.isConnected||activity.parentElement!==stream||stream.lastElementChild!==activity||activity.dataset.standalone==='true'){activity=createActivityGroup(stream,itemId,standalone);state.activities.set(turnId,activity)}if(!state.activityItems.has(turnId))state.activityItems.set(turnId,new Map);return activity}
function joinActivityText(value){if(typeof value==='string')return value;if(Array.isArray(value))return value.filter(part=>typeof part==='string').join('\n');return''}
function activityOutput(item){if(item.type==='reasoning')return joinActivityText(item.summary).trim()||joinActivityText(item.content).trim();const output=item.aggregatedOutput??item.output?.aggregatedOutput??item.output;if(typeof output==='string')return output;if(Array.isArray(output))return output.join('\n');return joinActivityText(item.content)||(item.result?JSON.stringify(item.result,null,2):'')}
function commandText(item){return item.command||(item.commandActions||[]).map(action=>action?.command).filter(Boolean).join('\n')||''}
function commandExitCode(item){return item.exitCode??item.output?.exitCode}
function commandFooter(item,data){if(data.active)return{label:'',icon:''};if(item.executionStatus==='interrupted'||item.status==='interrupted'||item.status==='cancelled')return{label:'Stopped',icon:''};const exitCode=commandExitCode(item);if(data.tone==='error')return{label:exitCode==null?'Failed':`Exit code ${exitCode}`,icon:''};return{label:'Success',icon:icons.check}}
function renderCommandShell(out,item,data){if(out.dataset.outputKind!=='command'){out.dataset.outputKind='command';out.className='activity-output command-shell-wrap';out.innerHTML='<div class="command-shell"><div class="command-shell-body"><div class="command-shell-command"><span aria-hidden="true">$</span><code></code></div><div class="command-shell-output"><pre></pre></div></div><div class="command-shell-footer"></div></div>'}const output=activityOutput(item),pre=out.querySelector('.command-shell-output pre'),footer=commandFooter(item,data);out.querySelector('.command-shell-command code').textContent=commandText(item);pre.textContent=output||(data.active?'':'No output');pre.classList.toggle('empty',!output);out.querySelector('.command-shell-footer').innerHTML=`${footer.icon}<span>${footer.label}</span>`}
function inlineFileChangeDiff(change){const raw=unifiedDiffFromFileChanges([change]),review=parseUnifiedDiff(raw);if(!review.hasChanges){const diff=change.diff||change.unified_diff||'';return diff?`<pre>${escapeHtml(diff)}</pre>`:''}return `<div class="file-change-inline-diff">${review.files.flatMap(file=>file.hunks.map(hunk=>`<div class="file-change-inline-hunk"><div class="review-hunk-head">${escapeHtml(hunk.header)}</div><div class="review-lines">${hunk.lines.map(reviewLineHtml).join('')}</div></div>`)).join('')}</div>`}
function renderFileChangeOutput(out,item,data){out.dataset.outputKind='file-change';out.className='activity-output file-change-output';const changes=item.changes||[],legacy=activityOutput(item);if(!changes.length){out.innerHTML=`<div class="file-change-progress">${escapeHtml(legacy||(data.active?'Waiting for patch details…':'No patch details'))}</div>`;return}out.innerHTML=changes.map(change=>{const path=change.path||change.filePath||'Changed file',kind=typeof change.kind==='string'?change.kind:change.kind?.type||'update';return `<section class="file-change-output-item"><div class="file-change-output-head">${codexIcon('fileDiff')}<span>${escapeHtml(shortPath(path))}</span><small>${escapeHtml(kind)}</small></div>${inlineFileChangeDiff(change)}</section>`}).join('')}
function isExplorationActivity(item,data=summarizeActivity(item)){return item.type==='commandExecution'&&['read','search','list'].includes(data.category)}
function renderActivityOutput(out,item,data){if(item.type==='imageView'){out.dataset.outputKind='image';out.className='activity-output activity-image-output';out.innerHTML=renderItemImages(item,{cwd:imageCwd(item),className:'activity-image-grid'})||'<div class="message-image-unavailable" data-i18n-ui>Image unavailable</div>';return}if(item.type==='commandExecution'&&data.category==='command'){renderCommandShell(out,item,data);return}if(item.type==='fileChange'){renderFileChangeOutput(out,item,data);return}if(item.type==='reasoning'){const text=activityOutput(item);out.dataset.outputKind='reasoning';out.className='activity-output reasoning-output message-text';out.innerHTML=text?renderAssistantMarkdown(text,{cwd:imageCwd(item)}):'';return}out.dataset.outputKind='plain';out.className='activity-output';out.textContent=isExplorationActivity(item,data)?'':activityOutput(item)||''}
function activityItemExpansionKey(row){const threadId=state.active?.id,turnId=row.closest('[data-turn-id]')?.dataset.turnId,itemId=row.dataset.itemId;return threadId&&turnId&&itemId?`codex-webui-activity-item:${threadId}:${turnId}:${itemId}`:null}
function savedActivityItemExpansion(row){const key=activityItemExpansionKey(row),saved=key&&localStorage.getItem(key);return saved==='open'?true:saved==='closed'?false:null}
function setActivityExpanded(row,expanded,persist=false){
  row.classList.toggle('expanded',expanded);
  row.setAttribute('aria-expanded',String(expanded));
  if(!persist)return;
  if(expanded)revealScene(row.nextElementSibling);
  const key=activityItemExpansionKey(row);
  if(key)localStorage.setItem(key,expanded?'open':'closed');
  // A standalone row may become the anchor of a group on the next event.
  const group=row.closest('.activity-group.single:not([data-standalone])');
  if(group)rememberActivityGroup(group,expanded);
}
function motionIcon(name){return `<span class="activity-motion" data-animation="${name}"></span>`}
const motionRequests=new WeakMap();
async function mountMotion(row,name){
  const holder=row.querySelector('.activity-motion');
  if(!holder)return;
  state.motion.get(row)?.destroy();
  state.motion.delete(row);
  const owner={};
  motionRequests.set(row,owner);
  if(reducedMotion.matches){stopMotion(row);return}
  holder.innerHTML=codexIcon('loaderCircle','motion-fallback');
  const current=()=>holder.isConnected&&motionRequests.get(row)===owner;
  try{
    const response=await fetch(`/assets/codex-motion/${name}.json`);
    if(!response.ok)throw Error('Animation unavailable');
    const data=await response.json();
    if(!Array.isArray(data?.layers)||!data.layers.length)throw Error('Animation unavailable');
    if(!current())return;
    if(reducedMotion.matches){stopMotion(row);return}
    holder.replaceChildren();
    const animation=lottie.loadAnimation({container:holder,renderer:'svg',loop:true,autoplay:!row.closest('.waiting-approval'),
      animationData:data,rendererSettings:{preserveAspectRatio:'xMidYMid meet'}});
    state.motion.set(row,animation);
  }catch{if(current())holder.innerHTML=codexIcon('loaderCircle','motion-fallback')}
}
function activityIconName(item,data=summarizeActivity(item)){if(item.type==='reasoning')return null;if(data.tone==='error')return'triangleAlert';if(item.type==='fileChange')return'fileDiff';if(data.category==='image')return'image';if(data.category==='read')return'file';if(data.category==='search'||item.type==='webSearch')return'search';if(data.category==='list')return'list';if(data.category==='command')return'terminal';return'wrench'}
function stopMotion(row,tone){motionRequests.delete(row);const animation=state.motion.get(row);animation?.destroy();state.motion.delete(row);const holder=row.querySelector('.activity-motion'),turnId=row.closest('[data-turn-id]')?.dataset.turnId,item=state.activityItems.get(turnId)?.get(row.dataset.itemId),data=item?summarizeActivity(item):{tone};if(!holder)return;const icon=activityIconName(item||{},data);holder.innerHTML=icon?codexIcon(icon):''}
function activityItemId(item){return String(item.id||item.callId||item.requestId||`${item.type}-${Date.now()}`)}
reducedMotion.addEventListener('change',()=>{
  for(const row of document.querySelectorAll('.activity-item.active')){
    const holder=row.querySelector('.activity-motion');if(!holder)continue;
    if(row.closest('.waiting-approval'))stopMotion(row);else mountMotion(row,holder.dataset.animation);
  }
  for(const entry of Object.values(terminalStates))if(entry.term)entry.term.options.cursorBlink=!reducedMotion.matches;
});
function activityCounts(items){
  let reads=0,searches=0,listings=0,edits=0,commands=0,tools=0,failed=0,active;
  for(const item of items){
    const data=summarizeActivity(item);
    if(data.tone==='error'){failed++;continue}
    if(data.active){active=item;continue}
    if(data.category==='read')reads++;
    else if(data.category==='search'||item.type==='webSearch')searches++;
    else if(data.category==='list')listings++;
    else if(item.type==='fileChange')edits+=Math.max(1,item.changes?.length||0);
    else if(data.category==='command')commands++;
    else tools++;
  }
  const parts=[];
  const count=(n,one,many)=>{if(n)parts.push(t(n===1?one:many,{n}))};
  count(reads,'{n} read','{n} reads');
  count(searches,'{n} search','{n} searches');
  count(listings,'{n} listing','{n} listings');
  count(edits,'{n} edit','{n} edits');
  count(commands,'{n} command','{n} commands');
  count(tools,'{n} tool','{n} tools');
  return {parts,failed,active};
}
function setActivitySummaryIcon(activity,item){const holder=activity.querySelector('.activity-summary-icon'),icon=item&&activityIconName(item);if(holder){holder.hidden=!icon;holder.innerHTML=icon?codexIcon(icon):''}}
function activityDetail({category,detail}){
  if(i18n.locale==='zh-CN'){
    if((category==='search'||category==='list')&&detail==='files')return '文件';
    if(category==='search')return detail.replace(/^for /,'');
    if(category==='list')return detail.replace(/^files in (.+)$/,'$1 中的文件');
    if(category==='read'&&detail==='file')return '文件';
  }
  return shortPath(detail||'');
}
function activeActivityLabel(item){
  const {label,detail,category}=summarizeActivity(item);
  if(category==='command'&&detail)return t('Running {command}',{command:detail.split('\n')[0].slice(0,80)});
  return [t(label),activityDetail({category,detail})].filter(Boolean).join(' ');
}
function commandRowSummary(item,data,expanded){if(data.active)return expanded?data.label:activeActivityLabel(item);const interrupted=item.executionStatus==='interrupted'||item.status==='interrupted'||item.status==='cancelled',command=commandText(item);if(!interrupted&&data.tone==='error')return expanded||!command?'Command failed':`Command failed: ${command}`;if(expanded)return interrupted?'Stopped command':'Ran command';return`${interrupted?'Stopped':'Ran'}${command?` ${command}`:' command'}`}
function updateCommandRowSummary(row,item,data,expanded=row.classList.contains('expanded')){const summary=row.querySelector('.activity-name');if(summary)summary.textContent=commandRowSummary(item,data,expanded)}
function updateActivitySummary(activity){
  const turnId=activity.closest('[data-turn-id]')?.dataset.turnId,allItems=state.activityItems.get(turnId);
  const rows=[...activity.querySelectorAll('.activity-item')],items=rows.map(row=>allItems?.get(row.dataset.itemId)).filter(Boolean);
  if(!items.length){
    if(!activity.classList.contains('waiting-approval'))activity.remove();
    if(turnId===activeTurnId())syncTurnWorkingIndicator();
    syncWorkedForDivider(turnId);
    return;
  }
  const summary=activity.querySelector('.activity-summary-copy');
  const {parts,failed,active}=activityCounts(items);
  const detail=workDetailSelect.value;
  activity.classList.toggle('single',items.length===1&&(detail!=='compact'||!!activity.dataset.standalone));
  activity.classList.toggle('detailed',detail==='detailed');
  activity.classList.toggle('active',!!active);
  const waiting=activity.classList.contains('waiting-approval');
  const manual=savedActivityGroupExpansion(activity);
  const open=detail==='detailed'||(manual??rows.some(row=>row.classList.contains('expanded')));
  if(waiting)parts.splice(0,parts.length,t('Waiting for approval'));
  else if(active&&!open)parts.unshift(activeActivityLabel(active));
  else if(active&&!parts.length)parts.push(t(items.length===1?'{n} tool':'{n} tools',{n:items.length}));
  setActivitySummaryIcon(activity,active||items[0]);
  summary.textContent=parts.join(' · ');
  activity.querySelector('.activity-failures').textContent=failed?t('{n} failed',{n:failed}):'';
  const button=activity.querySelector('.activity-summary');
  button.classList.toggle('open',open);
  button.setAttribute('aria-expanded',String(open));
  activity.querySelector('.activity-items').classList.toggle('open',open);
  if(turnId===activeTurnId())syncTurnWorkingIndicator();
  syncWorkedForDivider(turnId);
}
function addActivity(item,activity,id=activityItemId(item)){
  const exitCode=commandExitCode(item);
  if(item.type==='commandExecution'&&Number.isInteger(exitCode)&&exitCode!==0&&(!item.status||item.status==='completed'))item={...item,status:'failed'};
  const data=summarizeActivity(item),turn=activity.closest('[data-turn-id]'),turnId=turn.dataset.turnId,items=state.activityItems.get(turnId)||new Map,box=activity.querySelector('.activity-items');items.set(id,item);state.activityItems.set(turnId,items);let row=box.querySelector(`[data-item-id="${CSS.escape(id)}"]`);if(!row){row=document.createElement('div');row.className='activity-item entering';row.dataset.itemId=id;box.append(row);const out=document.createElement('div');out.className='activity-output';box.append(out)}const imageView=item.type==='imageView',reasoning=item.type==='reasoning',command=item.type==='commandExecution'&&data.category==='command',fileChange=item.type==='fileChange',expanded=savedActivityItemExpansion(row)??row.classList.contains('expanded');row.className=`activity-item ${command?'command-activity ':''}${reasoning?'reasoning-activity ':''}${imageView?'image-activity ':''}${fileChange?'file-change-activity ':''}${data.active?'active':'settled'} ${data.tone}`;if(command){state.motion.get(row)?.destroy();state.motion.delete(row);row.innerHTML=`<span class="activity-command-icon">${icons.terminal}</span><div class="activity-copy"><div class="activity-name">${escapeHtml(commandRowSummary(item,data,expanded))}</div></div><span class="activity-command-chevron">${icons.chevron}</span>`}else if(reasoning){state.motion.get(row)?.destroy();state.motion.delete(row);row.innerHTML=`<div class="activity-copy"><div class="activity-name">${escapeHtml(data.label)}</div></div><span class="activity-reasoning-chevron">${icons.chevron}</span>`}else{const detail=activityDetail(data);row.innerHTML=`${motionIcon(data.animation)}<div class="activity-copy"><div class="activity-name"><span class="activity-label">${escapeHtml(data.label)}</span>${detail?` <span class="activity-detail">${escapeHtml(detail)}</span>`:''}</div></div><span class="activity-result">${fileChange?icons.chevron:''}</span>`}const out=row.nextElementSibling;renderActivityOutput(out,item,data);const reasoningOutput=reasoning&&!!activityOutput(item),expandable=imageView||command||fileChange||reasoningOutput||(!reasoning&&!isExplorationActivity(item,data)&&!!activityOutput(item));if(expandable){row.setAttribute('role','button');row.tabIndex=0;setActivityExpanded(row,expanded)}else{row.removeAttribute('role');row.removeAttribute('aria-expanded');row.tabIndex=-1;row.classList.remove('expanded')}row.onclick=expandable?()=>{const next=!row.classList.contains('expanded');setActivityExpanded(row,next,true);if(command)updateCommandRowSummary(row,item,data,next)}:null;row.onkeydown=expandable?event=>{if(event.key==='Enter'||event.key===' '){event.preventDefault();row.click()}}:null;if(!command&&!reasoning){if(data.active)mountMotion(row,data.animation);else stopMotion(row,data.tone)}updateActivitySummary(activity);return row}
function diffForTurn(turnId){return state.turnDiffs.get(turnId)||null}
function recordTurnReview(turnId,raw,source='fileChange'){if(!turnId||!raw)return null;const existing=state.turnDiffs.get(turnId);if(source!=='native'&&existing?.source==='native')return existing;const review=parseUnifiedDiff(raw);if(!review.hasChanges)return null;review.turnId=turnId;review.raw=raw;review.source=source;state.turnDiffs.set(turnId,review);state.activeReview=review;$('#reviewTab').hidden=false;renderChanges();return review}
function syncTurnReviewFromItems(turnId){const items=state.activityItems.get(turnId),changes=items?[...items.values()].flatMap(item=>item?.type==='fileChange'&&Array.isArray(item.changes)?item.changes:[]):[],raw=unifiedDiffFromFileChanges(changes);if(raw)recordTurnReview(turnId,raw)}
function saveReviewPreferences(){localStorage.setItem('codex-webui-review-preferences',JSON.stringify(reviewPreferences))}
function reviewLineHtml(line){if(!line)return '<div class="review-line empty"><span class="review-sign"></span><code></code></div>';return `<div class="review-line ${line.type}"><span class="review-sign">${line.type==='add'?'+':line.type==='delete'?'−':' '}</span><code>${escapeHtml(line.text)}</code></div>`}
function reviewHunkHtml(hunk){if(reviewPreferences.mode==='split'){return `<div class="review-split-lines">${splitDiffHunk(hunk).map(row=>`<div class="review-split-row"><div class="review-side old">${reviewLineHtml(row.left)}</div><div class="review-side new">${reviewLineHtml(row.right)}</div></div>`).join('')}</div>`}return `<div class="review-lines">${hunk.lines.map(reviewLineHtml).join('')}</div>`}
function syncReviewControls(review){const has=!!review?.hasChanges;$('#reviewMode').disabled=!has;$('#reviewWrap').disabled=!has;$('#reviewExpand').disabled=!has;$('#reviewPatch').disabled=!has||!state.active?.id||!review?.turnId;$('#reviewMode').title=reviewPreferences.mode==='unified'?'Switch to split diff':'Switch to unified diff';$('#reviewWrap').title=reviewPreferences.wrap?'Disable word wrap':'Enable word wrap';$('#reviewExpand').title=reviewPreferences.expanded?'Collapse all diffs':'Expand all diffs';$('#reviewPatch').title=reviewPatchState==='undo'?'Undo changes':'Reapply changes';$('#reviewPatch').innerHTML=codexIcon(reviewPatchState==='undo'?'undo':'redo')}
function renderChanges(){const list=$('#changeList'),review=state.activeReview||[...state.turnDiffs.values()].at(-1)||null,reviewVisible=document.body.classList.contains('side-panel-open')&&!$('#reviewPanelContent').hidden;document.body.classList.toggle('review-split-open',reviewVisible&&reviewPreferences.mode==='split'&&!!review?.hasChanges&&innerWidth>1200);list.dataset.mode=reviewPreferences.mode;list.classList.toggle('wrap',reviewPreferences.wrap);if(review?.hasChanges){$('#changeCount').textContent=review.fileCount;$('#changeSummary').textContent=`${review.fileCount} changed file${review.fileCount===1?'':'s'}`;$('#reviewStats').innerHTML=`<span class="plus">+${review.linesAdded}</span><span class="minus">−${review.linesDeleted}</span>`;list.innerHTML='';for(const file of review.files){const section=document.createElement('section');section.className='review-file';section.dataset.path=file.path;section.innerHTML=`<button class="review-file-head" aria-expanded="${reviewPreferences.expanded}">${codexIcon('chevronDown','review-chevron')}<span class="review-file-name">${escapeHtml(shortPath(file.path))}</span><span class="review-file-stats"><span class="plus">+${file.linesAdded}</span><span class="minus">−${file.linesDeleted}</span></span></button><div class="review-hunks"${reviewPreferences.expanded?'':' hidden'}></div>`;const body=section.querySelector('.review-hunks');for(const hunk of file.hunks){const h=document.createElement('div');h.className='review-hunk';h.innerHTML=`<div class="review-hunk-head">${escapeHtml(hunk.header)}</div>${reviewHunkHtml(hunk)}`;body.append(h)}section.querySelector('.review-file-head').onclick=e=>{const open=e.currentTarget.getAttribute('aria-expanded')==='true';e.currentTarget.setAttribute('aria-expanded',String(!open));body.hidden=open};list.append(section)}syncReviewControls(review);return}$('#reviewStats').textContent='';$('#changeCount').textContent=state.changes.size;$('#changeSummary').textContent=state.changes.size?`${state.changes.size} changed file${state.changes.size===1?'':'s'}`:'No changes yet';list.innerHTML='';for(const [path,ch] of state.changes){const el=document.createElement('div');el.className='change-item';el.innerHTML=`<div class="change-path">${icons.file}<span>${escapeHtml(shortPath(path))}</span></div><div class="change-stats"><span class="plus">+${ch.additions||0}</span> <span class="minus">−${ch.deletions||0}</span></div>`;list.append(el)}if(!state.changes.size)list.innerHTML='<div class="panel-empty">Changes made by Codex will appear here.</div>';syncReviewControls(null)}
async function applyActiveReviewPatch(){const review=state.activeReview;if(!review?.turnId||!state.active?.id)return;const action=reviewPatchState,button=$('#reviewPatch');button.disabled=true;button.innerHTML=codexIcon('loaderCircle','review-loading');try{const response=await fetch('/api/review/patch',{method:'POST',headers:{'content-type':'application/json'},body:JSON.stringify({threadId:state.active.id,turnId:review.turnId,action})}),result=await response.json();if(!response.ok)throw new Error(result.error||'Review patch failed');reviewPatchState=action==='undo'?'reapply':'undo';toast(action==='undo'?'Changes reverted':'Changes reapplied')}catch(error){toast(error.message)}finally{syncReviewControls(review)}}
function applyTerminalInteraction(p){const itemId=String(p.itemId),current=state.activityItems.get(p.turnId)?.get(itemId);if(current?.type!=='commandExecution')return;let buffer=current.terminalInputBuffer||'',commands=[];for(const char of String(p.stdin||'')){if(char==='\r'||char==='\n'){const command=buffer.trim();if(command)commands.push(command);buffer='';continue}if(char==='\u0003'){buffer='';continue}if(char==='\b'||char==='\u007f'){buffer=buffer.slice(0,-1);continue}buffer+=char}const actions=[...(current.commandActions||[]),...commands.map(command=>({type:'unknown',command}))];upsertItem({...current,status:'inProgress',terminalInputBuffer:buffer,commandActions:actions},p.turnId)}

const compactionRequests=new Map();
function compactionFailure(error){
  if(error?.codexErrorInfo==='contextWindowExceeded'||/context window|context_length_exceeded/i.test(error?.message||''))
    return projectText('压缩失败：请求仍超过上限，原对话已保留','Compaction failed: request still too large. Original chat retained.');
  return projectText('压缩失败，请检查模型服务后重试','Compaction failed. Check the model service and retry.');
}
function dropCompaction(id,job){
  if(compactionRequests.get(id)!==job)return;
  clearTimeout(job.timer);compactionRequests.delete(id);
}
async function compactCurrentThread(){
  const thread=state.active,id=thread?.id,input=$('#prompt'),draft=input.value;
  closeComposerAutocomplete();
  if(!id||thread.archived){toast(projectText('请先打开未归档的对话','Open an unarchived chat first'));return}
  if(!state.connected){toast(t('Connecting to Codex'));return}
  if(activeTurnId()||submitting.has(id)||compactionRequests.has(id)||reviewerRequests.has(id)||state.requestCards.size){
    toast(projectText('本轮结束后再压缩','Wait for this turn to finish'));return;
  }
  const job={turnId:null,seen:false};compactionRequests.set(id,job);
  const generation=composerDraftId;
  const here=()=>state.active?.id===id&&generation===composerDraftId;
  try{
    await rpc('thread/compact/start',{threadId:id});
    if(here()&&input.value===draft){input.value='';resizePrompt()}
    if(compactionRequests.get(id)!==job)return;
    if(!job.turnId){
      if(here())toast(projectText('已请求压缩，等待 Codex 开始','Compaction requested. Waiting for Codex.'));
      job.timer=setTimeout(()=>{
        if(job.turnId||compactionRequests.get(id)!==job)return;
        dropCompaction(id,job);
        if(here()){toast(projectText('未收到压缩状态，请检查对话','Compaction status unavailable. Check the chat.'));scheduleActiveThreadSync(0)}
      },30000);
    }
  }catch(error){
    if(!job.turnId)dropCompaction(id,job);
    if(here()&&!job.turnId)toast(error?.silentTransportSwitch?projectText('连接已变化，请检查压缩状态','Connection changed. Check compaction status.'):t(threadInputErrorMessage(error)),4800);
  }
}
function trackCompaction(method,p){
  const id=p.threadId,job=compactionRequests.get(id);
  if(!job)return;
  if(method==='turn/started'&&!job.turnId){
    job.turnId=p.turn?.id;clearTimeout(job.timer);
    const notification=$('#toast');
    if(id===state.active?.id&&notification.textContent===projectText('已请求压缩，等待 Codex 开始','Compaction requested. Waiting for Codex.'))notification.classList.remove('show');
  }
  if(method==='thread/closed'){dropCompaction(id,job);return}
  if((method==='item/started'||method==='item/completed')&&p.item?.type==='contextCompaction'&&p.turnId===job.turnId){
    job.seen=true;
    if(state.active?.id===id)syncTurnWorkingIndicator();
  }
  if(method!=='turn/completed'||!job.turnId||p.turn?.id!==job.turnId)return;
  dropCompaction(id,job);if(state.active?.id!==id)return;
  if(p.turn.status==='failed'||p.turn.error)toast(compactionFailure(p.turn.error),5200);
  else if(p.turn.status==='interrupted')toast(projectText('已停止压缩','Compaction stopped'));
  else if(p.turn.status==='completed'&&job.seen){
    showCompactBoundary(job.turnId);toast(projectText('上下文压缩完成','Context compacted'));
    const root=$('#conversation');
    if(!root.querySelector('.user-message,.message-text'))void recoverCompactHistory(id);
  }
  else toast(projectText('未确认压缩结果，请检查对话','Could not confirm compaction. Check the chat.'));
}
async function recoverCompactHistory(id){
  const generation=activeThreadSyncGeneration,root=$('#conversation');
  try{
    const result=await readOpeningPage(id);
    if(state.active?.id!==id||generation!==activeThreadSyncGeneration||root.querySelector('.user-message,.message-text'))return;
    const turns=result.thread.turns||[];
    if(!turns.length)return;
    state.active.turns=turns;paintReadHistory(state.active,root);
    if(!state.turnWindow)addHistoryControl(id,result.nextCursor);
    scrollOpenedThreadToBottom();
  }catch{if(state.active?.id===id)toast(projectText('历史加载失败，请重新打开会话','Reopen the chat to retry loading history'))}
}
function onNotification(method,p){
  watchReader(method,p);
  if(p.threadId&&p.turnId&&retryTurns.get(p.threadId)===p.turnId&&
     ['item/started','item/agentMessage/delta','item/reasoning/summaryTextDelta','item/reasoning/textDelta'].includes(method)){
    retryTurns.delete(p.threadId);
    if(p.threadId===state.active?.id&&activeTurnId()===p.turnId)syncTurnWorkingIndicator();
  }
  if(method==='error'&&p.threadId){
    const id=p.threadId,turnId=p.turnId||sidebarActiveTurns.get(id)||(id===state.active?.id&&activeTurnId());
    if(!turnId){if(id===state.active?.id&&!p.willRetry)toast(failureReason(p.error||p.message));return}
    if(pastTurns.has(id+':'+turnId)||sidebarActiveTurns.has(id)&&sidebarActiveTurns.get(id)!==turnId)return;
    if(p.willRetry){
      retryTurns.set(id,turnId);
      if(state.active?.id===id&&activeTurnId()===turnId)syncTurnWorkingIndicator();
    }else{
      const turn={id:turnId,status:'failed',error:p.error||p.message};
      observeOutcome(id,turn);updateSidebarThreadActivity('turn/completed',{threadId:id,turn});
      if(state.active?.id===id){
        if(activeTurnId()===turnId)setActiveTurnId('');
        showTurnFailure(turn);scrollBottom();scheduleActiveThreadSync(0);
      }
    }
    return;
  }
  if(method==='turn/started'||method==='turn/completed'){
    const id=p.threadId||state.active?.id;
    if(p.turn?.id&&pastTurns.has(id+':'+p.turn.id))return;
    if(method==='turn/started'){retryTurns.delete(id);trackLatest(id,p.turn?.id)}
    if(method==='turn/completed'&&sidebarActiveTurns.has(id)&&p.turn?.id&&sidebarActiveTurns.get(id)!==p.turn.id)return;
    observeOutcome(id,p.turn);noteWorker(id,p.turn);
  }
  if(method==='thread/readState/changed'){
    if(updateReceipt(p.threadId,p.readState)){
      syncUnreadDots();
      if(p.threadId===state.active?.id)scheduleSeen();
      if(!state.threads.some(t=>t.id===p.threadId))refreshThreadsSoon();
    }
    return;
  }
  trackCompaction(method,p);
  if(method==='thread/status/changed'||method==='turn/started'||method==='turn/completed'){updateSidebarThreadActivity(method,p);if(method==='turn/completed')requestAnimationFrame(scheduleSeen)}
  if (p.threadId && p.threadId !== state.active?.id) {
    if (method === 'turn/completed') {
      maybeNotifyTaskCompleted(p);
      refreshThreadsSoon();
      return;
    }
    if (method.startsWith('item/') || method.startsWith('turn/') || method === 'serverRequest/resolved') return;
  }
  resumeFollowingBeforeUpdate();
  if(method==='serverRequest/resolved'){
    pendingRevision++;
    const request=state.requestCards.get(p.requestId);
    if(request){
      state.requestCards.delete(p.requestId);
      request.card.remove();
      setApprovalWaiting(request.group,request.itemId,false);
    }
    return;
  }
  if(method==='account/updated')loadAccount(true);
  else if(method==='account/rateLimits/updated'&&(!p.rateLimits?.limitId||p.rateLimits.limitId==='codex'))scheduleAccountUsageRefresh();
  else if(method==='thread/started'){if(p.thread?.parentThreadId){rememberAgentMeta(p.thread);scheduleAgentPaint()}else{addStartedThread(p.thread);renderThreads()}}
  else if(method==='thread/name/updated'){const t=state.threads.find(x=>x.id===p.threadId);if(t)t.name=p.name;renderThreads();renderHeader()}
  else if(method==='turn/started'){if(!p.threadId||p.threadId===state.active?.id)setActiveTurnId(p.turn?.id||'');scrollBottom();scheduleActiveThreadSync(0)}
  else if(method==='item/started')upsertItem({...p.item,status:'inProgress'},p.turnId);
  else if(method==='item/completed'){const status=['failed','declined','interrupted','cancelled','canceled'].includes(p.item?.status)?p.item.status:'completed';upsertItem({...p.item,status},p.turnId)}
  else if(method==='item/agentMessage/delta'){let el=state.items.get(p.itemId);if(!el){upsertItem({id:p.itemId,type:'agentMessage',text:''},p.turnId);el=state.items.get(p.itemId)}const body=el.querySelector('.message-text');body.dataset.raw=(body.dataset.raw||'')+p.delta;body.innerHTML=renderAssistantMarkdown(body.dataset.raw,{cwd:imageCwd()});scrollBottom()}
  else if(method==='item/reasoning/summaryPartAdded')upsertReasoningDelta(p,null);
  else if(method==='item/reasoning/summaryTextDelta')upsertReasoningDelta(p,'summary');
  else if(method==='item/reasoning/textDelta')upsertReasoningDelta(p,'content');
  else if(method==='item/commandExecution/outputDelta'){const turn=state.turns.get(p.turnId),row=turn?.querySelector(`[data-item-id="${CSS.escape(p.itemId)}"]`),item=state.activityItems.get(p.turnId)?.get(String(p.itemId));if(item)item.aggregatedOutput=(item.aggregatedOutput||'')+(p.delta||'');if(row){const target=row.nextElementSibling.querySelector('.command-shell-output pre')||row.nextElementSibling;target.textContent=(target.classList.contains('empty')?'':target.textContent||'')+(p.delta||'');target.classList.remove('empty')}}
  else if(method==='item/commandExecution/terminalInteraction')applyTerminalInteraction(p)
  else if(method==='item/fileChange/outputDelta'){const itemId=String(p.itemId),current=state.activityItems.get(p.turnId)?.get(itemId),item=current?.type==='fileChange'?{...current,status:'inProgress'}:{id:itemId,type:'fileChange',status:'inProgress',changes:[]};item.aggregatedOutput=(item.aggregatedOutput||'')+(p.delta||'');upsertItem(item,p.turnId)}
  else if(method==='item/fileChange/patchUpdated'){const itemId=String(p.itemId),current=state.activityItems.get(p.turnId)?.get(itemId),item=current?.type==='fileChange'?{...current,status:'inProgress',changes:p.changes||[]}:{id:itemId,type:'fileChange',status:'inProgress',changes:p.changes||[]};upsertItem(item,p.turnId)}
  else if(method==='turn/diff/updated'){if(p.threadId&&state.active?.id&&p.threadId!==state.active.id)return;recordTurnReview(p.turnId,p.diff||'','native')}
  else if(method==='turn/completed'){if((!p.threadId||p.threadId===state.active?.id)&&(!p.turn?.id||activeTurnId()===p.turn.id))setActiveTurnId('');if(p.turn?.items)for(const i of p.turn.items)upsertItem(i,p.turn.id);if(p.turn?.id)syncWorkedForDivider(p.turn.id,turnDurationMs(p.turn));showTurnFailure(p.turn);if(turnFailed(p.turn))scrollBottom();maybeNotifyTaskCompleted(p);scheduleActiveThreadSync(0);refreshThreadsSoon()}
  else if(method==='thread/tokenUsage/updated'){const threadId=p.threadId||state.active?.id;if(threadId&&p.tokenUsage)state.tokenUsage.set(threadId,p.tokenUsage);if(threadId===state.active?.id)renderContextUsage()}
  else if(method==='thread/status/changed'){
    if(p.threadId===state.active?.id){

      state.active.status=p.status;

      scheduleActiveThreadSync(0);
    }
    refreshThreadsSoon();
  }
  else if(method==='error')toast(p.error?.message||p.message||'Codex error');
}
function upsertReasoningDelta(p,field){const itemId=String(p.itemId),items=state.activityItems.get(p.turnId),current=items?.get(itemId),item=current?.type==='reasoning'?{...current,status:'inProgress'}:{id:itemId,type:'reasoning',status:'inProgress',summary:[],content:[]};if(field){const index=field==='summary'?(p.summaryIndex??0):(p.contentIndex??0),parts=Array.isArray(item[field])?[...item[field]]:[];while(parts.length<=index)parts.push('');parts[index]=(parts[index]||'')+(p.delta||'');item[field]=parts}upsertItem(item,p.turnId);scrollBottom()}
function setApprovalWaiting(group,itemId,waiting){if(!group)return;const row=itemId?group.querySelector(`[data-item-id="${CSS.escape(itemId)}"]`):null,summary=group.querySelector('.activity-summary-copy');group.classList.toggle('waiting-approval',waiting);if(waiting){summary.textContent='Waiting for approval';summary.classList.remove('loading-shimmer');if(row)state.motion.get(row)?.pause();syncTurnWorkingIndicator()}else{if(row){const clip=state.motion.get(row),holder=row.querySelector('.activity-motion');if(clip)clip.play();else if(holder)mountMotion(row,holder.dataset.animation)}updateActivitySummary(group)}}
function approvalIcon(kind){return kind==='network'?codexIcon('globe'):kind==='patch'?codexIcon('fileDiff'):kind==='permission'?codexIcon('shield'):codexIcon('terminal')}
function approvalBody(model,p){if(model.kind==='exec'||model.kind==='network')return `<div class="approval-command"><code>${escapeHtml(p.command||model.title)}</code></div>`;if(model.kind==='patch'){const review=diffForTurn(p.turnId);return review?.hasChanges?`<button type="button" class="approval-review-link">${codexIcon('fileDiff')}<span>Review ${review.fileCount} changed file${review.fileCount===1?'':'s'}</span><span class="plus">+${review.linesAdded}</span><span class="minus">−${review.linesDeleted}</span></button>`:''}return permissionRows(p.permissions).map(row=>`<div class="permission-row"><span>${escapeHtml(row.label)}</span><code>${escapeHtml(shortPath(row.value))}</code></div>`).join('')}
let pendingRevision=0;
async function syncPendingApprovals(threadId){
  if(!threadId||!state.connected)return;
  const revision=++pendingRevision;
  try{
    const {data}=await rpc('host/pending',{threadId});
    if(!Array.isArray(data)||revision!==pendingRevision||state.active?.id!==threadId)return;
    const outstanding=new Set(data.map(req=>req.id));
    for(const [id,entry] of state.requestCards){
      if(outstanding.has(id))continue;
      entry.card.remove();state.requestCards.delete(id);setApprovalWaiting(entry.group,entry.itemId,false);
    }
    for(const req of data)if(req.params?.threadId===threadId)onServerRequest(req);
  }catch{/* A reconnect will retry the read, never a decision. */}
}
let visibleRefresh=null,turnRevision=0;
function refreshVisibleTask(){
  const threadId=state.active?.id;
  if(!threadId||!state.connected)return;
  void syncPendingApprovals(threadId);
  // Invalidate an older poll, even if the visible turn ID hasn't changed.
  visibleRefresh={generation:activeThreadSyncGeneration,version:reviewerVersion};
  scheduleActiveThreadSync(0);
}
async function onServerRequest(req){
  const p=req.params||{};
  if(p.threadId && p.threadId!==state.active?.id)return;
  if(state.requestCards.get(req.id)?.card.isConnected)return;
  // Other app-server clients can handle request types this UI cannot display.
  if(!['item/commandExecution/requestApproval','item/fileChange/requestApproval','item/permissions/requestApproval'].includes(req.method))return;
  resumeFollowingBeforeUpdate();
  const group=ensureActivity(p.turnId||'approval',$('#conversation'),p.itemId),model=buildApprovalModel(req),card=document.createElement('section');card.className='approval-card';card.dataset.codexApprovalSurface='';card.innerHTML=`<div class="approval-content"><div class="approval-identity">${approvalIcon(model.kind)}<span>${escapeHtml(model.identity)}</span></div><div class="approval-title">${escapeHtml(model.title)}</div>${model.subtitle?`<div class="approval-subtitle">${escapeHtml(shortPath(model.subtitle))}</div>`:''}${model.reason?`<div class="approval-reason"><span>Reason</span><p>${escapeHtml(model.reason)}</p></div>`:''}</div><div class="approval-body">${approvalBody(model,p)}</div><form class="approval-actions">${model.leading?`<button type="button" class="approval-leading">${escapeHtml(model.leading.label)}</button>`:''}<div class="approval-actions-main"><button type="button" class="approval-deny">${escapeHtml(model.deny.label)}</button>${model.scoped?`<div class="approval-split"><button type="submit" class="approval-primary" autofocus>${escapeHtml(model.primary.label)}</button><button type="button" class="approval-menu-toggle" aria-label="Approval options" aria-expanded="false">${codexIcon('chevronDown')}</button><div class="approval-menu" hidden><button type="button" class="approval-scoped">${escapeHtml(model.scoped.label)}</button></div></div>`:`<button type="submit" class="approval-primary" autofocus>${escapeHtml(model.primary.label)}</button>`}</div></form>`;group.after(card);state.requestCards.set(req.id,{card,group,itemId:p.itemId});setApprovalWaiting(group,p.itemId,true);card.querySelectorAll('.approval-menu-toggle,.approval-leading').forEach(b=>b.hidden=true);const answer=async(decision)=>{
  if(!state.connected){toast(t('Connecting to Codex'));return}
  if(!card.isConnected||card.dataset.busy||p.threadId!==state.active?.id)return;
  pendingRevision++;card.dataset.busy='true';card.querySelectorAll('button').forEach(b=>b.disabled=true);
  try{
    await respondToCodex(req.id,model.kind==='permission'?decision:{decision});
    if(state.requestCards.get(req.id)?.card!==card)return;
    setApprovalWaiting(group,p.itemId,false);card.remove();state.requestCards.delete(req.id);
  }catch(error){
    delete card.dataset.busy;card.querySelectorAll('button').forEach(b=>b.disabled=false);
    if(card.isConnected)toast(t(error.message));
  }
};card.querySelector('form').onsubmit=e=>{e.preventDefault();answer(model.primary.decision)};card.querySelector('.approval-deny').onclick=()=>answer(model.deny.decision);card.querySelector('.approval-scoped')?.addEventListener('click',()=>answer(model.scoped.decision));card.querySelector('.approval-leading')?.addEventListener('click',()=>answer(model.leading.decision));card.querySelector('.approval-review-link')?.addEventListener('click',()=>openReviewPanel(diffForTurn(p.turnId)));const menuToggle=card.querySelector('.approval-menu-toggle'),menu=card.querySelector('.approval-menu');menuToggle?.addEventListener('click',()=>{const open=menu.hidden;menu.hidden=!open;menuToggle.setAttribute('aria-expanded',String(open))});scrollBottom()}
const slashCommandCatalog=[
  {id:'model',title:'Model',description:'Choose model and reasoning effort',icon:'wrench'},
  {id:'plan',title:'Plan mode',description:'Turn plan mode on',icon:'list'},
  {id:'project',title:'Project',description:'Choose project for new tasks',icon:'folderOpen'},
  {id:'reasoning',title:'Reasoning',description:'Choose reasoning effort',icon:'wrench'},
  {id:'init',title:'Init',description:'Create an AGENTS.md file with instructions for Codex',icon:'file'},
  {id:'mcp',title:'MCP',description:'Show MCP server status',icon:'wrench'},
  {id:'compact',title:'Compact',description:"Compact this task's context",icon:'list',requiresThread:true},
  {id:'status',title:'Status',description:'Show task id, context usage, and rate limits',icon:'info',requiresThread:true},
];
function closeComposerAutocomplete(){const menu=$('#composerAutocomplete');autocompleteState.requestId++;menu.hidden=true;menu.replaceChildren();delete menu.dataset.type;autocompleteState.match=null;autocompleteState.items=[];autocompleteState.selected=0;autocompleteState.message=''}
function renderComposerAutocomplete(){const menu=$('#composerAutocomplete'),items=autocompleteState.items;menu.innerHTML='';menu.dataset.type=autocompleteState.match?.type||'';menu.setAttribute('aria-label',autocompleteState.match?.type==='slash'?'Slash command menu':'Mention menu');if(!items.length){const empty=document.createElement('div');empty.className='autocomplete-empty';empty.textContent=autocompleteState.message||(autocompleteState.match?.type==='mention'?'Type to search for files':'No commands');menu.append(empty)}else for(const[index,item]of items.entries()){const button=document.createElement('button');button.type='button';button.className='autocomplete-item'+(index===autocompleteState.selected?' selected':'');button.dataset.autocompleteId=item.id;button.role='option';button.setAttribute('aria-selected',String(index===autocompleteState.selected));button.innerHTML=`${codexIcon(item.icon||'file')}<span class="autocomplete-copy"><strong class="autocomplete-title">${escapeHtml(item.title)}</strong><small class="autocomplete-description">${escapeHtml(item.description)}</small></span>`;button.onpointerdown=event=>event.preventDefault();button.onclick=()=>selectComposerAutocomplete(index);menu.append(button)}menu.hidden=false}
function currentComposerCwd(){if(state.projectless&&!state.active)return'';const path=state.active?.cwd||$('#projectPath').textContent||state.config.defaultCwd;return path.startsWith('~')?state.config.home+path.slice(1):path}
async function searchMentionSuggestions(match){const query=match.query.trim(),requestId=++autocompleteState.requestId;if(!query){autocompleteState.items=[];autocompleteState.message=state.projectless&&!state.active?'Choose a project to mention files':'Type to search for files';renderComposerAutocomplete();return}const tasks=state.threads.filter(thread=>titleOf(thread).toLowerCase().includes(query.toLowerCase())).slice(0,5).map(thread=>({id:`task:${thread.id}`,source:'task',threadId:thread.id,title:titleOf(thread),description:`Task · ${shortPath(thread.cwd)}`,icon:'messageSquare'})),cwd=currentComposerCwd();if(!cwd){autocompleteState.items=[{id:'choose-project',source:'action',title:'Choose project',description:'Select a project to mention files',icon:'folderOpen'},...tasks];autocompleteState.selected=0;autocompleteState.message='';renderComposerAutocomplete();return}autocompleteState.items=[];autocompleteState.message='Searching files…';renderComposerAutocomplete();try{const response=await fetch(`/api/files/search?cwd=${encodeURIComponent(cwd)}&query=${encodeURIComponent(query)}`,{cache:'no-store'}),data=await response.json();if(!response.ok)throw new Error(data.error||'File search unavailable');if(requestId!==autocompleteState.requestId||autocompleteState.match?.type!=='mention'||autocompleteState.match.query!==match.query)return;const files=(data.items||[]).map(item=>{const parts=item.path.split('/');return{id:`${item.kind}:${item.path}`,source:item.kind,path:item.path,title:parts.at(-1),description:parts.length>1?parts.slice(0,-1).join('/'):(item.kind==='folder'?'Folder':'File'),icon:item.kind==='folder'?'folderOpen':'file'}});autocompleteState.items=[...files,...tasks];autocompleteState.selected=0;autocompleteState.message=autocompleteState.items.length?'':'No files or tasks found';renderComposerAutocomplete()}catch(error){if(requestId!==autocompleteState.requestId)return;autocompleteState.items=tasks;autocompleteState.message=tasks.length?'':error.message;renderComposerAutocomplete()}}
function updateComposerAutocomplete(){const input=$('#prompt'),match=getComposerAutocomplete(input.value,input.selectionStart??input.value.length);if(!match){closeComposerAutocomplete();return}autocompleteState.match=match;autocompleteState.selected=0;if(match.type==='slash'){autocompleteState.requestId++;const query=match.query.trim().toLowerCase();autocompleteState.items=slashCommandCatalog.filter(item=>(!item.requiresThread||state.active)&&(item.id.includes(query)||item.title.toLowerCase().includes(query)));autocompleteState.message='';renderComposerAutocomplete();return}searchMentionSuggestions(match)}
function moveComposerAutocomplete(delta){if(!autocompleteState.items.length)return;autocompleteState.selected=(autocompleteState.selected+delta+autocompleteState.items.length)%autocompleteState.items.length;renderComposerAutocomplete()}
function setPlanMode(active){state.planMode=Boolean(active);refreshComposerPlaceholder();syncPermissionControl()}
function applyAutocompleteToken(match,replacement){const input=$('#prompt'),result=applyComposerSuggestion(input.value,match,replacement);input.value=result.text;input.setSelectionRange(result.cursor,result.cursor);resizePrompt()}
function renderContextTray(){const tray=$('#composerContextTray');tray.innerHTML='';for(const mention of state.composerMentions){const chip=document.createElement('div');chip.className='composer-context-chip';chip.dataset.contextId=mention.id;chip.innerHTML=`${codexIcon(mention.icon||'file')}<span>${escapeHtml(mention.title)}</span><button type="button" aria-label="Remove ${escapeHtml(mention.title)}">${codexIcon('x')}</button>`;chip.querySelector('button').onclick=()=>{state.composerMentions=state.composerMentions.filter(item=>item.id!==mention.id);renderContextTray()};tray.append(chip)}tray.hidden=!state.composerMentions.length}
function selectComposerAutocomplete(index=autocompleteState.selected){const item=autocompleteState.items[index],match=autocompleteState.match;if(!item||!match)return;const id=item.id;if(item.source==='action'&&id==='choose-project'){closeComposerAutocomplete();openProjectPicker()}else if(item.source==='file'||item.source==='folder'){applyAutocompleteToken(match,`@${item.path}`);if(!state.composerMentions.some(mention=>mention.id===item.id))state.composerMentions.push({...item});renderContextTray();closeComposerAutocomplete()}else if(item.source==='task'){applyAutocompleteToken(match,`@${item.title}`);if(!state.composerMentions.some(mention=>mention.id===item.id))state.composerMentions.push({...item});renderContextTray();closeComposerAutocomplete()}else{if(id==='init')applyAutocompleteToken(match,'/init');closeComposerAutocomplete();if(id==='plan'){setPlanMode(!state.planMode);$('#prompt').value='';resizePrompt()}else if(id==='model'){ $('#prompt').value='';resizePrompt();openModelMenu()}else if(id==='reasoning'){ $('#prompt').value='';resizePrompt();openModelMenu()}else if(id==='project'){ $('#prompt').value='';resizePrompt();openFolderPicker()}else if(id==='mcp'){ $('#prompt').value='';resizePrompt();toast('MCP status requires the native desktop status surface.')}else if(id==='compact'){void compactCurrentThread()}else if(id==='status'){ $('#prompt').value='';resizePrompt();toast(state.active?.id?`Task ${state.active.id}`:'No active task')}}requestAnimationFrame(()=>$('#prompt').focus())}
function handlePromptInput(){
  resizePrompt();updateComposerAutocomplete();
  const el=$('#prompt');
  if(compactWidth.matches && el.selectionStart===el.value.length)requestAnimationFrame(()=>{
    if(document.activeElement===el&&el.selectionStart===el.value.length)el.scrollTop=el.scrollHeight;
  });
}
function handlePromptKeydown(event) {
  // Some browsers report an IME key as 229 at the composition boundary.
  if (event.isComposing || event.keyCode === 229) return;
  if (!$('#composerAutocomplete').hidden) {
    if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
      event.preventDefault();
      moveComposerAutocomplete(event.key === 'ArrowDown' ? 1 : -1);
      return;
    }
    if ((event.key === 'Enter' && !event.shiftKey) || event.key === 'Tab') {
      event.preventDefault();
      selectComposerAutocomplete();
      return;
    }
    if (event.key === 'Escape') {
      event.preventDefault();
      closeComposerAutocomplete();
      return;
    }
  }
  if (event.key === 'Enter' && !event.shiftKey) {
    event.preventDefault();
    if (attachments.some(item=>!item.path)) return;
    $('#composer').requestSubmit();
  }
}
async function resumeActiveThread() {
  if (!state.active) return null;
  const threadId = state.active.id, generation = activeThreadSyncGeneration;
  const accessMode=selectedPermission().mode;
  const resumed = await rpc('thread/resume', {threadId, excludeTurns: true,accessMode});
  if(resumed?.thread?.id!==threadId)throw Error('Thread mismatch');
  if((accessMode==='guardian-approvals'&&resumed.reviewer!=='auto_review')||(accessMode==='full-access')!==(resumed.mode==='full-access'))throw Error('权限未生效，未发送');
  if (generation !== activeThreadSyncGeneration || threadId !== state.active?.id) return null;
  state.active = {...state.active, ...resumed.thread, turns: state.active.turns,
    model:resumed.model??resumed.thread.model??state.active.model,
    reasoningEffort:resumed.reasoningEffort??resumed.thread.reasoningEffort??state.active.reasoningEffort};
  renderModels();
  renderHeader();
  return resumed;
}
const attachmentButton = document.querySelector('[data-composer-control="add"]');
const attachmentMenu = $('#attachmentMenu');
let attachments = [];
let composerDraftId = 0;

// Drafts never leave this tab. No chat text is copied to persistent storage.
const drafts=new Map();
// Losing the receipt is not proof the host discarded the message. Keep this
// guard across thread switches, even if the next attempt could send directly.
const uncertainQueues=new Map();
function warnUncertainQueue(){toast(t('Queue status unknown. Check this chat before sending again.'),5200)}
const submitting=new Set();
function currentDraft(){return {value:$('#prompt').value,mentions:[...state.composerMentions],attachments}}
function storeDraft(key,draft){
  drafts.delete(key);
  if(draft.value||draft.mentions.length||draft.attachments.length)drafts.set(key,draft);
}
function restoreDraft(key){
  const draft=drafts.get(key);drafts.delete(key);
  $('#prompt').value=draft?.value||'';state.composerMentions=draft?.mentions||[];
  attachments=draft?.attachments||[];
  renderAttachments();
}
function beginComposerDraft(next) {
  if(next!==undefined)storeDraft(state.active?.id||null,currentDraft());
  composerDraftId++;
  showAttachmentMenu(false);
}
function recoverDraft(key,previous){
  const visible=(state.active?.id||null)===key;
  const next=visible?currentDraft():drafts.get(key);
  const draft={value:[previous.value,next?.value].filter(Boolean).join('\n'),mentions:[...previous.mentions,...(next?.mentions||[])],
    attachments:[...previous.attachments,...(next?.attachments||[])]};
  storeDraft(key,draft);
  if(visible){restoreDraft(key);renderContextTray()}
}
function syncAttachmentUploadControls() {
  const uploading = attachments.some(item => item.controller || item.validating);
  attachmentButton.disabled = uploading || submitting.has(state.active?.id||null);
  if(uploading){if(attachmentButton.getAttribute('aria-busy')!=='true')beginPending(attachmentButton)}else endPending(attachmentButton);
  attachmentButton.setAttribute('aria-label',t(uploading?'Uploading attachments…':'Attach files'));

}

function showAttachmentMenu(open) {
  attachmentMenu.hidden = !open;
  attachmentButton.setAttribute('aria-expanded', String(open));
  if (open) {
    closeComposerAutocomplete();
    attachmentMenu.querySelector('button').focus({preventScroll:true});
  }
}
attachmentButton.onclick = () => showAttachmentMenu(attachmentMenu.hidden);
for (const option of attachmentMenu.querySelectorAll('[data-picker]')) {
  const input = document.getElementById(option.dataset.picker);
  let pickerGeneration;
  input.oncancel = () => { pickerGeneration = undefined; };
  option.onclick = () => {
    showAttachmentMenu(false);
    attachmentButton.focus({preventScroll:true});
    pickerGeneration = composerDraftId;
    input.click();
  };
  input.onchange = () => {
    const files = [...input.files];
    input.value = '';
    const current = pickerGeneration === undefined || pickerGeneration === composerDraftId;
    pickerGeneration = undefined;
    if (current) queueAttachmentUploads(files, input.id !== 'composerFileInput');
  };
}
document.addEventListener('click', event => {
  if (!attachmentMenu.hidden && !attachmentButton.contains(event.target) && !attachmentMenu.contains(event.target)) showAttachmentMenu(false);
}, true);
document.addEventListener('keydown', event => {
  if (event.key === 'Escape' && !attachmentMenu.hidden) {
    event.preventDefault();
    showAttachmentMenu(false);
    attachmentButton.focus();
  }
});
const composer = $('#composer');
composer.addEventListener('paste', event => {
  const data = event.clipboardData;
  if (!data) return;
  const files = data.files.length ? [...data.files] : [...data.items]
    .filter(item => item.kind === 'file').map(item => item.getAsFile()).filter(Boolean);
  if (!files.length) return;
  // Some clipboards include the file's local path as text. Never paste that into the draft.
  event.preventDefault();
  queueAttachmentUploads(files);
});
composer.addEventListener('dragover', event => {
  if (!event.dataTransfer?.types.includes('Files')) return;
  event.preventDefault();
  event.dataTransfer.dropEffect = 'copy';
  composer.classList.add('file-drop');
});
composer.addEventListener('dragleave', event => {
  if (!composer.contains(event.relatedTarget)) composer.classList.remove('file-drop');
});
composer.addEventListener('drop', event => {
  composer.classList.remove('file-drop');
  if (!event.dataTransfer?.files.length) return;
  event.preventDefault();
  queueAttachmentUploads([...event.dataTransfer.files]);
});
function renderAttachments() {
  const tray = $('#composerAttachments');
  const visible = attachments.filter(item => !item.validating);
  tray.hidden = !visible.length;
  tray.replaceChildren(...visible.map(item => {
    const card = document.createElement('div');
    card.className = 'attachment-card';
    const label = escapeHtml(item.file.name);
    const preview = item.image ? `<img alt="${label}" src="${item.url}">`
      : `${codexIcon('file')}<span><strong data-i18n-ignore>${label}</strong><small>${describeFile(item.file)}</small></span>`;
    card.innerHTML = `<button type="button" class="attachment-preview" title="${label}">${preview}</button>
      <button type="button" class="attachment-remove" aria-label="${t('Remove attachment')}: ${label}">${codexIcon('x')}</button>`;
    if (!item.controller && !item.path) {
      const retry = document.createElement('button');
      retry.type = 'button';
      retry.className = 'attachment-retry';
      retry.textContent = t('Retry upload');
      retry.onclick = () => { startUpload(item); renderAttachments(); };
      card.append(retry);
    }
    card.querySelector('.attachment-preview').onclick = () => {
      if (item.image) openImageViewer(item.url, item.file.name, describeFile(item.file));
      else openFilePreview(null, item.file);
    };
    card.querySelector('.attachment-remove').onclick = () => {
      item.controller?.abort();
      if (item.url) URL.revokeObjectURL(item.url);
      attachments.splice(attachments.indexOf(item), 1);
      renderAttachments();
    };
    return card;
  }));
  resizePrompt();
}
function queueAttachmentUploads(files, photoOnly = false) {
  if (!files.length || state.active?.archived || submitting.has(state.active?.id||null)) return;
  const warning = attachmentLimit([...attachments.map(item => item.file), ...files]);
  if (warning) return toast(t(warning));
  // Capture this draft's list before decoding. Navigation swaps the visible list.
  const owner = attachments;
  for (const file of files) {
    const item = {file, validating:true};
    owner.push(item);
    prepareAttachment(file, photoOnly).then(prepared => {
      Object.assign(item, prepared, {validating:false});
      startUpload(item);
      if (attachments.includes(item)) renderAttachments();
    }, () => {
      owner.splice(owner.indexOf(item),1);
      if (owner === attachments) {
        renderAttachments();
        toast(t('Choose a valid PNG, JPEG, GIF or WebP image.'));
      }
    });
  }
  syncComposerSubmitState();
}
async function startUpload(item) {
  item.controller = new AbortController();
  try {
    item.path = await uploadAttachment(item.file, item.controller.signal);
  } catch {
    if (attachments.includes(item)) toast(t('Upload failed'));
  } finally {
    item.controller = null;
    if (attachments.includes(item)) renderAttachments();
  }
}

function externalWriter(){
  const thread=state.active,owner=thread?.webLiveReview?.turnId;
  return thread?.webExternalActive===true&&(!owner||owner!==activeTurnId());
}
async function queueNextTurn(threadId,draft,accessMode,originChanged){
  const text=draft.value.trim();
  if(!text||draft.attachments.length||draft.mentions.length||/^[!/]/.test(text)||/^\s*Attached file:/im.test(text)){
    toast(t('Only plain text can be queued. Remove attachments, mentions or commands.'));
    return false;
  }
  if(!confirm(t('Another Codex app or CLI is running this task. Queue this message for the next turn? It won’t change the current turn.')))return false;
  const clientUserMessageId=crypto.randomUUID();
  try{
    const ack=await rpc('host/queue/add',{threadId,text,accessMode,clientUserMessageId,confirmed:true});
    if(ack?.threadId!==threadId||ack.status!=='queued'||ack.clientUserMessageId!==clientUserMessageId||
      typeof ack.queuedSubmissionId!=='string'||!ack.queuedSubmissionId.trim())throw Error('Invalid queue receipt');
    if(!originChanged())toast(t('Queued for the next turn. Not sent yet.'),4200);
    return true;
  }catch(error){
    if(error?.serverCode==='queue_not_submitted'){
      if(!originChanged()){
        toast(projectText('未加入队列。请核对会话和权限后重试。','Not queued. Check the task and permissions before trying again.'),5200);
        refreshVisibleTask();
      }
      return false;
    }
    if(!uncertainQueues.has(threadId))uncertainQueues.set(threadId,new Set());
    uncertainQueues.get(threadId).add(text);
    if(!originChanged())warnUncertainQueue();
    return false;
  }
}
const interruptingTurns=new Set();
async function stopVisibleTurn(){
  const threadId=state.active?.id,turnId=activeTurnId();
  if(!threadId||!turnId||externalWriter()||interruptingTurns.has(turnId))return;
  if(!state.connected){toast(t('Connecting to Codex'));return}
  interruptingTurns.add(turnId);
  try{await rpc('turn/interrupt',{threadId,turnId})}
  catch(error){
    if(threadId!==state.active?.id||turnId!==activeTurnId())return;
    if(bridgeErrorCode(error)===NO_ACTIVE_TURN){setActiveTurnId('');scheduleActiveThreadSync(0)}
    else if(!error?.silentTransportSwitch)toast(t(threadInputErrorMessage(error)),5200);
  }finally{interruptingTurns.delete(turnId)}
}
async function submitPrompt(event){
  event.preventDefault();const key=state.active?.id||null;
  const value=$('#prompt').value.trim();
  if($('#conversation').getAttribute('aria-busy')==='true')return toast(t('Loading conversation…'));
  if(!attachments.length && value.toLowerCase()==='/compact')return compactCurrentThread();
  if(compactionRequests.has(key)&&(!activeTurnId()||value||attachments.length)){
    toast(projectText('压缩结束后再发送','Wait for compaction to finish'));return;
  }
  if(submitting.has(key))return;
  if(reviewerRequests.has(key)&&(!activeTurnId()||value||attachments.length)){toast(projectText('正在切换审批方式','Updating reviewer…'));return}
  if(!state.connected){toast(t('Connecting to Codex'));return}
  submitting.add(key);
  try{await submitDraft()}finally{submitting.delete(key);syncComposerSubmitState()}
}
async function submitDraft() {
  if(state.active?.archived){toast('归档对话仅供查看');return}
  closeComposerAutocomplete();
  closePermissionMenu();
  showAttachmentMenu(false);
  const original=currentDraft(), text=original.value.trim(), turnId=activeTurnId();
  if(turnId && !text && $('#sendButton').dataset.submitMode==='stop')return stopVisibleTurn();
  if(attachments.some(item=>!item.path) || (!text&&!attachments.length))return;
  if(uncertainQueues.get(state.active?.id)?.has(text))return warnUncertainQueue();
  const warning=attachmentLimit(attachments.map(item=>item.file));
  if(warning)return toast(t(warning));
  const input=turnInput(text,attachments);
  const originThreadId=state.active?.id||null, generation=composerDraftId;
  let draftKey=originThreadId, optimisticId=null;
  const originChanged=()=>generation!==composerDraftId||(state.active?.id||null)!==draftKey;
  if(state.active?.webFullConfirmationRequired){
    syncComposerSubmitState();
    const count=attachments.length,external=externalWriter();
    const changed=()=>originChanged()||activeTurnId()!==turnId||externalWriter()!==external||
      selectedPermission().mode!=='full-access'||$('#prompt').value!==original.value||
      attachments!==original.attachments||attachments.length!==count||
      state.composerMentions.length!==original.mentions.length||original.mentions.some((item,i)=>item!==state.composerMentions[i]);
    if(!await confirmFullAccess()||changed()||reviewerRequests.has(originThreadId))return;
    if(!await saveConfirmedAccess(originThreadId)||changed())return;
  }
  readingHistory=false;
  if(!state.active)resetActiveThreadSync();
  $('#prompt').value='';
  state.composerMentions=[];
  attachments=[];
  renderContextTray();
  renderAttachments();
  const accessMode=selectedPermission().mode;
  const accessChanged=()=>selectedPermission().mode!==accessMode||state.active?.webFullConfirmationRequired||reviewerRequests.has(originThreadId);
  let sent=false;
  const queue=()=>queueNextTurn(originThreadId,original,accessMode,originChanged);
  // Only resume can establish that this submission never reached a turn.
  const resume=async()=>{
    if(originChanged()||accessChanged())return false;
    try{return await resumeActiveThread()}
    catch(error){
      if(originChanged()||accessChanged()||error?.silentTransportSwitch)throw error;
      const code=error?.serverCode;
      const writerMessage=error.message===THREAD_ACTIVE_WRITER||/\balready has an active writer\b/i.test(error.message);
      const conflict=code===THREAD_ACTIVE_WRITER||((!code||code==='codex_error')&&writerMessage);
      if(code!=='desktop_writer'&&!(state.active.desktopQueueAvailable===true&&conflict))throw error;
      sent=await queue();
      return false;
    }
  };
  try {
    if(externalWriter()){
      if(state.active.desktopQueueAvailable!==true)throw createBridgeError('Already has an active writer',THREAD_ACTIVE_WRITER);
      sent=await queue();
      return;
    }
    if(turnId&&state.active){
      const steer=async id=>{
        await rpc('turn/steer',{threadId:originThreadId,expectedTurnId:id,input});
        sent=true;
        if(!originChanged())scheduleActiveThreadSync(0);
      };
      try {
        try {return await steer(turnId)}
        catch(error){
          if(originChanged()||bridgeErrorCode(error)!==THREAD_NOT_FOUND)throw error;
          if(!await resume()||originChanged()||accessChanged()||externalWriter())return;
          return await steer(turnId);
        }
      } catch(error) {
        if(originChanged()||bridgeErrorCode(error)!==NO_ACTIVE_TURN)throw error;
        if(activeTurnId()===turnId)setActiveTurnId('');
        // A shared poll may have started before the rejected steer. Never fall
        // through to turn/start on an invalidated or missing ownership read.
        if(!await syncActiveThread()||originChanged()||accessChanged()||externalWriter())return;
        const refreshed=activeTurnId();
        if(refreshed&&refreshed!==turnId){
          try {return await steer(refreshed)}
          catch(refreshError){
            if(originChanged()||bridgeErrorCode(refreshError)!==NO_ACTIVE_TURN)throw refreshError;
            if(activeTurnId()===refreshed)setActiveTurnId('');
          }
        }
      }
    }
    if(originChanged()||externalWriter())return;
    if(turnId&&!state.active)setActiveTurnId('');
    if(!state.active){
      const startingProjectless=state.projectless,cwd=$('#projectPath').textContent.replace(/^~/,state.config.home);
      const res=await rpc('thread/start',{cwd,confirmedFullAccess:accessMode==='full-access',selectedProjectId:startingProjectless?null:selectedProjectId,accessMode,model:state.selectedModel,...permissionThreadPolicy(),sessionStartSource:'startup'});
      if(originChanged())return;
      if((accessMode==='guardian-approvals'&&res.reviewer!=='auto_review')||(res.mode==='full-access')!==(accessMode==='full-access'))throw Error('权限未生效，未发送');
      if(accessMode==='full-access')fullSessions.add(res.thread.id);
      if(accessMode==='guardian-approvals')reviewerChoices.set(res.thread.id,'auto_review');
      state.active=addStartedThread({...res.thread,projectless:startingProjectless});
      draftKey=state.active.id;
      submitting.add(draftKey);
      rememberActiveThread(state.active.id);
      renderContextUsage();renderHeader();renderThreads();
      $('#conversation').innerHTML='';
    } else if(!await resume())return;
    if(originChanged()||accessChanged()||externalWriter())return;
    optimisticId='local-'+Date.now();
    // The server only allows image reads after it records the user message.
    const content=original.attachments.filter(item=>item.image).map(item=>({type:'image',url:URL.createObjectURL(item.file),name:item.file.name}));
    if(input[0].type==='text')content.unshift({type:'text',text:displayAttachmentText(input[0].text)});
    upsertItem({id:optimisticId,type:'userMessage',content},'optimistic');
    await rpc('turn/start',{threadId:state.active.id,accessMode,input,
      model:(!originThreadId||modelOverride)?state.selectedModel:undefined,
      effort:(!originThreadId||effortOverride)?$('#effortSelect').value:undefined,
      cwd:state.active.cwd,...permissionTurnPolicy(state.active.cwd)});
    sent=true;
  } catch(error) {
    if(optimisticId){
      const el=state.items.get(optimisticId);
      releaseOptimisticImages(el);
      el?.remove();state.items.delete(optimisticId);
    }
    if(!originChanged()&&!error?.silentTransportSwitch){
      let message=t(threadInputErrorMessage(error));
      for(const item of original.attachments)message=message.replaceAll(item.path,()=>item.file.name);
      toast(message,5200);
    }
  } finally {
    if(draftKey!==originThreadId)submitting.delete(draftKey);
    if(!sent)recoverDraft(draftKey,original);
    else for(const item of original.attachments)if(item.url)URL.revokeObjectURL(item.url);
  }
}
function threadSummarySignature(threads){return JSON.stringify(threads.map(thread=>[thread.id,thread.updatedAt,thread.recencyAt,thread.status,thread.cwd,thread.sidebarProject]))}
function applyThreadSummaries(threads){
  const previousKey=currentSidebarProjectKey();
  const nextSignature=threadSummarySignature(threads),changed=nextSignature!==threadListSignature;
  threadListSignature=nextSignature;
  state.threads=threads;
  const summary=state.active&&threads.find(thread=>thread.id===state.active.id);
  if(summary){
    const {turns}=state.active;
    const changedModel=summary.model&&summary.model!==state.active.model;
    state.active={...state.active,...summary,sidebarProject:summary.sidebarProject,turns};
    if(changedModel&&!modelOverride){
      if(!Object.hasOwn(summary,'reasoningEffort'))delete state.active.reasoningEffort;
      renderModels();
    }

    if(summary.status?.type==='active')scheduleActiveThreadSync(0);
  }
  if(changed||previousKey!==currentSidebarProjectKey())renderThreads();
  checkMissedOutcomes(threads);
}
function scheduleThreadListRefresh(delay=THREAD_LIST_POLL_MS){clearTimeout(threadListTimer);threadListTimer=setTimeout(refreshThreadList,document.visibilityState==='hidden'?Math.max(delay,8000):delay)}
async function refreshThreadList(){if($('#threadSearch').value.trim()){scheduleThreadListRefresh();return}if(threadListInFlight){scheduleThreadListRefresh(1000);return}threadListInFlight=true;try{await nativeHistory();}catch{}finally{threadListInFlight=false;scheduleThreadListRefresh()}}
function refreshThreadsSoon(){scheduleThreadListRefresh(600)}
function resetActiveThreadSync(){finishConversationRead();activeThreadSyncGeneration++;clearTimeout(activeThreadSyncTimer);activeThreadSyncTimer=null;activeThreadSyncSignature=''}
function scheduleActiveThreadSync(delay=ACTIVE_THREAD_SYNC_IDLE_MS){clearTimeout(activeThreadSyncTimer);if(!state.active)return;activeThreadSyncTimer=setTimeout(syncActiveThread,document.visibilityState==='hidden'?Math.max(delay,6000):delay)}
async function latestThreadTurn(threadId){try{const live=await rpc('host/thread/live',{threadId});if(live?.active&&live.turn)return live.turn}catch{}try{const result=await rpc('thread/turns/list',{threadId,limit:1,sortDirection:'desc',itemsView:'full'});return result.data?.[0]||null}catch{const result=await rpc('thread/read',{threadId,includeTurns:true});return result.thread?.turns?.at(-1)||null}}
function activeTurnId(){return $('#sendButton')?.dataset.turnId||''}
function syncComposerSubmitState(){
  const button=$('#sendButton');
  if(!button)return;
  const ready=attachments.every(item=>item.path);
  const hasInput=$('#prompt').value.trim() || (attachments.length && ready);
  const mode=externalWriter()?(state.active.desktopQueueAvailable===true?'queue':'send'):
    activeTurnId() ? (hasInput?'steer':'stop') : 'send';
  const label=mode==='stop'?'Stop':mode==='steer'?'Steer':mode==='queue'?'Queue for next turn':'Send message';
  button.dataset.submitMode=mode;
  button.disabled=mode!=='stop' && (submitting.has(state.active?.id||null) || !hasInput || !ready);
  button.classList.toggle('stop',mode==='stop');
  button.classList.toggle('steer',mode==='steer');
  button.innerHTML=codexIcon(mode==='stop'?'square':'arrowUp');
  button.title=t(label);
  button.setAttribute('aria-label',t(label));
  syncAttachmentUploadControls();
}
function syncTurnWorkingIndicator(){
  const root=$('#conversation'),previous=root.querySelector('.native-turn-timeline[data-generating]');
  const turnId=activeTurnId();
  if(previous&&previous.dataset.turnId!==turnId){
    previous.removeAttribute('data-generating');
    previous.querySelector('.turn-working')?.remove();
    previous.querySelector('.loading-shimmer')?.classList.remove('loading-shimmer');
    syncWorkedForDivider(previous.dataset.turnId);
    if(!previous.querySelector('.turn-event-stream > *, .turn-final-slot > *, [data-compact-boundary], .turn-failure'))previous.remove();
  }
  if(!turnId)return;
  const turn=ensureTurnTimeline(turnId,root);
  if(!turn.hasAttribute('data-generating')){
    turn.dataset.generating='';
    syncWorkedForDivider(turnId);
  }
  const retry=retryTurns.get(state.active?.id)===turnId,compacting=compactionRequests.get(state.active?.id)?.turnId===turnId;
  const waiting=turn.querySelector('.waiting-approval');
  const current=turn.querySelector('.turn-working');
  // Shine on the disclosure itself, or on its visible row, never both.
  let target;
  if(state.connected&&!waiting&&!retry&&!compacting){
    const row=Array.from(turn.querySelectorAll('.activity-item.active,.generated-image-pending.active')).at(-1);
    const group=row?.closest('.activity-group');
    if(!group)target=row;
    else if(group.classList.contains('single')||row.parentElement.classList.contains('open'))target=row.querySelector('.activity-name');
    else target=group.querySelector('.activity-summary-copy');
  }
  const old=turn.querySelector('.loading-shimmer');
  if(old&&old!==target&&old!==current)old.classList.remove('loading-shimmer');
  if(target||waiting||!state.connected){
    current?.remove();
    target?.classList.add('loading-shimmer');
    return;
  }
  const indicator=current||document.createElement('div');
  indicator.className='turn-working loading-shimmer';
  indicator.setAttribute('role','status');
  const label=retry?projectText('正在自动重试…','Retrying…'):compacting?projectText('正在压缩上下文…','Compacting context…'):t('Working');
  if(indicator.textContent!==label)indicator.textContent=label;
  if(!current)turn.append(indicator);
}
function setActiveTurnId(turnId=''){
  const button=$('#sendButton');if(!button)return;
  if(activeTurnId()!==(turnId||''))turnRevision++;
  button.dataset.turnId=turnId||'';syncComposerSubmitState();syncTurnWorkingIndicator();
}
function syncTurnRuntime(turn){
  const id=state.active?.id,job=compactionRequests.get(id);

  if(turn?.id&&(!activeTurnId()||activeTurnId()===turn.id)){
    observeOutcome(id,turn);
    if(turn.status!=='inProgress'&&sidebarActiveTurns.get(id)===turn.id)updateSidebarThreadActivity('turn/completed',{threadId:id,turn});
  }
  if(turn?.status==='inProgress'){if(outcomes.get(id)?.failed!==turn.id)setActiveTurnId(turn.id)}
  else if(turn?.id){
    if(job?.turnId===turn.id)trackCompaction('turn/completed',{threadId:id,turn});
    if(activeTurnId()===turn.id)setActiveTurnId('');
  }
}
function syncTurnSnapshot(turn,threadId=state.active?.id){if(!turn||!threadId||threadId!==state.active?.id||pastTurns.has(threadId+':'+turn.id)||activeTurnId()&&activeTurnId()!==turn.id&&sidebarActiveTurns.get(threadId)===activeTurnId())return false;const root=$('#conversation'),nearBottom=nearConversationBottom(root),turns=state.active.turns||[],index=turns.at(-1)?.id===turn.id?turns.length-1:turns.findIndex(existing=>existing.id===turn.id);if(index<0)turns.push(turn);else turns[index]=turn;state.active.turns=turns;root.querySelectorAll('.conversation-loading').forEach(node=>node.remove());renderTurn(turn,root);syncTurnRuntime(turn);requestAnimationFrame(scheduleSeen);if(nearBottom){readingHistory=false;scrollBottom()}return true}
function syncActiveThread(){if(activeThreadSyncPromise){if(activeThreadSyncPromiseGeneration===activeThreadSyncGeneration)return activeThreadSyncPromise;return activeThreadSyncPromise.then(()=>syncActiveThread())}activeThreadSyncPromiseGeneration=activeThreadSyncGeneration;activeThreadSyncPromise=runActiveThreadSync().finally(()=>{activeThreadSyncPromise=null});return activeThreadSyncPromise}
async function runActiveThreadSync(){
  if(!state.active)return;
  const generation=activeThreadSyncGeneration,threadId=state.active.id,revision=turnRevision,refresh=visibleRefresh;
  const current=()=>generation===activeThreadSyncGeneration&&threadId===state.active?.id;
  let nextDelay=ACTIVE_THREAD_SYNC_IDLE_MS;
  try{
    const turn=await latestThreadTurn(threadId).catch(()=>null);
    if(!current())return;
    // A live/history snapshot alone says nothing about who owns it. Read ownership
    // after the snapshot and apply both together, even if history hasn't changed.
    const metadata=await rpc('thread/read',{threadId,includeTurns:false}).catch(()=>null);
    if(!current())return;
    const thread=metadata?.thread;
    if(refresh!==visibleRefresh){nextDelay=0;return}
    if(thread?.id===threadId){
      if(revision!==turnRevision){nextDelay=0;return}
      const wasExternal=externalWriter();
      const owner=!thread.webExternalActive&&thread.webLiveReview?.turnId;
      state.active.webExternalActive=thread.webExternalActive;
      state.active.webLiveReview=thread.webLiveReview;
      state.active.desktopQueueAvailable=thread.desktopQueueAvailable;
      const idle=['idle','notLoaded'].includes(thread.status?.type);
      const waking=refresh?.generation===generation;
      const finished=!thread.webExternalActive&&!owner&&
        (wasExternal||idle&&(thread.webExternalActive===false||waking));
      const job=compactionRequests.get(threadId);
      if(waking&&finished&&idle&&job?.turnId)dropCompaction(threadId,job);
      const nextTurn=owner||(finished?'':activeTurnId());
      if(nextTurn!==activeTurnId())setActiveTurnId(nextTurn);
      else syncComposerSubmitState();
      if(waking&&refresh.version===reviewerVersion)restoreReviewer(thread);
      visibleRefresh=null;
      // An owner can finish or change between the live read and the metadata read.
      if(owner&&(owner!==turn?.id||turn.status!=='inProgress')){
        nextDelay=ACTIVE_THREAD_SYNC_ACTIVE_MS;
        return;
      }
      if(finished&&turn?.status==='inProgress')return true;
    }else if(thread||'webExternalActive' in state.active||state.active.desktopQueueAvailable)return;
    if(turn?.status==='inProgress'||externalWriter())nextDelay=ACTIVE_THREAD_SYNC_ACTIVE_MS;
    if(turn){
      const signature=JSON.stringify(turn);
      if(signature!==activeThreadSyncSignature&&syncTurnSnapshot(turn,threadId))activeThreadSyncSignature=signature;
    }
    return true;
  }catch{}finally{if(current())scheduleActiveThreadSync(nextDelay)}
}
function resizePrompt(){
  const e=$('#prompt'),top=e.scrollTop;
  e.style.height='auto';e.style.height=Math.min(190,e.scrollHeight)+'px';
  if(top)e.scrollTop=top;
  syncComposerSubmitState();
}
function scrollBottom(){
  requestAnimationFrame(()=>{
    const root=$('#conversation');
    if(!readingHistory)root.scrollTop=root.scrollHeight;
  });
}
function scrollOpenedThreadToBottom(){
  repairRedraw();
  const generation=activeThreadSyncGeneration;
  requestAnimationFrame(()=>{
    if(generation!==activeThreadSyncGeneration||readingHistory||performance.now()<gestureUntil)return;
    const root=$('#conversation');root.scrollTop=root.scrollHeight;
    requestAnimationFrame(()=>{if(generation===activeThreadSyncGeneration&&!readingHistory&&performance.now()>=gestureUntil)root.scrollTop=root.scrollHeight});
  });
}
function formatAge(ts){const s=Math.max(0,Date.now()/1000-ts);if(s<60)return'now';if(s<3600)return Math.floor(s/60)+'m';if(s<86400)return Math.floor(s/3600)+'h';return new Date(ts*1000).toLocaleDateString(undefined,{month:'short',day:'numeric'})}
function escapeHtml(v=''){return String(v).replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]))}
function toast(text,duration=2200){const e=$('#toast');e.textContent=text;e.classList.add('show');clearTimeout(toast.t);toast.t=setTimeout(()=>e.classList.remove('show'),duration)}
function syncSummaryPanel(){const workspace=state.projectless?'No project':($('#projectName').textContent||'Local workspace');$('#summaryWorkspace').textContent=workspace;$('#summaryBranch').textContent=state.projectless?'':state.active?.source==='remote'?'Remote workspace':'Local workspace'}
function overlayPanelsEnabled(){return !dockWidth.matches}
function setOverlayBackgroundInert(inert){
  // The two panel toggles are also dismiss/switch controls, not backdrop.
  $('.topbar .window-brand').inert=inert;
  $('.topbar .thread-heading').inert=inert;
  $('#sidebar').inert=inert||document.body.classList.contains('sidebar-collapsed')||(compactWidth.matches&&!document.body.classList.contains('mobile-sidebar-open'));
  const contentInert=inert||document.body.classList.contains('mobile-sidebar-open');
  $('.conversation-shell').inert=contentInert;
  if(!contentInert)requestAnimationFrame(scheduleSeen);

}
function focusPanel(panel,closeButton){if(!overlayPanelsEnabled())return;setOverlayBackgroundInert(true);panel.setAttribute('aria-modal','true');requestAnimationFrame(()=>closeButton.focus())}
function restorePanelFocus(panel,target){panel.setAttribute('aria-modal','false');if(!document.body.classList.contains('side-panel-open')&&!document.body.classList.contains('summary-panel-open'))setOverlayBackgroundInert(false);if(overlayPanelsEnabled()&&target?.isConnected)requestAnimationFrame(()=>target.focus())}
function syncOverlayPanelMode(){const overlay=overlayPanelsEnabled(),sideOpen=document.body.classList.contains('side-panel-open'),summaryOpen=document.body.classList.contains('summary-panel-open');setOverlayBackgroundInert(overlay&&(sideOpen||summaryOpen));$('#sidePanel').setAttribute('aria-modal',String(overlay&&sideOpen));$('#summaryPanel').setAttribute('aria-modal',String(overlay&&summaryOpen));if(overlay){const panel=summaryOpen?$('#summaryPanel'):sideOpen?$('#sidePanel'):null,close=summaryOpen?$('#closeSummaryPanel'):sideOpen?$('#closeSidePanel'):null;if(panel&&close&&!panel.contains(document.activeElement))requestAnimationFrame(()=>close.focus())}renderChanges()}
function setBrowserStatus(text,tone='ready'){const status=$('#browserStatus');status.dataset.tone=tone;$('#browserStatusText').textContent=text}
function updateBrowserControls(){const current=browserState.history[browserState.index]||'';$('#browserBack').disabled=browserState.index<=0;$('#browserForward').disabled=browserState.index<0||browserState.index>=browserState.history.length-1;$('#browserRefresh').disabled=!current;for(const link of [$('#browserOpenExternal'),$('#browserNoticeExternal')]){link.hidden=!current;if(current)link.href=current}}
function showBrowserNotice(title,description){$('#browserNoticeTitle').textContent=title;$('#browserNoticeDescription').textContent=description;$('#browserNotice').hidden=false;$('#browserLoading').hidden=true;endPending($('#browserFrameShell'));setBrowserStatus(title,'error')}
function finishBrowserLoad(requestId){if(requestId!==browserState.loadRequest)return;clearTimeout(browserState.loadTimer);$('#browserLoading').hidden=true;$('#browserNotice').hidden=true;endPending($('#browserFrameShell'));setBrowserStatus('Loaded. If the page is blank, the site may block embedding.','loaded')}
function navigateBrowser(value,{push=true}={}){const result=normalizeBrowserUrl(value);if(result.error){showBrowserNotice('Invalid address',result.error);$('#browserUrl').setAttribute('aria-invalid','true');return false}const url=result.url;$('#browserUrl').removeAttribute('aria-invalid');$('#browserUrl').value=url;if(push&&browserState.history[browserState.index]!==url){browserState.history=browserState.history.slice(0,browserState.index+1);browserState.history.push(url);browserState.index=browserState.history.length-1}const requestId=++browserState.loadRequest,frame=$('#browserFrame');clearTimeout(browserState.loadTimer);$('#browserEmpty').hidden=true;$('#browserNotice').hidden=true;$('#browserLoading').hidden=false;frame.hidden=false;frame.setAttribute('sandbox',browserSandboxFor(url,location.href));beginPending($('#browserFrameShell'));setBrowserStatus('Loading page...','loading');updateBrowserControls();frame.onload=()=>finishBrowserLoad(requestId);frame.onerror=()=>requestId===browserState.loadRequest&&showBrowserNotice('Page could not be loaded','The site did not complete the embedded request. Open it externally to continue.');frame.src=url;browserState.loadTimer=setTimeout(()=>{if(requestId===browserState.loadRequest)showBrowserNotice('Page may have blocked embedding','This site did not finish loading in the panel. It may block embedded browsers; you can open it externally instead.')},10000);return true}
function moveBrowserHistory(delta){const next=browserState.index+delta;if(next<0||next>=browserState.history.length)return;browserState.index=next;navigateBrowser(browserState.history[next],{push:false});updateBrowserControls()}
function openBrowserPanel(){const tab=$('#utilityTab');tab.textContent='Browser';tab.dataset.sidePanelTab='browser';tab.hidden=false;setSidePanelOpen(true,false);setSidePanelView('browser','Browser');updateBrowserControls();if(browserState.index<0&&!overlayPanelsEnabled())requestAnimationFrame(()=>$('#browserUrl').focus())}
const videoTab=$('#videoTab');
videoTab.onclick=()=>setSidePanelView('video',videoTab.textContent);
connectVideoPanel(()=>{
  videoTab.hidden=false;
  videoTab.textContent=projectText('视频','Video');
  setSidePanelOpen(true,false);
  videoTab.click();
  videoTab.scrollIntoView({block:'nearest',inline:'nearest'});
});
function leaveVideoThread(){
  if(videoTab.hidden)return;
  if(!$('#videoPanel').hidden)setSidePanelOpen(false);
  else clearVideoPanel();
}
function setSidePanelView(view,title){
  $('#videoPanel').hidden=view!=='video';
  if(view!=='video')$('#videoPanel video')?.pause();
  if(agentReader){clearTimeout(agentReader.timer);if(view==='side-task')requestAnimationFrame(()=>scheduleReader(agentReader,0))}const launcher=view==='launcher',review=view==='review',files=view==='files',browser=view==='browser',terminal=view==='terminal',sideTask=view==='side-task';$('#sidePanelLauncher').hidden=!launcher;$('#reviewPanelContent').hidden=!review;$('#browserPanel').hidden=!browser;$('#sideTerminalPanel').hidden=!terminal;$('#sideTaskPanel').hidden=!sideTask;$('#filesPanel').hidden=!files;for(const tab of document.querySelectorAll('.side-panel-tab')){const selected=tab.dataset.sidePanelTab===view;tab.classList.toggle('active',selected);tab.setAttribute('aria-selected',String(selected))}$('#newTab').hidden=false;if(review)$('#reviewTab').hidden=false;if(files||browser||terminal||sideTask)$('#utilityTab').hidden=false;$('#sidePanelTitle').textContent=title||(launcher?'New tab':review?'Review':$('#utilityTab').textContent);renderChanges();if(files)renderSideFiles(true);if(terminal)requestAnimationFrame(()=>{initializeTerminal(terminalStates.side);fitTerminal(terminalStates.side);terminalStates.side.term?.focus()});if(sideTask)renderSideTasks();if(overlayPanelsEnabled()&&document.body.classList.contains('side-panel-open'))requestAnimationFrame(()=>$('#closeSidePanel').focus())}
function openReviewPanel(review=null){state.activeReview=review||[...state.turnDiffs.values()].at(-1)||state.activeReview;setSidePanelOpen(true,false);setSidePanelView('review','Review')}
let sideFilesRoot;
let sideFilesController;
function showFileTreeStatus(container,message,pending=false){
  const status=document.createElement('div');
  status.className='files-tree-status'+(pending?' inline-pending':'');
  status.setAttribute('role','status');
  status.textContent=t(message);
  container.replaceChildren(status);
}
async function loadFileTreeLevel(container,root,path,signal){
  const finish=beginPending(container);
  showFileTreeStatus(container,'Loading files…',true);
  try{
    const query=new URLSearchParams({workspaceRoot:root,path});
    const response=await fetch(`/api/folders?${query}`,{signal,cache:'no-store'});
    if(!response.ok)throw new Error('Could not load files');
    const {folders,files=[]}=await response.json();
    if(signal.aborted)return false;
    const entries=document.createDocumentFragment();
    for(const folder of folders){
      const directory=document.createElement('details');
      const summary=document.createElement('summary');
      summary.className='files-tree-row';
      summary.innerHTML=`${codexIcon('chevronRight','files-tree-chevron')}${codexIcon('folderOpen')}<span>${escapeHtml(folder.name)}</span>`;
      const children=document.createElement('div');
      children.className='files-tree-children';
      directory.append(summary,children);
      directory.ontoggle=async()=>{
        if(!directory.open||directory.dataset.loaded||signal.aborted)return;
        directory.dataset.loaded='true';
        if(!await loadFileTreeLevel(children,root,folder.path,signal))delete directory.dataset.loaded;
      };
      entries.append(directory);
    }
    for(const file of files){
      const link=document.createElement('a');
      link.className='files-tree-row files-tree-file';
      link.href=localDownloadUrl(encodeURIComponent(file.path),root);
      link.download=file.name;
      link.innerHTML=`${codexIcon('file')}<span>${escapeHtml(file.name)}</span>`;
      entries.append(link);
    }
    if(entries.childNodes.length)container.replaceChildren(entries);
    else showFileTreeStatus(container,'This folder is empty');
    return true;
  }catch{
    if(!signal.aborted)showFileTreeStatus(container,'Could not load files');
    return false;
  }finally{finish()}
}
function renderSideFiles(force=false){
  if($('#filesPanel').hidden||$('#sidePanel').hidden)return;
  const root=state.active
    ? (state.active.projectless?null:state.active.cwd)
    : (state.projectless?null:state.workspaceContext?.cwd);
  if(!force&&root===sideFilesRoot)return;
  sideFilesRoot=root;
  sideFilesController?.abort();
  const heading=$('#filesPanelRoot'),tree=$('#filesTree');
  heading.hidden=!root;
  heading.textContent=root?shortPath(root):'';
  heading.title=root||'';
  if(!root){showFileTreeStatus(tree,'No project folder for this chat');return}
  sideFilesController=new AbortController();
  loadFileTreeLevel(tree,root,root,sideFilesController.signal);
}
function openUtilityPanel(kind){
  if(kind==='browser'){openBrowserPanel();return}
  const title={terminal:'Terminal','side-task':'Side tasks',files:'Files'}[kind];
  if(!title)return;
  const tab=$('#utilityTab');
  tab.textContent=kind==='side-task'?projectText('子 Agent','Subagents'):t(title);
  tab.dataset.sidePanelTab=kind;
  setSidePanelOpen(true,false);
  setSidePanelView(kind,t(title));
}
function setSidePanelOpen(open,reset=true){const panel=$('#sidePanel'),trigger=$('#toggleSidePanel'),wasOpen=!panel.hidden;panel.inert=!open;if(open){setMobileSidebarOpen(false);setSummaryPanelOpen(false);if(!wasOpen){sidePanelReturnFocus=document.activeElement instanceof HTMLElement?document.activeElement:trigger;panel.hidden=false;document.body.classList.add('side-panel-open');trigger.setAttribute('aria-pressed','true');trigger.setAttribute('aria-expanded','true')}if(reset)setSidePanelView('launcher','New tab');if(!wasOpen)focusPanel(panel,$('#closeSidePanel'))}else{clearVideoPanel();closeAgentReader();panel.hidden=true;document.body.classList.remove('side-panel-open','review-split-open');trigger.setAttribute('aria-pressed','false');trigger.setAttribute('aria-expanded','false');restorePanelFocus(panel,sidePanelReturnFocus);sidePanelReturnFocus=null}}
function setSummaryPanelOpen(open){const panel=$('#summaryPanel'),trigger=$('#toggleSummaryPanel');panel.inert=!open;if(open){setMobileSidebarOpen(false);setSidePanelOpen(false,false);summaryPanelReturnFocus=document.activeElement instanceof HTMLElement?document.activeElement:trigger;panel.hidden=false;document.body.classList.add('summary-panel-open');trigger.setAttribute('aria-pressed','true');trigger.setAttribute('aria-expanded','true');syncSummaryPanel();focusPanel(panel,$('#closeSummaryPanel'))}else{panel.hidden=true;document.body.classList.remove('summary-panel-open');trigger.setAttribute('aria-pressed','false');trigger.setAttribute('aria-expanded','false');restorePanelFocus(panel,summaryPanelReturnFocus);summaryPanelReturnFocus=null}}
// A missing historical file is not a pending generation or an empty message.
$('#conversation').addEventListener('error',event=>{
  const img=event.target;
  if(!img.matches?.('img.message-image')||img.naturalWidth||!img.isConnected)return;
  const button=img.closest('.message-image-button');if(!button)return;
  const note=document.createElement('span');note.className='message-image-unavailable';
  note.textContent=projectText('图片暂时无法加载','Image unavailable');
  button.replaceChildren(note);
},true);
function closeImageViewer(){const dialog=$('#imageViewer');if(dialog.open)dialog.close()}
function openImageViewer(source,title='Image',path=''){const dialog=$('#imageViewer'),image=$('#imageViewerImage');imageViewerReturnFocus=document.activeElement instanceof HTMLElement?document.activeElement:null;$('#imageViewerTitle').textContent=title||'Image';$('#imageViewerPath').textContent=path||title||'';$('#imageViewerError').hidden=true;image.hidden=false;image.alt=title||'';image.src=source;$('#imageViewerOriginal').href=source;if(!dialog.open)dialog.showModal();requestAnimationFrame(()=>$('#closeImageViewer').focus())}
const MAX_FILE_PREVIEW_BYTES=512*1024;
let filePreviewRequest;
async function readFilePreview(response){
  const reader=response.body.getReader(),decoder=new TextDecoder();
  let bytes=0,text='';
  while(true){
    const {value,done}=await reader.read();
    if(done)return {text:text+decoder.decode(),truncated:false};
    const remaining=MAX_FILE_PREVIEW_BYTES-bytes;
    if(value.byteLength>remaining){
      text+=decoder.decode(value.subarray(0,remaining));
      await reader.cancel();
      return {text,truncated:true};
    }
    bytes+=value.byteLength;
    text+=decoder.decode(value,{stream:true});
  }
}
function showFilePreviewText(container,text,lineStart,lineEnd){
  const pre=document.createElement('pre');
  pre.className='file-preview-text';
  container.replaceChildren(pre);
  const lines=lineStart?text.split('\n'):null;
  if(!lines||lineStart>lines.length){pre.textContent=text;return}
  const end=Math.max(lineStart,lineEnd||0),mark=document.createElement('mark');
  mark.textContent=lines.slice(lineStart-1,end).join('\n');
  const prefix=lineStart>1?lines.slice(0,lineStart-1).join('\n')+'\n':'';
  const suffix=end<lines.length?'\n'+lines.slice(end).join('\n'):'';
  pre.append(prefix,mark,suffix);
  mark.scrollIntoView({block:'center'});
}
async function openFilePreview(link, file = null){
  if(!file&&!URL.canParse(link.dataset.filePreview,location.origin))return;
  const url=file ? URL.createObjectURL(file) : new URL(link.dataset.filePreview,location.origin);
  if(!file && (url.origin!==location.origin||url.pathname!=='/api/files/download'))return;
  const dialog=$('#filePreview'),status=$('#filePreviewStatus'),content=$('#filePreviewContent');
  const path=file ? describeFile(file) : link.dataset.fileReference||link.dataset.fileDownload||'';
  const filename=file?.name||link?.getAttribute('download')||path.split(/[\\/]/).at(-1)||t('File preview');
  const lineStart=Number(link?.dataset.fileLineStart)||null,lineEnd=Number(link?.dataset.fileLineEnd)||null;
  if(file)dialog.addEventListener('close',()=>URL.revokeObjectURL(url),{once:true});
  filePreviewRequest?.abort();
  const request=new AbortController();
  filePreviewRequest=request;
  $('#filePreviewTitle').textContent=filename;
  $('#filePreviewPath').textContent=uploadName(path)||path;
  const download=$('#filePreviewDownload');
  download.href=file ? url : url.href;
  download.download=filename;
  content.className='';
  content.replaceChildren();
  status.hidden=false;
  status.textContent=t('Loading preview…');
  const finish=beginPending(status);
  if(!dialog.open)dialog.showModal();
  dialog.querySelector('.file-preview-stage').scrollTop=0;
  try{
    if(file && file.type==='application/pdf') {
      const pdf = document.createElement('iframe');
      pdf.title = filename;
      pdf.src = url;
      pdf.style.cssText = 'width:100%;height:100%;border:0';
      content.style.height = '100%';
      content.append(pdf);
      status.hidden = true;
      return;
    }
    content.style.height = '';
    const response=file ? new Response(file) : await fetch(url,{signal:request.signal,cache:'no-store'});
    if(!response.ok)throw new Error('Preview unavailable');
    const {text,truncated}=await readFilePreview(response);
    if(request.signal.aborted)return;
    status.hidden=!truncated&&Boolean(text);
    status.textContent=t(truncated?'Showing the first 512 KiB. Download for the full file.':'This file is empty');
    if(link?.hasAttribute('data-file-markdown')&&!lineStart){
      content.className='message-text';
      content.innerHTML=renderFileMarkdown(text);
      for(const anchor of content.querySelectorAll('a[href]')){
        anchor.target='_blank';
        anchor.rel='noopener noreferrer';
      }
    }else showFilePreviewText(content,text,lineStart,lineEnd);
  }catch{
    if(request.signal.aborted)return;
    status.hidden=false;
    status.textContent=t('File preview could not be loaded');
  }finally{finish()}
}
$('#filePreview').addEventListener('click',event=>{if(event.target===event.currentTarget)event.currentTarget.close()});
$('#filePreview').addEventListener('close',()=>{if(!$('#filePreview').open)filePreviewRequest?.abort()});
function currentTerminalCwd(){const path=state.active?.cwd||localStorage.getItem('codex-webui-project')||state.config.defaultCwd||$('#projectPath').textContent||'.';return path.startsWith('~')?state.config.home+path.slice(1):path}
function terminalIsVisible(terminalState){const host=$(`#${terminalState.hostId}`),panel=$(`#${terminalState.panelId}`);return host&&!host.hidden&&panel&&!panel.hidden}
function fitTerminal(terminalState){const host=$(`#${terminalState.hostId}`);if(!terminalState.fit||!terminalIsVisible(terminalState)||host.clientWidth<1||host.clientHeight<1)return;try{terminalState.fit.fit()}catch{}}
function sendTerminalResize(terminalState){const ws=terminalState.ws,term=terminalState.term;if(ws?.readyState===WebSocket.OPEN&&term)ws.send(JSON.stringify({type:'resize',cols:term.cols,rows:term.rows}))}
function connectTerminal(terminalState){if(terminalState.ws&&[WebSocket.OPEN,WebSocket.CONNECTING].includes(terminalState.ws.readyState))return;clearTimeout(terminalState.reconnectTimer);const proto=location.protocol==='https:'?'wss:':'ws:',host=$(`#${terminalState.hostId}`),ws=new WebSocket(`${proto}//${location.host}/terminal?cwd=${encodeURIComponent(currentTerminalCwd())}`);terminalState.ws=ws;ws.binaryType='arraybuffer';host.dataset.connected='false';ws.onopen=()=>{host.dataset.connected='true';requestAnimationFrame(()=>{fitTerminal(terminalState);sendTerminalResize(terminalState);terminalState.term?.focus()})};ws.onmessage=async event=>{const data=event.data instanceof Blob?new Uint8Array(await event.data.arrayBuffer()):event.data instanceof ArrayBuffer?new Uint8Array(event.data):String(event.data);terminalState.term?.write(data)};ws.onerror=()=>ws.close();ws.onclose=()=>{host.dataset.connected='false';if(terminalState.ws===ws)terminalState.ws=null;if(terminalIsVisible(terminalState))terminalState.reconnectTimer=setTimeout(()=>connectTerminal(terminalState),1000)}}
function initializeTerminal(terminalState){if(terminalState.term){connectTerminal(terminalState);requestAnimationFrame(()=>fitTerminal(terminalState));return}const dark=matchMedia('(prefers-color-scheme:dark)').matches,host=$(`#${terminalState.hostId}`),term=new Terminal({cursorBlink:!reducedMotion.matches,cursorStyle:'block',fontFamily:'ui-monospace, "SFMono-Regular", "SF Mono", Menlo, Consolas, monospace',fontSize:12,lineHeight:1.2,scrollback:5000,theme:dark?{background:'#181818',foreground:'#f2f2f2',cursor:'#f2f2f2',selectionBackground:'#3b4a5a'}:{background:'#ffffff',foreground:'#0d0d0d',cursor:'#0d0d0d',selectionBackground:'#c8dcf4'}}),fit=new FitAddon;term.loadAddon(fit);term.open(host);terminalState.term=term;terminalState.fit=fit;term.onData(data=>{const ws=terminalState.ws;if(ws?.readyState===WebSocket.OPEN)ws.send(new TextEncoder().encode(data))});term.onResize(()=>sendTerminalResize(terminalState));terminalState.resizeObserver=new ResizeObserver(()=>requestAnimationFrame(()=>fitTerminal(terminalState)));terminalState.resizeObserver.observe(host);connectTerminal(terminalState);globalThis.__codexTerminals=terminalStates;globalThis.__codexTerminal={term,fit,state:terminalState}}
// Narrow windows use a drawer, independently of desktop visibility and touch input.
const compactWidth=matchMedia('(max-width: 800px), (pointer: coarse) and (max-width: 960px) and (max-height: 540px)');
// The keyboard can shrink and pan only the visual viewport. Don't resize to pinch zoom.
function observeMobileViewport(){
  const vv=window.visualViewport, root=document.documentElement, shell=$('#app');
  const conversation=$('#conversation'), prompt=$('#prompt');
  let frame=0, lastWidth=0;
  function fit(){
    frame=0;
    if(!compactWidth.matches){
      root.style.removeProperty('--chat-height');root.style.removeProperty('--chat-offset');root.style.removeProperty('--draft-lines-height');
      root.classList.remove('short-chat','keyboard-open');lastWidth=0;return;
    }
    if(vv && Math.abs(vv.scale-1)>.02)return;
    // WebKit can retain the old keyboard height after blur + rotation.
    const editing=document.activeElement?.matches('textarea,input:not([type=button]):not([type=checkbox]),[contenteditable=true]');
    const layout=document.documentElement.clientHeight||innerHeight;
    const height=Math.floor(editing?(vv?.height||innerHeight):Math.max(innerHeight,vv?.height||0));
    if(height<=0)return;
    const keyboard=!!editing && (layout-height>80||innerHeight-height>80||(vv?.offsetTop||0)>0);
    const top=editing?Math.max(0,Math.round(vv?.offsetTop||0)):0;
    root.style.setProperty('--chat-height',height+'px');
    // Snap the scrollable draft to whole lines, including the input padding.
    const short=height<310;
    const cap=short?Math.max(34,Math.min(height-148,86)):Math.max(48,Math.min(height*.32,190));
    const padding=short?14:20,line=short?20:22;
    root.style.setProperty('--draft-lines-height',(Math.max(1,Math.floor((cap-padding)/line))*line+padding)+'px');
    root.style.setProperty('--chat-offset',top+'px');
    root.classList.toggle('keyboard-open',keyboard);
    root.classList.toggle('short-chat',height<310);
    if(shell.clientWidth!==lastWidth){lastWidth=shell.clientWidth;if(prompt.value)resizePrompt()}
    if(prompt.value&&prompt.selectionStart===prompt.value.length)prompt.scrollTop=prompt.scrollHeight;
  }
  function requestFit(){if(!frame)frame=requestAnimationFrame(fit)}
  // Safari may report an intermediate viewport while animating keyboard or rotation.
  let settleFit;
  function afterTransition(){requestFit();clearTimeout(settleFit);settleFit=setTimeout(requestFit,450)}
  for(const event of ['resize','scroll'])vv?.addEventListener(event,requestFit,{passive:true});
  for(const event of ['resize','orientationchange','pageshow','focusin','focusout'])window.addEventListener(event,afterTransition,{passive:true});
  compactWidth.addEventListener('change',requestFit);
  // A lazy image or a tool result changes scrollHeight without resizing the
  // scroller itself. Track the rendered turns, not each individual token.
  const followEnd=()=>{
    if(!compactWidth.matches||readingHistory||historyAnchor||!state.active?.id)return;
    const bottom=conversation.scrollHeight-conversation.clientHeight;
    if(bottom-conversation.scrollTop>1){
      conversation.scrollTop=bottom;
      historyScrollTop=conversation.scrollTop;
    }
  };
  const sizes=new ResizeObserver(followEnd);
  // The rendered size can be the same before and after innerHTML replacement:
  // ResizeObserver alone will then miss the scroll position lost in between.
  const redraws=new MutationObserver(changes=>{
    if(changes.some(c=>c.removedNodes.length||c.attributeName&&
       (c.attributeName!=='style'||c.target.tagName==='IMG')))repairRedraw();
  });
  function watchTurns(){
    sizes.disconnect();redraws.disconnect();cancelEndRepair();
    if(!compactWidth.matches)return;
    redraws.observe(conversation,{childList:true,subtree:true,attributeFilter:['src','hidden','open','style']});
    sizes.observe(conversation);
    for(const child of conversation.children)sizes.observe(child);
  }
  new MutationObserver(changes=>{
    if(!compactWidth.matches)return;
    for(const change of changes){
      for(const node of change.removedNodes)if(node.nodeType===1)sizes.unobserve(node);
      for(const node of change.addedNodes)if(node.nodeType===1&&node.parentNode===conversation)sizes.observe(node);
    }
    requestAnimationFrame(followEnd);
  }).observe(conversation,{childList:true});
  compactWidth.addEventListener('change',watchTurns);watchTurns();
  fit();
}
const dockWidth=matchMedia('(min-width: 961px)');
function readLayout(key){try{return localStorage.getItem('webui.layout.'+key)}catch{return null}}
function writeLayout(key,value){try{localStorage.setItem('webui.layout.'+key,String(value))}catch{}}
let sidebarCollapsed=readLayout('collapsed')==='true';
function syncSidebar(){
  const compact=compactWidth.matches;
  document.documentElement.classList.toggle('mobile-device',compact);
  if(!compact)document.body.classList.remove('mobile-sidebar-open');
  document.body.classList.toggle('sidebar-collapsed',!compact&&sidebarCollapsed);
  const visible=compact?document.body.classList.contains('mobile-sidebar-open'):!sidebarCollapsed;
  const toggle=$('#toggleSidebar');
  toggle.setAttribute('aria-expanded',String(visible));
  syncUnreadDots();requestAnimationFrame(scheduleSeen);
  const zh=t('Tasks')==='任务';
  toggle.title=visible?(zh?'收起侧栏':'Hide sidebar'):(zh?'展开侧栏':'Show sidebar');
  toggle.setAttribute('aria-label',toggle.title);
  const modal=overlayPanelsEnabled()&&document.body.matches('.side-panel-open,.summary-panel-open');
  setOverlayBackgroundInert(modal);
  for(const fn of layoutResizers)fn();
}
function setMobileSidebarOpen(open){
  if(!compactWidth.matches)return;
  document.body.classList.toggle('mobile-sidebar-open',open);
  syncSidebar();
  if(!open){
    if($('#sidebar').contains(document.activeElement)||$('#sidebarSearchPanel').contains(document.activeElement))$('#toggleSidebar').focus();
    setSidebarSearchOpen(false);setSidebarHelpOpen(false);toggleAccountMenu(false);
  }
}
function toggleSessionList(){
  if(compactWidth.matches){setMobileSidebarOpen(!document.body.classList.contains('mobile-sidebar-open'));return}
  sidebarCollapsed=!sidebarCollapsed;
  if(sidebarCollapsed){setSidebarSearchOpen(false);setSidebarHelpOpen(false);toggleAccountMenu(false)}
  writeLayout('collapsed',sidebarCollapsed);syncSidebar();
}
const layoutResizers=[];
// The desktop groups are intrinsic-width flex items. Measure them, not the
// available footer width, so changing the dock cannot feed back into the bound.
let composerMinimum=0;
function observeComposerWidth(){
  const footer=$('#composer .composer-footer');
  const groups=[...footer.querySelectorAll(':scope > .composer-left, :scope > .composer-right')];
  const measure=()=>{
    if(!dockWidth.matches)return;
    const style=getComputedStyle(footer);
    const inset=parseFloat(getComputedStyle($('.composer-dock')).getPropertyValue('--composer-gutter'));
    const spacing=parseFloat(style.paddingLeft)+parseFloat(style.paddingRight)+parseFloat(style.columnGap)+2*inset;
    const width=Math.ceil(spacing+groups.reduce((sum,el)=>sum+el.getBoundingClientRect().width,0));
    if(!Number.isFinite(width)||width===composerMinimum)return;
    composerMinimum=width;
    for(const sync of layoutResizers)sync();
  };
  const observer=new ResizeObserver(measure);
  groups.forEach(el=>observer.observe(el));
  dockWidth.addEventListener('change',measure);
  measure();
}
function setupPanelResize(panel){
  const key=panel.id+'.width', cssVar=panel.id==='sidePanel'?'--tools-width':'--summary-width';
  const grip=document.createElement('div');
  grip.className='panel-grip';grip.setAttribute('role','separator');grip.tabIndex=0;
  grip.setAttribute('aria-orientation','vertical');grip.setAttribute('aria-controls',panel.id);
  grip.title=t('Tasks')==='任务'?'拖动调整宽度，双击复位':'Drag to resize, double-click to reset';
  grip.setAttribute('aria-label',grip.title);panel.prepend(grip);
  const initial=panel.id==='sidePanel'?400:360;
  let preferred=Number(readLayout(key))||initial,drag=null;
  function bounds(){
    const free=innerWidth-(sidebarCollapsed?0:Math.min(275,innerWidth*.20));
    const max=Math.floor(overlayPanelsEnabled()?innerWidth-60:free-composerMinimum);
    return [Math.min(300,max),max];
  }
  function apply(value,save=false){
    const [min,max]=bounds(),size=Math.max(min,Math.min(max,Math.round(value)));
    if(save){preferred=size;writeLayout(key,size)}
    document.body.style.setProperty(cssVar,size+'px');
    for(const [name,val] of Object.entries({min,max,now:size}))grip.setAttribute('aria-value'+name,String(val));
    if(!panel.hidden&&panel.id==='sidePanel')requestAnimationFrame(()=>fitTerminal(terminalStates.side));
  }
  const sync=()=>{if(!drag)apply(preferred)};layoutResizers.push(sync);sync();
  grip.onpointerdown=e=>{
    if(!e.isPrimary||e.button!==0||compactWidth.matches)return;
    drag={id:e.pointerId,x:e.clientX,width:panel.getBoundingClientRect().width};
    grip.setPointerCapture(e.pointerId);document.body.classList.add('panel-resizing');e.preventDefault();
  };
  grip.onpointermove=e=>{if(drag?.id===e.pointerId)apply(drag.width+drag.x-e.clientX)};
  function end(e){
    if(drag?.id!==e.pointerId)return;
    const size=drag.width+drag.x-e.clientX;drag=null;
    if(e.type==='pointerup')apply(size,true);else sync();
    document.body.classList.remove('panel-resizing');
  }
  grip.onpointerup=grip.onpointercancel=grip.onlostpointercapture=end;
  grip.ondblclick=()=>{preferred=initial;writeLayout(key,initial);sync()};
  grip.onkeydown=e=>{
    const [min,max]=bounds(),size=Number(grip.getAttribute('aria-valuenow'));
    const next={ArrowLeft:size+16,ArrowRight:size-16,Home:min,End:max,Enter:initial}[e.key];
    if(typeof next==='number'){e.preventDefault();apply(next,true)}
  };
}
function initLayout(){
  const notice=$('#toast');
  notice.setAttribute('role','status');
  $('.composer-dock').prepend(notice);
  observeMobileViewport();
  observeComposerWidth();
  setupPanelResize($('#sidePanel'));setupPanelResize($('#summaryPanel'));
  syncSidebar();
  compactWidth.addEventListener('change',()=>{setSidebarSearchOpen(false);syncSidebar();if(state.models.length)syncModelLabel()});
  addEventListener('resize',()=>{for(const sync of layoutResizers)sync()});
  $('#toggleSidebar').onclick=toggleSessionList;
  if(!/Mac|iPhone|iPad/.test(navigator.platform))$('#newTask kbd').textContent='Ctrl K';
}
function setHeadingPath(path){
  const node=$('#threadPath');
  const full=path&&path!=='~'&&path!==state.config.home?shortPath(path):'';
  node.textContent=full.split('/').filter(Boolean).at(-1)||'';
  node.title=full;$('#threadTitle').title=$('#threadTitle').textContent;
}
$('#sidebarBackdrop').onclick=()=>setMobileSidebarOpen(false);
function setSidebarSearchOpen(open){const panel=$('#sidebarSearchPanel'),input=$('#threadSearch');panel.hidden=!open;$('#sidebarSearchButton').setAttribute('aria-expanded',String(open));if(open){if(!compactWidth.matches&&sidebarCollapsed)toggleSessionList();setMobileSidebarOpen(true);requestAnimationFrame(()=>input.focus());return}if(input.value){input.value='';searchChanged()}}
function setSidebarHelpOpen(open){$('#sidebarHelpMenu').hidden=!open;$('#sidebarHelpButton').setAttribute('aria-expanded',String(open))}

$('#newTab').onclick=()=>setSidePanelView('launcher','New tab');$('#reviewTab').onclick=()=>openReviewPanel(state.activeReview);$('#utilityTab').onclick=()=>setSidePanelView($('#utilityTab').dataset.sidePanelTab,$('#utilityTab').textContent);$('#openSidePanelTab').onclick=()=>setSidePanelView('launcher','New tab');for(const action of document.querySelectorAll('[data-side-panel-action]'))action.onclick=()=>action.dataset.sidePanelAction==='review'?openReviewPanel():openUtilityPanel(action.dataset.sidePanelAction);$('#browserAddressForm').onsubmit=event=>{event.preventDefault();navigateBrowser($('#browserUrl').value)};$('#browserBack').onclick=()=>moveBrowserHistory(-1);$('#browserForward').onclick=()=>moveBrowserHistory(1);$('#browserRefresh').onclick=()=>browserState.index>=0&&navigateBrowser(browserState.history[browserState.index],{push:false});$('#reviewMode').onclick=()=>{reviewPreferences.mode=reviewPreferences.mode==='unified'?'split':'unified';saveReviewPreferences();renderChanges()};$('#reviewWrap').onclick=()=>{reviewPreferences.wrap=!reviewPreferences.wrap;saveReviewPreferences();renderChanges()};$('#reviewExpand').onclick=()=>{reviewPreferences.expanded=!reviewPreferences.expanded;saveReviewPreferences();renderChanges()};$('#reviewPatch').onclick=applyActiveReviewPatch;$('#composer').addEventListener('submit',submitPrompt);$('#prompt').addEventListener('input',handlePromptInput);$('#prompt').addEventListener('keydown',handlePromptKeydown);$('#threadSearch').addEventListener('input',searchChanged);$('#modelButton').addEventListener('click',toggleModelMenu);$('#modeButton').onclick=togglePermissionMenu;$('#confirmFullAccess').onclick=()=>$('#fullAccessDialog').close('confirm');document.querySelector('[data-composer-control="dictation"]').onclick=()=>toast('Dictation requires the native desktop audio bridge.');$('#newTask').onclick=startNewTask;initProjectPicker();$('#projectButton').onclick=openProjectPicker;$('#composerProjectButton').onclick=openProjectPicker;$('#accountButton').onclick=e=>{e.stopPropagation();if(state.account?.type==='chatgpt')toggleAccountMenu();else openSettings()};$('#toggleSummaryPanel').onclick=()=>setSummaryPanelOpen($('#summaryPanel').hidden);$('#closeImageViewer').onclick=closeImageViewer;$('#imageViewerImage').onload=()=>{$('#imageViewerImage').hidden=false;$('#imageViewerError').hidden=true};$('#imageViewerImage').onerror=()=>{$('#imageViewerImage').hidden=true;$('#imageViewerError').hidden=false};$('#imageViewer').addEventListener('click',event=>{if(event.target===event.currentTarget)closeImageViewer()});$('#imageViewer').addEventListener('close',()=>{const image=$('#imageViewerImage');image.removeAttribute('src');if(imageViewerReturnFocus?.isConnected)imageViewerReturnFocus.focus();imageViewerReturnFocus=null});
$('#sidebarSearchButton').onclick=event=>{event.stopPropagation();setSidebarSearchOpen($('#sidebarSearchPanel').hidden)};$('#sidebarSearchClose').onclick=()=>setSidebarSearchOpen(false);$('#sidebarHelpButton').onclick=event=>{event.stopPropagation();setSidebarHelpOpen($('#sidebarHelpMenu').hidden)};$('#sidebarHelpSettings').onclick=()=>{setSidebarHelpOpen(false);openSettings()};$('#sidebarHelpShortcuts').onclick=()=>{setSidebarHelpOpen(false);openSettings('keyboard-shortcuts')};$('#accountSettings').onclick=()=>openSettings();$('#accountProfile').onclick=()=>openSettings('profile');$('#accountUsage').onclick=()=>openSettings('profile');$('#accountShortcuts').onclick=()=>openSettings('keyboard-shortcuts');for(const button of document.querySelectorAll('[data-settings-page]'))button.onclick=()=>{
  const dialog=$('#settingsDialog'),mobile=settingsCompact.matches;
  const fromList=mobile&&settingsRoutePage()==='index';
  if(mobile)dialog.dataset.mobilePage='true';
  if(fromList)history.pushState({...history.state,codexWebuiSettings:true,settingsFromList:true},'',`/settings/${button.dataset.settingsPage}`);
  setSettingsPage(button.dataset.settingsPage,{updateRoute:!fromList});
  if(mobile)dialog.querySelector('[data-settings-content]:not([hidden]) .settings-mobile-back')?.focus({preventScroll:true});
};$('#settingsAutoReviewToggle').onchange=event=>setPermissionVisibility('autoReview',event.currentTarget.checked);$('#settingsTaskNotifyToggle').onchange=event=>setTaskNotifyEnabled(event.currentTarget.checked);$('#settingsFullAccessToggle').onchange=async event=>{if(!event.currentTarget.checked){setPermissionVisibility('fullAccess',false);return}event.currentTarget.checked=false;if(await confirmFullAccess())setPermissionVisibility('fullAccess',true)};$('#accountLogout').onclick=async()=>{if(!confirm('Log out?'))return;try{await rpc('account/logout');toggleAccountMenu(false);await loadAccount(true)}catch(error){toast(error.message)}};$('#settingsDialog').addEventListener('cancel',event=>{event.preventDefault();closeSettings()});
const workDetailSelect=$('#workDetailSelect'),workDetailKey='codex-webui-work-detail';
workDetailSelect.value=localStorage.getItem(workDetailKey)||'standard';
if(!workDetailSelect.value)workDetailSelect.value='standard';
function refreshActivityDisplay(){
  for(const group of document.querySelectorAll('#conversation .activity-group'))updateActivitySummary(group);
}
workDetailSelect.onchange=()=>{
  localStorage.setItem(workDetailKey,workDetailSelect.value);
  refreshActivityDisplay();
};
$('#languageSelect').value=i18n.preference;
$('#languageSelect').onchange=event=>i18n.setPreference(event.currentTarget.value);
function refreshLocalizedRuntime(){
  for(const row of document.querySelectorAll('.command-activity.active,.activity-item:has(.activity-detail)')){
    const item=state.activityItems.get(row.closest('[data-turn-id]').dataset.turnId)?.get(row.dataset.itemId);
    if(!item)continue;
    const detail=row.querySelector('.activity-detail');
    if(detail)detail.textContent=activityDetail(summarizeActivity(item));
    else updateCommandRowSummary(row,item,summarizeActivity(item));
  }
  refreshActivityDisplay();
  syncTurnWorkingIndicator();
  $('#languageSelect').value=i18n.preference;
  if(!state.active)$('#threadTitle').textContent=t('New task');
  syncProjectControl();
  if(state.account)renderAccount(state.account);else for(const id of ['accountName','accountMenuName','settingsAccountName'])$(`#${id}`).textContent=t('Settings');
  syncPermissionControl();syncModelLabel();refreshComposerPlaceholder();renderContextUsage();renderChanges();
  syncComposerSubmitState();
  if(!$('#modelMenu').hidden)renderModelMenuMain();
  if($('#settingsDialog').open){const current=document.querySelector('[data-settings-page].active')?.dataset.settingsPage||settingsRoutePage()||'general-settings';setSettingsPage(current,{updateRoute:false});filterSettingsNavigation($('#settingsSearch').value)}
}
i18n.subscribe(refreshLocalizedRuntime);
i18n.subscribe(renderAccountUsage);
// A suspended phone can return with an OPEN but dead socket. Probe on foreground;
// never replay a turn, approval or interrupt after a network transition.
let wakeTimer=0;
function wakeMobileChat(){
  if(!compactWidth.matches||document.visibilityState==='hidden')return;
  const ws=state.ws;
  if(state.connected&&ws?.readyState===WebSocket.OPEN){
    clearTimeout(wakeTimer);
    wakeTimer=setTimeout(()=>{if(state.ws===ws)fallbackToSse(ws)},5000);
    try{ws.send(JSON.stringify({type:'ping'}))}catch{fallbackToSse(ws);return}
  }else if(ws?.readyState>=WebSocket.CLOSING){fallbackToSse(ws);return}
  else if(state.transport==='sse'&&!state.connected){state.events?.close();state.events=null;connectSse();return}
  refreshVisibleTask();
}
window.addEventListener('pageshow',wakeMobileChat);
window.addEventListener('online',wakeMobileChat);
document.addEventListener('visibilitychange',()=>{
  if(document.visibilityState==='visible'){scheduleAccountUsageRefresh();wakeMobileChat()}
  else clearTimeout(wakeTimer);
});
refreshLocalizedRuntime();
$('#toggleSidePanel').onclick=()=>setSidePanelOpen($('#sidePanel').hidden);$('#closeSidePanel').onclick=()=>setSidePanelOpen(false);$('#closeSummaryPanel').onclick=()=>setSummaryPanelOpen(false);document.addEventListener('click',event=>{
  const target=event.target instanceof Element?event.target:null;
  const image=target?.closest('[data-image-src]');
  if(image){
    event.preventDefault();
    openImageViewer(image.dataset.imageSrc,image.dataset.imageTitle||image.querySelector('img')?.alt||'Image',image.dataset.imagePath||'');
    return;
  }
  const citation=target?.closest('a[data-file-reference]');
  const preview=target?.closest('a[data-file-preview]');
  if(preview){
    event.preventDefault();
    void openFilePreview(preview);
  }
  if(citation){
    event.preventDefault();
    dispatchEvent(new CustomEvent('codex-webui:file-reference',{detail:{
      path:citation.dataset.fileReference,
      lineStart:Number(citation.dataset.fileLineStart)||null,
      lineEnd:Number(citation.dataset.fileLineEnd)||null,
    }}));
  }
});
document.addEventListener('click',e=>{const path=e.composedPath();if(!path.includes($('#modelPicker')))closeModelMenu();if(!path.includes($('#permissionPicker')))closePermissionMenu();if(!path.includes($('#accountMenu'))&&!path.includes($('#accountButton')))toggleAccountMenu(false);if(!path.includes($('#sidebarSearchPanel'))&&!path.includes($('#sidebarSearchButton')))setSidebarSearchOpen(false);if(!path.includes($('#sidebarHelpMenu'))&&!path.includes($('#sidebarHelpButton')))setSidebarHelpOpen(false)});document.addEventListener('visibilitychange',()=>{if(document.visibilityState!=='visible')return;scheduleThreadListRefresh(0);scheduleActiveThreadSync(0)});addEventListener('keydown',e=>{if($('#filePreview').open||e.target instanceof Element&&e.target.closest('.terminal-host'))return;if(e.key==='Escape'){if(e.isComposing||e.keyCode===229||e.repeat||e.metaKey||e.ctrlKey||e.altKey||e.shiftKey)return;if($('#imageViewer').open){e.preventDefault();closeImageViewer();return}if($('#fullAccessDialog').open)return;if(e.defaultPrevented)return;if(!$('#sidebarSearchPanel').hidden){e.preventDefault();setSidebarSearchOpen(false);return}if(!$('#sidebarHelpMenu').hidden){e.preventDefault();setSidebarHelpOpen(false);return}if($('#settingsDialog').open){e.preventDefault();closeSettings();return}if(document.body.classList.contains('mobile-sidebar-open')){e.preventDefault();setMobileSidebarOpen(false);return}if(!$('#modelMenu').hidden||!$('#permissionMenu').hidden||!$('#accountMenu').hidden){
  e.preventDefault();closeModelMenu();closePermissionMenu();toggleAccountMenu(false);return;
}
if(!$('#composerAutocomplete').hidden){e.preventDefault();closeComposerAutocomplete();return}
if(document.fullscreenElement||$('#videoPanel video')?.webkitDisplayingFullscreen)return;
if(document.body.classList.contains('side-panel-open')){e.preventDefault();if(agentReader&&agentPaneVisible())closeAgentReader(true);else setSidePanelOpen(false);return}
if(document.body.classList.contains('summary-panel-open')){e.preventDefault();setSummaryPanelOpen(false);return}
if(document.querySelector('dialog[open]')||document.fullscreenElement)return;
if(activeTurnId()&&state.active?.id){e.preventDefault();void stopVisibleTurn()}
}if((e.metaKey||e.ctrlKey)&&e.key==='k'){e.preventDefault();startNewTask()}if((e.metaKey||e.ctrlKey)&&e.key==='j'){e.preventDefault();$('#toggleSidePanel').click()}});addEventListener('resize',()=>{syncOverlayPanelMode();for(const terminalState of Object.values(terminalStates))requestAnimationFrame(()=>fitTerminal(terminalState))});
globalThis.__codexWebuiDebug={notify:onNotification,request:onServerRequest,state,browserState,navigateBrowser,renderChanges,renderAccount,renderHeader,refreshComposerPlaceholder,setProjectless,openImageViewer,openThread,loadInitial,startNewTask,openSettings,closeSettings,settingsRoutePage,selectedPermission,permissionThreadPolicy,permissionTurnPolicy,setPermissionMode,setPermissionProfiles,setPermissionVisibility,renderPermissionMenu,filterAppModels,renderModels,syncTurnSnapshot,recordTurnReview,scrollOpenedThreadToBottom};
function boot(){
  initLayout();
  syncOverlayPanelMode();
  setStatus('connecting','Connecting to Codex');
  const savedProject=localStorage.getItem('codex-webui-project')?.replace(/^.*\/test-project$/,'');
  syncPermissionControl();
  const config=JSON.parse(decodeURIComponent(document.querySelector('meta[name="webui-config"]').content));
  const bridge=globalThis.__webuiBridge;
  delete globalThis.__webuiBridge;
  state.config=config;
  if(config.projectless||savedProject==='~')setProjectless();
  else setWorkspace(savedProject||config.defaultCwd||'.');
  refreshComposerPlaceholder();
  const initialSettingsPage=settingsRoutePage();
  if(initialSettingsPage)showSettings(initialSettingsPage,{updateRoute:false});
  connect(bridge);
}
boot();
