import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final cases = <String, String?>{
    'Émile Zola': 'ÉZ',
    'Łucja Żak': 'ŁŻ',
    'Иван Петров': 'ИП',
    '张伟': '张',
    'john smith': 'JS',
    'dana': 'D',
    '👩🏽‍💻': null,
    '123': null,
    '': null,
    'e\u0301mile Zola': 'E\u0301Z',
    '🦊 Fox': 'F',
    'Aleksandra Wiśniewska-Kowalczyk': 'AW',
  };

  for (final entry in cases.entries) {
    test('contact initials for ${entry.key}', () {
      final contact = ContactV2(displayName: entry.key, nativeContactId: 'test');
      expect(contact.initials, entry.value);
    });
  }

  test('structured names use whole letter graphemes', () {
    final contact = ContactV2(displayName: '', nativeContactId: 'test', firstName: 'e\u0301mile', lastName: 'Żak');
    expect(contact.initials, 'E\u0301Ż');
    expect('👩🏽‍💻'.firstAlpha, isNull);
  });
}
