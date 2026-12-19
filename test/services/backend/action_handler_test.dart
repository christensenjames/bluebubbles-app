import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/action_handler.dart';
import 'package:bluebubbles/services/backend/incoming_message_handler.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_handlers.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_service.dart';
import 'package:bluebubbles/services/backend/notifications/notifications_service.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

class _Log extends Fake implements BaseLogger {
  final messages = <String>[];
  final warnings = <String>[];
  final failures = <(Object, StackTrace?)>[];

  @override
  void info(dynamic log, {String? tag, Object? error, StackTrace? trace}) => messages.add('$log');

  @override
  void warn(dynamic log, {String? tag, Object? error, StackTrace? trace}) {
    warnings.add('$log');
    if (error != null) failures.add((error, trace));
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
  TestWidgetsFlutterBinding.ensureInitialized();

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

  test('live socket drops malformed chat events and continues processing messages', () async {
    for (final event in ['new-message', 'updated-message', 'participant-added']) {
      await handler.handleSocketEvent(event, {'chats': 'private'});
      expect(log.warnings.last, contains(event));
    }
    expect(handler.groups, isEmpty);
    expect(incoming.received, isEmpty);
    expect(log.messages.join(), isNot(contains('private')));

    await handler.handleSocketEvent('new-message', {
      'guid': 'message',
      'chats': [{'guid': 'chat'}],
    });
    expect(incoming.received.single.chat.guid, 'chat');
  });

  test('method channel reports an empty chat list as a permanent failure', () async {
    final channel = MethodChannelHandlers(MethodChannelService());
    await expectLater(
      channel.handle(const MethodCall('socket-event'), {'event': 'new-message', 'data': '{"chats":[]}'}),
      throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'no-retry')),
    );
    expect(incoming.received, isEmpty);
    expect(log.warnings.single, contains('new-message'));
  });

  test('method channel preserves the decoder stack for retry without exposing the participant', () async {
    final channel = MethodChannelHandlers(MethodChannelService());
    try {
      await channel.handle(const MethodCall('socket-event'), {
        'event': 'updated-message',
        'data': '{"guid":"message-42","chats":[{"guid":"private","participants":["private@example.com"]}]}',
      });
      fail('Expected the chat decoder to fail');
    } on FormatException catch (error, trace) {
      final failure = log.failures.single;
      expect(failure.$1, contains('NoSuchMethodError'));
      expect(error.toString(), isNot(contains('private')));
      expect(failure.$2.toString(), contains('Chat.fromMap'));
      expect(trace.toString(), contains('Chat.fromMap'));
    }
    expect(log.warnings.single, contains('updated-message'));
    expect(log.warnings.single, contains('message-42'));
    expect(log.messages.join(), isNot(contains('private')));
    expect(incoming.received, isEmpty);
  });

  test('live socket surfaces the first decoder failure without exposing the participant', () async {
    await expectLater(
      handler.handleSocketEvent('participant-added', {
        'chats': [
          {'guid': 'first', 'participants': ['private@example.com']},
          {'guid': 'second', 'participants': 3},
          {},
        ],
      }),
      throwsA(isA<FormatException>()
          .having((e) => e.message, 'decoder type', contains('NoSuchMethodError'))
          .having((e) => e.toString(), 'transport error', isNot(contains('private@example.com')))),
    );
    expect(log.failures.map((failure) => failure.$1), [contains('NoSuchMethodError'), contains('TypeError')]);
    expect(handler.groups, isEmpty);
  });

  test('chat decode warnings omit string participant addresses when a later chat succeeds', () async {
    const address = 'private@example.com';
    await handler.handleSocketEvent('participant-added', {
      'chats': [
        {'guid': 'first', 'participants': [address]},
        {'guid': 'second'},
      ],
    });
    expect(handler.groups, ['second']);
    expect(log.messages.join(), isNot(contains(address)));
    expect(log.failures.single.$1, contains('NoSuchMethodError'));
    expect(log.failures.single.$2.toString(), contains('Chat.fromMap'));
  });

  test('message and participant events skip unusable chats and dispatch the first decodable chat', () async {
    for (final event in ['new-message', 'updated-message', 'participant-added']) {
      for (final chats in [
        null,
        'private',
        [],
        [{'guid': 1}],
      ]) {
        await expectLater(handler.handleEvent(event, {'chats': chats}, 'socket'), throwsFormatException);
        expect(log.warnings.last, contains(event));
      }
      await expectLater(
        handler.handleEvent(event, {
          'chats': [{'guid': 'private', 'dateDeleted': 8640000000000001}],
        }, 'socket'),
        throwsA(isA<FormatException>()
            .having((e) => e.toString(), 'transport error', isNot(contains('8640000000000001')))),
      );
      await handler.handleEvent(event, {
        'guid': 'message',
        'chats': [
          null,
          {},
          {'guid': 'private', 'participants': 3},
          {'guid': 'private', 'dateDeleted': 8640000000000001},
          {'guid': 'chat'},
          {'guid': 'later'},
        ],
      }, 'socket');
    }
    expect(handler.groups, ['chat']);
    expect(incoming.received.map((e) => e.chat.guid), ['chat', 'chat']);
    expect(incoming.received.map((e) => e.type), [MessageEventType.newMessage, MessageEventType.updatedMessage]);
    expect(log.failures.where((failure) => failure.$1.toString().contains('TypeError')), hasLength(3));
    expect(log.messages.join(), isNot(contains('private')));
  });
}
