import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/backend/incoming_message_handler.dart';
import 'package:bluebubbles/services/backend/settings/settings_service.dart';
import 'package:bluebubbles/services/backend_ui_interop/event_dispatcher.dart';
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

void main() {
  setUpAll(openTestDatabase);

  test('a stale update dispatches the stored error to the open chat, event and latest preview', () async {
    isolateNameOverride = 'main';
    addTearDown(() => isolateNameOverride = null);
    final chat = Chat(guid: 'chat');
    final stored = Message(guid: 'message', text: 'hello', dateCreated: DateTime.utc(2025), error: 42);
    Database.messages.put(stored);
    final chats = _Chats()..headless = true;
    chats.chatStates[chat.guid] = _Preview()..latestMessage.value = stored;
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    GetIt.I.registerSingleton<ChatsService>(chats);
    GetIt.I.registerSingleton<EventDispatcher>(EventDispatcher());
    addTearDown(EventDispatcherSvc.close);
    final updates = <int?>[];
    final service = MessagesService(chat.guid)
      ..updateFunc = (Message message, {String? oldGuid}) => updates.add(message.error);
    service.struct.addMessages([stored]);
    Get.put(service, tag: chat.guid);
    addTearDown(() => Get.delete<MessagesService>(tag: chat.guid, force: true));
    final handler = IncomingMessageHandler.forTest(
      hydrateChat: (chat, message) async => chat,
      saveMessage: (chat, message, attachments) => throw StateError('unexpected new message'),
    );
    addTearDown(handler.dispose);
    final event = EventDispatcherSvc.stream.firstWhere((event) => event.type == 'updated-message');
    await handler.handle(IncomingPayload(
      type: MessageEventType.updatedMessage,
      source: MessageSource.socket,
      chat: chat,
      message: Message(guid: stored.guid, text: 'hello', dateCreated: DateTime.utc(2024), error: 0),
    ));
    expect(Message.findOne(guid: stored.guid)!.error, 42);
    expect(updates, [42]);
    expect(chats.preview?.error, 42);
    expect(((await event).data['message'] as Message).error, 42);
  });
}
