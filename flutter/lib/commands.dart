import 'package:flutter/foundation.dart';
import 'bridge.dart';

const catalog = {
  'model': '模型',
  'plan': '计划模式',
  'project': '选择项目',
  'reasoning': '推理强度',
  'init': '初始化 AGENTS.md',
  'mcp': 'MCP 状态',
  'compact': '压缩上下文',
  'status': '会话状态',
};
typedef MatchInfo = ({int start, int end, String query, bool slash});
MatchInfo? completion(String text, int offset) {
  if (offset < 0 || offset > text.length) return null;
  final before = text.substring(0, offset);
  final command = RegExp(r'^\s*/([^\s/]*)$').firstMatch(before);
  final m = command ?? RegExp(r'(?:^|\s)@([^\s@]*)$').firstMatch(before);
  if (m == null) return null;
  final query = m.group(1)!;
  return (
    start: offset - query.length - 1,
    end: offset,
    query: query,
    slash: command != null,
  );
}

List<String> commandMatches(String text, int offset, {required bool active}) {
  final m = completion(text, offset);
  if (m == null || !m.slash) return [];
  return [
    for (final entry in catalog.entries)
      if ((active || !['compact', 'status'].contains(entry.key)) &&
          (entry.key.contains(m.query.toLowerCase()) ||
              entry.value.contains(m.query)))
        entry.key,
  ];
}

Map<String, Obj> approvalChoices(Obj request) {
  final p = request['params'] is Obj
      ? request['params'] as Obj
      : <String, dynamic>{};
  final method = request['method'];
  if (method == 'item/permissions/requestApproval') {
    return {
      '拒绝': {'permissions': <String, dynamic>{}, 'scope': 'turn'},
      if (p['permissions'] is Obj)
        for (final scope in ['turn', 'session'])
          scope == 'turn' ? '仅允许本次' : '本会话允许': {
            'permissions': p['permissions'],
            'scope': scope,
            'strictAutoReview': false,
          },
    };
  }
  if (![
    'item/commandExecution/requestApproval',
    'item/fileChange/requestApproval',
  ].contains(method)) {
    return {};
  }
  final offered = p['availableDecisions'];
  bool allowed(Object x) =>
      offered == null ||
      offered is List &&
          offered.any((a) => x == a || a is Map && x is Map && mapEquals(a, x));
  final result = <String, Obj>{};
  for (final e in const {
    '拒绝': 'decline',
    '仅允许本次': 'accept',
    '本会话允许': 'acceptForSession',
  }.entries) {
    if (allowed(e.value)) result[e.key] = {'decision': e.value};
  }
  if (offered is List) {
    for (final decision in offered.whereType<Obj>()) {
      if (decision.containsKey('acceptWithExecpolicyAmendment') &&
          p['proposedExecpolicyAmendment'] != null) {
        result['允许此命令规则'] = {'decision': decision};
      }
      if (decision.containsKey('applyNetworkPolicyAmendment') &&
          p['proposedNetworkPolicyAmendments'] != null) {
        result['应用网络规则'] = {'decision': decision};
      }
    }
  }
  return result;
}
