import 'dart:async';
import 'dart:typed_data';

import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_service.dart';
import 'package:bluebubbles/services/backend/notifications/notifications_service.dart';
import 'package:bluebubbles/services/network/method_channel_actions.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../../helpers/test_database.dart';

class _MethodChannel extends MethodChannelService {
  final calls = <String>[];
  final arguments = <dynamic>[];
  Completer<void>? posting;
  Completer<void>? release;

  @override
  Future<dynamic> invokeMethod(String method, [dynamic args]) async {
    calls.add(method);
    arguments.add(args);
    if (method == 'create-incoming-message-notification' && posting != null) {
      posting!.complete();
      await release!.future;
    }
  }
}

void main() {
  late _MethodChannel channel;
  late Chat chat;
  final notifications = NotificationsService();
  final message = Message(guid: 'message', dateCreated: DateTime(2026));

  setUpAll(() async {
    await openTestDatabase();
  });

  setUp(() {
    Database.reset();
    chat = Chat(guid: 'iMessage;-;friend@example.com');
    chat.id = Database.chats.put(chat);
    channel = _MethodChannel();
    channel.actions = MethodChannelActions(channel);
    GetIt.I.registerSingleton<MethodChannelService>(channel);
  });

  tearDown(() => GetIt.I.unregister<MethodChannelService>());

  Future<void> post() => notifications.postIncomingMessageNotification(
        chat: chat,
        message: message,
        title: 'Friend',
        text: 'Hello',
        contactName: 'Friend',
        chatIcon: Uint8List(0),
        contactIcon: Uint8List(0),
        showReactionAction: false,
        reactionType: 'like',
      );

  test('posts a prepared notification for an active chat', () async {
    await post();
    expect(channel.calls, ['create-incoming-message-notification']);
  });

  test('does not post when the chat is deleted during preparation', () async {
    final prepared = Completer<void>();
    final pending = prepared.future.then((_) => post());
    chat.dateDeleted = DateTime.now();
    Database.chats.put(chat);
    prepared.complete();
    await pending;
    expect(channel.calls, isEmpty);
  });

  test('removes a notification and shortcut when deletion races with native posting', () async {
    channel.posting = Completer<void>();
    channel.release = Completer<void>();
    final pending = post();
    await channel.posting!.future;
    chat.dateDeleted = DateTime.now();
    Database.chats.put(chat);
    channel.release!.complete();
    await pending;
    expect(channel.calls, [
      'create-incoming-message-notification',
      'remove-share-targets',
      'delete-notification',
    ]);
    expect(channel.arguments[1]['guids'], [chat.guid]);
    expect(channel.arguments[2]['notification_id'], chat.id);
  });

  test('does not remove the shortcut for a replacement chat', () async {
    channel.posting = Completer<void>();
    channel.release = Completer<void>();
    final pending = post();
    await channel.posting!.future;
    Database.chats.remove(chat.id!);
    final replacement = Chat(guid: chat.guid);
    replacement.id = Database.chats.put(replacement);
    channel.release!.complete();
    await pending;
    expect(channel.calls, ['create-incoming-message-notification', 'delete-notification']);
    expect(channel.arguments.last['notification_id'], chat.id);
  });
}
