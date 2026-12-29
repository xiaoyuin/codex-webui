import {closeSync, createReadStream} from 'node:fs';
import {extname} from 'node:path';

const types = new Map([['.mp4','video/mp4'],['.m4v','video/mp4'],['.webm','video/webm'],['.mov','video/quicktime']]);
export const videoType = file => types.get(extname(file).toLowerCase());

// Native players issue single, inclusive byte ranges, including Safari's 0-1 probe.
export function videoRange(header, size) {
  if (header == null) return {status:200, start:0, end:size-1};
  const match = /^bytes=(\d*)-(\d*)$/i.exec(header.trim());
  if (!match || !size || (!match[1] && !match[2])) return null;
  const start = match[1] ? Number(match[1]) : Math.max(0, size-Number(match[2]));
  const end = match[1] && match[2] ? Math.min(Number(match[2]),size-1) : size-1;
  return start <= end ? {status:206, start, end} : null;
}

// Own the verified worktree descriptor even on HEAD, rejected requests and disconnects.
export function sendLocalFile(req, res, file, inline, encodedName) {
  let fd = file.fd;
  try {
    const type = videoType(file.filename);
    if (inline && !type) throw Error('Not a video');
    if (res.destroyed) return;
    const range = videoRange(type && req.method==='GET' && !req.headers['if-range'] ? req.headers.range : undefined, file.size);
    const headers = {
      'cache-control':'no-store', 'x-content-type-options':'nosniff',
      'cross-origin-resource-policy':'same-origin',
      ...(type ? {'accept-ranges':'bytes'} : {}),
    };
    if (!range) {
      res.writeHead(416,{...headers,'content-range':`bytes */${file.size}`,'content-length':'0'});
      return res.end();
    }
    const {status,start,end} = range;
    const length = end-start+1;
    const response = {
      ...headers,
      'content-type':inline ? type : 'application/octet-stream',
      'content-disposition':inline ? 'inline' : `attachment; filename="download"; filename*=UTF-8''${encodedName}`,
      'content-length':String(length),
      ...(status===206 ? {'content-range':`bytes ${start}-${end}/${file.size}`} : {}),
    };
    if (!length || req.method==='HEAD') {
      res.writeHead(status,response);
      return res.end();
    }
    const stream=createReadStream(file.path,{fd,autoClose:true,start,end});
    fd=undefined;
    stream.on('error',()=>res.destroy());
    res.once('close',()=>stream.destroy());
    res.writeHead(status,response);
    stream.pipe(res);
  } finally {
    if (fd !== undefined) closeSync(fd);
  }
}
