import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/test_database.dart';

void main() {
  setUpAll(() async {
    await openTestDatabase();
    isIsolateOverride = true;
  });
  setUp(Database.reset);

  test('draft save preserves the sync baseline until an empty clear is acknowledged', () async {
    final initial = Chat(guid: 'chat', textFieldAttachments: ['/local/photo.png'], textFieldSyncedAt: 100);
    final id = Database.chats.put(initial);
    final chat = Database.chats.get(id)!;
    chat.textFieldText = 'new draft';
    chat.textFieldRuns = '[{"range":[0,3]}]';
    chat.textFieldPendingSync = true;
    await chat.saveAsync(updateTextFieldText: true);

    final pending = Database.chats.get(id)!;
    expect(pending.textFieldText, 'new draft');
    expect(pending.textFieldRuns, '[{"range":[0,3]}]');
    expect(pending.textFieldPendingSync, isTrue);
    expect(pending.textFieldSyncedAt, 100);
    expect(pending.textFieldAttachments, ['/local/photo.png']);

    pending.textFieldText = null;
    pending.textFieldRuns = null;
    await pending.saveAsync(updateTextFieldText: true);
    final pendingClear = Database.chats.get(id)!;
    expect(pendingClear.textFieldText, isNull);
    expect(pendingClear.textFieldRuns, isNull);
    expect(pendingClear.textFieldPendingSync, isTrue);
    expect(pendingClear.textFieldSyncedAt, 100);

    pendingClear.textFieldPendingSync = false;
    pendingClear.textFieldSyncedAt = 101;
    await pendingClear.saveAsync(updateTextFieldText: true);
    final acknowledged = Database.chats.get(id)!;
    expect(acknowledged.textFieldPendingSync, isFalse);
    expect(acknowledged.textFieldSyncedAt, 101);
  });
}
