part of 'workspace.dart';

/// Kept by Login per server origin, never serialized or shared across accounts.
class AttachmentDrafts {
  final _byThread = <String, List<_Attachment>>{};
}

enum _Source { photos, camera, files }

bool get _mobilePicker =>
    defaultTargetPlatform == TargetPlatform.android ||
    defaultTargetPlatform == TargetPlatform.iOS;

class _Attachment {
  _Attachment(String originalName, this.bytes, {required bool photo}) {
    final format = _imageFormat(bytes);
    isImage = format != null;
    // Some native pickers convert HEIC to JPEG/PNG without changing its suffix.
    final heic = RegExp(r'\.hei[cf]$', caseSensitive: false);
    name = photo && format != null
        ? originalName.replaceFirst(heic, '.$format')
        : originalName;
  }
  late final String name;
  late final bool isImage;
  final Uint8List bytes;

  // Match the host's supported signatures rather than trusting the extension.
  static String? _imageFormat(Uint8List bytes) {
    final header = String.fromCharCodes(bytes.take(12));
    if (header.startsWith('\xff\xd8\xff')) return 'jpg';
    if (header.startsWith('\x89PNG\r\n\x1a\n')) return 'png';
    if (header.startsWith('GIF87a') || header.startsWith('GIF89a')) {
      return 'gif';
    }
    if (header.length == 12 &&
        header.startsWith('RIFF') &&
        header.endsWith('WEBP')) {
      return 'webp';
    }
    return null;
  }

  String get size {
    final n = bytes.length;
    if (n < 1024) return '$n B';
    if (n < 1024 * 1024) return '${(n / 1024).ceil()} KB';
    return '${(n / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  String get details => name.contains('.')
      ? '${name.split('.').last.toUpperCase()} · $size'
      : size;
}

extension _ComposerAttachments on _WorkspaceState {
  String localized(String zh, String en) =>
      widget.prefs?.language == 'en' ? en : zh;

