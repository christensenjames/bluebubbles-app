import 'dart:async';
import 'dart:convert';

import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/interfaces/image_interface.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:ffmpeg_kit_flutter_new_min/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new_min/return_code.dart';
import 'package:file_picker/file_picker.dart' hide PlatformFile;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:get/get.dart';
import 'package:image_size_getter/file_input.dart';
import 'package:image_size_getter/image_size_getter.dart' as isg;
import 'package:path/path.dart';
import 'package:bluebubbles/models/models.dart' show AttachmentUploadProgress;
import 'package:bluebubbles/utils/file_utils.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:saver_gallery/saver_gallery.dart';
import 'package:universal_html/html.dart' as html;
import 'package:universal_io/io.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:vcf_dart/vcf_dart.dart';

// ignore: non_constant_identifier_names
AttachmentsService AttachmentsSvc = Get.isRegistered<AttachmentsService>()
    ? Get.find<AttachmentsService>()
    : Get.put(AttachmentsService());

/// Wrapper class for attachments being sent that includes both the file and send progress
class AttachmentWithProgress {
  final PlatformFile file;
  final AttachmentUploadProgress progress;

  AttachmentWithProgress(this.file, this.progress);
}

/// A card can outlive the network that prevented its preview from downloading.
class AttachmentPreviewLoader {
  StreamSubscription<List<ConnectivityResult>>? _network;
  Worker? _policy;
  void Function()? _detach;
  void Function()? _pendingResume;

  Object? load(Attachment attachment, {
    required void Function(PlatformFile) onComplete,
    void Function()? onError,
    bool explicit = false,
  }) {
    dispose();
    return _start(attachment, onComplete, onError, explicit);
  }

  Object? _start(
      Attachment attachment, void Function(PlatformFile) onComplete, void Function()? onError, bool explicit) {
    final content = AttachmentsSvc.getContent(attachment, autoDownload: true, isExplicitDownload: explicit);
    if (content is! AttachmentDownloadController) return content;

    void complete(PlatformFile file) {
      _detach = null;
      dispose();
      onComplete(file);
    }

    void failed() {
      _detach = null;
      if (!content.blockedByNetwork) {
        dispose();
        onError?.call();
      } else if (_network == null) {
        _waitForNetwork(attachment, onComplete, onError);
      } else if (_pendingResume != null) {
        scheduleMicrotask(_pendingResume!);
        _pendingResume = null;
      }
    }

    content.completeFuncs.add(complete);
    content.errorFuncs.add(failed);
    _detach = () {
      content.current.completeFuncs.remove(complete);
      content.current.errorFuncs.remove(failed);
    };
    return attachment;
  }

  void _waitForNetwork(Attachment attachment, void Function(PlatformFile) onComplete, void Function()? onError) {
    late final StreamSubscription<List<ConnectivityResult>> subscription;
    void resume() {
      if (_network != subscription) return;
      if (_detach != null) {
        _pendingResume = resume;
        return;
      }
      final content = _start(attachment, onComplete, onError, false);
      if (content is PlatformFile) {
        dispose();
        onComplete(content);
      }
    }

    void networkChanged(List<ConnectivityResult> results) {
      if (AttachmentsService.isWifiOrEthernet(results)) resume();
    }

    subscription =
        Connectivity().onConnectivityChanged.listen(networkChanged, onError: AttachmentsSvc._logConnectivityError);
    _network = subscription;
    _policy = ever(SettingsSvc.settings.onlyWifiDownload, (onlyWifi) {
      if (!onlyWifi) resume();
    });
    unawaited(Connectivity().checkConnectivity().then(networkChanged, onError: AttachmentsSvc._logConnectivityError));
  }

  void dispose() {
    _detach?.call();
    _detach = null;
    _pendingResume = null;
    _network?.cancel();
    _network = null;
    _policy?.dispose();
    _policy = null;
  }
}

class AttachmentsService extends GetxService {
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  bool _wasOnUnmeteredNetwork = false;
  final Set<String> _upgradingAttachmentGuids = {};
  final Map<String, Future<void>> _replacementPreparations = {};

  /// UI isolate only: the upgrade downloads must not start from a headless worker.
  void watchForLowResUpgrades() {
    if (kIsWeb || _connectivitySubscription != null) return;
    _connectivitySubscription =
        Connectivity().onConnectivityChanged.listen(_handleConnectivityChange, onError: _logConnectivityError);
    unawaited(Connectivity().checkConnectivity().then(_handleConnectivityChange, onError: _logConnectivityError));
  }

  void _logConnectivityError(Object error) =>
      Logger.warn('Connectivity check failed', error: error, tag: 'AttachmentsService');

  void _handleConnectivityChange(List<ConnectivityResult> results) {
    final isUnmetered = isWifiOrEthernet(results);
    if (isUnmetered && !_wasOnUnmeteredNetwork) _upgradeLowResAttachments();
    _wasOnUnmeteredNetwork = isUnmetered;
  }

  /// The already-converted sibling of [basePath], if one is on disk. Checks the
  /// current format first, then the legacy `.png` older builds wrote for HEIC —
  /// those files decode fine, so there's no reason to reconvert.
  /// Null means nothing has been converted yet.
  String? _existingConvertedPath(Attachment attachment, String basePath) {
    for (final candidate in {"$basePath.${attachment.convertedExtension}", "$basePath.png"}) {
      if (File(candidate).existsSync()) return candidate;
    }
    return null;
  }

  /// Whether [attachment] (or its converted sibling) is already on disk at [path]
  /// (defaults to `attachment.path`). Read-only -- unlike [getContent], this never
  /// starts a download, so it's safe to call from a `build()`-time visibility check.
  bool hasLocalFile(Attachment attachment, {String? path}) {
    if (kIsWeb) return attachment.bytes != null;
    final pathName = path ?? attachment.path;
    return File(pathName).existsSync() || _existingConvertedPath(attachment, pathName) != null;
  }

