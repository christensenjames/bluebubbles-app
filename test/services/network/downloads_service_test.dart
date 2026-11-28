import 'dart:async';

import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Response;
import 'package:get_it/get_it.dart';
import 'package:universal_io/io.dart';

void main() {

  group('AttachmentDownloadController explicit promotion', () {
    late Directory attachmentsDir;

    setUp(() {
      attachmentsDir = Directory.systemTemp.createTempSync('downloads_service_test');
      GetIt.I.registerSingleton<BaseLogger>(_FakeLogger());
      GetIt.I.registerSingleton<SettingsService>(_FakeSettingsService());
      GetIt.I.registerSingleton<FilesystemService>(_FakeFilesystemService(attachmentsDir.path));
      GetIt.I.registerSingleton<ChatsService>(_FakeChatsService());
    });

    tearDown(() async {
      Get.reset();
      await GetIt.I.reset();
      attachmentsDir.deleteSync(recursive: true);
    });
    test('explicit image downloads skip cellular resizing', () async {
      var connectivityChecks = 0;
      final rig = _Rig(checkConnectivity: () async {
        connectivityChecks++;
        return [ConnectivityResult.mobile];
      });
      rig.begin(explicit: true);
      await rig.until(() => rig.requests.isNotEmpty);
      expect(connectivityChecks, 0);
      expect(rig.requests.single.maxSize, isNull);
      await rig.requests.single.finish();
      await rig.until(() => rig.completions.isNotEmpty);
    });

    test('automatic image downloads use the mobile-data size limit', () async {
      var connectivityChecks = 0;
      final rig = _Rig(checkConnectivity: () async {
        connectivityChecks++;
        return [ConnectivityResult.mobile];
      });
      rig.begin();
      await rig.until(() => rig.requests.isNotEmpty);
      expect(connectivityChecks, 1);
      expect(rig.requests.single.maxSize, 1280);
      await rig.requests.single.finish();
      await rig.until(() => rig.completions.isNotEmpty);
    });


    test('promotion before sizing issues one full-size request and one completion', () async {
      final connectivity = Completer<List<ConnectivityResult>>();
      final rig = _Rig(checkConnectivity: () => connectivity.future);

      final controller = rig.begin();
      expect(rig.join(), same(controller));
      connectivity.complete([ConnectivityResult.mobile]);

      await rig.until(() => rig.requests.length == 1);
      expect(rig.requests.single.maxSize, isNull);
      await rig.requests.single.finish();
      await rig.until(() => rig.completions.isNotEmpty);

      rig.expectSingleFinalCompletion(size: _fullBytes);
      expect(rig.requests, hasLength(1));
      expect(rig.attachment.metadata?['_lowRes'], isNot(true));
    });

    test('promotion during the sized transfer retries once at full size without intermediate publication', () async {
      final rig = _Rig();

      final controller = rig.begin();
      await rig.until(() => rig.requests.length == 1);
      expect(rig.requests.single.maxSize, 1280);

      expect(rig.join(), same(controller));
      await rig.requests[0].finish(resized: true);
      await rig.until(() => rig.requests.length == 2);

      expect(rig.requests[1].maxSize, isNull);
      rig.expectNothingPublished(controller);

      await rig.requests[1].finish();
      await rig.until(() => rig.completions.isNotEmpty);

      expect(rig.requests, hasLength(2));
      rig.expectSingleFinalCompletion(size: _fullBytes);
      expect(rig.saves, [false, true]);
      expect(rig.attachment.metadata?['_lowRes'], isNot(true));
    });

    test('promotion during processing of the sized response skips publication and retries', () async {
      final rig = _Rig();
      rig.attachmentsService.loadGate = Completer<void>();

      final controller = rig.begin();
      await rig.until(() => rig.requests.length == 1);
      await rig.requests[0].finish(resized: true);
      await rig.until(() => rig.attachmentsService.loadCalls == 1);
      expect(controller.state.value, AttachmentDownloadState.processing);

      expect(rig.join(), same(controller));
      rig.attachmentsService.loadGate!.complete();
      await rig.until(() => rig.requests.length == 2);

      expect(rig.requests[1].maxSize, isNull);
      expect(rig.saves, [false]);
      rig.expectNothingPublished(controller);

      await rig.requests[1].finish();
      await rig.until(() => rig.completions.isNotEmpty);

      expect(rig.requests, hasLength(2));
      rig.expectSingleFinalCompletion(size: _fullBytes);
      expect(rig.saves, [false, true]);
    });

    test('promotion during completion publication of the sized response retries before publishing', () async {
      final rig = _Rig();
      rig.saveGate = Completer<void>();

      final controller = rig.begin();
      await rig.until(() => rig.requests.length == 1);
      await rig.requests[0].finish(resized: true);
      await rig.until(() => rig.saves.length == 2);
      expect(controller.state.value, AttachmentDownloadState.processing);

      expect(rig.join(), same(controller));
      rig.saveGate!.complete();
      await rig.until(() => rig.requests.length == 2);

      expect(rig.requests[1].maxSize, isNull);
      rig.expectNothingPublished(controller);

      await rig.requests[1].finish();
      await rig.until(() => rig.completions.isNotEmpty);

      expect(rig.requests, hasLength(2));
      rig.expectSingleFinalCompletion(size: _fullBytes);
    });

    test('full-size request that is still resized completes without another retry', () async {
      final rig = _Rig();

      final controller = rig.begin();
      await rig.until(() => rig.requests.length == 1);
      expect(rig.join(), same(controller));
      await rig.requests[0].finish(resized: true);
      await rig.until(() => rig.requests.length == 2);

      expect(rig.requests[1].maxSize, isNull);
      await rig.requests[1].finish(resized: true);
      await rig.until(() => rig.completions.isNotEmpty);

      expect(rig.requests, hasLength(2));
      rig.expectSingleFinalCompletion(size: _resizedBytes);
      expect(rig.attachment.metadata?['_lowRes'], true);
    });

    test('explicit download whose only request comes back resized does not retry', () async {
      final rig = _Rig();

      rig.begin(explicit: true);
      await rig.until(() => rig.requests.length == 1);
      expect(rig.requests.single.maxSize, isNull);
      await rig.requests.single.finish(resized: true);
      await rig.until(() => rig.completions.isNotEmpty);

      expect(rig.requests, hasLength(1));
      rig.expectSingleFinalCompletion(size: _resizedBytes);
    });

    test('concurrent explicit joins share one retry and each callback fires once', () async {
      final rig = _Rig();

      final controller = rig.begin();
      await rig.until(() => rig.requests.length == 1);
      for (var i = 0; i < 3; i++) {
        expect(rig.join(), same(controller));
      }

      await rig.requests[0].finish(resized: true);
      await rig.until(() => rig.requests.length == 2);
      for (var i = 0; i < 2; i++) {
        expect(rig.join(), same(controller));
      }
      rig.expectNothingPublished(controller);

      await rig.requests[1].finish();
      await rig.until(() => rig.completions.isNotEmpty);

      expect(rig.requests.map((r) => r.maxSize), [1280, null]);
      expect(rig.subscriberCalls, hasLength(6));
      expect(rig.subscriberCalls, everyElement(1));
      expect(rig.completions, hasLength(6));
      expect(rig.files, hasLength(1));
      expect(rig.states.where((s) => s == AttachmentDownloadState.complete), hasLength(1));
      expect(rig.service.getController(rig.attachment.guid), isNull);
    });

    test('resized status is saved before publication when the original retry fails', () async {
      final rig = _Rig();
      final controller = rig.begin();
      await rig.until(() => rig.requests.isNotEmpty);
      rig.join();
      await rig.requests.first.finish(resized: true);
      await rig.until(() => rig.requests.length == 2);
      expect(rig.savedLowRes, [true]);
      expect(rig.fileExistedAtSave, [false]);
      rig.requests.last.response.completeError(Exception('original unavailable'));
      await rig.until(() => controller.state.value == AttachmentDownloadState.error);
      expect(await File(rig.attachment.path).exists(), isTrue);
      expect(rig.savedLowRes, [true]);
      expect(rig.completions, isEmpty);
    });

    test('superseding during processing does not retry the old controller', () async {
      final rig = _Rig();
      rig.attachmentsService.loadGate = Completer<void>();
      final old = rig.begin();
      var errors = 0;
      old.errorFuncs.add(() => errors++);
      await rig.until(() => rig.requests.isNotEmpty);
      rig.join();
      await rig.requests.first.finish(resized: true);
      await rig.until(() => rig.attachmentsService.loadCalls == 1);
      rig.service.clearControllerForGuid(rig.attachment.guid!);
      rig.begin(explicit: true);
      await rig.until(() => rig.requests.length == 2);
      rig.attachmentsService.loadGate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(errors, 1);
      expect(old.state.value, AttachmentDownloadState.error);
      expect(rig.requests, hasLength(2));
      await rig.requests.last.finish();
      await rig.until(() => rig.completions.isNotEmpty);
    });

    test('canceling a queued download settles an explicit export', () async {
      final rig = _Rig();
      GetIt.I<SettingsService>().settings.maxConcurrentDownloads.value = 0;
      AttachmentsSvc = AttachmentsService();
      final export = AttachmentsSvc.resolveExplicitFile(rig.attachment);
      final result = expectLater(export, throwsA(isA<Exception>()));
      expect(rig.service.getController(rig.attachment.guid)?.state.value, AttachmentDownloadState.queued);
      rig.service.clearControllerForGuid(rig.attachment.guid!);
      await result;
      expect(rig.requests, isEmpty);
    });
  });
}