  Future<void> attachmentMenu(BuildContext anchor) async {
    final key = draftKey;
    final choices = [
      (_Source.photos, Icons.photo_outlined, localized('照片', 'Photos')),
      if (_mobilePicker)
        (
          _Source.camera,
          Icons.photo_camera_outlined,
          localized('拍照', 'Take photo'),
        ),
      (_Source.files, Icons.folder_outlined, localized('文件', 'Files')),
    ];
    final overlay = Overlay.of(anchor).context.findRenderObject()! as RenderBox;
    final box = anchor.findRenderObject()! as RenderBox;
    final anchorSize = box.size;
    final top = box.localToGlobal(Offset.zero, ancestor: overlay).dy;
    final height = math.min(
      choices.length * 48.0 + 12,
      math.max(48.0, top - MediaQuery.paddingOf(anchor).top - 14),
    );
    final source = await showMenu<_Source>(
      context: anchor,
      requestFocus: false,
      positionBuilder: (_, constraints) {
        final point = box.attached
            ? box.localToGlobal(Offset.zero, ancestor: overlay)
            : Offset.zero;
        return RelativeRect.fromSize(
          (point - Offset(0, height + 6)) & anchorSize,
          constraints.biggest,
        );
      },
      color: colors.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 8,
      shadowColor: Colors.black26,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: colors.onSurface.withValues(alpha: .08)),
      ),
      constraints: BoxConstraints(
        minWidth: 172,
        maxWidth: 196,
        maxHeight: height,
      ),
      menuPadding: const EdgeInsets.symmetric(vertical: 6),
      items: [
        for (final (source, icon, label) in choices)
          PopupMenuItem(
            value: source,
            child: Row(
              children: [
                Icon(icon, size: 21),
                const SizedBox(width: 14),
                Flexible(child: Text(label)),
              ],
            ),
          ),
      ],
    );
    if (mounted && key == draftKey && source != null) {
      await attach(source: source);
    }
  }

  Future<List<_Attachment>> _readAttachments(
    _Source source,
    List<XFile>? dropped,
  ) async {
    final remaining = 8 - attachments.length;
    final countError = FormatException(
      localized('最多添加 8 个附件。', 'Attach up to 8 items.'),
    );
    if (remaining <= 0) throw countError;
    final files = dropped ?? await _pickAttachments(source, remaining);
    if (files.length > remaining) throw countError;
    var budget =
        25 * 1024 * 1024 -
        attachments.fold<int>(0, (sum, item) => sum + item.bytes.length);
    final added = <_Attachment>[];
    for (final file in files) {
      if (file is DropItemDirectory) {
        throw FormatException(
          localized('请选择文件，而非文件夹。', 'Choose files, not folders.'),
        );
      }
      final bookmark = file is DropItem ? file.extraAppleBookmark : null;
      final scoped =
          bookmark != null &&
          await DesktopDrop.instance.startAccessingSecurityScopedResource(
            bookmark: bookmark,
          );
      try {
        final sizeError = FormatException(
          localized(
            '附件总大小不能超过 25 MiB。',
            'Attachments cannot exceed 25 MiB in total.',
          ),
        );
        if (await file.length() > budget) throw sizeError;
        final item = _Attachment(
          file.name,
          await file.readAsBytes(),
          photo: source != _Source.files,
        );
        budget -= item.bytes.length;
        if (budget < 0) throw sizeError;
        if (source != _Source.files && !item.isImage) {
          throw FormatException(
            localized(
              '请选择 JPEG、PNG、WebP 或 GIF 图片。',
              'Choose JPEG, PNG, WebP or GIF images.',
            ),
          );
        }
        added.add(item);
      } finally {
        if (scoped) {
          await DesktopDrop.instance.stopAccessingSecurityScopedResource(
            bookmark: bookmark,
          );
        }
      }
    }
    return added;
  }

  Future<List<XFile>> _pickAttachments(_Source source, int remaining) async {
    if (source == _Source.files) return openFiles();
    if (!_mobilePicker) {
      return openFiles(
        acceptedTypeGroups: [
          XTypeGroup(
            label: localized('照片', 'Photos'),
            extensions: const ['jpg', 'jpeg', 'png', 'gif', 'webp'],
            uniformTypeIdentifiers: const [
              'public.jpeg',
              'public.png',
              'com.compuserve.gif',
              'org.webmproject.webp',
            ],
          ),
        ],
      );
    }
    // Native resizing allows HEIC conversion on supported Android devices.
    final picker = ImagePicker();
    if (source == _Source.camera) {
      final file = await picker.pickImage(
        source: ImageSource.camera,
        maxWidth: 4096,
        maxHeight: 4096,
        requestFullMetadata: false,
      );
      return [?file];
    }
    return picker.pickMultiImage(
      limit: remaining,
      maxWidth: 4096,
      maxHeight: 4096,
      requestFullMetadata: false,
    );
  }

  Widget attachmentStrip(bool compact, ValueChanged<_Attachment>? remove) {
    final behavior = ScrollConfiguration.of(context);
    final height = compact ? 54.0 : 78.0;
    return SizedBox(
      height: height,
      child: ScrollConfiguration(
        behavior: behavior.copyWith(
          dragDevices: {...behavior.dragDevices, PointerDeviceKind.mouse},
        ),
        child: ListView(
          key: ValueKey(draftKey),
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 4),
          children: [
            for (final item in attachments)
              _attachmentTile(item, height, remove),
          ],
        ),
      ),
    );
  }

  Widget _attachmentTile(
    _Attachment item,
    double height,
    ValueChanged<_Attachment>? remove,
  ) => SizedBox(
    width: item.isImage ? height : 196,
    child: Stack(
      children: [
        Positioned.fill(
          top: 10,
          bottom: 4,
          right: 14,
          child: Semantics(
            label: localized('预览：${item.name}', 'Preview: ${item.name}'),
            button: true,
            child: GestureDetector(
              onTap: () => _previewAttachment(item),
              child: Container(
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  color: soft,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: item.isImage
                    ? Image.memory(
                        item.bytes,
                        fit: BoxFit.cover,
                        cacheWidth: 192,
                        errorBuilder: (_, _, _) =>
                            const Icon(Icons.broken_image_outlined),
                      )
                    : _fileCard(item),
              ),
            ),
          ),
        ),
        Positioned(
          top: 0,
          right: 2,
          child: IconButton(
            constraints: const BoxConstraints.tightFor(width: 32, height: 32),
            padding: EdgeInsets.zero,
            style: IconButton.styleFrom(
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            tooltip: localized(
              '移除附件：${item.name}',
              'Remove attachment: ${item.name}',
            ),
            onPressed: remove == null ? null : () => remove(item),
            icon: Container(
              width: 22,
              height: 22,
              decoration: BoxDecoration(
                color: Colors.black87,
                shape: BoxShape.circle,
                border: Border.all(color: colors.surface, width: 1.5),
              ),
              child: const Icon(Icons.close, color: Colors.white, size: 14),
            ),
          ),
        ),
      ],
    ),
  );

  Widget _fileCard(_Attachment item) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 12),
    child: Row(
      children: [
        const Icon(Icons.insert_drive_file_outlined),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Flexible(
                child: Text(
                  item.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w500),
                ),
              ),
              Flexible(
                child: Text(
                  item.details,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    ),
  );

  Future<void> _previewAttachment(_Attachment item) => showDialog<void>(
    context: context,
    builder: (c) {
      final close = IconButton(
        tooltip: localized('关闭预览', 'Close preview'),
        onPressed: () => Navigator.pop(c),
        color: item.isImage ? Colors.white : null,
        icon: const Icon(Icons.close),
      );
      if (!item.isImage) {
        String? text;
        if (item.bytes.length <= 64 * 1024 && !item.bytes.contains(0)) {
          try {
            text = utf8.decode(item.bytes);
          } on FormatException {
            // Binary files only have a metadata preview.
          }
        }
        return AlertDialog(
          scrollable: true,
          title: Text(item.name),
          content: SelectableText([item.details, ?text].join('\n\n')),
          actions: [close],
        );
      }
      return Dialog.fullscreen(
        backgroundColor: Colors.black,
        child: Stack(
          fit: StackFit.expand,
          children: [
            InteractiveViewer(
              maxScale: 8,
              child: Image.memory(
                item.bytes,
                fit: BoxFit.contain,
                errorBuilder: (_, _, _) => Center(
                  child: Text(
                    localized('无法预览图片', 'Cannot preview image'),
                    style: const TextStyle(color: Colors.white),
                  ),
                ),
              ),
            ),
            Align(
              alignment: Alignment.topRight,
              child: Material(
                shape: const CircleBorder(),
                color: Colors.black54,
                child: close,
              ),
            ),
          ],
        ),
      );
    },
  );
}