  dynamic getContent(
    Attachment attachment, {
    String? path,
    bool? autoDownload,
    bool isExplicitDownload = false,
    bool suppressAutoSave = false,
    Function(PlatformFile)? onComplete,
  }) {
    if (attachment.guid?.startsWith("temp") ?? false) {
      final sendProgress = OutgoingMsgHandler.attachmentProgress.firstWhereOrNull((e) => e.guid == attachment.guid);
      if (sendProgress != null) {
        // Check if we can also get the file to display behind the progress
        if (!kIsWeb) {
          final pathName = path ?? attachment.path;
          if (File(pathName).existsSync()) {
            final file = PlatformFile(name: attachment.transferName!, path: pathName, size: attachment.totalBytes ?? 0);
            // Return both the file and progress so UI can show image with progress overlay
            return AttachmentWithProgress(file, sendProgress);
          }
        }
        // If we can't get the file, just return the progress
        return sendProgress;
      } else {
        // Check if the temp attachment file was saved locally before send
        // This handles the case where an attachment is being prepared for send
        if (!kIsWeb) {
          final pathName = path ?? attachment.path;
          if (File(pathName).existsSync()) {
            // File exists at the temp path, return it
            return PlatformFile(name: attachment.transferName!, path: pathName, size: attachment.totalBytes ?? 0);
          }

          // If file doesn't exist at temp path, it may have been replaced with a real GUID
          // Try to find the updated attachment from the message
          // This is a fallback for when the UI still references the old temp attachment object
          if (attachment.message.target != null) {
            try {
              final message = attachment.message.target!;
              final messageAttachments = message.dbAttachments;
              final match = messageAttachments.firstWhereOrNull(
                (a) =>
                    !a.guid!.startsWith("temp") &&
                    a.transferName == attachment.transferName &&
                    a.totalBytes == attachment.totalBytes,
              );

              if (match != null) {
                // Found the updated attachment! Check if its file exists
                if (File(match.path).existsSync()) {
                  return PlatformFile(name: match.transferName!, path: match.path, size: match.totalBytes ?? 0);
                }
              }
            } catch (e) {
              // If lookup fails, continue to fallback below
            }
          }

          // Last resort: search for file by name in attachment directories
          // This is less precise but handles edge cases
          try {
            final attachmentsDir = Directory(FilesystemSvc.attachmentsPath);
            if (attachmentsDir.existsSync()) {
              final dirs = attachmentsDir.listSync().whereType<Directory>();
              for (final dir in dirs) {
                final fileName = attachment.transferName;
                if (fileName != null) {
                  final potentialFile = File("${dir.path}/${Attachment.safeFileName(fileName)}");
                  if (potentialFile.existsSync() &&
                      (attachment.totalBytes == null || potentialFile.lengthSync() == attachment.totalBytes)) {
                    return PlatformFile(name: fileName, path: potentialFile.path, size: attachment.totalBytes ?? 0);
                  }
                }
              }
            }
          } catch (e) {
            // If search fails, fall through to return attachment
          }
        }
        return attachment;
      }
    }

    if (attachment.guid?.contains("demo") ?? false) {
      return PlatformFile(
        name: attachment.transferName!,
        path: null,
        size: attachment.totalBytes ?? 0,
        bytes: Uint8List.fromList([]),
      );
    }

    if (kIsWeb || attachment.guid == null) {
      if (attachment.bytes == null && (autoDownload ?? SettingsSvc.settings.autoDownload.value)) {
        // Only start a download when there is actually a GUID to request from the server.
        // Pre-picked / ephemeral attachments (guid == null) cannot be downloaded; returning
        // the bare Attachment here will show a placeholder in the UI rather than crashing.
        if (attachment.guid != null) {
          return AttachmentDownloader.startDownload(
            attachment,
            isExplicitDownload: isExplicitDownload,
            suppressAutoSave: suppressAutoSave,
            onComplete: onComplete,
          );
        }
        // No GUID and no bytes — return a PlatformFile with whatever path is available.
        return PlatformFile(name: attachment.transferName!, path: path, size: attachment.totalBytes ?? 0);
      } else {
        return PlatformFile(
          name: attachment.transferName!,
          path: path,
          size: attachment.totalBytes ?? 0,
          bytes: attachment.bytes,
        );
      }
    }

    final pathName = path ?? attachment.path;
    final convertedPath = _existingConvertedPath(attachment, pathName);
    final localFileExists = hasLocalFile(attachment, path: pathName);

    final needsOriginal =
        localFileExists &&
        isExplicitDownload &&
        (AttachmentDownloader.getController(attachment.guid) != null || _syncLowResFlag(attachment));

    // Prefer local file presence over the persisted flag because isDownloaded can
    // drift out of sync with filesystem state (e.g. failed display / stale DB flag).
    if (localFileExists && !needsOriginal) {
      // For images, check if we need HEIC/TIFF conversion. Both fall back to the
      // original when nothing has been converted yet — iOS/macOS decode HEIC
      // natively, and everywhere else conversion happens on first display.
      String? compatiblePath = pathName;
      final needsConversion =
          (attachment.mimeType?.contains('image/hei') ?? false) ||
          (attachment.mimeType?.contains('image/tif') ?? false);
      if (needsConversion) {
        compatiblePath = convertedPath ?? pathName;
      } else if (!File(pathName).existsSync() && convertedPath != null) {
        // Fallback when original file is gone but converted file remains.
        compatiblePath = convertedPath;
      }

      return PlatformFile(name: attachment.transferName!, path: compatiblePath, size: attachment.totalBytes ?? 0);
    } else if (needsOriginal ||
        AttachmentDownloader.getController(attachment.guid) != null ||
        (autoDownload ?? SettingsSvc.settings.autoDownload.value)) {
      return AttachmentDownloader.startDownload(
        attachment,
        isExplicitDownload: isExplicitDownload,
        suppressAutoSave: suppressAutoSave,
        onComplete: onComplete,
      );
    } else {
      return attachment;
    }
  }

  String createAppleLocation(double longitude, double latitude) {
    List<String> lines = [
      "BEGIN:VCARD",
      "VERSION:3.0",
      "PRODID:-//Apple Inc.//macOS 13.0//EN",
      "N:;Current Location;;;",
      "FN:Current Location",
      "URL;type=pref:https://maps.apple.com/?ll=$longitude\\,$latitude&q=$longitude\\,$latitude",
      "END:VCARD",
      "",
    ];
    return lines.join("\n");
  }

  String? parseAppleLocationUrl(String appleLocation) {
    final lines = appleLocation.split("\n");
    final line = lines.firstWhereOrNull((e) => e.contains("URL"));
    if (line != null) {
      return line.split("pref:").last;
    } else {
      return null;
    }
  }

  ContactV2 parseAppleContact(String appleContact) {
    final contact = VCardStack.fromData(appleContact).items.first;
    final nameVals = contact.findFirstProperty(VConstants.name)?.values;
    final c = ContactV2(
      nativeContactId: randomString(8),
      displayName: contact.findFirstProperty(VConstants.formattedName)?.values.firstOrNull ?? "Unknown",
      firstName: nameVals?.elementAtOrNull(1),
      lastName: nameVals?.elementAtOrNull(0),
      middleName: nameVals?.elementAtOrNull(2),
      namePrefix: nameVals?.elementAtOrNull(3),
      nameSuffix: nameVals?.elementAtOrNull(4),
    );
    c.phoneNumbers = (contact.findFirstProperty(VConstants.phone)?.values ?? [])
        .map((v) => ContactPhone(number: v.toString(), label: ''))
        .toList();
    c.emailAddresses = (contact.findFirstProperty(VConstants.email)?.values ?? [])
        .map((v) => ContactEmail(address: v.toString(), label: ''))
        .toList();
    return c;
  }

