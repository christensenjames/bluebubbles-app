import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/actions/chat_actions.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../helpers/test_database.dart';

void main() {
  setUpAll(openTestDatabase);
  setUp(Database.reset);

  test('purging a chat keeps participants in both restorable and live chats', () async {
    final restorable = Handle(address: 'restorable@example.com');
    final live = Handle(address: 'live@example.com');
    final unique = Handle(address: 'unique@example.com');
    Database.handles.putMany([restorable, live, unique]);
    final target = Chat(guid: 'target')..handles.addAll([restorable, live, unique]);
    final deleted = Chat(guid: 'deleted', dateDeleted: DateTime.utc(2025))..handles.add(restorable);
    final active = Chat(guid: 'active')..handles.add(live);
    Database.chats.putMany([target, deleted, active]);

    await ChatActions.deleteChat({'chatId': target.id, 'attachmentsPath': '', 'deleteHandles': true});

    expect(Database.chats.get(target.id!), isNull);
    expect(Database.handles.get(unique.id!), isNull);
    expect(Database.chats.get(deleted.id!)!.handles.single.address, restorable.address);
    expect(Database.chats.get(active.id!)!.handles.single.address, live.address);
  });

  test('deleting without participant cleanup keeps even the last reference’s handle', () async {
    final handle = Handle(address: 'participant@example.com');
    Database.handles.put(handle);
    final chat = Chat(guid: 'target')..handles.add(handle);
    Database.chats.put(chat);

    await ChatActions.deleteChat({'chatId': chat.id, 'attachmentsPath': '', 'deleteHandles': false});

    expect(Database.chats.get(chat.id!), isNull);
    expect(Database.handles.get(handle.id!)!.address, handle.address);
  });
}
