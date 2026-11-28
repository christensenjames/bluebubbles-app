import 'dart:io';

import 'package:bluebubbles/services/backend/java_dart_interop/intents_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const package = 'com.bluebubbles.messaging';
  const privateRoots = ['/data/user/0/$package', '/data/data/$package'];
  const shareCache = '/data/user/0/$package/cache';

  bool isPrivate(String path) => IntentsService.isPrivateAppFile(path, privateRoots, shareCache);

  group('IntentsService.isPrivateAppFile', () {
    test('rejects a shared_prefs file', () {
      expect(isPrivate('/data/user/0/$package/shared_prefs/FlutterSharedPreferences.xml'), isTrue);
    });

    test('rejects the /data/data alias of the app data directory', () {
      expect(isPrivate('/data/data/$package/shared_prefs/FlutterSharedPreferences.xml'), isTrue);
      expect(isPrivate('/data/data/$package/app_flutter/objectbox/data.mdb'), isTrue);
    });

    test('rejects a path with .. that resolves inside the app data directory', () {
      expect(isPrivate('/storage/emulated/0/../../../data/user/0/$package/shared_prefs/x.xml'), isTrue);
      expect(isPrivate('$shareCache/shared_abc/../../shared_prefs/x.xml'), isTrue);
    });

    test('allows the folder the native side copies content shares into', () {
      expect(isPrivate('$shareCache/shared_Ab12Cd/IMG_0001.jpg'), isFalse);
    });

    test('rejects other cache files that are not share copies', () {
      expect(isPrivate('$shareCache/payloads/secret.json'), isTrue);
      expect(isPrivate('$shareCache/IMG_0001.jpg'), isTrue);
    });

    test('rejects a file named shared_* directly under the cache', () {
      expect(isPrivate('$shareCache/shared_x'), isTrue);
    });

    test('allows a normal file in shared storage', () {
      expect(isPrivate('/storage/emulated/0/Download/x.jpg'), isFalse);
    });

    group('with a real directory tree', () {
      late Directory sandbox;
      late String root;
      late File secret;

      setUp(() {
        sandbox = Directory.systemTemp.createTempSync('intents_shared_path_');
        root = '${sandbox.resolveSymbolicLinksSync()}/data/$package';
        Directory('$root/shared_prefs').createSync(recursive: true);
        Directory('$root/cache/shared_Ab12Cd').createSync(recursive: true);
        Directory('${sandbox.path}/Download').createSync();
        secret = File('$root/shared_prefs/FlutterSharedPreferences.xml')..writeAsStringSync('password');
      });

      tearDown(() => sandbox.deleteSync(recursive: true));

      bool isPrivateInSandbox(String path) =>
          IntentsService.isPrivateAppFile(File(path).resolveSymbolicLinksSync(), [root], '$root/cache');

      test('rejects a symlink outside the app data that points at a private file', () {
        final link = Link('${sandbox.path}/Download/photo.jpg')..createSync(secret.path);

        expect(IntentsService.isPrivateAppFile(link.absolute.path, [root], '$root/cache'), isFalse);
        expect(isPrivateInSandbox(link.path), isTrue);
      });

      test('rejects a symlink inside a shared_* folder that points at a private file', () {
        final link = Link('$root/cache/shared_Ab12Cd/photo.jpg')..createSync(secret.path);

        expect(IntentsService.isPrivateAppFile(link.path, [root], '$root/cache'), isFalse);
        expect(isPrivateInSandbox(link.path), isTrue);
      });

      test('allows a regular file inside a shared_* folder', () {
        final copy = File('$root/cache/shared_Ab12Cd/photo.jpg')..writeAsStringSync('jpeg');

        expect(isPrivateInSandbox(copy.path), isFalse);
      });
    });
  });

  group('IntentsService.isOwnProviderUri', () {
    bool isOwn(String uri, {String packageName = package}) => IntentsService.isOwnProviderUri(uri, packageName);

    test('refuses the app\'s own FileProvider', () {
      expect(isOwn('content://$package.fileprovider/root/data/data/$package/shared_prefs/x.xml'), isTrue);
      expect(isOwn('content://$package.fileprovider/cache/shared_abc/IMG_0001.jpg'), isTrue);
    });

    test('refuses the own FileProvider of every flavor by its own package name', () {
      for (final flavor in ['', '.joel', '.tanay', '.alpha', '.beta']) {
        expect(isOwn('content://$package$flavor.fileprovider/root/x', packageName: '$package$flavor'), isTrue);
      }
    });

    test('refuses spellings of the own authority that Android resolves to the same provider', () {
      expect(isOwn('content://0@$package.fileprovider/root/x'), isTrue);
      expect(isOwn('content://${package.toUpperCase()}.FILEPROVIDER/root/x'), isTrue);
      expect(isOwn('CONTENT://$package.fileprovider/root/x'), isTrue);
      expect(isOwn('content://com.bluebubbles.messaging%2Efileprovider/root/x'), isTrue);
    });

    test('allows another app\'s FileProvider', () {
      expect(isOwn('content://com.whatsapp.fileprovider/shared/x.jpg'), isFalse);
      expect(isOwn('content://$package.beta.fileprovider/root/x'), isFalse);
      expect(isOwn('content://$package.fileprovider.other/root/x'), isFalse);
      expect(isOwn('content://other.example/$package.fileprovider'), isFalse);
    });

    test('allows media and documents authorities', () {
      expect(isOwn('content://media/external/images/media/42'), isFalse);
      expect(isOwn('content://com.android.providers.media.documents/document/image%3A42'), isFalse);
      expect(isOwn('content://com.android.externalstorage.documents/document/primary%3ADownload%2Fx.jpg'), isFalse);
      expect(isOwn('content://com.android.providers.downloads.documents/document/17'), isFalse);
    });

    test('does not treat a file:// URI as a provider URI', () {
      expect(isOwn('file:///storage/emulated/0/Download/x.jpg'), isFalse);
    });
  });
}