  /// Saves [attachments] to the device as one batch (a "download all" / "save selected" action).
  ///
  /// Asks for a destination folder once, if this platform asks at all: always on desktop, and on Android only
  /// with "Ask where to save". Any attachment that isn't on the device yet is downloaded first (joining a
  /// download already in progress). Everything is then saved and one summary snackbar is shown. Attachments
  /// that can't be fetched from the server (still sending, or no GUID) and have no local file count as failed.
  ///
  /// A single attachment goes through [saveToDisk], so it keeps the one-file flow (desktop "Save As").
  Future<void> saveAllToDisk(Iterable<Attachment> attachments) async {
    final list = attachments.toList();
    if (list.isEmpty) return;

    if (list.length == 1 || kIsWeb) {
      // Web (deprecated) can only hand the browser one download per file.
      for (final attachment in list) {
        final file = await _resolveForSave(attachment);
        if (file != null) await saveToDisk(file, isDocument: _isDocument(attachment));
      }
      return;
    }

    String? directory;
    if (kIsDesktop) {
      directory = await _pickSaveDirectory(initialDirectory: await FilesystemSvc.downloadsDirectory);
      if (directory == null) return;
    } else if (batchSaveAsksForFolder) {
      directory = await _pickSaveDirectory(initialDirectory: SettingsSvc.settings.autoSaveDocsLocation.value);
      if (directory == null) return;
    }

    final pending = list.where((a) => getContent(a, autoDownload: false) is! PlatformFile).length;
    if (pending > 0) {
      showSnackbar('Downloading', 'Downloading ${_attachmentCount(pending)} before saving…',
          type: SnackbarType.info, durationMs: 3000);
    }
    final files = await Future.wait(list.map(_resolveForSave));

    var saved = 0;
    var savedToGallery = false;
    String? savedToFolder;
    for (int i = 0; i < list.length; i++) {
      final file = files[i];
      if (file == null) continue;
      try {
        if (kIsDesktop) {
          await _copyIntoDirectory(file, directory!);
          savedToFolder = directory;
        } else {
          final folder = await _writeOnMobile(file, directory: directory, isDocument: _isDocument(list[i]));
          if (folder == null) {
            savedToGallery = true;
          } else {
            savedToFolder = folder;
          }
        }
        saved++;
      } catch (e, s) {
        Logger.error('Failed to save attachment ${list[i].guid}', error: e, trace: s, tag: 'AttachmentsService');
      }
    }

    final failed = list.length - saved;
    if (saved == 0) {
      return showSnackbar('Error', 'Failed to save ${_attachmentCount(list.length)}!', type: SnackbarType.error);
    }
    final where = savedToGallery && savedToFolder != null
        ? ''
        : savedToGallery
            ? ' to gallery'
            : ' to ${FilesystemSvc.toDisplayPath(savedToFolder!)}';
    final failedNote = failed > 0 ? ' ($failed failed)' : '';
    final folder = savedToFolder;
    showSnackbar(
      'Success',
      'Saved ${_attachmentCount(saved)}$where!$failedNote',
      durationMs: 3000,
      actionLabel: kIsDesktop && folder != null ? 'OPEN FOLDER' : null,
      onAction: kIsDesktop && folder != null ? () => launchUrl(Uri.directory(folder)) : null,
    );
  }

  /// Whether [saveAllToDisk] (for more than one attachment) starts by asking for a destination folder: always on
  /// desktop, and on Android with "Ask where to save". Callers that would otherwise confirm a multi-file save can
  /// skip their own prompt then.
  bool get batchSaveAsksForFolder => !kIsWeb && (kIsDesktop || SettingsSvc.settings.askWhereToSave.value);

  static String _attachmentCount(int n) => n == 1 ? '1 attachment' : '$n attachments';

  static bool _isDocument(Attachment a) => a.mimeStart != 'image' && a.mimeStart != 'video';

  /// How long [saveAllToDisk] waits on a download that is running but has stopped making progress before
  /// counting it as failed, so one stuck download can't hold back the rest of the batch and its summary.
  /// Downloads still queued behind others (at most two run at once) don't count down.
  static const Duration _stalledDownloadTimeout = Duration(minutes: 2);

  /// The attachment's file, downloading it first when it isn't on the device. Null when it can't be fetched,
  /// the download fails, or it stalls for [_stalledDownloadTimeout].
  Future<PlatformFile?> _resolveForSave(Attachment attachment) {
    final content = getContent(attachment, autoDownload: false, isExplicitDownload: true, suppressAutoSave: true);
    if (content is PlatformFile) {
      final local = _localOriginal(attachment);
      if (local != null) return Future.value(local);
      if (kIsWeb || attachment.guid == null || attachment.guid!.startsWith('temp')) return Future.value(content);
    }
    if (attachment.guid == null || attachment.guid!.startsWith("temp")) return Future.value(null);

    final completer = Completer<PlatformFile?>();
    void finish(PlatformFile? file) {
      if (!completer.isCompleted) completer.complete(file);
    }

    late final AttachmentDownloadController controller;
    controller = AttachmentDownloader.startDownload(
      attachment,
      isExplicitDownload: true,
      suppressAutoSave: true,
      onComplete: (PlatformFile file) {
        _adoptDownload(controller, attachment, file);
        finish(file);
      },
      onError: () => finish(null),
    );

    Timer? stallTimer;
    AttachmentDownloadController watched = controller;
    StreamSubscription? stateSubscription;
    StreamSubscription? progressSubscription;
    void watchCurrent() {
      final current = controller.current;
      if (!identical(watched, current) || stateSubscription == null) {
        stateSubscription?.cancel();
        progressSubscription?.cancel();
        watched = current;
        stateSubscription = watched.state.listen((_) => watchCurrent());
        progressSubscription = watched.progress.listen((_) => watchCurrent());
      }
      stallTimer?.cancel();
      if (watched.state.value != AttachmentDownloadState.downloading) return;
      stallTimer = Timer(_stalledDownloadTimeout, () {
        Logger.warn('Download of ${attachment.guid} stalled; leaving it out of the batch save',
            tag: 'AttachmentsService');
        finish(null);
      });
    }
    watchCurrent();
    return completer.future.whenComplete(() {
      stallTimer?.cancel();
      stateSubscription?.cancel();
      progressSubscription?.cancel();
    });
  }

  Future<String?> _pickSaveDirectory({String? initialDirectory}) => FilePicker.getDirectoryPath(
        initialDirectory: initialDirectory,
        dialogTitle: 'Choose a location to save these files',
        windowsOptions: const WindowsOptions(lockParentWindow: true),
        linuxOptions: const LinuxOptions(lockParentWindow: true),
      );

  /// Copies [file] into [directory] without overwriting: a name already taken gets " (1)", " (2)", ...
  Future<void> _copyIntoDirectory(PlatformFile file, String directory) async {
    final target = _availablePath(directory, file.name);
    if (file.path != null) {
      await File(file.path!).copy(target);
    } else {
      await File(target).writeAsBytes(file.bytes!);
    }
  }

  static String _availablePath(String directory, String name) {
    name = basename(name);
    var candidate = join(directory, name);
    final stem = basenameWithoutExtension(name);
    final ext = extension(name);
    for (var i = 1; File(candidate).existsSync(); i++) {
      candidate = join(directory, '$stem ($i)$ext');
    }
    return candidate;
  }

  /// Android save without any prompt or snackbar. Returns the folder written to, or null when the file went to
  /// the gallery and documents to the documents folder from settings.
  Future<String?> _writeOnMobile(PlatformFile file, {String? directory, bool isDocument = false}) async {
    if (directory == null && !isDocument) {
      File? tempFile;
      try {
        final String path;
        if (file.path == null && file.bytes != null) {
          tempFile = File(join(FilesystemSvc.appTempPath, '${randomString(8)}${extension(file.name)}'));
          await tempFile.create(recursive: true);
          await tempFile.writeAsBytes(file.bytes!);
          path = tempFile.path;
        } else {
          path = file.path!;
        }
        final result = await SaverGallery.saveFile(
          filePath: path,
          fileName: file.name,
          albumPath: SettingsSvc.settings.autoSavePicsLocation.value,
          skipIfExists: false,
        );
        if (result.isSuccess) return null;
        Logger.warn('Gallery save failed: ${result.errorMessage}');
      } catch (ex, stack) {
        Logger.warn('Gallery save failed', error: ex, trace: stack);
      } finally {
        if (tempFile != null) {
          try {
            if (await tempFile.exists()) await tempFile.delete();
          } catch (ex, stack) {
            Logger.error('Failed to delete temporary attachment!', error: ex, trace: stack);
          }
        }
      }
    }
    final savePath = directory ?? SettingsSvc.settings.autoSaveDocsLocation.value;
    await _copyIntoDirectory(file, savePath);
    return savePath;
  }

