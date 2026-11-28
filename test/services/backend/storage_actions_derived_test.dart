import 'dart:io';

import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/actions/storage_actions.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../helpers/test_database.dart';

void main() {
  late Directory dir;

  setUpAll(openTestDatabase);

  setUp(() {
    Database.reset();
    dir = Directory.systemTemp.createTempSync('storage_derived_');
  });

  tearDown(() {
    dir.deleteSync(recursive: true);
  });

  /// Deletes thumbnails and conversions from an attachment folder holding [names]; returns the names left.
  Future<Set<String>> deleteDerived(List<String> names) async {
    final message = Message(guid: 'msg-1', text: 'msg', dateCreated: DateTime.utc(2025));
    Database.messages.put(message);
    Database.attachments.put(Attachment(guid: 'att-1')..message.target = message);
    final folder = Directory(p.join(dir.path, 'att-1'))..createSync();
    for (final name in names) {
      File(p.join(folder.path, name)).writeAsStringSync(name);
    }

    await StorageActions.deleteAttachments({
      'ageFilter': 'all',
      'segments': ['thumbnailsAndConversions'],
      'attachmentsPath': dir.path,
    });

    return {for (final f in folder.listSync().whereType<File>()) p.basename(f.path)};
  }

  test('received attachment named notes.unprobed alone in its folder is an original', () async {
    expect(await deleteDerived(['notes.unprobed']), {'notes.unprobed'});
  });

  test('clip.mov.v2.unprobed beside clip.mov is derived and clip.mov is not', () async {
    expect(await deleteDerived(['clip.mov', 'clip.mov.v2.unprobed']), {'clip.mov'});
  });

  test('.v2.unprobed name without its source sibling is an original', () async {
    expect(await deleteDerived(['clip.mov.v2.unprobed']), {'clip.mov.v2.unprobed'});
  });

  test('plain .unprobed name is not derived even beside its stripped base', () async {
    expect(await deleteDerived(['notes', 'notes.unprobed']), {'notes', 'notes.unprobed'});
  });
}
