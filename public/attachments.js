const MAX_BYTES = 25 * 1024 * 1024;
const MAX_COUNT = 8;
const formats = new Map([['jpg','jpeg'],['jpeg','jpeg'],['png','png'],['gif','gif'],['webp','webp']]);

export function attachmentLimit(files) {
  if (files.length > MAX_COUNT) return 'You can attach up to 8 files.';
  if (files.some(file => file.size > MAX_BYTES) || files.reduce((total,file) => total + file.size,0) > MAX_BYTES)
    return 'Attachments must total 25 MiB or less.';
  return '';
}

// A picker filter and the MIME type are both hints, not proof of a usable image.
export async function prepareAttachment(file, photoOnly) {
  const ext = file.name.split('.').at(-1).toLowerCase();
  const type = file.type.toLowerCase();
  const named = file.name.includes('.') && formats.get(ext);
  const declared = type.startsWith('image/') && formats.get(type.slice(6));
  const image = photoOnly || type.startsWith('image/') || named || /\.(avif|heic|heif|svgz?|bmp|tiff?|ico|jxl|jfif)$/i.test(file.name);
  if (!image) return {file, image:false};
  if ((type && type !== 'application/octet-stream' && !declared) || (!named && file.name.includes('.'))) throw Error('Unsupported image');
  const bytes = new Uint8Array(await file.slice(0,12).arrayBuffer());
  const magic = String.fromCharCode(...bytes);
  const detected = magic.startsWith('\x89PNG\r\n\x1a\n') ? 'png' : magic.startsWith('\xff\xd8\xff') ? 'jpeg'
    : /^GIF8[79]a/.test(magic) ? 'gif' : magic.startsWith('RIFF') && magic.slice(8)==='WEBP' ? 'webp' : null;
  if (!detected || (declared && declared !== detected) || (named && named !== detected)) throw Error('Invalid image');
  const name = named ? file.name : `${file.name || 'photo'}.${detected}`;
  const normalized = new File([file],name,{type:`image/${detected}`});
  const url = URL.createObjectURL(normalized);
  try {
    const preview = new Image();
    preview.src = url;
    await preview.decode();
    return {file:normalized, image:true, url};
  } catch (error) {
    URL.revokeObjectURL(url);
    throw error;
  }
}

export function describeFile(file) {
  const type = file.name.match(/\.([a-z\d]{1,8})$/i)?.[1].toUpperCase();
  const size = file.size < 1024 ? `${file.size} B` : file.size < 1024 * 1024
    ? `${Math.ceil(file.size / 1024)} KB` : `${(file.size / (1024 * 1024)).toFixed(1)} MB`;
  return type ? `${type} · ${size}` : size;
}

export async function uploadAttachment(file, signal) {
  const response = await fetch(`/api/files/upload?name=${encodeURIComponent(file.name)}`, {
    method: 'POST', headers: {'Content-Type': 'application/octet-stream'}, body: file, signal,
  });
  const result = await response.json();
  if (!response.ok || typeof result?.path !== 'string' || !result.path.trim()) throw Error('Upload failed');
  return result.path;
}

export function turnInput(text, attachments) {
  const lines = text ? [text] : [];
  const images = [];
  for (const {image,path} of attachments) {
    if (image) images.push({type:'localImage',path});
    else lines.push(`Attached file: ${JSON.stringify(path)}`);
  }
  return lines.length ? [{type:'text',text:lines.join('\n')},...images] : images;
}

export function uploadName(path) {
  if (typeof path !== 'string') return '';
  const match = path.match(/^(?:[A-Za-z]:)?(?:[\\/][^\\/\x00-\x1f]+)*[\\/]tmp[\\/]attachment-[\w-]+[\\/]([^\\/\x00-\x1f]+)$/);
  return match && !['.','..'].includes(match[1]) ? match[1] : '';
}

// Do not rewrite prose, arbitrary paths or unquoted, non-system references.
export function displayAttachmentText(text, format = name => `📎 ${name}`) {
  if (!text.includes('Attached file: ')) return text;
  return text.split('\n').map(line => {
    if (!line.startsWith('Attached file: "')) return line;
    try {
      const path = JSON.parse(line.slice('Attached file: '.length));
      if (line !== `Attached file: ${JSON.stringify(path)}`) return line;
      const name = uploadName(path);
      if (name) return format(name);
    } catch { /* Not a system marker. */ }
    return line;
  }).join('\n');
}

// Older thread lists can end mid-escape or mid-surrogate in the final filename.
// Repair only that line and require the same canonical upload marker as above.
export function displayAttachmentPreview(text) {
  const start = text.lastIndexOf('\n') + 1;
  const last = text.slice(start);
  if (last.startsWith('Attached file: "')) {
    const repaired = last.replace(/[\\\uD800-\uDBFF]$/, '') + '…"';
    const shown = displayAttachmentText(repaired);
    if (shown !== repaired) return displayAttachmentText(text.slice(0, start)) + shown;
  }
  return displayAttachmentText(text);
}