  Future<void> saveToDisk(PlatformFile file, {bool isAutoDownload = false, bool isDocument = false}) async {
    if (kIsWeb) {
      final content = base64.encode(file.bytes!);
      // create a fake download element and "click" it
      html.AnchorElement(href: "data:application/octet-stream;charset=utf-16le;base64,$content")
        ..setAttribute("download", file.name)
        ..click();
    } else if (kIsDesktop) {
      if (file.path == null && file.bytes == null) {
        return showSnackbar('Error', 'That attachment has no data to save!', type: SnackbarType.error);
      }

      final String? picked;
      try {
        picked = await saveFileAs(
          fileName: file.name,
          initialDirectory: await FilesystemSvc.downloadsDirectory,
          sourcePath: file.path,
          bytes: file.path == null ? file.bytes : null,
        );
      } catch (ex, stack) {
        Logger.error('Failed to save attachment!', error: ex, trace: stack);
        return showSnackbar('Error', 'Failed to save attachment!', type: SnackbarType.error);
      }

      if (picked == null) return;
      // Non-nullable copy: the null check above doesn't promote inside the
      // snackbar's callback.
      final String savePath = picked;

      showSnackbar(
        'Success',
        'Saved attachment to ${basename(savePath)}!',
        durationMs: 3000,
        actionLabel: "Open file",
        onAction: () => launchUrl(Uri.file(savePath)),
        type: SnackbarType.success,
      );
    } else {
      String? directory;
      if (SettingsSvc.settings.askWhereToSave.value && !isAutoDownload) {
        directory = await FilePicker.getDirectoryPath(
          initialDirectory: SettingsSvc.settings.autoSaveDocsLocation.value,
          dialogTitle: 'Choose a location to save this file',
          windowsOptions: const WindowsOptions(lockParentWindow: true),
          linuxOptions: const LinuxOptions(lockParentWindow: true),
        );
        if (directory == null) return;
      }

      try {
        final folder = await _writeOnMobile(file, directory: directory, isDocument: isDocument);
        if (isAutoDownload) return;
        if (folder == null) {
          showSnackbar('Success', 'Saved attachment to gallery!', type: SnackbarType.success);
        } else {
          showSnackbar('Success', 'Saved attachment to ${FilesystemSvc.toDisplayPath(folder)} folder!',
              type: SnackbarType.success);
        }
      } catch (ex, stack) {
        Logger.error('Failed to save attachment!', error: ex, trace: stack);
        showSnackbar('Error', 'Failed to save attachment!', type: SnackbarType.error);
      }
    }
  }

  static bool isWifiOrEthernet(List<ConnectivityResult> results) =>
      results.contains(ConnectivityResult.wifi) || results.contains(ConnectivityResult.ethernet);

  /// Whether auto-download is allowed by settings (and optional storage permission).
  ///
  /// [requestStoragePermission] is for in-conversation downloads. The pin-grid
  /// preview path passes false so a list tile never pops a permission dialog.
  Future<bool> canAutoDownload({bool requestStoragePermission = true}) async {
    if (requestStoragePermission) {
      final canSave = (await Permission.storage.request()).isGranted;
      if (!canSave) return false;
    }
    if (!SettingsSvc.settings.autoDownload.value) return false;
    if (!SettingsSvc.settings.onlyWifiDownload.value) return true;
    try {
      return isWifiOrEthernet(await Connectivity().checkConnectivity());
    } catch (error) {
      _logConnectivityError(error);
      return false;
    }
  }

  void _upgradeLowResAttachments() {
    final attachments = Database.runInTransaction(TxMode.read, () {
      final query = Database.attachments.query(Attachment_.dbMetadata.contains('"_lowRes":true')).build();
      try {
        return query.find();
      } finally {
        query.close();
      }
    });

    for (final attachment in attachments) {
      final guid = attachment.guid;
      if (guid == null || !_upgradingAttachmentGuids.add(guid)) continue;
      AttachmentDownloader.startDownload(
        attachment,
        onComplete: (file) {
          _upgradingAttachmentGuids.remove(guid);
          _publishDownload(attachment, file);
        },
        onError: () => _upgradingAttachmentGuids.remove(guid),
      );
    }
  }

  void _copyDownloadedProperties(Attachment downloaded, Attachment target) {
    if (identical(downloaded, target)) return;
    target
      ..metadata = downloaded.metadata
      ..exif = downloaded.exif
      ..width = downloaded.width
      ..height = downloaded.height;
  }

  void _publishDownload(Attachment downloaded, PlatformFile file) {
    final message = downloaded.message.target;
    final chatGuid = message?.chat.target?.guid;
    final messageGuid = message?.guid;
    final guid = downloaded.guid;
    if (chatGuid == null || messageGuid == null || guid == null) return;
    final state = maybeFindMessagesSvc(chatGuid)?.getAttachmentState(messageGuid, guid);
    if (state == null) return;
    _copyDownloadedProperties(downloaded, state.attachment);
    state.updateResolvedFileInternal(file);
  }

  PlatformFile? _localOriginal(Attachment attachment) {
    if (kIsWeb || attachment.guid == null || attachment.guid!.startsWith('temp')) return null;
    final original = File(attachment.path);
    if (!original.existsSync()) return null;
    return PlatformFile(name: attachment.transferName!, path: original.path, size: original.lengthSync());
  }

  void _adoptDownload(AttachmentDownloadController controller, Attachment caller, PlatformFile file) {
    _copyDownloadedProperties(controller.current.attachment, caller);
    _publishDownload(controller.current.attachment, file);
  }

  bool _syncLowResFlag(Attachment attachment) {
    // The caller's on-screen instance can predate the resized download; the stored row is current.
    final stored = Database.runInTransaction(TxMode.read, () {
      final query = Database.attachments.query(Attachment_.guid.equals(attachment.guid!)).build();
      try {
        return query.findFirst();
      } finally {
        query.close();
      }
    });
    if ((stored ?? attachment).metadata?['_lowRes'] != true) return false;
    attachment.metadata = {...?attachment.metadata, '_lowRes': true};
    return true;
  }

  /// Original file for an explicit export, downloading it if needed; falls back to [current] and throws on failure.
  Future<PlatformFile?> resolveExplicitFile(Attachment attachment, {PlatformFile? current, bool forSave = false}) async {
    final done = Completer<PlatformFile>();
    final content = getContent(
      attachment,
      autoDownload: true,
      isExplicitDownload: true,
      suppressAutoSave: forSave,
      onComplete: done.complete,
    );
    final AttachmentDownloadController controller;
    if (content is AttachmentDownloadController) {
      controller = content;
    } else if (content is PlatformFile && !kIsWeb && attachment.guid != null && !attachment.guid!.startsWith('temp')) {
      final local = _localOriginal(attachment);
      if (local != null) return local;
      controller = AttachmentDownloader.startDownload(
        attachment,
        isExplicitDownload: true,
        suppressAutoSave: forSave,
        onComplete: done.complete,
      );
    } else {
      return current ?? (content is PlatformFile ? content : null);
    }

    controller.errorFuncs.add(() => done.completeError(controller.cancelled
        ? AttachmentDownloadCancelled()
        : controller.current.failure ?? Exception('Failed to download ${attachment.transferName ?? attachment.guid}')));
    final file = await done.future;
    _adoptDownload(controller, attachment, file);
    return file;
  }

