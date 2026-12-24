import 'bridge.dart';

const incrementalItems = {
  'item/commandExecution/outputDelta',
  'item/commandExecution/terminalInteraction',
  'item/fileChange/outputDelta',
  'item/fileChange/patchUpdated',
  'item/reasoning/summaryPartAdded',
  'item/reasoning/summaryTextDelta',
  'item/reasoning/textDelta',
};
Obj liveItem(String method, Obj p, Obj? previous, String itemId) {
  final result = <String, dynamic>{
    'id': itemId,
    'status': 'inProgress',
    ...?previous,
  };
  if (method.startsWith('item/reasoning/')) {
    result['type'] = 'reasoning';
    final summary = method != 'item/reasoning/textDelta';
    final index = p[summary ? 'summaryIndex' : 'contentIndex'] ?? 0;
    if (index is! int || index < 0 || index > 2048) return result;
    final key = summary ? 'summary' : 'content';
    final parts = [...?(result[key] as List?)?.whereType<String>()];
    while (parts.length <= index) {
      parts.add('');
    }
    parts[index] += p['delta']?.toString() ?? '';
    result[key] = parts;
  } else {
    result['type'] = method.startsWith('item/fileChange/')
        ? 'fileChange'
        : 'commandExecution';
    if (method == 'item/fileChange/patchUpdated') {
      if (p['changes'] is List) {
        result['changes'] = p['changes'];
      }
    } else if (method == 'item/commandExecution/terminalInteraction') {
      // Show that input was requested, without reflecting terminal input.
      result['terminalInteraction'] = true;
    } else {
      final output = '${result['aggregatedOutput'] ?? ''}${p['delta'] ?? ''}';
      result['aggregatedOutput'] = output.length > 524288
          ? output.substring(output.length - 524288)
          : output;
    }
  }
  return result;
}