const _resizedBytes = 3;
const _fullBytes = 10;

class _Request {
  _Request(this.guid, this.maxSize, this.savePath);

  final String guid;
  final int? maxSize;
  final String savePath;
  final Completer<Response> response = Completer<Response>();

  Future<void> finish({bool resized = false}) async {
    final file = File(savePath);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List.filled(resized ? _resizedBytes : _fullBytes, 1));
    response.complete(Response(
      requestOptions: RequestOptions(path: guid),
      statusCode: 200,
      headers: Headers.fromMap({
        if (resized) 'x-bb-resized': ['1'],
      }),
    ));
  }
}

class _Rig {
  _Rig({Future<List<ConnectivityResult>> Function()? checkConnectivity}) {
    service = AttachmentDownloadService(
      checkConnectivity: checkConnectivity ?? () async => [ConnectivityResult.mobile],
      lowQualityImagesOnCellular: () => true,
      downloadRequest: (guid, {onReceiveProgress, maxSize, cancelToken, savePath}) {
        final request = _Request(guid, maxSize, savePath!);
        requests.add(request);
        return request.response.future;
      },
      saveAttachment: (a) async {
        saves.add(a.isDownloaded);
        savedLowRes.add(a.metadata?['_lowRes'] == true);
        fileExistedAtSave.add(File(a.path).existsSync());
        if (a.isDownloaded) await saveGate?.future;
      },
    );
    AttachmentDownloader = service;
    AttachmentsSvc = attachmentsService;
  }