  Future<bool> prepareAttachmentReplacement(Attachment attachment, {required bool deleteOriginal}) async {
    var updateAttachment = false;
    if (deleteOriginal && attachment.isDownloaded) {
      attachment.isDownloaded = false;
      updateAttachment = true;
    }

    if (!kIsWeb) {
      final convertedPaths = {attachment.convertedPath, attachment.legacyConvertedPath};
      for (final path in {attachment.path, ...convertedPaths}) {
        invalidateVideoThumbnail(path);
      }
      final pathsToDelete = {
        for (final path in {attachment.path, ...convertedPaths})
          ...[_videoThumbnailPath(path), _unprobedVideoThumbnailPath(path)],
        if (deleteOriginal) attachment.path,
        for (final path in convertedPaths)
          if (path != attachment.path) path,
      };

      for (final path in pathsToDelete) {
        final file = File(path);
        try {
          if (await file.exists()) await file.delete();
        } on PathNotFoundException {
          // The file can disappear between the existence check and deletion.
        }
      }
      await deleteImagePreviews(attachment);

      final imageCache = PaintingBinding.instance.imageCache;
      for (final path in {attachment.path, ...convertedPaths, ...pathsToDelete}) {
        imageCache.evict(FileImage(File(path)));
      }
    }

    if (attachment.metadata != null) {
      attachment.metadata!.remove('_dimensions_processed');
      attachment.metadata!.remove('_orientation_processed');
      attachment.metadata!.remove('_orientation');
      attachment.metadata!.remove('_raw_width');
      attachment.metadata!.remove('_raw_height');
      updateAttachment = true;
    }

    if (attachment.height != null || attachment.width != null) {
      attachment.height = null;
      attachment.width = null;
      updateAttachment = true;
    }

    if (attachment.exif != null) {
      attachment.exif = null;
      updateAttachment = true;
    }

    return updateAttachment;
  }

  Future<void> redownloadAttachment(
    Attachment attachment, {
    Function(PlatformFile)? onComplete,
    Function()? onError,
  }) async {
    if (attachment.guid == null || attachment.guid!.startsWith('temp')) {
      return;
    }
    late final AttachmentDownloadController controller;
    controller = AttachmentDownloader.startDownload(
      attachment,
      isExplicitDownload: true,
      forceFresh: true,
      deferred: true,
      onComplete: onComplete,
      onError: onError ?? () {
        if (identical(controller.current, controller) && !controller.cancelled) {
          showSnackbar('Error', 'Failed to download ${attachment.transferName ?? 'attachment'}!',
              type: SnackbarType.error);
        }
      },
    );
    final guid = attachment.guid!;
    final previousPreparation = _replacementPreparations[guid];
    final preparationDone = Completer<void>();
    _replacementPreparations[guid] = preparationDone.future;

    // Clear in-memory payload so stale bytes are not treated as a completed file.
    attachment.bytes = null;

    // Drop the cached VideoController -- its decode/aspect ratio is from the file we're
    // about to replace.
    final chatGuid = attachment.message.target?.chat.target?.guid;
    if (chatGuid != null && Get.isRegistered<ConversationViewController>(tag: chatGuid)) {
      Get.find<ConversationViewController>(tag: chatGuid).invalidateVideoPlayer(attachment.guid!);
    }

    try {
      if (previousPreparation != null) await previousPreparation;
      if (!identical(controller.current, controller)) return;
      final updateAttachment = await prepareAttachmentReplacement(attachment, deleteOriginal: true);
      if (updateAttachment) await attachment.saveAsync(null);
      if (identical(controller.current, controller)) controller.release();
    } catch (e, s) {
      if (!identical(controller.current, controller)) return;
      await controller.fail('re-download preparation failed', error: e, trace: s);
      rethrow;
    } finally {
      if (identical(_replacementPreparations[guid], preparationDone.future)) {
        _replacementPreparations.remove(guid);
      }
      preparationDone.complete();
    }
  }

  /// Returns the RAW (decode-native, unrotated) pixel size read straight from
  /// the container/SOF header. This is the authoritative dimension source —
  /// EXIF dimension tags are metadata and can disagree with the actual pixels.
  Future<Size> getImageSizing(String filePath) async {
    try {
      dynamic file = File(filePath);
      final sizeResult = await isg.ImageSizeGetter.getSizeResultAsync(AsyncInput(FileInput(file)));
      final size = sizeResult.size;
      return Size(size.width.toDouble(), size.height.toDouble());
    } catch (ex) {
      return const Size(0, 0);
    }
  }

  /// Returns the on-disk thumbnail path for [filePath] if one already exists there, else null.
  /// A plain existence check -- disk is the only source of truth, so there's no cache to
  /// invalidate when a video gets redownloaded/replaced.
  String? getCachedVideoThumbnailSync(String filePath) {
    final cachedPath = _videoThumbnailPath(filePath);
    if (File(cachedPath).existsSync()) return cachedPath;
    final unprobedPath = _unprobedVideoThumbnailPath(filePath);
    return File(unprobedPath).existsSync() ? unprobedPath : null;
  }

  // .v2: v1 HDR thumbnails were extracted unconverted.
  static String _videoThumbnailPath(String filePath) => "$filePath.v2.thumbnail";
  static String _unprobedVideoThumbnailPath(String filePath) => "$filePath.v2.unprobed";
  static final _reprobedVideoPaths = <String>{};
  static final _videoThumbnailFlights = <String, ({Object token, Future<String?> future})>{};
  static int _thumbnailTempId = 0;

  void invalidateVideoThumbnail(String filePath) {
    _videoThumbnailFlights.remove(filePath);
    _reprobedVideoPaths.remove(filePath);
  }

  // ffmpeg-kit min has no zscale; iall=bt2020 overrides the arib-std-b67 tags that colorspace rejects.
  static const _hdrToSdrFilter = 'colorspace=all=bt709:iall=bt2020:space=smpte170m';

  /// The filter chain behind every video thumbnail. Shared by the ffmpeg-kit path and the arm64
  /// Linux shell-out below so the two can't drift apart.
  ///
  /// Rotation is left to ffmpeg's default `-autorotate`, which handles iPhone .mov rotation flags
  /// correctly on its own.
  /// `thumbnail`: scans a short frame window for a non-blank one (iPhone clips often open on a
  /// black frame).
  /// `scale=iw*sar:ih,setsar=1`: bakes sample aspect ratio into pixel dimensions before the
  /// box-fit -- some .mov clips have non-1:1 SAR, and a plain `scale=W:H` ignores it, unlike real
  /// playback (mpv/media_kit), producing a wrongly-proportioned thumbnail.
  /// `scale=512:512:force_original_aspect_ratio=decrease`: the actual box-fit.
  static String _thumbnailFilter({required bool hdr}) =>
      'thumbnail,${hdr ? '$_hdrToSdrFilter,' : ''}'
      'scale=iw*sar:ih,setsar=1,scale=512:512:force_original_aspect_ratio=decrease';

  // PQ excluded: colorspace has no PQ curve.
  Future<bool?> _needsHdrToSdr(String filePath) async {
    try {
      final args = [
        '-v',
        'error',
        '-select_streams',
        'v:0',
        '-show_entries',
        'stream=color_primaries,color_transfer',
        '-of',
        'default=nw=1',
        filePath,
      ];
      final String output;
      if (_useSystemFfmpeg) {
        final result = await Process.run('ffprobe', args);
        if (result.exitCode != 0) {
          Logger.warn('ffprobe failed for $filePath (rc=${result.exitCode}) stderr=${result.stderr}',
              tag: 'VideoThumbnail');
          return null;
        }
        output = result.stdout as String;
      } else {
        final session = await FFprobeKit.executeWithArguments(args);
        final returnCode = await session.getReturnCode();
        if (!ReturnCode.isSuccess(returnCode)) {
          final logs = await session.getAllLogsAsString();
          Logger.warn('ffprobe failed for $filePath (rc=$returnCode) logs=$logs', tag: 'VideoThumbnail');
          return null;
        }
        output = await session.getOutput() ?? '';
      }
      return output.contains('color_primaries=bt2020') && !output.contains('color_transfer=smpte2084');
    } catch (e, s) {
      Logger.warn('HDR probe failed for $filePath', error: e, trace: s, tag: 'VideoThumbnail');
      return null;
    }
  }

