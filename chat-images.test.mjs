import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync, symlinkSync } from 'node:fs';
import { realpathSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import * as images from './chat-images.mjs';
test('only referenced chat pictures in workspace and linked worktree', () => {
  const home = realpathSync(mkdtempSync(join(tmpdir(), 'art-')));
  try {
    const cwd = join(home, 'Projects/demo'),
      wt = join(home, '.codex/worktrees/temp/demo'),
      other = join(home, '.codex/worktrees/no/other');
    for (const p of [cwd, wt, other]) mkdirSync(p, { recursive: true });
    const src = join(wt, 'preview.jpg'),
      png = join(cwd, 'local.png');
    const jpg = Buffer.from('ffd8ffe00004ffffd9', 'hex');
    for (const p of [src, join(wt, 'private.jpg'), join(other, 'no.jpg'), join(home, 'no.jpg')])
      writeFileSync(p, jpg);
    writeFileSync(png, Buffer.from('89504e470d0a1a0a', 'hex'));
    writeFileSync(join(cwd, 'fake.jpg'), 'not an image');
    symlinkSync(src, join(cwd, 'alias.jpg'));
    const index = images.chatImages(home, () => [wt]);
    const id = 'a';
    const get = (path, base = cwd) => index.read(new URLSearchParams({ path, cwd: base, threadId: id }));
    assert.throws(() => get(src));
    index.rpc(
      'thread/turns/list',
      { threadId: id },
      { data: [{ items: [{ type: 'agentMessage', text: `![sample](${src})` }] }] },
    );
    index.rpc('thread/read', { threadId: id }, { thread: { id, cwd } });
    assert.throws(() => index.read(new URLSearchParams({ path: src, cwd, threadId: 'different' })));
    assert.throws(() => index.read(new URLSearchParams({ path: src, cwd })));
    assert.deepEqual(get(src).bytes, jpg);
    assert.throws(() => get(src, other));
    assert.throws(() => get(join(wt, 'private.jpg')));
    for (const path of ['local.png', 'alias.jpg', 'fake.jpg', join(other, 'no.jpg'), join(home, 'no.jpg')])
      index.note({ method: 'item/completed', params: { threadId: id, item: { type: 'imageView', path } } });
    assert.equal(get('local.png').contentType, 'image/png');
    for (const path of ['alias.jpg', 'fake.jpg', join(other, 'no.jpg'), join(home, 'no.jpg')])
      assert.throws(() => get(path));
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});
