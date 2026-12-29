import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';
import 'bridge.dart';
import 'session.dart';
import 'video_preview.dart';

String? fileReference(String root, String path) {
  final value = path.trim().replaceFirst(
    RegExp(r'(:\d+(:\d+)?|#L\d+(-L?\d+)?)$'),
    '',
  );
  if (root.isEmpty ||
      root == '/' ||
      value.isEmpty ||
      value.contains('\\') ||
      value.contains('\x00') ||
      value.contains('://') ||
      value.startsWith('//') ||
      RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:').hasMatch(value) ||
      value.split('/').contains('..')) {
    return null;
  }
  final full = value.startsWith('/') ? value : '$root/$value';
  return full.startsWith('$root/') ? full : null;
}

String exportName(String name) {
  final part = name
      .split(RegExp(r'[/\\]'))
      .last
      .replaceAll(RegExp(r'[:\x00-\x1f]'), '_');
  return ['', '.', '..'].contains(part) ? 'download' : part;
}

Future<bool> saveBytes(String name, Uint8List bytes) async {
  final safe = exportName(name);
  if (Platform.isIOS || Platform.isAndroid) {
    final shared = await SharePlus.instance.share(
      ShareParams(
        files: [XFile.fromData(bytes, name: safe)],
        fileNameOverrides: [safe],
        sharePositionOrigin: const Rect.fromLTWH(20, 60, 2, 2),
      ),
    );
    return shared.status == ShareResultStatus.success;
  }
  final path = await getSaveLocation(suggestedName: safe);
  if (path == null) return false;
  await XFile.fromData(bytes).saveTo(path.path);
  return true;
}

Future<void> previewReference(
  BuildContext context,
  Session s,
  String path,
) async {
  final current = s.current;
  final root = current == null
      ? (s.project?['path'])
      : current['projectless'] == true ||
            current['workspaceKind'] == 'projectless'
      ? null
      : current['cwd'];
  final ref = root == null ? null : fileReference(root, path);
  final api = s.api;
  if (ref == null || api is! WebApi) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('无法预览项目外的文件')));
    return;
  }
  if (isVideoPath(ref)) {
    await showVideoPreview(
      context,
      label: exportName(ref),
      source: ref,
      api: api,
      cwd: root,
    );
    return;
  }
  final data = (api as WebApi).download('/api/files/download', {
    'cwd': root,
    'path': ref,
  });
  await showDialog<void>(
    context: context,
    builder: (c) => Dialog.fullscreen(
      child: SafeArea(
        child: FutureBuilder<Uint8List>(
          future: data,
          builder: (c, result) {
            final bytes = result.data;
            final image = RegExp(
              r'\.(jpg|jpeg|png|gif|webp|bmp)$',
              caseSensitive: false,
            ).hasMatch(ref);
            return Column(
              children: [
                Row(
                  children: [
                    const CloseButton(),
                    Expanded(
                      child: Text(
                        exportName(ref),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    IconButton(
                      tooltip: '下载文件',
                      onPressed: bytes == null
                          ? null
                          : () async {
                              try {
                                await saveBytes(ref, bytes);
                              } catch (e) {
                                if (c.mounted) {
                                  ScaffoldMessenger.of(c).showSnackBar(
                                    SnackBar(content: Text(displayError(e))),
                                  );
                                }
                              }
                            },
                      icon: const Icon(Icons.download_outlined),
                    ),
                  ],
                ),
                const Divider(),
                Expanded(
                  child: result.hasError
                      ? Center(child: Text(displayError(result.error!)))
                      : bytes == null
                      ? const Center(child: CircularProgressIndicator())
                      : image
                      ? InteractiveViewer(
                          maxScale: 6,
                          child: Image.memory(
                            bytes,
                            errorBuilder: (_, _, _) => const Text('图片不可用'),
                          ),
                        )
                      : SingleChildScrollView(
                          padding: const EdgeInsets.all(16),
                          child: SelectableText(
                            utf8.decode(
                              bytes.take(524288).toList(),
                              allowMalformed: true,
                            ),
                            style: const TextStyle(fontFamily: 'monospace'),
                          ),
                        ),
                ),
              ],
            );
          },
        ),
      ),
    ),
  );
}