  static final _useSystemFfmpeg = Platform.isLinux && Platform.version.contains('linux_arm64');

  /// Generates (or reuses) a video thumbnail and returns the path to it on disk -- never loads
  /// the decoded thumbnail into memory as bytes, so callers must render it via [Image.file].
  ///
  /// A usable `$filePath.v2.thumbnail` is reused without probing. A path with only `$filePath.v2.unprobed`
  /// is probed again once per app session, then served from the unprobed file. Otherwise a new thumbnail
  /// is generated: cached there when the HDR probe succeeds, written to `$filePath.v2.unprobed` when it
  /// fails, and to a temp file when [useCachedFile] is false.
  Future<String?> getVideoThumbnail(String filePath, {bool useCachedFile = true}) {
    if (!useCachedFile) return _generateVideoThumbnail(filePath, useCachedFile: false);
    final existing = _videoThumbnailFlights[filePath];
    if (existing != null) return existing.future;
    final generation = Object();
    final future = _generateVideoThumbnail(filePath, useCachedFile: true, generation: generation);
    _videoThumbnailFlights[filePath] = (token: generation, future: future);
    return future.whenComplete(() {
      if (identical(_videoThumbnailFlights[filePath]?.future, future)) {
        _videoThumbnailFlights.remove(filePath);
      }
    });
  }

  Future<String?> _generateVideoThumbnail(String filePath, {required bool useCachedFile, Object? generation}) async {
    final cachedPath = _videoThumbnailPath(filePath);
    final unprobedPath = _unprobedVideoThumbnailPath(filePath);
    var cachedLowRes = false;
    var unprobedExists = false;
    if (useCachedFile) {
      final cachedExists = await File(cachedPath).exists();
      cachedLowRes = cachedExists && await _isLowResThumbnailFile(cachedPath);
      if (!identical(_videoThumbnailFlights[filePath]?.token, generation)) return null;
      if (cachedExists && !cachedLowRes) return cachedPath;
      unprobedExists = await File(unprobedPath).exists();
      if (!identical(_videoThumbnailFlights[filePath]?.token, generation)) return null;
      if (unprobedExists && !_reprobedVideoPaths.add(filePath)) {
        if (cachedLowRes && File(cachedPath).existsSync()) File(cachedPath).deleteSync();
        return unprobedPath;
      }
    }

    final hdr = await _needsHdrToSdr(filePath);
    if (useCachedFile && !identical(_videoThumbnailFlights[filePath]?.token, generation)) return null;
    if (useCachedFile && hdr == null) {
      _reprobedVideoPaths.add(filePath);
      if (unprobedExists) {
        if (cachedLowRes && File(cachedPath).existsSync()) File(cachedPath).deleteSync();
        return unprobedPath;
      }
    }
    final destPath = !useCachedFile
        ? join(FilesystemSvc.sysTempPath, "thumbnail_${DateTime.now().microsecondsSinceEpoch}.jpg")
        : hdr == null
            ? unprobedPath
            : cachedPath;
    final outputPath = useCachedFile
        ? join(dirname(filePath), '.video-thumbnail-${DateTime.now().microsecondsSinceEpoch}-${_thumbnailTempId++}.tmp')
        : destPath;

    final filter = _thumbnailFilter(hdr: hdr ?? false);

    bool success;

    // Forced -f mjpeg: the cached and unprobed dest paths have no image extension for ffmpeg to
    // infer a format from.
    final args = [
      '-y',
      '-i', filePath,
      '-vf', filter,
      '-frames:v', '1',
      '-q:v', '2',
      '-f', 'mjpeg',
      outputPath,
    ];

    try {
      if (_useSystemFfmpeg) {
        final result = await Process.run('ffmpeg', args);
        success = result.exitCode == 0;
        if (!success) {
          Logger.warn('ffmpeg thumbnail failed for $filePath (rc=${result.exitCode}) stderr=${result.stderr}',
              tag: 'VideoThumbnail');
        }
      } else {
        final session = await FFmpegKit.executeWithArguments(args);
        final returnCode = await session.getReturnCode();
        success = ReturnCode.isSuccess(returnCode);
        if (!success) {
          final logs = await session.getAllLogsAsString();
          Logger.warn('ffmpeg thumbnail failed for $filePath (rc=$returnCode) command=$args logs=$logs',
              tag: 'VideoThumbnail');
        }
      }
      if (!success) {
        if (useCachedFile && await File(outputPath).exists()) await File(outputPath).delete();
        if (useCachedFile && !identical(_videoThumbnailFlights[filePath]?.token, generation)) return null;
        if (useCachedFile && cachedLowRes) {
          final old = File(cachedPath);
          if (old.existsSync()) old.deleteSync();
          PaintingBinding.instance.imageCache.evict(FileImage(old));
        }
        return unprobedExists ? unprobedPath : null;
      }
      if (useCachedFile) {
        if (!identical(_videoThumbnailFlights[filePath]?.token, generation)) {
          final output = File(outputPath);
          if (output.existsSync()) output.deleteSync();
          return null;
        }
        File(outputPath).renameSync(destPath);
        PaintingBinding.instance.imageCache.evict(FileImage(File(destPath)));
        if (destPath == unprobedPath && cachedLowRes) {
          final old = File(cachedPath);
          if (old.existsSync()) old.deleteSync();
          PaintingBinding.instance.imageCache.evict(FileImage(old));
        }
      }
      return destPath;
    } catch (ex, stacktrace) {
      if (useCachedFile && await File(outputPath).exists()) await File(outputPath).delete();
      Logger.error('ffmpeg thumbnail threw for $filePath -> $destPath', error: ex, trace: stacktrace, tag: 'VideoThumbnail');
      rethrow;
    }
  }

  /// Thumbnails were historically generated at 128px, which looks blurry now that video previews
  /// render at message-bubble size — treat those disk caches as stale so they get regenerated.
  Future<bool> _isLowResThumbnailFile(String path) async {
    try {
      final sizeResult = await isg.ImageSizeGetter.getSizeResultAsync(AsyncInput(FileInput(File(path))));
      final size = sizeResult.size;
      return size.width < 256 && size.height < 256;
    } catch (ex) {
      Logger.debug('_isLowResThumbnailFile: could not read header for $path ($ex)', tag: 'VideoThumbnail');
      return false;
    }
  }

  /// Synchronous [ensureImageCompatibility]: the path if no conversion is pending, else null.
  String? readyCompatiblePath(Attachment attachment, {String? actualPath}) {
    final filePath = actualPath ?? attachment.path;
    final mime = attachment.mimeType;
    if (kIsWeb || mime == null || attachment.mimeStart != "image") return filePath;
    if (mime.contains('image/tif')) {
      final convertedPath = "$filePath.png";
      return File(convertedPath).existsSync() ? convertedPath : null;
    }
    if (mime.contains('image/hei') && !Platform.isIOS && !Platform.isMacOS) {
      return _existingConvertedPath(attachment, filePath);
    }
    return filePath;
  }

