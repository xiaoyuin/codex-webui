// Chat text can identify a file, but only the project download API may open it.
export function videoReference(value){
 if(typeof value!=='string'||!value||value.length>8192||/[\\\x00-\x1f]/.test(value))return null;
 if(/^https:\/\//i.test(value)){
  try{
   const url=new URL(value);
   if(!url.hostname||url.username||url.password||!videoExtension(url.pathname))return null;
   return {host:url.host,source:url.href,name:url.pathname.split('/').pop()};
  }catch{return null}
 }
 const raw=value.replace(/^(?:file:\/\/|sandbox:)/i,'');
 let path;try{path=decodeURIComponent(raw)}catch{return null}
 if(!videoExtension(path)||/^(?:[\w+.-]+:|\/\/)|[?#\\\x00-\x1f]/.test(path)||path.split('/').includes('..'))return null;
 return {source:raw,name:path.split('/').pop()};
}
export const videoExtension=path=>/\.(mp4|mov|m4v|webm)$/i.test(path);
const esc=value=>String(value).replaceAll('&','&amp;').replaceAll('"','&quot;').replaceAll('<','&lt;').replaceAll('>','&gt;');
export function videoPreview(value,label,cwd){
 const info=videoReference(value);if(!info)return esc(label);
 const title=label&&label!==value?label:info.name;
 const url=info.host?info.source:`/api/files/download?${new URLSearchParams({cwd,path:info.source})}`;
 return `<button type="button" class="chat-video" data-play-url="${esc(url)}"><span aria-hidden="true">▶</span><span>${esc(title)}${info.host?`<small>${esc(info.host)}</small>`:''}</span></button>`;
}
