import 'dart:async';
import 'package:codex_webui/bridge.dart';

class Scenario implements Channel {
  final log = <(String, Obj)>[];
  final bus = StreamController<Obj>.broadcast(sync: true);
  @override
  Stream<Obj> get events => bus.stream;
  @override
  void answer(int id, Obj result) => log.add(('approval', result));
  static const project = {
    'id': 'p',
    'name': 'Orchard',
    'path': '/example/Orchard',
  };
  static const main = {
    'id': 'a',
    'name': '核对发布清单',
    'model': 'gpt-5',
    'reasoningEffort': 'high',
    'sidebarProject': project,
  };
  static const other = {'id': 'b', 'name': '检查项目布局'};
  static const child = {
    'id': 'c',
    'agentNickname': 'Lin',
    'parentThreadId': 'a',
    'status': {'type': 'idle'},
  };
  bool failSend = false;
  Completer<Obj>? hold;
  void notify(String method, Obj params) => bus.add({
    'type': 'codex/notification',
    'payload': {'method': method, 'params': params},
  });
  @override
  Future<Obj> call(String method, [Obj params = const {}]) async {
    log.add((method, params));
    final id = params['threadId'];
    switch (method) {
      case 'thread/list':
        return {
          'data': [main, other],
          'readStates': {
            'b': {
              'revision': 'r',
              'firstUnread': {'turnId': 't'},
            },
          },
        };
      case 'host/projects':
        return {
          'choices': [project],
        };
      case 'model/list':
        return {
          'data': [
            {
              'model': 'gpt-5',
              'displayName': 'GPT-5',
              'supportedReasoningEfforts': [
                {'reasoningEffort': 'high'},
              ],
            },
          ],
        };
      case 'host/agents':
        return {
          'data': id == null && params['parentThreadId'] == 'a' ? [child] : [],
        };
      case 'thread/resume':
      case 'thread/read':
        return {
          'thread': id == 'a'
              ? main
              : id == 'b'
              ? other
              : child,
        };
      case 'thread/turns/list':
        if (hold != null && id == 'a') return hold!.future;
        if (id == 'a' && params['cursor'] == null) {
          return {
            'data': [
              {
                'id': 'compact',
                'items': [
                  {'type': 'contextCompaction'},
                ],
              },
            ],
            'nextCursor': 'next',
          };
        }
        return {
          'data': [
            {
              'id': 't',
              'status': 'completed',
              'items': [
                {
                  'type': 'userMessage',
                  'content': [
                    {
                      'type': 'text',
                      'text': id == 'c' ? '核对手机聊天页面布局' : '请分别检查手机布局和发布清单。',
                    },
                  ],
                },
                {
                  'type': 'agentMessage',
                  'text': id == 'c' ? '已确认输入框与消息没有重叠。' : '检查已完成。',
                },
              ],
            },
          ],
        };
      case 'thread/start':
        return {
          'thread': {'id': 'new', 'name': '新对话'},
        };
      case 'turn/start':
        if (failSend) throw TimeoutException('发送结果未知');
        return {
          'turn': {'id': 'live', 'status': 'inProgress'},
        };
      case 'thread/readState/update':
        return {
          'readState': {'revision': 'r2', 'firstUnread': null},
        };
      case 'host/pending':
        return {'data': []};
      case 'turn/interrupt':
      case 'turn/steer':
      case 'thread/compact/start':
        return {};
      default:
        throw StateError(method);
    }
  }
}
