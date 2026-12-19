import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/action_handler.dart';
import 'package:bluebubbles/services/backend/incoming_message_handler.dart';
import 'package:bluebubbles/services/backend/notifications/notifications_service.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

class _Log extends Fake implements BaseLogger {
  final messages = <String>[];
  final warnings = <String>[];

  @override
  void info(dynamic log, {String? tag, Object? error, StackTrace? trace}) => messages.add('$log');

  @override
  void warn(dynamic log, {String? tag, Object? error, StackTrace? trace}) {
    warnings.add('$log');
    messages.add('$log $error');
  }
}

class _Notifications extends Fake implements NotificationsService {
  final removed = <List<String>>[];
  final cleared = <String>[];

  @override
  Future<void> createAliasesRemovedNotification(List<String> aliases) async => removed.add(aliases);

  @override
  Future<void> clearFaceTimeNotification(String callUuid) async => cleared.add(callUuid);
}

class _Incoming extends Fake implements IncomingMessageHandler {
  final received = <IncomingPayload>[];

  @override
  Future<void> handle(IncomingPayload payload, {bool front = false}) async => received.add(payload);
}

class _Handler extends ActionHandler {
  final groups = <String>[];

  @override
  Future<Chat> handleNewOrUpdatedChat(Chat partialData) async {
    groups.add(partialData.guid);
    return partialData;
  }
}

void main() {
  late _Handler handler;
  late _Log log;
  late _Notifications notifications;
  late _Incoming incoming;

  setUp(() {
    handler = _Handler();
    log = _Log();
    notifications = _Notifications();
    incoming = _Incoming();
    GetIt.I.registerSingleton<BaseLogger>(log);
    GetIt.I.registerSingleton<NotificationsService>(notifications);
    GetIt.I.registerSingleton<IncomingMessageHandler>(incoming);
  });
  tearDown(() => GetIt.I.reset());

  test('mixed alias lists notify only usable addresses and do not put addresses in logs', () async {
    for (final aliases in [null, 'private', [], [false, ' '], [null, 'private', 7, 'other']]) {
      await handler.handleEvent('imessage-aliases-removed', {'aliases': aliases}, 'socket');
    }
    expect(notifications.removed, [['private', 'other']]);
    expect(log.warnings, hasLength(4));
    expect(log.messages.join(), isNot(contains('private')));
  });

  test('invalid FaceTime fields warn without disclosing values; a subsequent end status still clears the call', () async {
    for (final data in <Map<String, dynamic>>[
      {'status_id': 'private'},
      {'status_id': 6.5, 'uuid': 'private'},
      {'status_id': 6, 'uuid': 42},
      {'status_id': 4, 'uuid': 'call', 'is_audio': 'private'},
      {'status_id': '6', 'uuid': 'call'},
    ]) {
      await handler.handleEvent('ft-call-status-changed', data, 'socket');
    }
    expect(notifications.cleared, ['call']);
    expect(log.warnings, hasLength(4));
    expect(log.warnings.last, contains('is_audio'));
    expect(log.messages.join(), isNot(contains('private')));
  });

  test('message and participant events skip unusable chats and dispatch the first decodable chat', () async {
    for (final event in ['new-message', 'updated-message', 'participant-added']) {
      for (final chats in [null, 'private', [], [{'guid': 1}]]) {
        await handler.handleEvent(event, {'chats': chats}, 'socket');
      }
      await handler.handleEvent(event, {
        'guid': 'message',
        'chats': [null, {}, {'guid': 'private', 'participants': 3}, {'guid': 'chat'}, {'guid': 'later'}],
      }, 'socket');
    }
    expect(handler.groups, ['chat']);
    expect(incoming.received.map((e) => e.chat.guid), ['chat', 'chat']);
    expect(incoming.received.map((e) => e.type), [MessageEventType.newMessage, MessageEventType.updatedMessage]);
    expect(log.warnings, hasLength(12));
    expect(log.messages.join(), isNot(contains('private')));
  });
}
