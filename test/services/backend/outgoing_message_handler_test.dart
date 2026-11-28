import 'dart:async';

import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/backend/outgoing_message_handler.dart';
import 'package:bluebubbles/services/backend/settings/settings_service.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:bluebubbles/services/network/http_service.dart';
import 'package:bluebubbles/services/ui/chat/chats_service.dart';
import 'package:bluebubbles/services/ui/message/messages_service.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Response;
import 'package:get_it/get_it.dart';

import '../../helpers/test_database.dart';

void main() {
  setUpAll(() async {
    await openTestDatabase();
    isIsolateOverride = true;
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    GetIt.I.registerSingleton<ChatsService>(ChatsService());
    final http = HttpService()
      ..originOverride = 'http://localhost'
      ..dio = Dio();
    http.message = MessageApi(http);
    GetIt.I.registerSingleton<HttpService>(http);
  });
  setUp(() {
    Database.reset();
    GetIt.I<HttpService>().dio.interceptors.clear();
  });
  tearDown(() => Get.delete<MessagesService>(tag: 'chat-guid', force: true));

  test('missing temp message saves the replacement with its chat', () async {
    final chat = Chat(guid: 'chat-guid');
    Database.chats.put(chat);
    final replacement = Message.fromMap({'guid': 'real-guid'});

    await OutgoingMessageHandler.swapOutgoingMessage(chat, 'temp-guid', replacement);

    expect(Message.findOne(guid: 'real-guid')!.chat.target!.guid, 'chat-guid');
    expect(Message.findOne(guid: 'temp-guid'), isNull);
  });

  test('existing temp message is renamed and keeps its chat', () async {
    final chat = Chat(guid: 'chat-guid');
    Database.chats.put(chat);
    Message.fromMap({'guid': 'temp-guid'}).save(chat: chat);
    final replacement = Message.fromMap({'guid': 'real-guid'});

    await OutgoingMessageHandler.swapOutgoingMessage(chat, 'temp-guid', replacement);

    expect(Message.findOne(guid: 'real-guid')!.chat.target!.guid, 'chat-guid');
    expect(Message.findOne(guid: 'temp-guid'), isNull);
  });

  for (final realVisible in [false, true]) {
    test('HTTP gap fill reconciles socket row with ${realVisible ? 'both bubbles' : 'temp bubble only'}', () async {
      final chat = Chat(guid: 'chat-guid');
      Database.chats.put(chat);
      final created = DateTime.utc(2024);
      final temp = Message(guid: 'pending', text: 'hello', dateCreated: created)..save(chat: chat);
      final socket = Message(guid: 'server', text: 'hello', dateCreated: created)..save(chat: chat);
      final response = Message(guid: 'server', text: 'hello', dateCreated: created, attributedBody: [
        AttributedBody(string: 'hello', runs: [
          Run(range: [0, 5], attributes: Attributes(messagePart: 0, rawAttributes: {'__kIMTextBoldAttributeName': 1})),
        ]),
      ]);
      GetIt.I<HttpService>().dio.interceptors.add(InterceptorsWrapper(onRequest: (request, handler) {
        handler.resolve(Response(requestOptions: request, statusCode: 200, data: {'data': response.toMap()}));
      }));

      final updated = Completer<void>();
      final service = MessagesService(chat.guid)
        ..updateFunc = (Message message, {String? oldGuid}) {
          if (!updated.isCompleted) updated.complete();
        }
        ..removeFunc = (Message message) {};
      service.struct.addMessages([temp, if (realVisible) socket]);
      for (final message in [temp, if (realVisible) socket]) {
        service.messageStates[message.guid!] = MessageState(message)..onInit();
      }
      Get.put(service, tag: chat.guid);

      await OutgoingMessageHandler().sendMessage(chat, temp, null, null);
      await updated.future.timeout(const Duration(seconds: 5));

      expect(Message.findOne(guid: 'pending'), isNull);
      expect(Message.findOne(guid: 'server')!.attributedBody.single.runs.single.attributes!.isBold, isTrue);
      expect(service.struct.getMessage('pending'), isNull);
      expect(service.struct.getMessage('server'), isNotNull);
      expect(service.messageStates['server']!.parts.single.runs.single.attributes!.isBold, isTrue);
    });
  }
}
