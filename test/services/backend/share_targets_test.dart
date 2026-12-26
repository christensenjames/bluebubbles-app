import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/intents_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_database.dart';

void main() {
  setUpAll(openTestDatabase);
  setUp(Database.reset);

  test('only live conversations are eligible for shortcuts', () {
    final chat = Chat(guid: 'chat');
    Database.chats.put(chat);
    expect(IntentsService.findActiveChat('chat')?.id, chat.id);
    Database.chats.put(chat..dateDeleted = DateTime.utc(2026));
    expect(IntentsService.findActiveChat('chat'), isNull);
    Database.chats.remove(chat.id!);
    expect(IntentsService.findActiveChat('chat'), isNull);
  });

  test('a missing shortcut opens the recipient picker with shared text', () async {
    final intents = _RecordingIntents();
    await intents.openChat('gone', text: 'shared text', isInitialIntent: true);
    expect(intents.sharedText, 'shared text');
  });

  test('a soft-deleted shortcut preserves a file-only share but ignores launcher taps', () async {
    Database.chats.put(Chat(guid: 'deleted', dateDeleted: DateTime.utc(2026)));
    final intents = _RecordingIntents();
    await intents.openChat('deleted', isInitialIntent: false);
    expect(intents.sharedFiles, isNull);
    final file = PlatformFile(name: 'photo.jpg', size: 42, path: '/shared/photo.jpg');
    await intents.openChat('deleted', attachments: [file], isInitialIntent: false);
    expect(intents.sharedFiles, [file]);
  });
}

class _RecordingIntents extends IntentsService {
  String? sharedText;
  List<PlatformFile>? sharedFiles;

  @override
  Future<void> openChat(String? guid,
      {String? text, List<PlatformFile> attachments = const [], required bool isInitialIntent}) async {
    if (guid != null) {
      return super.openChat(guid, text: text, attachments: attachments, isInitialIntent: isInitialIntent);
    }
    sharedText = text;
    sharedFiles = attachments;
  }
}
