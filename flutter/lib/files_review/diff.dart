import 'dart:convert';
import 'dart:math' as math;

import '../bridge.dart';

class DiffHunk {
  DiffHunk(this.header);
  final String header;
  final lines = <String>[];
  late final split = _pairs().toList();

  // Pair consecutive deletions and additions, padding the shorter side.
  Iterable<(String?, String?)> _pairs() sync* {
    var i = 0;
    while (i < lines.length) {
      final start = i;
      while (i < lines.length && lines[i].startsWith('-')) {
        i++;
      }
      final middle = i;
      while (i < lines.length && lines[i].startsWith('+')) {
        i++;
      }
      if (start == i) {
        yield (lines[i], lines[i]);
        i++;
      } else {
        for (var j = 0; j < math.max(middle - start, i - middle); j++) {
          yield (
            start + j < middle ? lines[start + j] : null,
            middle + j < i ? lines[middle + j] : null,
          );
        }
      }
    }
  }
}

class DiffFile {
  DiffFile(this.path, this.kind);
  String path, kind;
  final hunks = <DiffHunk>[];
  int added = 0, deleted = 0;
}

class TurnDiff {
  final files = <DiffFile>[];
  int get added => files.fold(0, (n, file) => n + file.added);
  int get deleted => files.fold(0, (n, file) => n + file.deleted);

  bool get hunksAvailable => added + deleted > 0;
  final String revision;
  final bool previewOnly;
  TurnDiff.fromChanges(List<Obj> changes)
    : previewOnly = false,
      revision = jsonEncode(changes) {
    for (final change in changes) {
      final path = change['path'] ?? change['filePath'];
      if (path is! String || path.isEmpty || path.contains(RegExp(r'[\r\n]'))) {
        continue;
      }
      final kind = change['kind'];
      final type = kind is Obj ? kind['type'] : kind;
      final raw = change['diff'] ?? change['unified_diff'];
      _parse(raw is String ? raw : '', path, type is String ? type : 'update');
    }
  }

  TurnDiff.native(String raw, {this.previewOnly = false}) : revision = raw {
    _parse(raw, '', 'update');
  }

  static final _range = RegExp(r'^@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@');
  static final _git = RegExp(r'^diff --git a/(.+) b/(.+)$');

  void _parse(String raw, String path, String kind) {
    DiffFile? file;
    DiffHunk? hunk;
    final lines = raw.replaceAll('\r\n', '\n').split('\n');
    int oldLeft = 0, newLeft = 0;
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (line.startsWith('diff --git ')) {
        file = DiffFile(
          _git.firstMatch(line)?.group(2) ?? line.substring(11),
          kind,
        );
        files.add(file);
        hunk = null;
        continue;
      }
      // A removed line beginning with '-- ' is not a new file header.
      if (line.startsWith('--- ') &&
          i + 1 < lines.length &&
          lines[i + 1].startsWith('+++ ') &&
          oldLeft <= 0 &&
          newLeft <= 0) {
        if (hunk != null) file = null;
        hunk = null;
      } else if (file == null && path.isEmpty) {
        continue;
      }
      if (file == null) {
        file = DiffFile(path, kind);
        files.add(file);
      }
      if (line.startsWith('@@')) {
        final match = _range.firstMatch(line);
        oldLeft = int.tryParse(match?.group(1) ?? '') ?? 1;
        newLeft = int.tryParse(match?.group(2) ?? '') ?? 1;
        hunk = DiffHunk(line);
        file.hunks.add(hunk);
      } else if (hunk != null) {
        if (line.isEmpty) continue;
        if (line.startsWith('-') || line.startsWith(' ')) oldLeft--;
        if (line.startsWith('+') || line.startsWith(' ')) newLeft--;
        hunk.lines.add(line);
        if (line.startsWith('+')) file.added++;
        if (line.startsWith('-')) file.deleted++;
      } else if (line.startsWith('--- ') || line.startsWith('+++ ')) {
        final name = line.substring(4).split('\t').first;
        if (name == '/dev/null') {
          file.kind = line.startsWith('---') ? 'add' : 'delete';
        } else {
          file.path = name.replaceFirst(RegExp(r'^[ab]/'), '');
        }
      }
    }
  }
}
