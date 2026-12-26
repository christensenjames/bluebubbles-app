import 'dart:io' as io;
import 'package:bluebubbles/helpers/backend/settings_helpers.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:dio/dio.dart';
import 'package:firebase_dart/firebase_dart.dart';
import 'package:firebase_dart/implementation/pure_dart.dart';
import 'package:firebase_dart/src/firestore.dart' show FirebaseFirestore;
import 'package:flutter/foundation.dart';
import 'package:get/get.dart' hide Response;
import 'package:bluebubbles/database/models.dart';

FirebaseDatabaseService fdb = Get.isRegistered<FirebaseDatabaseService>()
    ? Get.find<FirebaseDatabaseService>()
    : Get.put(FirebaseDatabaseService());

typedef _Project = ({String apiKey, String appId, String projectId, String? databaseURL});

class FirebaseDatabaseService extends GetxService {
  @override
  void onInit() {
    super.onInit();
    if (kIsDesktop || kIsWeb) {
      FirebaseDart.setup(
        platform: Platform.web(
          currentUrl: Uri.base.toString(),
          isMobile: false,
          isOnline: true,
        ),
      );
    }
  }

  String? getClientId() {
    if (kIsWeb && (kDebugMode || Uri.base.toString().contains("tneotia.github.io"))) {
      return '500464701389-5u2eogcqls1eljhu3hq825oed6iue1f0.apps.googleusercontent.com';
    }
    if (kIsWeb) return '500464701389-8trcdkcj7ni5l4dn6n7l795rhb1asnh3.apps.googleusercontent.com';
    if (kIsDesktop) return '500464701389-18rfq995s6dqo3e5d3n2e7i3ljr0uc9i.apps.googleusercontent.com';
    return null;
  }

  String? getServerClientId() {
    if (!kIsWeb && io.Platform.isAndroid) {
      return '500464701389-8trcdkcj7ni5l4dn6n7l795rhb1asnh3.apps.googleusercontent.com';
    }
    return null;
  }

  Future<bool> fetchFirebaseConfig() async {
    try {
      final response = await HttpSvc.fcm.getServiceAccount();
      Map<String, dynamic>? data = response.data["data"];
      if (!isNullOrEmpty(data)) {
        FCMData newData = FCMData.fromMap(data!);
        await SettingsSvc.saveFCMData(newData);
      }
    } catch (e, s) {
      Logger.error("Failed to fetch Firebase Config!", error: e, trace: s);
      if (e is Response && e.statusCode == 404) {
        await FCMData.deleteFcmData();
      }

      return false;
    }

    return true;
  }

  static final _apps = <_Project, Future<FirebaseApp>>{};
  static int _nextApp = 0;

  _Project get _project {
    final data = SettingsSvc.fcmData;
    return (
      apiKey: data.apiKey ?? '',
      appId: data.applicationID ?? '',
      projectId: data.projectID ?? '',
      databaseURL: data.firebaseURL,
    );
  }

  Future<FirebaseApp> _appFor(_Project project) => _apps.putIfAbsent(project, () => _initializeApp(project));

  Future<FirebaseDatabase> currentDatabase() async => FirebaseDatabase(app: await _appFor(_project));

  Future<FirebaseApp> _initializeApp(_Project project) async {
    try {
      return await Firebase.initializeApp(
        name: 'bluebubbles-${_nextApp++}',
        options: FirebaseOptions(
          apiKey: project.apiKey,
          appId: project.appId,
          messagingSenderId: '',
          projectId: project.projectId,
          databaseURL: project.databaseURL,
        ),
      );
    } catch (_) {
      _apps.remove(project);
      rethrow;
    }
  }

  Future<String?> readServerUrl(FirebaseApp app) async {
    if (!isNullOrEmpty(app.options.databaseURL)) {
      final ref = FirebaseDatabase(app: app).reference().child('config').child('serverUrl');
      final event = await ref.onValue.first;
      return event.snapshot.value;
    }
    final db = FirebaseFirestore.instanceFor(app: app);
    final doc = await db.collection("server").doc("config").get();
    return doc.data()?['serverUrl'];
  }

  /// Fetch the new server URL from the Firebase Database
  ///
  /// The fetched URL is saved with `force: true`, which restarts the socket as a side effect, unless the server
  /// settings changed during the fetch: then it is discarded and null is returned.
  /// Callers that restart the socket themselves should pass
  /// [restartSocket] as false so the connection isn't torn down twice in a row.
  Future<String?> fetchNewUrl({bool restartSocket = true}) async {
    // Make sure setup is complete and we have valid data
    if (!SettingsSvc.settings.finishedSetup.value) return null;
    if (SettingsSvc.fcmData.isNull) {
      Logger.error("Firebase Data was null when fetching new URL!");
      return null;
    }

    try {
      String? url;
      Logger.info("Fetching new server URL from Firebase");
      final project = _project;
      final address = SettingsSvc.settings.serverAddress.value;
      bool stillCurrent(String expectedAddress) =>
          SettingsSvc.settings.finishedSetup.value &&
          !SettingsSvc.fcmData.isNull &&
          project == _project &&
          expectedAddress == SettingsSvc.settings.serverAddress.value;

      if (kIsWeb || kIsDesktop) {
        final app = await _appFor(project);
        final result = await readServerUrl(app);
        if (result != null) url = sanitizeServerAddress(address: result);
      } else {
        // First, try to auth with FCM with the current data
        Logger.info('Authenticating with FCM', tag: 'FCM-Auth');
        await MethodChannelSvc.actions.firebaseAuth(fcmData: SettingsSvc.fcmData.toMap());
        url = sanitizeServerAddress(address: await MethodChannelSvc.actions.getServerUrl());
      }

      if (!stillCurrent(address)) return null;
      final target = url ?? address;
      final saved = await saveNewServerUrl(target, force: true, restartSocket: restartSocket);
      return saved && stillCurrent(target) ? url : null;
    } catch (e, s) {
      Logger.error("Failed to fetch URL!", error: e, trace: s);
      return null;
    }
  }
}
