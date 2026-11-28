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

  final created = DateTime.utc(2024);
  final edited = DateTime.utc(2025);

  test('conditional replacement keeps an intervening newer edit', () async {
    final stored = Message(guid: 'message', text: 'edited', dateCreated: created, dateEdited: edited, error: 1);
    Database.messages.put(stored);
    final older = Message(guid: 'message', text: 'old', dateCreated: created, country: 'US');

    final result = await Message.replaceMessage('message', older, onlyIfShouldReplace: true);

    expect(result.id, stored.id);
    expect(result.text, 'edited');
    expect(result.dateEdited!.millisecondsSinceEpoch, edited.millisecondsSinceEpoch);
    expect(result.error, 1);
    expect(result.country, isNull);
    expect(Database.messages.get(stored.id!)!.text, 'edited');
  });

  test('conditional replacement writes an equal-date gap fill', () async {
    final stored = Message(guid: 'message', text: 'text', dateCreated: created);
    Database.messages.put(stored);
    final fuller = Message(guid: 'message', text: 'text', dateCreated: created, country: 'US');

    final result = await Message.replaceMessage('message', fuller, onlyIfShouldReplace: true);

    expect(result.country, 'US');
    expect(Database.messages.get(stored.id!)!.country, 'US');
  });

  test('incoming relink preserves newer receipt and error fields', () async {
    final stored = Message(guid: 'message', text: 'new', dateCreated: created, dateEdited: edited, error: 1);
    Database.messages.put(stored);
    final older = Message(guid: 'message', text: 'old', dateCreated: created, associatedMessageGuid: 'first');

    final result = await Message.replaceMessage('message', older, onlyIfShouldReplace: true, allowRelink: true);

    expect(result.text, 'new');
    expect(result.error, 1);
    expect(result.dateEdited!.millisecondsSinceEpoch, edited.millisecondsSinceEpoch);
    expect(result.associatedMessageGuid, 'first');
  });

  test('replacement remains unconditional by default', () async {
    final stored = Message(guid: 'message', text: 'edited', dateCreated: created, dateEdited: edited);
    Database.messages.put(stored);
    final older = Message(guid: 'message', text: 'old', dateCreated: created);

    final result = await Message.replaceMessage('message', older);

    expect(result.text, 'old');
  });
}
