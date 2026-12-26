import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/actions/contact_v2_actions.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a local number must match the entire area code and subscriber number', () {
    final phones = PhoneHandleIndex()
      ..add(Handle(address: '+15551234567'))
      ..add(Handle(address: '+16551234567'))
      ..add(Handle(address: '+13051234567'))
      ..add(Handle(address: '3051234567'));
    expect(phones.matches(ContactV2.normalizePhoneNumber('(555) 123-4567')).single.address, '+15551234567');
    expect(phones.matches('1234567'), isEmpty);
  });

  test('explicit country codes cannot match through a common national number or formatted alias', () {
    final phones = PhoneHandleIndex()
      ..add(Handle(address: '+4412125550100', formattedAddress: '212 555 0100'))
      ..add(Handle(address: '+442079460018'));
    expect(phones.matches('+12125550100'), isEmpty);
    expect(phones.matches('+12079460018'), isEmpty);
  });

  test('UK trunk prefixes and eight-digit Hong Kong numbers match without dropping local digits', () {
    final phones = PhoneHandleIndex()
      ..add(Handle(address: '+44 20 7946 0018'))
      ..add(Handle(address: '+852 2123 4567'));
    expect(phones.matches('02079460018').single.address, '+44 20 7946 0018');
    expect(phones.matches('2079460018').single.address, '+44 20 7946 0018');
    expect(phones.matches('21234567').single.address, '+852 2123 4567');
    expect(phones.matches('31234567'), isEmpty);
  });

  test('international contacts with a trunk marker or 00 prefix retain the country and full area code', () {
    final phones = PhoneHandleIndex()
      ..add(Handle(address: '+442079460018'))
      ..add(Handle(address: '+12079460018'))
      ..add(Handle(address: '+442879460018'));
    for (final contact in ['+44 (0)20 7946 0018', '0044 20 7946 0018', '0044 (0)20 7946 0018']) {
      expect(phones.matches(ContactV2.normalizePhoneNumber(contact)).single.address, '+442079460018');
    }
  });

  test('noncanonical international handles share the same full-number key', () {
    final phones = PhoneHandleIndex()
      ..add(Handle(address: '0044 20 7946 0018'))
      ..add(Handle(address: '+44 (0)20 7946 0018'));
    expect(phones.matches('+442079460018').map((h) => h.address),
        unorderedEquals(['0044 20 7946 0018', '+44 (0)20 7946 0018']));
    expect(phones.matches('+12079460018'), isEmpty);
  });

  test('international contacts match complete local handles and numbers missing just the plus', () {
    final phones = PhoneHandleIndex()
      ..add(Handle(address: '020 7946 0018'))
      ..add(Handle(address: '442079460018'))
      ..add(Handle(address: '020 8946 0018'));
    expect(phones.matches('+442079460018').map((h) => h.address), unorderedEquals(['020 7946 0018', '442079460018']));
  });

  test('a shared local handle matches neither international contact but unique forms still match', () {
    final phones = PhoneHandleIndex()
      ..add(Handle(address: '2079460018'))
      ..add(Handle(address: '02079460018'))
      ..add(Handle(address: '+12079460018'))
      ..addContactNumber('+442079460018')
      ..addContactNumber('+12079460018')
      ..addContactNumber('00442079460018');
    expect(phones.matches('+442079460018').single.address, '02079460018');
    expect(phones.matches('+12079460018').single.address, '+12079460018');
    expect(phones.matches('2079460018').map((h) => h.address), contains('2079460018'));
  });

  test('known regions link complete national forms without a plus sign', () {
    final phones = PhoneHandleIndex()
      ..add(Handle(address: '16502530000', country: 'us'))
      ..add(Handle(address: '02079460018', country: 'GB'))
      ..add(Handle(address: '16502530001'));
    expect(phones.matches(ContactV2.normalizePhoneNumber('(650) 253-0000')).single.address, '16502530000');
    expect(phones.matches('16502530000').single.address, '16502530000');
    expect(phones.matches('442079460018').single.address, '02079460018');
    expect(phones.matches('6502530001'), isEmpty);
    expect(phones.matches('+12079460018'), isEmpty);
  });

  test('region-known numbers still reject ambiguous national matches', () {
    final phones = PhoneHandleIndex()
      ..add(Handle(address: '442079460018', country: 'GB'))
      ..add(Handle(address: '+12079460018'));
    expect(phones.matches('2079460018'), isEmpty);
    expect(phones.matches('+442079460018').single.address, '442079460018');
  });

  test('an ambiguous national number cannot identify a country, but explicit numbers still match', () {
    final phones = PhoneHandleIndex()
      ..add(Handle(address: '+442079460018'))
      ..add(Handle(address: '+12079460018'));
    expect(phones.matches('2079460018'), isEmpty);
    expect(phones.matches('+442079460018').single.address, '+442079460018');
  });

  test('short codes match in full only', () {
    final index = PhoneHandleIndex()..add(Handle(address: '12345'));
    expect(index.matches('12345').single.address, '12345');
    expect(index.matches('22345'), isEmpty);
    expect(index.matches('345'), isEmpty);
  });
}
