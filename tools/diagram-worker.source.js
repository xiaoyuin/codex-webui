// Rebuild in a disposable directory with this file, beautiful-mermaid@1.1.3,
// elkjs@0.11.1 and entities@7.0.1. Run `esbuild --bundle --platform=browser
// --format=iife --minify --outfile=worker.js < diagram-worker.source.js` (0.25.12), gzip -n -9
// and base64-encode into public/diagram-worker.gz.b64. No remote styles.
import {renderMermaidSVG} from 'beautiful-mermaid';
// ELK checks for the presence of document to choose its synchronous layout
// engine. A frozen marker selects that path without installing an actual DOM.
Object.defineProperty(globalThis,'document',{value:Object.freeze({})});
self.onmessage = ({data:{source,dark}}) => {
 try {
  const svg=renderMermaidSVG(source,{transparent:true, font:'system-ui',bg:dark?'#202831':'#f4f7fa',fg:dark?'#e6e8ee':'#283343'});
  self.postMessage(svg.replace(/@import[^\n]*/gi,''));
 } catch { self.postMessage(null) }
};
