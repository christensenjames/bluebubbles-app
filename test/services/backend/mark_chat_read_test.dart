import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_handlers.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await openTestDatabase();
    Database.initComplete.complete();
  });
  setUp(Database.reset);

  Future<bool> markRead() => MethodChannelHandlers(MethodChannelService()).handle(
        const MethodCall('MarkChatRead'),
        {'chatGuid': 'chat'},
      );

  test('Mark Read finishes without restoring a notification for a permanently deleted chat', () async {
    final id = Database.chats.put(Chat(guid: 'chat'));
    Database.chats.remove(id);

    expect(await markRead(), isTrue);
    expect(Chat.findOne(guid: 'chat'), isNull);
  });

  test('Mark Read finishes without changing a soft-deleted chat', () async {
    Database.chats.put(Chat(guid: 'chat', dateDeleted: DateTime.utc(2026), hasUnreadMessage: true));

    expect(await markRead(), isTrue);
    final chat = Chat.findOne(guid: 'chat')!;
    expect(chat.dateDeleted, isNotNull);
    expect(chat.hasUnreadMessage, isTrue);
  });
}