  /// Converts HEIC/TIFF images to PNG if needed (only on platforms that don't support them natively).
  /// Also extracts image dimensions and metadata lazily.
  /// Returns the path to use (converted or original), or null if conversion failed.
  Future<String?> ensureImageCompatibility(Attachment attachment, {String? actualPath}) async {
    if (kIsWeb || attachment.mimeType == null || attachment.mimeStart != "image") {
      return actualPath ?? attachment.path;
    }

    final filePath = actualPath ?? attachment.path;
    File originalFile = File(filePath);

    // Create parent directory if needed (desktop)
    if (kIsDesktop && !await originalFile.parent.exists()) {
      await originalFile.parent.create(recursive: true);
    }

    // TIFF: Always needs conversion (Flutter doesn't support TIFF natively on any platform)
    if (attachment.mimeType!.contains('image/tif')) {
      final convertedPath = "$filePath.png";
      if (await File(convertedPath).exists()) {
        return convertedPath;
      }

      // Convert TIFF to PNG
      try {
        final image = await ImageInterface.convertToPng(
          PlatformFile(
            name: attachment.transferName ?? 'image.tiff',
            path: originalFile.path,
            size: attachment.totalBytes ?? 0,
          ),
        );

        if (image != null) {
          await File(convertedPath).writeAsBytes(image);
          return convertedPath;
        }
      } catch (ex, stack) {
        Logger.error('Failed to convert TIFF!', error: ex, trace: stack);
      }
      return null;
    }

    // HEIC: Only convert on platforms that don't support it natively
    // Android 9+ and iOS have native support
    if (attachment.mimeType!.contains('image/hei')) {
      // Checks the legacy `.png` too, so files converted by older builds are
      // reused rather than reconverted.
      final existing = _existingConvertedPath(attachment, filePath);
      if (existing != null) return existing;

      final convertedPath = "$filePath.${attachment.convertedExtension}";

      // iOS/macOS: Native HEIC support, use original
      if (!kIsWeb && (Platform.isIOS || Platform.isMacOS)) {
        return filePath;
      }

      // Android: Check API level (28+ has native support)
      // For now, convert all Android to be safe for older devices
      try {
        // keepExif: false is load-bearing. autoCorrectionAngle defaults to
        // true, so the plugin has already rotated the pixels -- copying the
        // source Orientation tag onto the output would make Flutter's decoder
        // rotate a second time. This was the original orientation bug.
        //
        // JPEG, not PNG: camera photos have no alpha to preserve, and PNG
        // costs a full-resolution decode on every draw (see
        // Attachment.convertedExtension). Stickers and Genmoji are the
        // exception: they're see-through, and small.
        final file = await FlutterImageCompress.compressAndGetFile(
          filePath,
          convertedPath,
          format: attachment.convertedExtension == "png" ? CompressFormat.png : CompressFormat.jpeg,
          keepExif: false,
          quality: 90,
        );

        if (file == null) {
          Logger.error("Failed to convert HEIC!");
          return filePath; // Fallback to original, may not display on old devices
        }

        return convertedPath;
      } catch (ex, stack) {
        Logger.error('Failed to convert HEIC!', error: ex, trace: stack);
        return filePath; // Fallback to original
      }
    }

    // All other formats: use as-is
    return filePath;
  }

  /// Writes freshly-extracted dimensions onto the entity and, when the
  /// attachment has a live [AttachmentState], through that too — otherwise the
  /// reactive `width`/`height` pair silently goes stale against the DB record.
  void _applyDimensions(Attachment attachment, int width, int height) {
    attachment.width = width;
    attachment.height = height;

    final message = attachment.message.target;
    final chatGuid = message?.chat.target?.guid;
    final messageGuid = message?.guid;
    final attachmentGuid = attachment.guid;
    if (chatGuid == null || messageGuid == null || attachmentGuid == null) return;

    maybeFindMessagesSvc(chatGuid)?.getAttachmentState(messageGuid, attachmentGuid)?.updateDimensionsInternal(
      width,
      height,
    );
  }

  /// Property extractions currently running, keyed by file path. Fast scrolling
  /// otherwise fires one isolate EXIF read (plus possibly a HEIC conversion)
  /// per tile, each rebuilding its widget on completion.
  final Map<String, Future<String?>> _propertyJobs = {};

  Future<String?> loadImageProperties(Attachment attachment, {String? actualPath}) async {
    if (kIsWeb || attachment.mimeType == null || attachment.mimeStart != "image") {
      return null;
    }

    final filePath = actualPath ?? attachment.path;

    // Check if orientation/dimensions have already been processed.
    // We don't want to rely on the height/width or metadata alone because
    // it doesn't give the full picture of how to display the image (orientation, etc).
    // We need to "double-check" by reading EXIF and image properties directly.
    if (attachment.metadata?['_orientation_processed'] == true) {
      return filePath;
    }

    final inFlight = _propertyJobs[filePath];
    if (inFlight != null) return inFlight;

    final job = _loadImageProperties(attachment, filePath);
    _propertyJobs[filePath] = job;
    try {
      return await job;
    } finally {
      _propertyJobs.remove(filePath);
    }
  }

  Future<String?> _loadImageProperties(Attachment attachment, String filePath) async {
    final isGif = attachment.mimeType == "image/gif";

    // Step 1 -- EXIF, read from the ORIGINAL file before any format conversion
    // runs (in an isolate to avoid UI lag). Conversion can silently drop the
    // orientation tag, so reading post-conversion would lose it entirely.
    //
    // EXIF is the source of truth for ORIENTATION ONLY. Its dimension tags
    // (`ExifImageWidth`/`ExifImageLength`, `Image ImageWidth`) are metadata:
    // they go stale when an editor crops without rewriting EXIF, IFD0 often
    // describes the embedded thumbnail rather than the image, and both are
    // frequently absent. They are kept only as a last-resort fallback below.
    int orientation = 1;
    int? exifWidth;
    int? exifHeight;
    if (!isGif) {
      try {
        final result = await ImageInterface.readExifOrientation(filePath);
        if (result != null) {
          orientation = result['orientation'] as int? ?? 1;
          exifWidth = result['width'] as int?;
          exifHeight = result['height'] as int?;
          final raw = result['raw'];
          // Crossed an isolate boundary -- copy rather than hard-cast.
          attachment.exif = raw is Map ? Map<String, String>.from(raw) : <String, String>{};
        } else {
          // Null means EXIF has never been loaded. Empty map means we attempted to load it.
          attachment.exif ??= {};
        }
      } catch (ex, stack) {
        Logger.error('Failed to read EXIF orientation!', error: ex, trace: stack);
      }
    } else {
      // GIFs don't produce EXIF data, but mark as loaded for loaded-vs-unloaded semantics.
      attachment.exif ??= {};
    }

    // Step 2 -- resolve the file that will actually be decoded.
    final compatiblePath = await ensureImageCompatibility(attachment, actualPath: filePath);
    if (compatiblePath == null) return null;

    // A converted file has already had its rotation baked into the pixels
    // (flutter_image_compress's autoCorrectionAngle) and carries no
    // orientation tag, so it is upright. Recording the source's orientation
    // against those dimensions would swap them a second time.
    if (compatiblePath != filePath) {
      orientation = 1;
      exifWidth = null;
      exifHeight = null;
    }

    // Step 3 -- dimensions from the container/SOF header of the file we will
    // decode. This is ground truth; EXIF only fills in if it fails.
    int? rawWidth;
    int? rawHeight;
    if (isGif) {
      try {
        // Read GIF dimensions in isolate (avoids loading full file into memory)
        final dimensions = await ImageInterface.getGifDimensions(compatiblePath);
        if (dimensions != null && dimensions['width'] != 0 && dimensions['height'] != 0) {
          rawWidth = dimensions['width'];
          rawHeight = dimensions['height'];
        }
      } catch (ex, stack) {
        Logger.error('Failed to get GIF dimensions!', error: ex, trace: stack);
      }
    } else {
      try {
        final size = await getImageSizing(compatiblePath);
        if (size.width != 0 && size.height != 0) {
          rawWidth = size.width.toInt();
          rawHeight = size.height.toInt();
        }
      } catch (ex, stack) {
        Logger.error('Failed to get Image Properties!', error: ex, trace: stack);
      }
    }

    // Step 4 -- EXIF dimensions, only if the header read produced nothing.
    rawWidth ??= exifWidth;
    rawHeight ??= exifHeight;

    attachment.metadata ??= {};
    attachment.metadata!['_orientation'] = orientation;

    final dimensionsLoaded = rawWidth != null && rawHeight != null && rawWidth > 0 && rawHeight > 0;
    if (dimensionsLoaded) {
      attachment.metadata!['_raw_width'] = rawWidth;
      attachment.metadata!['_raw_height'] = rawHeight;
      _applyDimensions(attachment, rawWidth, rawHeight);
      // Only mark processed once we actually have dimensions, so a failed
      // read is retried on the next view rather than cached as "done".
      attachment.metadata!['_orientation_processed'] = true;
    }

    await attachment.saveAsync(null);

    return filePath;
  }

