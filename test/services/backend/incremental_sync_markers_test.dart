import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/models/server_details.dart';
import 'package:bluebubbles/services/backend/settings/actions/shared_preferences_admin_actions.dart';
import 'package:bluebubbles/services/backend/settings/settings_service.dart';
import 'package:bluebubbles/services/backend/settings/shared_preferences_service.dart';
import 'package:bluebubbles/services/backend/sync/incremental_sync_manager.dart';
import 'package:bluebubbles/services/backend/sync/sync_manager_impl.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:bluebubbles/services/network/http_service.dart';
import 'package:bluebubbles/services/ui/chat/chats_service.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../../helpers/test_database.dart';

const _previousSync = 1700000000000;
const _syncEnd = 1700000600000;
const _previousRowId = 20;
const _address = 'friend@example.com';
const _chatGuid = 'iMessage;-;$_address';

Map<String, dynamic> _row(int rowId, int created, {int? delivered}) => {
      'guid': 'msg-$rowId',
      'originalROWID': rowId,
      'text': 'message $rowId',
      'isFromMe': true,
      'dateCreated': created,
      'dateDelivered': ?delivered,
      'chats': [
        {
          'guid': _chatGuid,
          'chatIdentifier': _address,
          'style': 45,
          'participants': [
            {'address': _address, 'service': 'iMessage'},
          ],
        },
      ],
    };

// ROWID 30 was created after the new-message pass counted its total, so only the receipt pass returns it.
List<Map<String, dynamic>> _rowsFor(String? dateField) => switch (dateField) {
      null => [_row(21, _previousSync + 100000), _row(22, _previousSync + 200000)],
      'updated' => [_row(30, _previousSync + 500000, delivered: _previousSync + 550000)],
      _ => [],
    };

void main() {
  late _RecordingPrefs prefs;
  late List<Map<String, dynamic>> queries;

  setUpAll(() async {
    await openTestDatabase();
    isIsolateOverride = true;
    GetIt.I.registerSingleton<SettingsService>(_V2SettingsService());
    GetIt.I.registerSingleton<ChatsService>(ChatsService()..headless = true);
    final http = HttpService()
      ..originOverride = 'http://localhost'
      ..dio = Dio();
    http.message = MessageApi(http);
    GetIt.I.registerSingleton<HttpService>(http);
  });
  tearDownAll(() => isIsolateOverride = false);

  setUp(() {
    Database.reset();
    GetIt.I<HttpService>().dio.interceptors.clear();
    queries = [];
    SettingsSvc.settings = Settings()
      ..lastIncrementalSync.value = _previousSync
      ..lastIncrementalSyncRowId.value = _previousRowId;
    prefs = _RecordingPrefs();
    GetIt.I.registerSingleton<SharedPreferencesService>(prefs);
    final handle = Handle(address: _address);
    Database.handles.put(handle);
    final chat = Chat(guid: _chatGuid, chatIdentifier: _address, style: 45)..handles.add(handle);
    Database.chats.put(chat);
  });
  tearDown(() => GetIt.I.unregister<SharedPreferencesService>());

  void serve({String? failingDateField}) {
    GetIt.I<HttpService>().dio.interceptors
      ..clear()
      ..add(InterceptorsWrapper(onRequest: (request, handler) {
        final body = Map<String, dynamic>.from(request.data as Map);
        queries.add(body);
        final dateField = body['dateField'] as String?;
        if (dateField != null && dateField == failingDateField) {
          handler.reject(DioException.badResponse(
            statusCode: 500,
            requestOptions: request,
            response: Response(requestOptions: request, statusCode: 500),
          ));
          return;
        }
        final rows = _rowsFor(dateField);
        handler.resolve(Response(requestOptions: request, statusCode: 200, data: {
          'data': rows.skip(body['offset'] as int).take(body['limit'] as int).toList(),
          'metadata': {'total': rows.length},
        }));
      }));
  }

  // Mirrors SyncActions.performIncrementalSync, with a fixed end so the saved timestamp is exact.
  IncrementalSyncManager managerFromSavedMarkers() => IncrementalSyncManager(
        startTimestamp: SettingsSvc.settings.lastIncrementalSync.value,
        startRowId: SettingsSvc.settings.lastIncrementalSyncRowId.value,
        endTimestamp: _syncEnd,
        saveMarker: true,
      );

  test('a failed unsend pass saves neither marker, and the retry saves the sync end and new-message ROWID', () async {
    serve(failingDateField: 'retracted');
    final failed = managerFromSavedMarkers();

    await expectLater(failed.start(), throwsA(contains('status code of 500')));

    expect(queries.map((q) => q['dateField']), [null, 'updated', 'edited', 'retracted']);
    expect(Message.findOne(guid: 'msg-22'), isNotNull);
    expect(Message.findOne(guid: 'msg-30'), isNotNull);
    expect(failed.status.value, SyncStatus.COMPLETED_ERROR);
    expect(SettingsSvc.settings.lastIncrementalSync.value, _previousSync);
    expect(SettingsSvc.settings.lastIncrementalSyncRowId.value, _previousRowId);
    expect(prefs.admin.ints, isEmpty);

    serve();
    queries.clear();
    final retry = managerFromSavedMarkers();

    await retry.start();

    expect(queries.map((q) => q['dateField']), [null, 'updated', 'edited', 'retracted']);
    expect(queries.first['where'], [
      {'statement': 'message.ROWID > :startRowId', 'args': {'startRowId': _previousRowId}},
    ]);
    for (final change in queries.skip(1)) {
      expect((change['after'], change['before']), (_previousSync, _syncEnd), reason: '${change['dateField']}');
    }
    expect(Message.findOne(guid: 'msg-30')!.dateDelivered,
        DateTime.fromMillisecondsSinceEpoch(_previousSync + 550000));
    expect(retry.status.value, SyncStatus.COMPLETED_SUCCESS);
    expect(SettingsSvc.settings.lastIncrementalSync.value, _syncEnd);
    expect(SettingsSvc.settings.lastIncrementalSyncRowId.value, 22);
    expect(prefs.admin.ints, {'lastIncrementalSync': _syncEnd, 'lastIncrementalSyncRowId': 22});
  });
}

class _V2SettingsService extends SettingsService {
  @override
  ServerDetails get serverDetails => const ServerDetails(
        macOSVersion: 14,
        macOSMinorVersion: 0,
        serverVersion: '1.9.9',
        serverVersionCode: 199,
        apiVersions: [1, 2],
      );
}

class _RecordingPrefs extends Fake implements SharedPreferencesService {
  @override
  final _RecordingPrefsAdmin admin = _RecordingPrefsAdmin();
}

class _RecordingPrefsAdmin extends Fake implements SharedPreferencesAdminActions {
  final ints = <String, int>{};

  @override
  Future<void> setInt(String key, int value) async {
    ints[key] = value;
  }
}