  late final AttachmentDownloadService service;
  final attachmentsService = _FakeAttachmentsService();
  final attachment = Attachment(guid: 'attachment-guid', mimeType: 'image/jpeg', transferName: 'photo.jpg');
  final requests = <_Request>[];
  final saves = <bool>[];
  final savedLowRes = <bool>[];
  final fileExistedAtSave = <bool>[];
  final completions = <PlatformFile>[];
  final subscriberCalls = <int>[];
  final files = <PlatformFile>[];
  final states = <AttachmentDownloadState>[];
  Completer<void>? saveGate;

  AttachmentDownloadController begin({bool explicit = false}) {
    final controller = service.startDownload(attachment, onComplete: _subscriber(), isExplicitDownload: explicit);
    controller.state.listen(states.add);
    controller.file.listen((f) {
      if (f != null) files.add(f);
    });
    return controller;
  }

  AttachmentDownloadController join() =>
      service.startDownload(attachment, onComplete: _subscriber(), isExplicitDownload: true);

  void Function(PlatformFile) _subscriber() {
    final index = subscriberCalls.length;
    subscriberCalls.add(0);
    return (file) {
      subscriberCalls[index]++;
      completions.add(file);
    };
  }

  Future<void> until(bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail('condition not met within 5s');
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  void expectNothingPublished(AttachmentDownloadController controller) {
    expect(controller.state.value, AttachmentDownloadState.downloading);
    expect(controller.file.value, isNull);
    expect(files, isEmpty);
    expect(completions, isEmpty);
    expect(states, isNot(contains(AttachmentDownloadState.complete)));
    expect(attachment.isDownloaded, isFalse);
  }

  void expectSingleFinalCompletion({required int size}) {
    expect(subscriberCalls, isNotEmpty);
    expect(subscriberCalls, everyElement(1));
    expect(completions, hasLength(subscriberCalls.length));
    expect(completions.map((f) => f.size), everyElement(size));
    expect(files, hasLength(1));
    expect(files.single.size, size);
    expect(states.where((s) => s == AttachmentDownloadState.complete), hasLength(1));
    expect(states.last, AttachmentDownloadState.complete);
    expect(attachment.isDownloaded, isTrue);
  }
}

class _FakeLogger extends Fake implements BaseLogger {
  @override
  void info(dynamic log, {String? tag, Object? error, StackTrace? trace}) {}

  @override
  void warn(dynamic log, {String? tag, Object? error, StackTrace? trace}) {}

  @override
  void error(dynamic log, {String? tag, Object? error, StackTrace? trace}) {}

  @override
  void debug(dynamic log, {String? tag, Object? error, StackTrace? trace}) {}
}

class _FakeSettingsService extends Fake implements SettingsService {
  @override
  late Settings settings = Settings();
}

class _FakeFilesystemService extends Fake implements FilesystemService {
  _FakeFilesystemService(this.attachmentsPath);

  @override
  final String attachmentsPath;
}

class _FakeChatsService extends Fake implements ChatsService {
  @override
  ChatState? get activeChat => null;
}

class _FakeAttachmentsService extends Fake implements AttachmentsService {
  int loadCalls = 0;
  Completer<void>? loadGate;

  @override
  Future<String?> loadImageProperties(Attachment attachment, {String? actualPath}) async {
    loadCalls++;
    await loadGate?.future;
    return null;
  }

  @override
  Future<bool> prepareAttachmentReplacement(Attachment attachment, {required bool deleteOriginal}) async => false;
}

