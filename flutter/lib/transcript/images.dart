part of '../transcript.dart';

final _dataImage = RegExp(
  r'^data:image/(png|jpeg|gif|bmp|avif|webp);base64,',
  caseSensitive: false,
);
Iterable<Widget> _userText(String value) sync* {
  if (!value.contains('Attached file: ')) {
    yield Text(value);
    return;
  }
  final text = <String>[];
  for (final line in value.split('\n')) {
    final ref = uploadReference(line);
    if (ref == null) {
      text.add(line);
    } else if (!ref.image) {
      yield Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.insert_drive_file_outlined, size: 17),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                ref.name,
                overflow: TextOverflow.ellipsis,
                maxLines: 1,
              ),
            ),
          ],
        ),
      );
    }
  }
  if (text.isNotEmpty) yield Text(text.join('\n'));
}

List<Widget> _gallery(Transcript chat, Obj item, {String exclude = ''}) {
  final sources = <String, String>{};
  void add(dynamic value, [dynamic label]) {
    if (value is Map) value = value['url'] ?? value['path'] ?? value['src'];
    if (value is! String || value.trim().isEmpty) return;
    final src = value.trim();
    if (exclude.isNotEmpty && exclude.contains(src)) return;
    sources.putIfAbsent(src, () => label is String ? label : '');
  }

  if (item['imagePaths'] is List) {
    for (final path in item['imagePaths']) {
      add(path);
    }
  }
  if (item['type'] == 'imageGeneration') {
    final result = item['result'] is String
        ? (item['result'] as String).trim()
        : '';
    final mime = result.startsWith('iVBORw0KGgo')
        ? 'png'
        : result.startsWith('/9j/')
        ? 'jpeg'
        : result.startsWith('UklGR')
        ? 'webp'
        : null;
    if (_dataImage.hasMatch(result)) {
      add(result);
    } else if (mime != null) {
      add('data:image/$mime;base64,$result');
    } else {
      add(item['savedPath']);
    }
  }
  for (final part in [item, ...rows(item['content'])]) {
    if ('${part['type']}'.toLowerCase().contains('image')) {
      for (final key in [
        'path',
        'imagePath',
        'src',
        'url',
        'imageUrl',
        'image_url',
      ]) {
        add(
          part[key],
          part['alt'] ?? part['altText'] ?? part['title'] ?? part['name'],
        );
      }
    } else if (item['type'] == 'userMessage' &&
        part['type'] == 'text' &&
        part['text'] is String) {
      for (final line in const LineSplitter().convert(part['text'])) {
        final ref = uploadReference(line);
        if (ref != null && ref.image) add(ref.path);
      }
    }
  }
  return [
    for (final entry in sources.entries)
      _picture(chat, item, entry.key, entry.value, encoded: false),
  ];
}

Widget _picture(
  Transcript chat,
  Obj item,
  String source,
  String alt, {
  bool encoded = true,
}) {
  // Never send the workspace, thread, or credentials to a remote image host.
  final uri = _webUri(source);
  if (uri != null) {
    return Builder(
      builder: (context) =>
          _Link(alt.isEmpty ? '外部图片' : alt, () => _confirmLink(context, uri)),
    );
  }
  final path = _dataImage.hasMatch(source)
      ? source
      : _filePath(source, encoded: encoded);
  if (path == null || path.length >= 35000000) {
    return Text(alt.isEmpty ? '图片不可用' : alt);
  }
  final id = chat.thread['id'] ?? '',
      cwd = item['cwd'] ?? chat.thread['cwd'] ?? '';
  return _Photo(
    key: ValueKey((chat.api, id, cwd, path)),
    api: chat.api,
    id: id,
    cwd: cwd,
    path: path,
    alt: alt,
  );
}

class _Photo extends StatefulWidget {
  const _Photo({
    super.key,
    required this.api,
    required this.id,
    required this.cwd,
    required this.alt,
    required this.path,
  });
  final Channel api;
  final String id, cwd, alt;
  final String path;
  @override
  State<_Photo> createState() => _PhotoState();
}

class _PhotoState extends State<_Photo> {
  late final Future<Uint8List> bytes = load();
  Future<Uint8List> load() async {
    final path = widget.path;
    if (_dataImage.hasMatch(path) && path.length < 35000000) {
      return base64Decode(
        path.substring(path.indexOf(',') + 1).replaceAll(RegExp(r'\s+'), ''),
      );
    }
    final api = widget.api;
    if (api is Bridge) return api.image(widget.id, widget.cwd, path);
    if (api is WebApi) {
      return (api as WebApi).download('/api/images/local', {
        'threadId': widget.id,
        'cwd': widget.cwd,
        'path': path,
      });
    }
    throw const FormatException('图片不可用');
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List>(
    future: bytes,
    builder: (_, s) {
      if (!s.hasData) return Text(s.hasError ? '图片不可用' : '加载图片…');
      final pic = Image.memory(
        s.data!,
        fit: BoxFit.contain,
        semanticLabel: widget.alt.isEmpty ? '查看图片' : widget.alt,
        errorBuilder: (_, _, _) => const Text('图片不可用'),
      );
      return GestureDetector(
        onTap: () => showDialog<void>(
          context: context,
          builder: (c) => Dialog.fullscreen(
            child: SafeArea(
              child: Stack(
                children: [
                  Positioned.fill(
                    child: InteractiveViewer(maxScale: 5, child: pic),
                  ),
                  Align(
                    alignment: Alignment.topRight,
                    child: CloseButton(onPressed: () => Navigator.pop(c)),
                  ),
                ],
              ),
            ),
          ),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minWidth: 44,
            minHeight: 44,
            maxHeight: 300,
          ),
          child: pic,
        ),
      );
    },
  );
}
