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

  test('desktop lookups use the current project and discard late project and address results', () async {
    registerTestLogger();
    final settings = Settings()
      ..finishedSetup.value = true
      ..serverAddress.value = 'https://first.example'
      ..serverCertificateFingerprint.value = 'pinned';
    final data = FCMData(projectID: 'first', applicationID: 'app', apiKey: 'key', storageBucket: 'bucket', clientID: 'id');
    GetIt.I.registerSingleton<SettingsService>(SettingsService()
      ..settings = settings
      ..fcmData = data);
    final service = _Lookup()..onInit();
    addTearDown(service.reads.close);
    final firstRead = service.reads.stream.first;
    final first = service.fetchNewUrl();
    final (firstApp, firstResult) = await firstRead.timeout(const Duration(seconds: 5));
    expect(firstApp.options.projectId, 'first');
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
