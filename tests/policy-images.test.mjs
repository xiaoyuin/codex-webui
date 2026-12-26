import { afterAll, beforeAll, expect, test } from 'bun:test';
import {
  chmodSync, linkSync, mkdirSync, mkdtempSync, realpathSync, renameSync, rmSync,
  symlinkSync, truncateSync, writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { pathToFileURL } from 'node:url';

// Run the real policy in a disposable dist/ tree, never in the running app's upload directory.
const app = realpathSync(mkdtempSync(join(tmpdir(), 'policy-images-')));
const uploads = join(app, 'tmp');
const cwd = join(app, 'project');
let policy;
beforeAll(async () => {
  for (const dir of [uploads, cwd, join(app, 'public')]) mkdirSync(dir, { mode: 0o700 });
  const result = await Bun.build({
    entrypoints: [join(import.meta.dir, '../policy.mjs')],
    target: 'bun',
    outdir: join(app, 'dist'),
  });
  if (!result.success) throw new AggregateError(result.logs);
  ({ policy } = await import(pathToFileURL(result.outputs[0].path).href));
});
afterAll(() => rmSync(app, { recursive: true, force: true }));

const png = Buffer.from('89504e470d0a1a0a', 'hex');
const image = (path) => ({ type: 'localImage', path });
const text = (text) => ({ type: 'text', text });
function upload(name = '截图 1.png', bytes = png, root = uploads) {
  const path = join(mkdtempSync(join(root, 'attachment-')), name);
  writeFileSync(path, bytes, { flag: 'wx', mode: 0o600 });
  return image(path);
}
function turn(method, input) {
  return policy(method, { threadId: 't', expectedTurnId: 'active', input }, cwd);
}

for (const method of ['turn/start', 'turn/steer']) {
  test(`${method} preserves ordered mixed or image-only input`, () => {
    const first = upload();
    const mixed = [first, text('  原文\r\n  '), upload('second.png')];
    expect(turn(method, mixed).input).toEqual(mixed);
    expect(turn(method, [first]).input).toEqual([first]);
  });
}

test('image signatures, not filename extensions, select PNG, JPEG, GIF or WebP', () => {
  const valid = [
    upload('a.jpeg', Buffer.from('ffd8ffe0', 'hex')),
    upload('b.gif', 'GIF87a'),
    upload('c.gif', 'GIF89a'),
    upload('d.webp', 'RIFF\x04\0\0\0WEBP'),
    upload('no-extension'),
  ];
  expect(turn('turn/start', valid).input).toEqual(valid);
  for (const bytes of ['', 'not an image', 'GIF8', 'GIF88a', 'RIFF1234WAVE', 'RIFF1234WEB', '<svg/>', 'BM']) {
    expect(() => turn('turn/start', [upload('fake.png', bytes)])).toThrow();
  }
});

test('up to eight images in addition to a single text part', () => {
  const images = Array.from({ length: 8 }, () => upload());
  const input = [text('caption'), ...images];
  expect(turn('turn/start', input).input).toEqual(input);
  expect(() => turn('turn/start', [...images, upload()])).toThrow();
  expect(() => turn('turn/steer', [...input, upload()])).toThrow();
});

test('25 MiB is an inclusive limit across all image occurrences', () => {
  const big = upload();
  const small = upload();
  const max = 25 * 1024 * 1024;
  truncateSync(big.path, max - png.length);
  expect(turn('turn/steer', [big, small]).input).toEqual([big, small]);
  expect(() => turn('turn/steer', [big, big])).toThrow();
  truncateSync(big.path, max - png.length + 1);
  expect(() => turn('turn/start', [big, text('ok'), small])).toThrow();
  truncateSync(big.path, max + 1);
  expect(() => turn('turn/start', [big])).toThrow();
});

test('only canonical upload paths from this app are accepted', () => {
  const { path } = upload('sample.png');
  const other = join(cwd, 'tmp');
  mkdirSync(other, { mode: 0o700 });
  const wrongDir = join(uploads, 'attachment-too-long');
  mkdirSync(wrongDir, { mode: 0o700 });
  const wrong = join(wrongDir, 'sample.png');
  writeFileSync(wrong, png, { mode: 0o600 });
  const nested = upload('nested.png', png, dirname(path));
  for (const candidate of [
    null, 123, pathToFileURL(path), pathToFileURL(path).href, 'https://example.invalid/image.png',
    'data:image/png;base64,AA==', path.slice(app.length + 1), path.replace('/tmp/', '/tmp/../tmp/'),
    path.replace('/tmp/', '/tmp//'), path.replace('sample.png', './sample.png'), `${path}\0`,
    join(dirname(path), 'missing.png'), upload('other.png', png, other).path, wrong, nested.path,
    upload('back\\slash.png').path, upload('control\n.png').path,
  ]) {
    expect(() => turn('turn/start', [image(candidate)])).toThrow('Expected an uploaded image');
  }
});

test('rejects file, directory and root symlinks, hard links and non-files', () => {
  const { path } = upload('sample.png');
  const directory = dirname(path);
  const alias = join(directory, 'link.png');
  const folderAlias = join(uploads, 'attachment-dir123');
  const folder = join(directory, 'folder.png');
  mkdirSync(folder);
  symlinkSync(path, alias);
  symlinkSync(directory, folderAlias);
  for (const candidate of [alias, join(folderAlias, 'sample.png'), folder]) {
    expect(() => turn('turn/steer', [image(candidate)])).toThrow('Expected an uploaded image');
  }
  linkSync(path, join(cwd, 'copy.png'));
  expect(() => turn('turn/steer', [image(path)])).toThrow('Expected an uploaded image');
  const another = upload();
  const relocated = join(app, 'relocated');
  renameSync(uploads, relocated);
  try {
    symlinkSync(relocated, uploads);
    expect(() => turn('turn/steer', [another])).toThrow('Expected an uploaded image');
  } finally {
    rmSync(uploads, { force: true });
    renameSync(relocated, uploads);
  }
});

test('requires the private permissions of the upload handler', () => {
  const file = upload();
  chmodSync(file.path, 0o644);
  expect(() => turn('turn/start', [file])).toThrow('Expected an uploaded image');
  const shared = upload();
  chmodSync(dirname(shared.path), 0o755);
  expect(() => turn('turn/start', [shared])).toThrow('Expected an uploaded image');
  try {
    chmodSync(uploads, 0o777);
    const another = upload();
    expect(() => turn('turn/start', [another])).toThrow('Expected an uploaded image');
  } finally {
    chmodSync(uploads, 0o700);
  }
});

for (const method of ['turn/start', 'turn/steer']) {
  test(`${method} keeps the text-only contract and rejects malformed parts`, () => {
    const photo = upload();
    const caption = text('x'.repeat(24000));
    for (const item of [text(''), text('  \r\n\t'), caption]) {
      expect(turn(method, [{ ...item, extra: true }]).input).toEqual([item]);
    }
    expect(turn(method, [caption, photo]).input).toEqual([caption, photo]);
    const tooLong = text('x'.repeat(24001));
    for (const input of [
      null, {}, [], [null], [text(1)], [tooLong], [photo, tooLong], [text(''), photo, text('')],
      [{ type: 'image', url: 'https://example.invalid' }], [photo, { type: 'file', path: photo.path }],
      [photo, { type: 'unknown' }], [{ type: 'localImage', url: photo.path }],
      [{ ...photo, url: 'https://example.invalid' }],
    ]) {
      expect(() => turn(method, input)).toThrow();
    }
  });
}
