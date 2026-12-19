import 'dart:async';

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/settings/settings_service.dart';
import 'package:bluebubbles/services/network/firebase/firebase_database_service.dart';
import 'package:firebase_dart/firebase_dart.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../../helpers/test_database.dart';

class _Lookup extends FirebaseDatabaseService {
  final reads = StreamController<(FirebaseApp, Completer<String?>)>.broadcast();

  @override
  Future<String?> readServerUrl(FirebaseApp app) {
    final result = Completer<String?>();
    reads.add((app, result));
    return result.future;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final service = _Lookup();
  setUpAll(() {
    registerTestLogger();
    service.onInit();
  });
  tearDownAll(service.reads.close);
  tearDown(() => GetIt.I.unregister<SettingsService>());

  test('desktop restart targets the configured database before URL lookup and after switching projects', () async {
    final data = FCMData(
      projectID: 'alpha',
      applicationID: 'app',
      apiKey: 'key',
      firebaseURL: 'https://alpha.firebaseio.com',
    );
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..fcmData = data);

    final first = await service.currentDatabase();
    expect(first.app.options.projectId, 'alpha');
    expect(first.databaseURL, 'https://alpha.firebaseio.com');
    data.projectID = 'beta';
    data.firebaseURL = 'https://beta.firebaseio.com';
    final second = await service.currentDatabase();
    expect(second.app.options.projectId, 'beta');
    expect(second.databaseURL, 'https://beta.firebaseio.com');
  });

  test('desktop lookups use the current project and discard late project and address results', () async {
    final settings = Settings()
      ..finishedSetup.value = true
      ..serverAddress.value = 'https://first.example'
      ..serverCertificateFingerprint.value = 'pinned';
    final data = FCMData(
      projectID: 'first',
      applicationID: 'app',
      apiKey: 'key',
      storageBucket: 'bucket',
      clientID: 'id',
      firebaseURL: 'https://first.firebaseio.com',
    );
    GetIt.I.registerSingleton<SettingsService>(SettingsService()
      ..settings = settings
      ..fcmData = data);
    final firstRead = service.reads.stream.first;
    final first = service.fetchNewUrl();
    final (firstApp, firstResult) = await firstRead.timeout(const Duration(seconds: 5));
    expect(firstApp.options.projectId, 'first');
    expect((await service.currentDatabase()).app, same(firstApp));
    data.projectID = 'second';
    final secondRead = service.reads.stream.first;
    final second = service.fetchNewUrl();
    final (secondApp, secondResult) = await secondRead.timeout(const Duration(seconds: 5));
    expect(secondApp.options.projectId, 'second');
    firstResult.complete('https://obsolete.example');
    expect(await first, isNull);
    expect(settings.serverCertificateFingerprint.value, 'pinned');
    settings.serverAddress.value = 'https://manual.example';
    secondResult.complete('https://second.example');
    expect(await second, isNull);
    expect(settings.serverAddress.value, 'https://manual.example');
    expect(settings.serverCertificateFingerprint.value, 'pinned');
  });
}
