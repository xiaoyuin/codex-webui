import { test, expect } from 'bun:test';
import { mkdtempSync, writeFileSync, truncateSync, rmSync, openSync, fstatSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createServer } from 'node:http';
import { videoRange, videoType, sendLocalFile } from '../video-stream.mjs';
import { resolveLocalFile, LOCAL_FILE_MAX_BYTES } from '../file-service.js';

test('native single-range forms, inclusive last byte and unsatisfiable ranges',()=>{
  expect(videoRange('bytes=0-1',99)).toEqual({status:206,start:0,end:1});
  expect(videoRange('bytes=90-101',99)).toEqual({status:206,start:90,end:98});
  expect(videoRange('bytes=90-',99)).toEqual(videoRange('bytes=-9',99));
  expect(videoRange('bytes=-200',99)).toEqual({status:206,start:0,end:98});
  for (const bad of ['items=0-1','bytes=-0','bytes=','bytes=1-0','bytes=99-','bytes=0-2,4-6']) expect(videoRange(bad,99)).toBeNull();
  expect(videoRange('bytes=0-',0)).toBeNull();
  expect(['A.MP4','b.mov','C.WebM','D.m4v','z.mp4.txt'].map(videoType)).toEqual(['video/mp4','video/quicktime','video/webm','video/mp4',undefined]);
});
test('only video lifts the size cap; HEAD and 416 release held descriptors',()=>{
  const root=mkdtempSync(join(tmpdir(),'media-range-'));
  try {
    const options={cwd:root,allowedRoots:[root],unlimitedVideo:true};
    for (const f of ['clip.mp4','doc.zip']){writeFileSync(join(root,f),'');truncateSync(join(root,f),LOCAL_FILE_MAX_BYTES+10)}
    expect(()=>resolveLocalFile('doc.zip',options)).toThrow();
    const file=resolveLocalFile('clip.mp4',options);
    for(const method of ['HEAD','GET']){
      const fd=openSync(file.path,'r');let status;
      sendLocalFile({method,headers:{range:`bytes=${file.size}-`}},{writeHead(s){status=s},end(){}},{...file,fd},true,'clip.mp4');
      expect(status).toBe(method==='HEAD'?200:416);expect(()=>fstatSync(fd)).toThrow();
    }
  } finally {rmSync(root,{recursive:true,force:true})}
});
test('stream and download return different dispositions and the correct bytes',async()=>{
 const root=mkdtempSync(join(tmpdir(),'video-http-')); const path=join(root,'录屏.mp4');writeFileSync(path,'0123456789');
 const file={path,size:10,filename:'录屏.mp4'};
 const server=createServer((req,res)=>sendLocalFile(req,res,{...file,fd:openSync(path,'r')},req.url==='/stream',encodeURIComponent(file.filename)));
 try{
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  const url=`http://127.0.0.1:${server.address().port}`;
  const r=await fetch(url+'/stream',{headers:{range:'bytes=5-7'}});
  expect(r.status).toBe(206);expect(r.headers.get('content-range')).toBe('bytes 5-7/10');expect(r.headers.get('content-type')).toBe('video/mp4');expect(await r.text()).toBe('567');
  const download=await fetch(url+'/file');expect(download.headers.get('content-disposition')).toContain('attachment;');expect(await download.text()).toBe('0123456789');
 }finally{server.close();rmSync(root,{recursive:true,force:true})}
});
