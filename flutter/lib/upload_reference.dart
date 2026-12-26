import 'dart:convert';

/// Only recognize the exact marker written by WebUI, not arbitrary user paths.
final _upload = RegExp(
  r'^(?:[a-zA-Z]:)?/(?:[^/]+/)*tmp/attachment-[\w-]+/([^/\r\n]+)$',
);
final _picture = RegExp(
  r'\.(?:avif|bmp|gif|jpe?g|png|webp)$',
  caseSensitive: false,
);
({String name, String path, bool image})? uploadReference(String line) {
  const marker = 'Attached file: ';
  if (!line.startsWith(marker)) return null;
  try {
    final path = jsonDecode(line.substring(marker.length));
    if (path is! String) return null;
    final name = _upload.firstMatch(path.replaceAll('\\', '/'))?.group(1);
    if (name == null || name == '.' || name == '..') return null;
    return (name: name, path: path, image: _picture.hasMatch(name));
  } on FormatException {
    return null;
  }
}

/// Older thread lists can end mid-escape or mid-surrogate in the filename.
String? truncatedUploadName(String preview) {
  if (!preview.startsWith('Attached file: "') || preview.contains('\n')) {
    return null;
  }
  final prefix = preview.replaceFirst(RegExp(r'[\\\uD800-\uDBFF]$'), '');
  final repaired = '$prefix…"';
  final ref = uploadReference(repaired);
  if (ref == null || repaired != 'Attached file: ${jsonEncode(ref.path)}') {
    return null;
  }
  return ref.name;
}
