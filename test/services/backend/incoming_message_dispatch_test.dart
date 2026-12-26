import 'dart:async';

import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/backend/actions/message_actions.dart';
import 'package:bluebubbles/services/backend/incoming_message_handler.dart';
import 'package:bluebubbles/services/backend/outgoing_message_handler.dart';
import 'package:bluebubbles/services/backend/settings/settings_service.dart';
import 'package:bluebubbles/services/backend_ui_interop/event_dispatcher.dart';
import 'package:bluebubbles/services/isolates/global_isolate.dart';
import 'package:bluebubbles/services/ui/chat/chats_service.dart';
import 'package:bluebubbles/services/ui/message/messages_service.dart';
import 'package:flutter_test/flutter_test.dart' hide EventDispatcher;
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

import '../../helpers/test_database.dart';

class _Preview extends Fake implements ChatState {
  @override
  final Rxn<Message> latestMessage = Rxn<Message>();
}

class _Chats extends ChatsService {
  Message? preview;

  @override
  void updateChatLatestMessage(String chatGuid, Message message,
      {bool allowOlder = false, bool repositionImmediate = true, bool markReadIfFromMe = false}) {
    preview = message;
  }
}

class _SwapIsolate extends Fake implements GlobalIsolate {
  _SwapIsolate(this.onReplace);

  final Future<int> Function(dynamic) onReplace;

  @override
  Future<T> send<T>(IsolateRequestType type, {dynamic input, Duration? customTimeout}) async {
    if (type != IsolateRequestType.replaceMessage) throw StateError('Unexpected request: $type');
    return (await onReplace(input)) as T;
  }
}

