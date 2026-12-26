import {expect, test} from 'bun:test';
import {attachmentLimit, displayAttachmentPreview, displayAttachmentText, turnInput} from '../public/attachments.js';
import {renderItemImages, renderAssistantMarkdown} from '../public/rendering.js';
import {summarizeActivity} from '../public/codex-surfaces.js';

const photo = '/project/tmp/attachment-aA123b/图.png';
const path = '/project/tmp/attachment-abcd12/a "file".txt';
const marker = `Attached file: ${JSON.stringify(path)}`;

test('RPC input uses only nonempty text, quoted file references and ordered local images', () => {
  const image={image:true,path:photo}, file={image:false,path};
  expect(turnInput('',[image])).toEqual([{type:'localImage',path:photo}]);
  expect(turnInput('hi',[image,file,{image:true,path:'/next.jpg'}])).toEqual([
    {type:'text',text:`hi\n${marker}`},{type:'localImage',path:photo},{type:'localImage',path:'/next.jpg'},
  ]);
  expect(turnInput('',[file])).toEqual([{type:'text',text:marker}]);
  expect(turnInput('hello',[])).toEqual([{type:'text',text:'hello'}]);
});

test('only complete, JSON-quoted WebUI marker lines are reduced to basenames', () => {
  const literal=['user text: '+marker,marker+' literal',`Attached file: ${path}`,path,
    'Attached file: "/work/attachment-abcd12/a.txt"', 'Attached file: "/tmp/other/a.txt"',
    'Attached file: "/tmp/attachment-x/other/a.txt"', 'Attached file: "/tmp/attachment-a/a.txt" not system',
    'Attached file: "unclosed', '  '+marker, 'Attached file:  "/tmp/attachment-a/a.txt"'].join('\n');
  expect(displayAttachmentText(literal)).toBe(literal);
  const shown=displayAttachmentText(`question\n${marker}\nAttached file: "${photo}"`);
  expect(shown).toContain('question');
  expect(shown).toContain('a "file".txt');
  expect(shown).toContain('图.png');
  expect(shown).not.toContain('/tmp/');
});

test('only previews recover a clipped final upload, including a partial escape', () => {
  const clipped=marker.slice(0,marker.indexOf('"file'));
  expect(displayAttachmentPreview(`Question\n${clipped}`)).toBe('Question\n📎 a …');
  const prefix='Attached file: "/fixture/tmp/attachment-abc123/';
  const splitEmoji=(prefix+'x'.repeat(179-prefix.length)+'📄.pdf"').slice(0,180);
  expect(displayAttachmentPreview(splitEmoji)).toMatch(/^📎 x+…$/);
  expect(displayAttachmentText(clipped)).toBe(clipped);
  for (const text of ['Example: '+clipped,clipped+'\nmore',marker+' literal',
    clipped.replace('/tmp/','/src/'),clipped.replace('"/','/')]) {
    expect(displayAttachmentPreview(text)).toBe(text);
  }
});

test('attachment caps are inclusive across the whole draft', () => {
  const size=25*1024*1024;
  expect(attachmentLimit([{size}])).toBe('');
  expect(attachmentLimit([{size},{size:1}])).toContain('25 MiB');
  expect(attachmentLimit([{size:size+1}])).toContain('25 MiB');
  expect(attachmentLimit(Array(8).fill({size:1}))).toBe('');
  expect(attachmentLimit(Array(9).fill({size:1}))).toContain('8');
});

test('image views, citations and echoed system references do not display upload paths', () => {
  const gallery=renderItemImages({type:'userMessage',content:[{type:'localImage',path:photo,alt:photo}]});
  expect(gallery).toContain('图.png');
  expect(gallery).not.toContain(photo);
  expect(summarizeActivity({type:'imageView',imagePaths:[photo]}).detail).toBe('图.png');
  const citation=renderAssistantMarkdown(`[photo](${photo})`);
  expect(citation).not.toContain(`title="View ${photo}`);
  expect(renderAssistantMarkdown(marker)).not.toContain('/tmp/attachment-');
  expect(renderAssistantMarkdown('Text: '+marker)).toContain('/tmp/attachment-');
});
