import 'dart:async';
import 'dart:convert';
import 'dart:io' show IOOverrides;

import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/reaction/sticker_tapback_image.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/attachment/sticker_holder.dart';
import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/app/state/message_state_scope.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/types/constants.dart';
import 'package:bluebubbles/services/backend/actions/attachment_actions.dart';
import 'package:bluebubbles/services/isolates/global_isolate.dart';
import 'package:bluebubbles/services/network/api/attachment_api.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:connectivity_plus_platform_interface/connectivity_plus_platform_interface.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart'
    show Icons, MaterialApp, Center, SizedBox, ValueKey, Size, RawImage, Image, FileImage;
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Response;
import 'package:get_it/get_it.dart';
import 'package:universal_io/io.dart';
import '../../helpers/test_database.dart';

void main() {
  late ConnectivityPlatform defaultConnectivity;
  late AttachmentDownloadService defaultDownloader;
  late AttachmentsService defaultAttachments;

  setUpAll(() async {
    await openTestDatabase();
    defaultConnectivity = ConnectivityPlatform.instance;
    defaultDownloader = AttachmentDownloader;
    defaultAttachments = AttachmentsSvc;
  });

  tearDownAll(() {
    ConnectivityPlatform.instance = defaultConnectivity;
    AttachmentDownloader = defaultDownloader;
    AttachmentsSvc = defaultAttachments;
  });

  group('AttachmentDownloadController explicit promotion', () {
    late Directory attachmentsDir;

    setUp(() {
      Database.reset();
      attachmentsDir = Directory.systemTemp.createTempSync('downloads_service_test');
      if (!GetIt.I.isRegistered<BaseLogger>()) GetIt.I.registerSingleton<BaseLogger>(_FakeLogger());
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
      expect(rig.requests.single.original, isTrue);
      await rig.requests.single.finish();
      await rig.until(() => rig.completions.isNotEmpty);
    });

    test('long multibyte filenames fit in a staging file component', () async {
      final rig = _Rig();
      rig.attachment.transferName = '${'é' * 120}.jpg';
      rig.begin(explicit: true);
      await rig.until(() => rig.requests.isNotEmpty);
      await rig.requests.single.finish();
      await rig.until(() => rig.completions.isNotEmpty);
      expect(rig.completions.single.size, _fullBytes);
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

    test('failed connectivity check still downloads an automatic image when Wi-Fi only is off', () async {
      final rig = _Rig(checkConnectivity: () async => throw Exception('connectivity unavailable'));
      final controller = rig.begin();
      await rig.until(() => rig.requests.isNotEmpty || controller.cancelled);
      expect(rig.requests, hasLength(1));
      expect(rig.requests.single.maxSize, isNull);
      await rig.requests.single.finish();
      await rig.until(() => rig.completions.isNotEmpty);
    });

    test('failed connectivity check blocks an automatic image when Wi-Fi only is on', () async {
      final rig = _Rig(checkConnectivity: () async => throw Exception('connectivity unavailable'));
      SettingsSvc.settings.onlyWifiDownload.value = true;
      final controller = rig.begin();
      await rig.until(() => controller.cancelled);
      expect(controller.blockedByNetwork, isTrue);
      expect(rig.requests, isEmpty);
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

    test('promotion during a capped transfer requests original bytes even without resizing', () async {
      final rig = _Rig();

      final controller = rig.begin();
      await rig.until(() => rig.requests.length == 1);
      expect(rig.requests.single.maxSize, 1280);
      expect(rig.join(), same(controller));
      await rig.requests.single.finish();
      await rig.until(() => rig.requests.length == 2);
      expect(rig.requests.last.original, isTrue);
      await rig.requests.last.finish();
      await rig.until(() => rig.completions.isNotEmpty);

      expect(rig.requests, hasLength(2));
      rig.expectSingleFinalCompletion(size: _fullBytes);
      expect(rig.attachment.metadata?['_lowRes'], isNot(true));
    });

    test('a stale resized flag is cleared after requesting the original', () async {
      final rig = _Rig();
      rig.attachment.metadata = {'_lowRes': true};

      final controller = rig.begin();
      await rig.until(() => rig.requests.length == 1);
      expect(rig.join(), same(controller));
      await rig.requests.single.finish();
      await rig.until(() => rig.requests.length == 2);
      await rig.requests.last.finish();
      await rig.until(() => rig.completions.isNotEmpty);

      expect(rig.requests, hasLength(2));
      rig.expectSingleFinalCompletion(size: _fullBytes);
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

    test('full-size retry rejected when the server still marks it resized', () async {
      final rig = _Rig();
      final controller = rig.begin();
      await rig.until(() => rig.requests.length == 1);
      rig.join();
      await rig.requests[0].finish(resized: true);
      await rig.until(() => rig.requests.length == 2);
      await rig.requests[1].finish(resized: true);
      await rig.until(() => controller.state.value == AttachmentDownloadState.error);
      expect(rig.requests, hasLength(2));
      expect(rig.completions, isEmpty);
      expect(rig.attachment.metadata?['_lowRes'], true);
    });

    test('explicit uncapped response marked resized fails without retry', () async {
      final rig = _Rig();
      final controller = rig.begin(explicit: true);
      await rig.until(() => rig.requests.length == 1);
      await rig.requests.single.finish(resized: true);
      await rig.until(() => controller.state.value == AttachmentDownloadState.error);
      expect(rig.requests, hasLength(1));
      expect(rig.completions, isEmpty);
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
      await rig.requests.last.finish();
      await rig.until(() => rig.completions.isNotEmpty);
      expect(errors, 1);
      expect(old.state.value, AttachmentDownloadState.error);
      expect(rig.requests, hasLength(2));
      expect(rig.completions.single.size, _fullBytes);
      expect(await File(rig.attachment.path).length(), _fullBytes);
      expect(rig.attachment.metadata?['_lowRes'], isNot(true));
    });

    test('canceling a queued download settles an explicit export', () async {
      final rig = _Rig();
      GetIt.I<SettingsService>().settings.maxConcurrentDownloads.value = 0;
      AttachmentsSvc = AttachmentsService();
      final export = AttachmentsSvc.resolveExplicitFile(rig.attachment);
      final result = expectLater(export, throwsA(isA<AttachmentDownloadCancelled>()));
      expect(rig.service.getController(rig.attachment.guid)?.state.value, AttachmentDownloadState.queued);
      rig.service.clearControllerForGuid(rig.attachment.guid!);
      await result;
      expect(rig.requests, isEmpty);
    });

    test('canceling an active download starts the next queued download', () async {
      final rig = _Rig();
      GetIt.I<SettingsService>().settings.maxConcurrentDownloads.value = 1;
      rig.begin();
      await rig.until(() => rig.requests.length == 1);
      final next = Attachment(guid: 'next-guid', mimeType: 'image/jpeg', transferName: 'next.jpg', isOutgoing: false);
      final queued = rig.service.startDownload(next, isExplicitDownload: true);
      expect(queued.state.value, AttachmentDownloadState.queued);
      rig.service.clearControllerForGuid(rig.attachment.guid!);
      await rig.until(() => rig.requests.length == 2);
      expect(rig.requests.last.guid, 'next-guid');
      rig.requests.first.response.completeError(Exception('canceled'));
      await rig.requests.last.finish();
      await rig.until(() => queued.state.value == AttachmentDownloadState.complete);
    });

    test('superseding forwards waiters and uses a separate staging file', () async {
      final rig = _Rig();
      final old = rig.begin();
      await rig.until(() => rig.requests.length == 1);
      var errors = 0;
      old.errorFuncs.add(() => errors++);
      final replacement = rig.service.startDownload(rig.attachment, forceFresh: true, isExplicitDownload: true);
      await rig.until(() => rig.requests.length == 2);
      expect(rig.requests[0].savePath, isNot(rig.requests[1].savePath));
      await rig.requests.first.finish(resized: true);
      await rig.requests.last.finish();
      await rig.until(() => replacement.state.value == AttachmentDownloadState.complete);
      await rig.until(() => !File(rig.requests.first.savePath).existsSync());
      expect(errors, 0);
      expect(rig.completions.single.size, _fullBytes);
      expect(old.current, same(replacement));
    });

    test('staging file name ends in .part', () async {
      final rig = _Rig();
      rig.begin();
      await rig.until(() => rig.requests.length == 1);
      final savePath = rig.requests.single.savePath;
      expect(savePath, startsWith('${rig.attachment.path}.'));
      expect(savePath, endsWith('.part'));
    });

    test('forced re-download removes leftover staging files but keeps the active one', () async {
      final rig = _Rig();
      rig.begin();
      await rig.until(() => rig.requests.length == 1);
      final active = File(rig.requests.single.savePath);
      final leftover = File('${rig.attachment.path}.killedid.part');
      final unrelated = File('${rig.attachment.path}.thumb');
      await active.parent.create(recursive: true);
      for (final f in [active, leftover, unrelated]) {
        await f.writeAsBytes(const [1]);
      }
      rig.service.startDownload(rig.attachment, forceFresh: true, isExplicitDownload: true);
      await rig.until(() => !leftover.existsSync());
      expect(active.existsSync(), isTrue);
      expect(unrelated.existsSync(), isTrue);
    });

    test('active cancellation fires once and completion ignores cancellation', () async {
      final rig = _Rig();
      final controller = rig.begin();
      await rig.until(() => rig.requests.isNotEmpty);
      var errors = 0;
      controller.errorFuncs.add(() => errors++);
      controller.cancel();
      expect(rig.requests.first.token!.isCancelled, isTrue);
      rig.requests.first.response.completeError(Exception('canceled'));
      final completed = rig.service.startDownload(rig.attachment, isExplicitDownload: true);
      await rig.until(() => rig.requests.length == 2);
      await rig.requests.last.finish();
      await rig.until(() => completed.state.value == AttachmentDownloadState.complete);
      expect(errors, 1);
      expect(controller.state.value, AttachmentDownloadState.error);
      completed.errorFuncs.add(() => errors++);
      completed.cancel();
      expect(completed.state.value, AttachmentDownloadState.complete);
      expect(errors, 1);
    });

    test('Wi-Fi only leaves a cellular conversation attachment available for a manual download', () async {
      final rig = _Rig();
      SettingsSvc.settings.onlyWifiDownload.value = true;
      final messages = MessagesService('chat-guid');
      messages.messageStates['message-guid'] = MessageState(Message(guid: 'message-guid'));
      await messages.loadAttachmentContent('message-guid', rig.attachment);
      expect(rig.service.downloaders, isEmpty);
      expect(rig.requests, isEmpty);

      messages.startAttachmentDownload('message-guid', rig.attachment);
      await rig.until(() => rig.requests.isNotEmpty);
      expect(rig.requests.single.original, isTrue);
      await rig.requests.single.finish();
      await rig.until(() => rig.service.downloaders.isEmpty);
    });

    test('a conversation download that loses Wi-Fi before the request releases its slot', () async {
      var checks = 0;
      final rig = _Rig(checkConnectivity: () async => [checks++ == 0 ? ConnectivityResult.wifi : ConnectivityResult.mobile]);
      SettingsSvc.settings.onlyWifiDownload.value = true;
      final messages = MessagesService('chat-guid');
      messages.messageStates['message-guid'] = MessageState(Message(guid: 'message-guid'));
      await messages.loadAttachmentContent('message-guid', rig.attachment);
      await rig.until(() => rig.service.downloaders.isEmpty || rig.requests.isNotEmpty);
      expect(rig.requests, isEmpty);
      final state = messages.getAttachmentState('message-guid', rig.attachment.guid!)!;
      expect(state.activeDownload.value, isNull);
      expect(rig.service.getController(rig.attachment.guid), isNull);
    });

    testWidgets('tapping a blocked sticker requests the original on cellular', (tester) async {
      final rig = _Rig();
      SettingsSvc.settings.onlyWifiDownload.value = true;
      await IOOverrides.runZoned(() async {
        await tester.pumpWidget(MaterialApp(home: Center(child: StickerTapbackImage(attachment: rig.attachment))));
        await tester.pump();
        expect(rig.requests, isEmpty);
        await tester.tap(find.byIcon(Icons.download_outlined));
        await tester.pump();
        expect(rig.requests.single.original, isTrue);
        rig.service.clearControllerForGuid(rig.attachment.guid!);
        rig.requests.single.response.completeError(Exception('cancel test request'));
        await tester.pump();
      }, fseGetType: (_, _) async => FileSystemEntityType.notFound);
    });

    testWidgets('a placed sticker measures and draws its converted sibling without the original', (tester) async {
      final rig = _Rig();
      final attachment = rig.attachment
        ..id = 1
        ..mimeType = 'image/heic-sequence'
        ..transferName = 'sticker.heic'
        ..stickerPlacement = {
          'xScalar': 0.5,
          'yScalar': 0.5,
          'scale': 1.0,
          'rotation': 0.0,
          'parentPreviewWidth': 100.0,
        };
      final converted = File(attachment.convertedPath);
      converted.parent.createSync(recursive: true);
      converted.writeAsBytesSync(base64Decode(_pixelPng));
      final message = Message(guid: 'sticker-message')..dbAttachments.add(attachment);
      final state = MessageState(Message(guid: 'parent'));
      await tester.pumpWidget(MaterialApp(
        home: MessageStateScope(
          messageState: state,
          child: StickerHolder(stickerMessages: [message], controller: _FakeConversationController(), placed: true),
        ),
      ));
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (state.stickerSizes.isEmpty && DateTime.now().isBefore(deadline)) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
        await tester.pump();
      }
      final provider = tester.widget<Image>(find.byType(Image)).image as FileImage;
      expect(provider.file.path, converted.path);
      expect(state.stickerSizes[attachment.guid], const Size(1, 1));
      expect(tester.widget<RawImage>(find.byType(RawImage)).image, isNotNull);
      expect(rig.requests, isEmpty);
    });

    testWidgets('a placed sticker resumes on Wi-Fi and becomes visible', (tester) async {
      var network = ConnectivityResult.mobile;
      final rig = _Rig(checkConnectivity: () async => [network]);
      final changes = StreamController<List<ConnectivityResult>>.broadcast();
      addTearDown(changes.close);
      (ConnectivityPlatform.instance as _FakeConnectivity).changes = changes.stream;
      SettingsSvc.settings.onlyWifiDownload.value = true;
      rig.attachment.stickerPlacement = {
        'xScalar': 0.5,
        'yScalar': 0.5,
        'scale': 1.0,
        'rotation': 0.0,
        'parentPreviewWidth': 100.0,
      };
      final stickerId = Database.attachments.put(rig.attachment);
      final message = Message(guid: 'sticker-message')..dbAttachments.add(rig.attachment);
      await IOOverrides.runZoned(() async {
        await tester.pumpWidget(MaterialApp(
          home: Center(
            child: SizedBox(
              width: 100,
              height: 100,
              child: StickerHolder(stickerMessages: [message], controller: _FakeConversationController(), placed: true),
            ),
          ),
        ));
        await tester.pump();
      }, fseGetType: (_, _) async => FileSystemEntityType.notFound);
      await tester.runAsync(() => rig.until(() => changes.hasListener));
      expect(rig.requests, isEmpty);
      network = ConnectivityResult.wifi;
      changes.add([network]);
      await tester.runAsync(() async {
        await rig.until(() => rig.requests.isNotEmpty);
        await rig.requests.single.finish(bytes: base64Decode(_pixelPng));
      });
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (rig.service.downloaders.isNotEmpty && DateTime.now().isBefore(deadline)) {
        await tester.pump();
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
      }
      expect(rig.service.downloaders, isEmpty);
      await tester.pump();
      expect(find.byKey(ValueKey(stickerId)), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      expect(changes.hasListener, isFalse);
    });

    testWidgets('removing a blocked placed sticker stops its pending retry', (tester) async {
      final rig = _Rig();
      final changes = StreamController<List<ConnectivityResult>>.broadcast();
      addTearDown(changes.close);
      (ConnectivityPlatform.instance as _FakeConnectivity).changes = changes.stream;
      SettingsSvc.settings.onlyWifiDownload.value = true;
      rig.attachment
        ..id = 1
        ..stickerPlacement = {
          'xScalar': 0.5,
          'yScalar': 0.5,
          'scale': 1.0,
          'rotation': 0.0,
          'parentPreviewWidth': 100.0,
        };
      final message = Message(guid: 'sticker-message')..dbAttachments.add(rig.attachment);
      final controller = _FakeConversationController();
      await IOOverrides.runZoned(() async {
        await tester.pumpWidget(MaterialApp(
          home: StickerHolder(stickerMessages: [message], controller: controller, placed: true),
        ));
        await tester.pump();
      }, fseGetType: (_, _) async => FileSystemEntityType.notFound);
      await tester.runAsync(() => rig.until(() => changes.hasListener));
      await tester.pumpWidget(MaterialApp(
        home: StickerHolder(stickerMessages: const [], controller: controller, placed: true),
      ));
      expect(changes.hasListener, isFalse);
      SettingsSvc.settings.onlyWifiDownload.value = false;
      await tester.pump();
      expect(rig.requests, isEmpty);
    });

    test('a blocked card resumes on Ethernet without retaining its canceled download', () async {
      var network = ConnectivityResult.mobile;
      final rig = _Rig(checkConnectivity: () async => [network]);
      final changes = StreamController<List<ConnectivityResult>>.broadcast();
      addTearDown(changes.close);
      (ConnectivityPlatform.instance as _FakeConnectivity).changes = changes.stream;
      SettingsSvc.settings.onlyWifiDownload.value = true;
      final preview = AttachmentPreviewLoader();
      addTearDown(preview.dispose);
      final pending = preview.load(rig.attachment, onComplete: rig.completions.add);
      expect(pending, isNot(isA<AttachmentDownloadController>()));
      await rig.until(() => changes.hasListener);
      expect(rig.requests, isEmpty);
      expect(rig.service.downloaders, isEmpty);
      network = ConnectivityResult.ethernet;
      changes.add([network]);
      await rig.until(() => rig.requests.isNotEmpty);
      expect(rig.requests.single.original, isFalse);
      await rig.requests.single.finish();
      await rig.until(() => rig.completions.isNotEmpty);
      expect(rig.completions.single.path, rig.attachment.path);
      expect(changes.hasListener, isFalse);
    });

    test('a preview recovers when Wi-Fi arrives before the initial mobile probe returns', () async {
      final probe = Completer<List<ConnectivityResult>>();
      final started = Completer<void>();
      final rig = _Rig(checkConnectivity: () {
        if (started.isCompleted) return Future.value([ConnectivityResult.wifi]);
        started.complete();
        return probe.future;
      });
      final changes = StreamController<List<ConnectivityResult>>.broadcast(sync: true);
      addTearDown(changes.close);
      (ConnectivityPlatform.instance as _FakeConnectivity).changes = changes.stream;
      SettingsSvc.settings.onlyWifiDownload.value = true;
      final preview = AttachmentPreviewLoader();
      addTearDown(preview.dispose);
      preview.load(rig.attachment, onComplete: rig.completions.add);
      await started.future;
      changes.add([ConnectivityResult.wifi]);
      probe.complete([ConnectivityResult.mobile]);
      await rig.until(() => rig.requests.isNotEmpty);
      await rig.requests.single.finish();
      await rig.until(() => rig.completions.isNotEmpty);
      expect(rig.completions.single.path, rig.attachment.path);
      expect(changes.hasListener, isFalse);
    });

    test('a preview remembers an Ethernet handoff while a Wi-Fi retry is still checking connectivity', () async {
      final retry = Completer<List<ConnectivityResult>>();
      var network = ConnectivityResult.mobile;
      final started = Completer<void>();
      final rig = _Rig(checkConnectivity: () {
        if (network != ConnectivityResult.wifi) return Future.value([network]);
        started.complete();
        return retry.future;
      });
      final changes = StreamController<List<ConnectivityResult>>.broadcast(sync: true);
      addTearDown(changes.close);
      (ConnectivityPlatform.instance as _FakeConnectivity).changes = changes.stream;
      SettingsSvc.settings.onlyWifiDownload.value = true;
      final preview = AttachmentPreviewLoader();
      addTearDown(preview.dispose);
      preview.load(rig.attachment, onComplete: rig.completions.add);
      await rig.until(() => changes.hasListener);
      network = ConnectivityResult.wifi;
      changes.add([network]);
      await started.future;
      network = ConnectivityResult.ethernet;
      changes.add([network]);
      retry.complete([ConnectivityResult.mobile]);
      await rig.until(() => rig.requests.isNotEmpty);
      await rig.requests.single.finish();
      await rig.until(() => rig.completions.isNotEmpty);
      expect(rig.completions.single.path, rig.attachment.path);
      expect(changes.hasListener, isFalse);
    });

    test('turning off Wi-Fi only resumes a waiting preview without a connectivity change', () async {
      final rig = _Rig();
      SettingsSvc.settings.onlyWifiDownload.value = true;
      final preview = AttachmentPreviewLoader();
      addTearDown(preview.dispose);
      preview.load(rig.attachment, onComplete: rig.completions.add);
      await rig.until(() => rig.service.downloaders.isEmpty);
      SettingsSvc.settings.onlyWifiDownload.value = false;
      await rig.until(() => rig.requests.isNotEmpty);
      expect(rig.requests.single.original, isFalse);
      await rig.requests.single.finish();
      await rig.until(() => rig.completions.isNotEmpty);
    });

    test('disposing a waiting card removes its network and policy listeners', () async {
      final rig = _Rig();
      final changes = StreamController<List<ConnectivityResult>>.broadcast();
      addTearDown(changes.close);
      (ConnectivityPlatform.instance as _FakeConnectivity).changes = changes.stream;
      SettingsSvc.settings.onlyWifiDownload.value = true;
      final preview = AttachmentPreviewLoader();
      preview.load(rig.attachment, onComplete: rig.completions.add);
      await rig.until(() => changes.hasListener);
      preview.dispose();
      expect(changes.hasListener, isFalse);
      SettingsSvc.settings.onlyWifiDownload.value = false;
      await Future<void>.delayed(Duration.zero);
      expect(rig.requests, isEmpty);
      expect(rig.service.downloaders, isEmpty);
    });

    test('forced preview auto-download cannot bypass Wi-Fi only for non-images', () async {
      final rig = _Rig();
      SettingsSvc.settings.onlyWifiDownload.value = true;
      rig.attachment.mimeType = 'application/pdf';
      final controller = AttachmentsSvc.getContent(rig.attachment, autoDownload: true) as AttachmentDownloadController;
      await rig.until(() => controller.cancelled || rig.requests.isNotEmpty);
      expect(rig.requests, isEmpty);
      expect(rig.service.downloaders, isEmpty);
      expect(rig.saves, isEmpty);
    });

    test('an explicit request joining the Wi-Fi check can proceed on cellular', () async {
      final connectivity = Completer<List<ConnectivityResult>>();
      final rig = _Rig(checkConnectivity: () => connectivity.future);
      SettingsSvc.settings.onlyWifiDownload.value = true;
      final controller = rig.begin();
      expect(rig.join(), same(controller));
      connectivity.complete([ConnectivityResult.mobile]);
      await rig.until(() => rig.requests.isNotEmpty);
      expect(rig.requests.single.original, isTrue);
      await rig.requests.single.finish();
      await rig.until(() => rig.completions.length == 2);
    });

    test('a failed Wi-Fi check cancels an automatic PDF download and releases its slot', () async {
      final rig = _Rig(checkConnectivity: () async => throw Exception('connectivity unavailable'));
      SettingsSvc.settings.onlyWifiDownload.value = true;
      rig.attachment.mimeType = 'application/pdf';
      final controller = rig.begin();
      await rig.until(() => rig.service.downloaders.isEmpty || rig.requests.isNotEmpty);
      expect(controller.cancelled, isTrue);
      expect(rig.service.getController(rig.attachment.guid), isNull);
      expect(rig.requests, isEmpty);
      expect(rig.saves, isEmpty);
    });

    test('a manual PDF download joining a failed Wi-Fi check still fetches the original', () async {
      final connectivity = Completer<List<ConnectivityResult>>();
      final rig = _Rig(checkConnectivity: () => connectivity.future);
      SettingsSvc.settings.onlyWifiDownload.value = true;
      rig.attachment.mimeType = 'application/pdf';
      final controller = rig.begin();
      expect(rig.join(), same(controller));
      connectivity.completeError(Exception('connectivity unavailable'));
      await rig.until(() => rig.requests.isNotEmpty || rig.service.downloaders.isEmpty);
      expect(rig.requests.single.original, isTrue);
      await rig.requests.single.finish();
      await rig.until(() => rig.completions.length == 2);
      expect(rig.subscriberCalls, [1, 1]);
    });

    for (final connectivity in [ConnectivityResult.wifi, ConnectivityResult.ethernet]) {
      test('Wi-Fi only permits automatic conversation downloads over $connectivity', () async {
        final rig = _Rig(checkConnectivity: () async => [connectivity]);
        SettingsSvc.settings.onlyWifiDownload.value = true;
        final messages = MessagesService('chat-guid');
        messages.messageStates['message-guid'] = MessageState(Message(guid: 'message-guid'));
        await messages.loadAttachmentContent('message-guid', rig.attachment);
        await rig.until(() => rig.requests.isNotEmpty);
        expect(rig.requests.single.original, isFalse);
        await rig.requests.single.finish();
        await rig.until(() => rig.service.downloaders.isEmpty);
      });

      test('automatic download on $connectivity is not resized', () async {
        final rig = _Rig(checkConnectivity: () async => [connectivity]);
        final controller = rig.begin();
        await rig.until(() => rig.requests.isNotEmpty);
        expect(rig.requests.single.maxSize, isNull);
        await rig.requests.single.finish();
        await rig.until(() => controller.state.value == AttachmentDownloadState.complete);
      });
    }

    test('automatic GIF and disabled cellular resize are not capped', () async {
      final rig = _Rig();
      rig.attachment.mimeType = 'image/gif';
      final gif = rig.begin();
      await rig.until(() => rig.requests.isNotEmpty);
      expect(rig.requests.last.maxSize, isNull);
      rig.requests.last.response.completeError(Exception('stop GIF test'));
      await rig.until(() => gif.state.value == AttachmentDownloadState.error);
      rig.attachment.mimeType = 'image/jpeg';
      GetIt.I<SettingsService>().settings.lowQualityImagesOnCellular.value = false;
      final disabled = rig.begin();
      await rig.until(() => rig.requests.length == 2);
      expect(rig.requests.last.maxSize, isNull);
      await rig.requests.last.finish();
      await rig.until(() => disabled.state.value == AttachmentDownloadState.complete);
    });

    test('manual message download requests the original', () async {
      final rig = _Rig();
      final messages = MessagesService('chat-guid');
      messages.startAttachmentDownload('message-guid', rig.attachment);
      await rig.until(() => rig.requests.isNotEmpty);
      final controller = rig.service.getController(rig.attachment.guid)!;
      expect(rig.requests.single.maxSize, isNull);
      await rig.requests.single.finish();
      await rig.until(() => controller.state.value == AttachmentDownloadState.complete);
    });

    test('automatic message loading keeps the cellular size limit', () async {
      final rig = _Rig();
      final messages = MessagesService('chat-guid');
      messages.messageStates['message-guid'] = MessageState(Message(guid: 'message-guid'));
      await messages.loadAttachmentContent('message-guid', rig.attachment);
      await rig.until(() => rig.requests.isNotEmpty);
      final controller = rig.service.getController(rig.attachment.guid)!;
      expect(rig.requests.single.maxSize, 1280);
      await rig.requests.single.finish();
      await rig.until(() => controller.state.value == AttachmentDownloadState.complete);
    });

    test('redownload reserves its controller while deleting cached files', () async {
      final rig = _Rig();
      rig.attachmentsService.replacementGate = Completer<void>();
      final old = rig.begin();
      await rig.until(() => rig.requests.length == 1);
      final reset = AttachmentsSvc.redownloadAttachment(rig.attachment);
      final replacement = rig.service.getController(rig.attachment.guid)!;
      expect(replacement, isNot(same(old)));
      expect(replacement.state.value, AttachmentDownloadState.queued);
      expect(rig.service.startDownload(rig.attachment), same(replacement));
      expect(rig.requests, hasLength(1));
      rig.requests.first.response.completeError(Exception('canceled'));
      rig.attachmentsService.replacementGate!.complete();
      await reset;
      await rig.until(() => rig.requests.length == 2);
      await rig.requests.last.finish();
      await rig.until(() => replacement.state.value == AttachmentDownloadState.complete);
      expect(rig.completions.single.size, _fullBytes);
    });

    test('a superseded preparation failure is silent and does not stop its replacement', () async {
      final rig = _Rig();
      final gate = Completer<void>();
      rig.attachmentsService.replacementGate = gate;
      var errors = 0;
      final first = AttachmentsSvc.redownloadAttachment(rig.attachment, onError: () => errors++);
      final second = AttachmentsSvc.redownloadAttachment(rig.attachment, onError: () => errors++);
      rig.attachmentsService.replacementGate = null;
      gate.completeError(Exception('disk failure'));
      await first;
      await second;
      await rig.until(() => rig.requests.length == 1);
      expect(errors, 0);
      await rig.requests.single.finish();
      await rig.until(() => rig.service.getController(rig.attachment.guid) == null);
    });

    test('failed re-download preparation reports one error, starts no download and frees the queue', () async {
      final rig = _Rig();
      rig.attachmentsService.replacementError = Exception('disk full');
      var errors = 0;
      await expectLater(
        AttachmentsSvc.redownloadAttachment(rig.attachment, onError: () => errors++),
        throwsA(isA<Exception>()),
      );
      expect(errors, 1);
      expect(rig.requests, isEmpty);
      expect(rig.service.getController(rig.attachment.guid), isNull);

      final next = Attachment(guid: 'next-guid', mimeType: 'image/jpeg', transferName: 'next.jpg', isOutgoing: false);
      final queued = rig.service.startDownload(next, isExplicitDownload: true);
      await rig.until(() => rig.requests.length == 1);
      expect(rig.requests.single.guid, 'next-guid');
      await rig.requests.single.finish();
      await rig.until(() => queued.state.value == AttachmentDownloadState.complete);
    });

    test('a failed re-download preparation does not start a second download from the conversation', () async {
      final rig = _Rig();
      rig.attachmentsService.replacementError = Exception('disk full');
      var errors = 0;
      final messages = MessagesService('chat-guid');
      await messages.redownloadAttachment('message-guid', rig.attachment, onError: () => errors++);
      expect(errors, 1);
      expect(rig.requests, isEmpty);
      expect(rig.service.getController(rig.attachment.guid), isNull);
    });

    test('a 404 whose guid cannot be repaired fails once without a second request', () async {
      final rig = _Rig();
      rig.attachment.message.target = Message(guid: 'message-guid');
      var fetches = 0;
      rig.onFetchOne = (_) async {
        fetches++;
        return Response(
          requestOptions: RequestOptions(path: ''),
          statusCode: 200,
          data: {
            'data': {'attachments': []},
          },
        );
      };
      var errors = 0;
      final controller = rig.begin();
      controller.errorFuncs.add(() => errors++);
      await rig.until(() => rig.requests.length == 1);
      rig.requests.single.response.completeError(_notFound());
      await rig.until(() => controller.state.value == AttachmentDownloadState.error);
      expect(fetches, 1);
      expect(errors, 1);
      expect(rig.requests, hasLength(1));
      expect(rig.service.getController(rig.attachment.guid), isNull);
    });

    test('promoted original waits behind another active download', () async {
      final rig = _Rig();
      GetIt.I<SettingsService>().settings.maxConcurrentDownloads.value = 1;
      rig.attachmentsService.loadGate = Completer<void>();
      final first = rig.begin();
      await rig.until(() => rig.requests.length == 1);
      rig.join();
      await rig.requests.first.finish(resized: true);
      await rig.until(() => rig.attachmentsService.loadCalls == 1);
      final other = Attachment(
        guid: 'other-guid',
        mimeType: 'image/jpeg',
        transferName: 'other.jpg',
        isOutgoing: false,
      );
      final second = rig.service.startDownload(other, isExplicitDownload: true);
      await rig.until(() => rig.requests.length == 2);
      rig.attachmentsService.loadGate!.complete();
      await rig.until(() => first.state.value == AttachmentDownloadState.queued);
      expect(rig.requests, hasLength(2));
      await rig.requests[1].finish();
      await rig.until(() => second.state.value == AttachmentDownloadState.complete);
      await rig.until(() => rig.requests.length == 3);
      expect(rig.requests.last.maxSize, isNull);
      await rig.requests.last.finish();
      await rig.until(() => first.state.value == AttachmentDownloadState.complete);
    });
  });

  group('explicit exports', () {
    late Directory attachmentsDir;
    setUp(() {
      Database.reset();
      isIsolateOverride = true;
      attachmentsDir = Directory.systemTemp.createTempSync('downloads_export_test');
      if (!GetIt.I.isRegistered<BaseLogger>()) GetIt.I.registerSingleton<BaseLogger>(_FakeLogger());
      GetIt.I.registerSingleton<SettingsService>(_FakeSettingsService());
      GetIt.I<SettingsService>().settings.titleBarStyle.value = BBTitleBarStyle.native;
      GetIt.I.registerSingleton<SocketService>(SocketService());
      GetIt.I.registerSingleton<FilesystemService>(_FakeFilesystemService(attachmentsDir.path));
      GetIt.I.registerSingleton<ChatsService>(_FakeChatsService());
    });
    tearDown(() async {
      isIsolateOverride = false;
      Get.reset();
      await GetIt.I.reset();
      attachmentsDir.deleteSync(recursive: true);
    });

    test('cached resized file with stale caller metadata is replaced before export', () async {
      final rig = _Rig();
      rig.attachment.metadata = {'_lowRes': true};
      final id = Database.attachments.put(rig.attachment);
      final caller = Database.attachments.get(id)!..metadata = null;
      final cached = File(caller.path);
      await cached.parent.create(recursive: true);
      await cached.writeAsBytes(List.filled(_resizedBytes, 1));
      final export = AttachmentsSvc.resolveExplicitFile(caller, forSave: true);
      await rig.until(() => rig.requests.isNotEmpty);
      expect(rig.requests.single.maxSize, isNull);
      await rig.requests.single.finish();
      final file = await export;
      expect(file!.size, _fullBytes);
      expect(caller.metadata?['_lowRes'], isNot(true));
      expect(await cached.length(), _fullBytes);
    });

    test('cached conversion exports original and missing original is fetched', () async {
      final rig = _Rig();
      rig.attachment.mimeType = 'image/heic';
      Database.attachments.put(rig.attachment);
      final original = File(rig.attachment.path);
      await original.parent.create(recursive: true);
      await original.writeAsBytes(List.filled(_fullBytes, 1));
      final converted = File(rig.attachment.convertedPath);
      await converted.writeAsBytes(List.filled(_resizedBytes, 1));
      final local = await AttachmentsSvc.resolveExplicitFile(rig.attachment);
      expect(local!.path, original.path);
      await original.delete();
      final export = AttachmentsSvc.resolveExplicitFile(rig.attachment);
      await rig.until(() => rig.requests.isNotEmpty);
      expect(rig.requests.single.maxSize, isNull);
      await rig.requests.single.finish();
      expect((await export)!.path, original.path);
    });

    test('bulk save joins an automatic transfer and exports the original once', () async {
      final rig = _Rig();
      rig.begin();
      await rig.until(() => rig.requests.length == 1);
      final save = AttachmentsSvc.saveAllToDisk([rig.attachment]);
      await rig.requests.first.finish(resized: true);
      await rig.until(() => rig.requests.length == 2);
      expect(rig.requests.last.maxSize, isNull);
      await rig.requests.last.finish();
      await save;
      expect(rig.attachmentsService.savedFiles, hasLength(1));
      expect(rig.attachmentsService.savedFiles.single.size, _fullBytes);
    });

    test('explicit export follows a replacement controller', () async {
      final rig = _Rig();
      final export = AttachmentsSvc.resolveExplicitFile(rig.attachment);
      await rig.until(() => rig.requests.length == 1);
      final replacement = rig.service.startDownload(rig.attachment, forceFresh: true, isExplicitDownload: true);
      await rig.until(() => rig.requests.length == 2);
      rig.requests.first.response.completeError(Exception('superseded'));
      await rig.requests.last.finish();
      expect((await export)!.size, _fullBytes);
      expect(replacement.state.value, AttachmentDownloadState.complete);
    });

    test('explicit export follows a chain of replacements and completes once', () async {
      final rig = _Rig();
      rig.begin(explicit: true);
      final export = AttachmentsSvc.resolveExplicitFile(rig.attachment);
      await rig.until(() => rig.requests.length == 1);
      rig.service.startDownload(rig.attachment, forceFresh: true, isExplicitDownload: true);
      await rig.until(() => rig.requests.length == 2);
      final last = rig.service.startDownload(rig.attachment, forceFresh: true, isExplicitDownload: true);
      await rig.until(() => rig.requests.length == 3);
      rig.requests[0].response.completeError(Exception('superseded'));
      rig.requests[1].response.completeError(Exception('superseded'));
      await rig.requests[2].finish();
      expect((await export)!.size, _fullBytes);
      await rig.until(() => last.state.value == AttachmentDownloadState.complete);
      expect(rig.requests, hasLength(3));
      expect(rig.subscriberCalls, everyElement(1));
      expect(rig.completions.single.size, _fullBytes);
    });

    test('failed explicit export throws and bulk save leaves the file out', () async {
      final rig = _Rig();
      final export = AttachmentsSvc.resolveExplicitFile(rig.attachment);
      final failure = expectLater(
        export,
        throwsA(allOf(isA<Exception>(), isNot(isA<AttachmentDownloadCancelled>()))),
      );
      await rig.until(() => rig.requests.length == 1);
      rig.requests.single.response.completeError(Exception('server down'));
      await failure;

      final save = AttachmentsSvc.saveAllToDisk([rig.attachment]);
      await rig.until(() => rig.requests.length == 2);
      rig.requests.last.response.completeError(Exception('server down'));
      await save;
      expect(rig.attachmentsService.savedFiles, isEmpty);
    });

    test('a 404 repairs the stale guid and retries once under the new guid', () async {
      final rig = _Rig();
      rig.attachment.message.target = Message(guid: 'message-guid');
      Database.attachments.put(rig.attachment);
      rig.onFetchOne = (_) async => _repairedGuidResponse();

      final controller = rig.begin();
      await rig.until(() => rig.requests.length == 1);
      rig.requests.single.response.completeError(_notFound());
      await rig.until(() => rig.requests.length == 2);
      expect(rig.requests.last.guid, 'repaired-guid');
      await rig.requests.last.finish();
      await rig.until(() => controller.state.value == AttachmentDownloadState.complete);
      expect(rig.requests, hasLength(2));
      expect(rig.completions, hasLength(1));
    });

    test('canceling during stale guid repair sends no second request', () async {
      final rig = _Rig();
      rig.attachment.message.target = Message(guid: 'message-guid');
      Database.attachments.put(rig.attachment);
      final fetchGate = Completer<Response>();
      var fetches = 0;
      rig.onFetchOne = (_) {
        fetches++;
        return fetchGate.future;
      };

      final controller = rig.begin();
      await rig.until(() => rig.requests.length == 1);
      rig.requests.single.response.completeError(_notFound());
      await rig.until(() => fetches == 1);
      controller.cancel();
      fetchGate.complete(_repairedGuidResponse());
      await rig.until(() => rig.attachment.guid == 'repaired-guid');
      await pumpEventQueue();
      expect(rig.requests, hasLength(1));
    });
  });
}

const _pixelPng = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=';
const _resizedBytes = 3;
const _fullBytes = 10;

DioException _notFound() => DioException(
  requestOptions: RequestOptions(path: ''),
  response: Response(requestOptions: RequestOptions(path: ''), statusCode: 404),
);

Response _repairedGuidResponse() => Response(
  requestOptions: RequestOptions(path: ''),
  statusCode: 200,
  data: {
    'data': {
      'attachments': [
        {
          'guid': 'repaired-guid',
          'originalGuid': 'attachment-guid',
          'mimeType': 'image/jpeg',
          'transferName': 'photo.jpg',
        },
      ],
    },
  },
);

class _Request {
  _Request(this.guid, this.maxSize, this.savePath, this.token, this.original);

  final String guid;
  final int? maxSize;
  final String savePath;
  final CancelToken? token;
  final bool original;
  final Completer<Response> response = Completer<Response>();

  Future<void> finish({bool resized = false, List<int>? bytes}) async {
    final file = File(savePath);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes ?? List.filled(resized ? _resizedBytes : _fullBytes, 1));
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
    ConnectivityPlatform.instance = _FakeConnectivity(checkConnectivity ?? () async => [ConnectivityResult.mobile]);
    GetIt.I.registerSingleton<HttpService>(_FakeHttpService(this));
    GetIt.I.registerSingleton<GlobalIsolate>(_FakeGlobalIsolate(this));
    service = AttachmentDownloadService();
    AttachmentDownloader = service;
    AttachmentsSvc = attachmentsService;
  }

  late final AttachmentDownloadService service;
  final attachmentsService = _FakeAttachmentsService();
  final attachment = Attachment(
    guid: 'attachment-guid',
    mimeType: 'image/jpeg',
    transferName: 'photo.jpg',
    isOutgoing: false,
  );
  final requests = <_Request>[];
  final saves = <bool>[];
  final savedLowRes = <bool>[];
  final fileExistedAtSave = <bool>[];
  final completions = <PlatformFile>[];
  final subscriberCalls = <int>[];
  final files = <PlatformFile>[];
  final states = <AttachmentDownloadState>[];
  Completer<void>? saveGate;
  Future<Response> Function(String messageGuid)? onFetchOne;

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

class _FakeConversationController extends Fake implements ConversationViewController {}

class _FakeConnectivity extends ConnectivityPlatform {
  _FakeConnectivity(this._check);

  final Future<List<ConnectivityResult>> Function() _check;
  Stream<List<ConnectivityResult>> changes = const Stream.empty();

  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged => changes;

  @override
  Future<List<ConnectivityResult>> checkConnectivity() => _check();
}

class _FakeHttpService extends Fake implements HttpService {
  _FakeHttpService(_Rig rig)
    : attachment = _FakeAttachmentApi(rig),
      message = _FakeMessageApi(rig);

  @override
  late AttachmentApi attachment;

  @override
  late MessageApi message;
}

class _FakeAttachmentApi extends Fake implements AttachmentApi {
  _FakeAttachmentApi(this._rig);

  final _Rig _rig;

  @override
  Future<Response> download(
    String guid, {
    void Function(int, int)? onReceiveProgress,
    bool original = false,
    int? maxSize,
    CancelToken? cancelToken,
    String? savePath,
  }) {
    final request = _Request(guid, maxSize, savePath!, cancelToken, original);
    _rig.requests.add(request);
    return request.response.future;
  }
}

class _FakeMessageApi extends Fake implements MessageApi {
  _FakeMessageApi(this._rig);

  final _Rig _rig;

  @override
  Future<Response> fetchOne(String guid, {String withQuery = "", CancelToken? cancelToken}) => _rig.onFetchOne!(guid);
}

/// Stands in for the background isolate: records each attachment save, then writes it to the test database.
class _FakeGlobalIsolate extends Fake implements GlobalIsolate {
  _FakeGlobalIsolate(this._rig);

  final _Rig _rig;

  @override
  Future<T> send<T>(IsolateRequestType type, {dynamic input, Duration? customTimeout}) async {
    if (type != IsolateRequestType.saveAttachmentAsync) throw UnimplementedError('$type');
    final saved = Attachment.fromMap(input['attachmentData'] as Map<String, dynamic>);
    _rig.saves.add(saved.isDownloaded);
    _rig.savedLowRes.add(saved.metadata?['_lowRes'] == true);
    final id = await AttachmentActions.saveAttachmentAsync(input);
    _rig.fileExistedAtSave.add(File(saved.path).existsSync());
    if (saved.isDownloaded) await _rig.saveGate?.future;
    return id as T;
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

class _FakeAttachmentsService extends AttachmentsService {
  int loadCalls = 0;
  Completer<void>? loadGate;
  Completer<void>? replacementGate;
  Object? replacementError;
  final savedFiles = <PlatformFile>[];

  @override
  Future<void> saveToDisk(PlatformFile file, {bool isAutoDownload = false, bool isDocument = false}) async {
    savedFiles.add(file);
  }

  @override
  Future<String?> loadImageProperties(Attachment attachment, {String? actualPath}) async {
    loadCalls++;
    await loadGate?.future;
    return null;
  }

  @override
  Future<bool> prepareAttachmentReplacement(Attachment attachment, {required bool deleteOriginal}) async {
    if (deleteOriginal) {
      await replacementGate?.future;
      final error = replacementError;
      if (error != null) throw error;
    }
    return false;
  }
}