void main() {
  setUpAll(openTestDatabase);

  final chat = Chat(guid: 'chat');
  late _Chats chats;
  late IncomingMessageHandler handler;
  late MessagesService service;
  final updates = <Message>[];

  setUp(() {
    Database.reset();
    updates.clear();
    GetIt.I.pushNewScope();
    addTearDown(() => GetIt.I.popScope());
    isolateNameOverride = 'main';
    addTearDown(() => isolateNameOverride = null);
    chats = _Chats()..headless = true;
    chats.chatStates[chat.guid] = _Preview();
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    GetIt.I.registerSingleton<ChatsService>(chats);
    GetIt.I.registerSingleton<EventDispatcher>(EventDispatcher());
    addTearDown(EventDispatcherSvc.close);
    service = MessagesService(chat.guid)
      ..updateFunc = (Message message, {String? oldGuid}) => updates.add(message);
    Get.put(service, tag: chat.guid);
    addTearDown(() => Get.delete<MessagesService>(tag: chat.guid, force: true));
    handler = IncomingMessageHandler.forTest(
      hydrateChat: (chat, message) async => chat,
      saveMessage: (chat, message, attachments) => throw StateError('unexpected new message'),
    );
    addTearDown(handler.dispose);
  });

  void show(Message stored) {
    Database.messages.put(stored);
    chats.chatStates[chat.guid]!.latestMessage.value = stored;
    service.struct.addMessages([stored]);
  }

  test('a stale update dispatches the stored error to the open chat, event and latest preview', () async {
    final stored = Message(guid: 'message', text: 'hello', dateCreated: DateTime.utc(2025), error: 42);
    show(stored);
    final event = EventDispatcherSvc.stream.firstWhere((event) => event.type == 'updated-message');
    await handler.handle(IncomingPayload(
      type: MessageEventType.updatedMessage,
      source: MessageSource.socket,
      chat: chat,
      message: Message(guid: stored.guid, text: 'hello', dateCreated: DateTime.utc(2024), error: 0),
    ));
    expect(Message.findOne(guid: stored.guid)!.error, 42);
    expect(updates.single.error, 42);
    expect(chats.preview?.error, 42);
    expect(((await event).data['message'] as Message).error, 42);
  });

  Future<void> confirmSend() => handler.handle(IncomingPayload(
        type: MessageEventType.newMessage,
        source: MessageSource.socket,
        chat: chat,
        tempGuid: 'temp-send',
        message: Message(guid: 'confirmed', text: 'hello', dateCreated: DateTime.utc(2025)),
      ));

  test('an echo missing isFromMe leaves the HTTP failure to fail the send', () async {
    show(Message(guid: 'temp-send', text: 'hello', dateCreated: DateTime.utc(2025)));
    final outgoing = OutgoingMessageHandler();
    GetIt.I.registerSingleton<OutgoingMessageHandler>(outgoing);
    final http = Completer<Map<String, dynamic>>();
    Object? sendError;
    final send = outgoing.sendWithRaceForTesting(
      tempGuid: 'temp-send',
      chat: chat,
      httpCall: () => http.future,
      onSuccess: (_) async => fail('unexpected HTTP success'),
      onError: (error, _) async {
        sendError = error;
      },
    );

    await handler.handle(IncomingPayload(
      type: MessageEventType.newMessage,
      source: MessageSource.socket,
      chat: chat,
      tempGuid: 'temp-send',
      message: Message.fromMap({'guid': 'confirmed', 'text': 'hello'}),
    ));

    final failure = StateError('HTTP failed');
    final assertion = expectLater(send, throwsA(same(failure)));
    http.completeError(failure);
    await assertion;
    expect(sendError, same(failure));
    expect(Message.findOne(guid: 'temp-send'), isNotNull);
    expect(updates, isEmpty);
  });

  test('a failed outgoing swap is reconciled on the same row without losing a newer attachment', () async {
    final stored = Message(guid: 'temp-send', text: 'hello', dateCreated: DateTime.utc(2025));
    show(stored);
    var first = true;
    GetIt.I.registerSingleton<GlobalIsolate>(_SwapIsolate((data) async {
      if (!first) return MessageActions.replaceMessage(data);
      first = false;
      Database.attachments.put(Attachment(guid: 'newer')..message.target = stored);
      return stored.id!;
    }));

    await confirmSend();

    expect(Message.findOne(guid: 'temp-send'), isNull);
    expect(Message.findOne(guid: 'confirmed')?.id, stored.id);
    expect(updates.single.dbAttachments.single.guid, 'newer');
    expect(service.struct.getMessage('confirmed')?.isSending, isFalse);
    expect(chats.preview?.guid, 'confirmed');
  });

  test('a failed swap keeps the pending row and UI aligned until a later echo reconciles them', () async {
    final stored = Message(guid: 'temp-send', text: 'hello', dateCreated: DateTime.utc(2025));
    show(stored);
    var writable = false;
    GetIt.I.registerSingleton<GlobalIsolate>(_SwapIsolate((data) async {
      if (!writable) throw StateError('write failed');
      return MessageActions.replaceMessage(data);
    }));

    await confirmSend();

    expect(Message.findOne(guid: 'temp-send')?.id, stored.id);
    expect(Message.findOne(guid: 'confirmed'), isNull);
    expect(service.struct.getMessage('temp-send')?.isSending, isTrue);
    expect(updates, isEmpty);
    expect(chats.preview, isNull);

    writable = true;
    await confirmSend();

    expect(Message.findOne(guid: 'temp-send'), isNull);
    expect(Message.findOne(guid: 'confirmed')?.id, stored.id);
    expect(updates.single.guid, 'confirmed');
    expect(service.struct.getMessage('temp-send'), isNull);
    expect(chats.preview?.isSending, isFalse);
  });

  test('a soft-deleted send is confirmed under its real GUID without restoring the bubble', () async {
    final deleted = DateTime.utc(2025, 1, 2);
    final stored = Message(guid: 'temp-send', text: 'hello', dateCreated: DateTime.utc(2025), dateDeleted: deleted);
    Database.messages.put(stored);
    final sent = Completer<void>();
    final outgoing = OutgoingMessageHandler()..registerSendProgressTracker('temp-send', chat, sent);
    GetIt.I.registerSingleton<OutgoingMessageHandler>(outgoing);
    var first = true;
    GetIt.I.registerSingleton<GlobalIsolate>(_SwapIsolate((data) async {
      if (!first) return MessageActions.replaceMessage(data);
      first = false;
      return stored.id!;
    }));

    await confirmSend();

    expect(sent.isCompleted, isTrue);
    expect(Message.findOne(guid: 'temp-send'), isNull);
    final confirmed = Message.findOne(guid: 'confirmed')!;
    expect(confirmed.id, stored.id);
    expect(confirmed.dateDeleted?.toUtc(), deleted);

    await handler.handle(IncomingPayload(
      type: MessageEventType.updatedMessage,
      source: MessageSource.socket,
      chat: chat,
      message: Message(guid: 'confirmed', text: 'hello', dateCreated: DateTime.utc(2025)),
    ));
    expect(service.struct.getMessage('confirmed'), isNull);
    expect(updates, isEmpty);
    expect(chats.preview, isNull);
  });

  test('a send deleted during confirmation is not added back to the open chat', () async {
    final stored = Message(guid: 'temp-send', text: 'hello', dateCreated: DateTime.utc(2025));
    show(stored);
    GetIt.I.registerSingleton<GlobalIsolate>(_SwapIsolate((_) async {
      Database.messages.remove(stored.id!);
      return stored.id!;
    }));

    await confirmSend();

    expect(Message.findOne(guid: 'confirmed'), isNull);
    expect(service.struct.getMessage('confirmed'), isNull);
    expect(updates, isEmpty);
    expect(chats.preview, isNull);
  });
}
