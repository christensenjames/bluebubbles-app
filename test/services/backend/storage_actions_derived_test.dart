import 'dart:io';

import 'package:bluebubbles/services/backend/actions/storage_actions.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('storage_derived_');
  });

  tearDown(() {
    dir.deleteSync(recursive: true);
  });

  List<File> createFiles(List<String> names) {
    return [
      for (final name in names) File(p.join(dir.path, name))..writeAsStringSync(name),
    ];
  }

  test('received attachment named notes.unprobed alone in its folder is an original', () {
    final files = createFiles(['notes.unprobed']);

    expect(StorageActions.isDerived('notes.unprobed', files), isFalse);
  });

  test('clip.mov.v2.unprobed beside clip.mov is derived and clip.mov is not', () {
    final files = createFiles(['clip.mov', 'clip.mov.v2.unprobed']);

    expect(StorageActions.isDerived('clip.mov.v2.unprobed', files), isTrue);
    expect(StorageActions.isDerived('clip.mov', files), isFalse);
  });

  test('.v2.unprobed name without its source sibling is an original', () {
    final files = createFiles(['clip.mov.v2.unprobed']);

    expect(StorageActions.isDerived('clip.mov.v2.unprobed', files), isFalse);
  });

  test('plain .unprobed name is not derived even beside its stripped base', () {
    final files = createFiles(['notes', 'notes.unprobed']);

    expect(StorageActions.isDerived('notes.unprobed', files), isFalse);
  });
}
