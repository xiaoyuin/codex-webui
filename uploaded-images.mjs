import { closeSync, constants, existsSync, fstatSync, lstatSync, openSync, readSync, realpathSync } from 'node:fs';
import { join, resolve, sep } from 'node:path';

// Mirror server.ts in both the source tree and the dist/server.js bundle.
const here = import.meta.dirname;
const appRoot = existsSync(join(here, 'public')) ? here : resolve(here, '..');
const uploads = join(appRoot, 'tmp');

function hasImageSignature(fd) {
  const header = Buffer.alloc(12);
  const length = readSync(fd, header, 0, header.length, 0);
  const bytes = header.toString('hex', 0, length);
  return (
    bytes.startsWith('89504e470d0a1a0a') || // PNG
    bytes.startsWith('ffd8ff') || // JPEG
    bytes.startsWith('474946383761') || bytes.startsWith('474946383961') || // GIF87a, GIF89a
    /^52494646.{8}57454250$/.test(bytes) // RIFF....WEBP
  );
}

function privateDirectory(path) {
  const st = lstatSync(path);
  return st.isDirectory() && st.uid === process.getuid() && (st.mode & 0o7777) === 0o700;
}

export function uploadedImageSize(path) {
  const invalid = Error('Expected an uploaded image');
  if (typeof path !== 'string' || !path.startsWith(uploads + sep)) throw invalid;
  const parts = path.slice(uploads.length + 1).split(sep, 3);
  const [directory, name] = parts;
  if (
    parts.length !== 2 || !/^attachment-[a-zA-Z0-9]{6}$/.test(directory) ||
    !name || name === '.' || name === '..' || /[\\\u0000-\u001f\u007f]/.test(name) || Buffer.byteLength(name) > 255
  ) throw invalid;
  try {
    if (!privateDirectory(uploads) || !privateDirectory(join(uploads, directory))) throw invalid;
    const file = lstatSync(path);
    if (!file.isFile() || realpathSync(path) !== path) throw invalid;
    const fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    try {
      const st = fstatSync(fd);
      if (st.ino !== file.ino || st.dev !== file.dev || st.nlink !== 1) throw invalid;
      if (st.uid !== process.getuid() || (st.mode & 0o7777) !== 0o600) throw invalid;
      if (!hasImageSignature(fd) || realpathSync(path) !== path) throw invalid;
      return st.size;
    } finally {
      closeSync(fd);
    }
  } catch {
    throw invalid;
  }
}