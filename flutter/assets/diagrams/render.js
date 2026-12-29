// Runs in an isolated, network-disabled offscreen document. Only a raster
// image crosses back into Flutter; never insert a chat message as HTML.
window.drawDiagram = async (source, dark) => {
  const stage = document.getElementById('stage');
  const ink = dark ? '#e6e8ee' : '#283343';
  const fill = dark ? '#202831' : '#f4f7fa';
  let svg;
  if (window.mermaid) {
    mermaid.initialize({startOnLoad:false,securityLevel:'strict',suppressErrorRendering:true,
      htmlLabels:false,flowchart:{htmlLabels:false,useMaxWidth:false},maxTextSize:24000,maxEdges:300,
      theme:'base',themeVariables:{darkMode:dark,background:fill,primaryColor:fill,primaryBorderColor:ink,
        lineColor:ink,primaryTextColor:ink,textColor:ink,secondaryColor:dark?'#293445':'#e9f1ff',
        tertiaryColor:fill,edgeLabelBackground:fill,fontFamily:'system-ui, sans-serif',fontSize:'16px'}});
    const result=await mermaid.render('preview',source,stage);
    const doc=new DOMParser().parseFromString(result.svg,'image/svg+xml');
    svg=doc.documentElement;
  } else {
    if(!source.includes('=>')||!source.includes('->')) throw Error('Invalid flow');
    window.flowchart.parse(source).drawSVG('stage',{'line-width':1.6,'font-size':16,
      'font-color':ink,'line-color':ink,'element-color':ink,'fill':fill,'font-family':'sans-serif'});
    svg=stage.querySelector('svg');
  }
  if(!svg || svg.localName!=='svg' || svg.querySelector('script, foreignObject, iframe, image, object, embed, audio, video'))throw Error('Unsupported diagram');
  for(const el of svg.querySelectorAll('*'))for(const attr of Array.from(el.attributes)){
    if(/^on/i.test(attr.name) || (attr.localName==='href'&&!attr.value.startsWith('#')))el.removeAttributeNode(attr);
  }
  const vb=svg.viewBox.baseVal;
  const w=vb.width||parseFloat(svg.getAttribute('width')), h=vb.height||parseFloat(svg.getAttribute('height'));
  if(!(w>0&&h>0&&w<50000&&h<50000))throw Error('Invalid size');
  if(!vb.width)svg.setAttribute('viewBox',`0 0 ${w} ${h}`);
  const scale=Math.min(3,2560/w,2560/h,Math.sqrt(3600000/(w*h)));
  const canvas=document.createElement('canvas');canvas.width=Math.ceil(w*scale);canvas.height=Math.ceil(h*scale);
  svg.removeAttribute('style');svg.setAttribute('width',canvas.width);svg.setAttribute('height',canvas.height);
  const img=new Image();const loaded=new Promise((resolve,reject)=>{img.onload=resolve;img.onerror=()=>reject(Error('Invalid SVG'));});
  img.src='data:image/svg+xml;charset=utf-8,'+encodeURIComponent(new XMLSerializer().serializeToString(svg));
  await loaded;
  canvas.getContext('2d').drawImage(img,0,0);stage.replaceChildren();
  return canvas.toDataURL('image/png').split(',')[1];
};
