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

    test('allows a normal file in shared storage', () {
      expect(isPrivate('/storage/emulated/0/Download/x.jpg'), isFalse);
    });
  });
}