  /// Paths of previews already confirmed on disk this session, so a widget can
  /// decide synchronously whether to render the preview or the placeholder
  /// without an async stat. Only the fact of existence is held here — the
  /// bytes belong in Flutter's own `imageCache`, which knows how to evict them.
  final Set<String> _generatedPreviews = {};

  /// Preview generations currently running, keyed by preview path. Scroll churn
  /// recreates `_ImageViewerState`, so without this two generations can
  /// interleave writes to the same file.
  final Map<String, Future<String?>> _previewJobs = {};

  /// The preview path for [attachment] at the current quality setting, but only
  /// if it is already known to exist. Null means "render the placeholder and
  /// call [getOrCreateImagePreview]".
  String? knownPreviewPath(Attachment attachment) {
    final path = attachment.previewPathForQuality(_imagePreviewQuality);
    return _generatedPreviews.contains(path) ? path : null;
  }

  void clearImagePreviewCache() => _generatedPreviews.clear();

  // Preview resolution/quality both track the user's "image preview quality"
  // setting (0.25-1.0, same knob already used to scale inline cacheWidth
  // elsewhere), so a lower slider produces a smaller, more compressed -- and
  // thus faster-loading -- preview file.
  static const int _imagePreviewBaseMaxDimension = 1080;
  static const int _imagePreviewMinDimension = 270;

  int get _imagePreviewMaxDimension {
    final factor = SettingsSvc.settings.previewImageQuality.value;
    return (_imagePreviewBaseMaxDimension * factor)
        .round()
        .clamp(_imagePreviewMinDimension, _imagePreviewBaseMaxDimension)
        .toInt();
  }

  int get _imagePreviewQuality {
    final factor = SettingsSvc.settings.previewImageQuality.value;
    return (factor * 100).round().clamp(25, 100).toInt();
  }

  /// Deletes every generated preview for [attachment], across all quality
  /// buckets, and forgets them. Used when the source file is being replaced.
  Future<void> deleteImagePreviews(Attachment attachment) async {
    final prefix = "${attachment.path}.preview.";
    final cachedPaths = _generatedPreviews.where((path) => path.startsWith(prefix)).toList();
    _generatedPreviews.removeAll(cachedPaths);
    final imageCache = PaintingBinding.instance.imageCache;
    for (final path in cachedPaths) {
      imageCache.evict(FileImage(File(path)));
    }

    final dir = Directory(attachment.directory);
    if (!await dir.exists()) return;
    await for (final entity in dir.list()) {
      if (entity is File && entity.path.startsWith(prefix)) {
        imageCache.evict(FileImage(File(entity.path)));
        try {
          await entity.delete();
        } on PathNotFoundException {
          // A preview can disappear between listing and deletion.
        }
      }
    }
  }

  /// Returns the path to a downsampled preview file for [attachment]
  /// (resolution/JPEG quality driven by the user's preview image quality
  /// setting), generating + disk-caching it on first use.
  /// The original attachment file is never modified. Returns null if
  /// generation fails or isn't applicable (e.g. GIFs, which play natively
  /// and don't get a static preview).
  Future<String?> getOrCreateImagePreview(Attachment attachment, {String? actualPath}) async {
    if (kIsWeb || attachment.mimeType == null || attachment.mimeStart != "image") return null;
    if (attachment.mimeType == "image/gif") return null;

    final filePath = actualPath ?? attachment.path;
    // The filename carries the quality bucket, so moving the slider produces a
    // different path rather than silently reusing a preview at the old quality.
    final previewPath = attachment.previewPathForQuality(_imagePreviewQuality);

    final inFlight = _previewJobs[previewPath];
    if (inFlight != null) return inFlight;

    final job = _generateImagePreview(attachment, filePath, previewPath);
    _previewJobs[previewPath] = job;
    try {
      return await job;
    } finally {
      _previewJobs.remove(previewPath);
    }
  }

  Future<String?> _generateImagePreview(Attachment attachment, String filePath, String previewPath) async {
    if (await File(previewPath).exists()) {
      _generatedPreviews.add(previewPath);
      return previewPath;
    }
    if (!await File(filePath).exists()) return null;

    // Generate into a temp sibling and rename into place. Writing straight to
    // the final path means a kill mid-write leaves a truncated file that
    // exists() happily accepts forever.
    //
    // The `.jpg` has to stay last: flutter_image_compress asserts the target
    // filename matches the requested format, so a plain `.tmp` suffix would
    // throw in debug builds and silently produce no HEIC previews.
    final tempPath = "${previewPath.substring(0, previewPath.length - '.jpg'.length)}.tmp.jpg";
    final isHeic = attachment.mimeType!.contains('image/hei');
    bool ok = false;

    if (isHeic) {
      // HEIC: the `image` package can't decode HEIC, so use
      // flutter_image_compress directly -- it handles decode+rotate+resize
      // +encode in one native call. Not available on Windows/Linux (no
      // platform implementation for this plugin), so this is expected to
      // fail gracefully there -- callers fall back to the original file.
      try {
        // rotate: 0 -- flutter_image_compress's autoCorrectionAngle defaults
        // to true and already applies the source's EXIF orientation to the
        // pixels. Passing a rotation on top of that double-rotates.
        final result = await FlutterImageCompress.compressAndGetFile(
          filePath,
          tempPath,
          format: CompressFormat.jpeg,
          quality: _imagePreviewQuality,
          minWidth: _imagePreviewMaxDimension,
          minHeight: _imagePreviewMaxDimension,
          rotate: 0,
          keepExif: false,
        );
        ok = result != null;
      } catch (ex) {
        Logger.warn('Failed to generate HEIC image preview (platform may not support it): $ex');
        ok = false;
      }
    } else {
      try {
        ok = await ImageInterface.generatePreview(
          path: filePath,
          outputPath: tempPath,
          maxDimension: _imagePreviewMaxDimension,
          quality: _imagePreviewQuality,
        );
      } catch (ex, stack) {
        Logger.error('Failed to generate image preview!', error: ex, trace: stack);
        ok = false;
      }
    }

    if (!ok) {
      try {
        final temp = File(tempPath);
        if (await temp.exists()) await temp.delete();
      } catch (_) {}
      return null;
    }

    try {
      await moveFile(File(tempPath), previewPath);
    } catch (ex, stack) {
      Logger.error('Failed to move image preview into place!', error: ex, trace: stack);
      return null;
    }

    _generatedPreviews.add(previewPath);
    return previewPath;
  }
}
