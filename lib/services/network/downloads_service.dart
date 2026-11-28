import 'package:bluebubbles/utils/file_utils.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:collection/collection.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:get/get.dart' hide Response;
import 'package:universal_io/io.dart';

/// Download state for attachments
enum AttachmentDownloadState {
  /// Waiting in queue to start downloading
  queued,

  /// Currently downloading from server
  downloading,

  /// Download complete, now processing (EXIF extraction, format conversion, etc.)
  processing,

  /// Download and processing complete
  complete,

  /// Download or processing failed
  error,
}

/// Get an instance of our [AttachmentDownloadService]
// ignore: non_constant_identifier_names
AttachmentDownloadService AttachmentDownloader = Get.isRegistered<AttachmentDownloadService>()
    ? Get.find<AttachmentDownloadService>()
    : Get.put(AttachmentDownloadService());

typedef AttachmentDownloadRequest = Future<Response> Function(
  String guid, {
  void Function(int, int)? onReceiveProgress,
  int? maxSize,
  CancelToken? cancelToken,
  String? savePath,
});

class AttachmentDownloadService extends GetxService {
  final RxList<String> downloaders = <String>[].obs;
  final Map<String, List<AttachmentDownloadController>> _downloaders = {};
  final Future<List<ConnectivityResult>> Function() _checkConnectivity;
  final bool Function() _lowQualityImagesOnCellular;
  final AttachmentDownloadRequest _downloadRequest;
  final Future<void> Function(Attachment) _saveAttachment;

  AttachmentDownloadService({
    Future<List<ConnectivityResult>> Function()? checkConnectivity,
    bool Function()? lowQualityImagesOnCellular,
    AttachmentDownloadRequest? downloadRequest,
    Future<void> Function(Attachment)? saveAttachment,
  })  : _checkConnectivity = checkConnectivity ?? Connectivity().checkConnectivity,
        _lowQualityImagesOnCellular =
            lowQualityImagesOnCellular ?? (() => SettingsSvc.settings.lowQualityImagesOnCellular.value),
        _downloadRequest = downloadRequest ??
            ((guid, {onReceiveProgress, maxSize, cancelToken, savePath}) => HttpSvc.attachment.download(
                  guid,
                  onReceiveProgress: onReceiveProgress,
                  maxSize: maxSize,
                  cancelToken: cancelToken,
                  savePath: savePath,
                )),
        _saveAttachment = saveAttachment ?? ((a) => a.saveAsync(a.message.target));

  bool _isActiveState(AttachmentDownloadState state) {
    return state == AttachmentDownloadState.queued ||
        state == AttachmentDownloadState.downloading ||
        state == AttachmentDownloadState.processing;
  }

  void _removeGuidFromQueueMap(String guid) {
    downloaders.remove(guid);
    final emptyKeys = <String>[];
    for (final entry in _downloaders.entries) {
      entry.value.removeWhere((e) => e.attachment.guid == guid);
      if (entry.value.isEmpty) {
        emptyKeys.add(entry.key);
      }
    }

    for (final key in emptyKeys) {
      _downloaders.remove(key);
    }
  }

  AttachmentDownloadController? getController(String? guid) {
    if (guid == null) return null;

    // Drop stale queued references first so callers only ever get live work.
    _removeGuidFromQueueMap(guid);

    final registered = Get.isRegistered<AttachmentDownloadController>(tag: guid)
        ? Get.find<AttachmentDownloadController>(tag: guid)
        : null;
    if (registered == null || !_isActiveState(registered.state.value)) {
      if (registered != null && Get.isRegistered<AttachmentDownloadController>(tag: guid)) {
        Get.delete<AttachmentDownloadController>(tag: guid);
      }
      return null;
    }

    // Ensure queue map reflects the currently active controller instance.
    final chatGuid = registered.attachment.message.target?.chat.target?.guid ?? "unknown";
    _downloaders.putIfAbsent(chatGuid, () => []);
    if (!_downloaders[chatGuid]!.contains(registered)) {
      _downloaders[chatGuid]!.add(registered);
    }
    if (!downloaders.contains(guid)) {
      downloaders.add(guid);
    }

    return registered;
  }

  void clearControllerForGuid(String guid, {bool deleteRegistered = true}) {
    _removeGuidFromQueueMap(guid);
    if (Get.isRegistered<AttachmentDownloadController>(tag: guid)) {
      // Abort any in-flight request before dropping the registration -- otherwise
      // a still-running fetchAttachment() keeps writing to the same deterministic
      // `.part` path a freshly-started controller (or a redownload's file wipe)
      // will also touch, and whichever one loses the race hits a rename/delete on
      // a file the other side already moved out from under it.
      Get.find<AttachmentDownloadController>(tag: guid).cancel();
      if (deleteRegistered) {
        Get.delete<AttachmentDownloadController>(tag: guid);
      }
    }
  }

  AttachmentDownloadController startDownload(
    Attachment a, {
    Function(PlatformFile)? onComplete,
    Function? onError,
    bool isExplicitDownload = false,
    bool suppressAutoSave = false,
    bool forceFresh = false,
  }) {
    final guid = a.guid;
    if (guid != null && forceFresh) {
      clearControllerForGuid(guid);
    }

    if (guid != null) {
      final existing = getController(guid);
      if (existing != null) {
        if (isExplicitDownload) existing._isExplicitDownload = true;
        if (suppressAutoSave) existing._suppressAutoSave = true;
        if (onComplete != null) existing.completeFuncs.add(onComplete);
        if (onError != null) existing.errorFuncs.add(onError);
        return existing;
      }
    }

    return Get.put(
      AttachmentDownloadController(
        attachment: a,
        onComplete: onComplete,
        onError: onError,
        isExplicitDownload: isExplicitDownload,
        suppressAutoSave: suppressAutoSave,
      ),
      tag: a.guid!,
    );
  }

  void _addToQueue(AttachmentDownloadController downloader) {
    downloaders.add(downloader.attachment.guid!);
    final chatGuid = downloader.attachment.message.target?.chat.target?.guid ?? "unknown";
    if (_downloaders.containsKey(chatGuid)) {
      _downloaders[chatGuid]!.add(downloader);
    } else {
      _downloaders[chatGuid] = [downloader];
    }
    _fetchNext();
  }

  void _removeFromQueue(AttachmentDownloadController downloader) {
    final guid = downloader.attachment.guid!;
    final chatGuid = downloader.attachment.message.target?.chat.target?.guid ?? "unknown";
    _downloaders[chatGuid]?.removeWhere((e) => identical(e, downloader));
    if (_downloaders[chatGuid]?.isEmpty ?? false) _downloaders.remove(chatGuid);
    if (!_downloaders.values.flattened.any((e) => e.attachment.guid == guid)) downloaders.remove(guid);
    if (Get.isRegistered<AttachmentDownloadController>(tag: guid) &&
        identical(Get.find<AttachmentDownloadController>(tag: guid), downloader)) {
      Get.delete<AttachmentDownloadController>(tag: guid);
    }
    _fetchNext();
  }

  void _fetchNext() {
    final maxDownloads = SettingsSvc.settings.maxConcurrentDownloads.value;
    if (_downloaders.values.flattened.where((e) => e.state.value == AttachmentDownloadState.downloading).length <
        maxDownloads) {
      AttachmentDownloadController? activeChatDownloader;
      // first check if we have an active chat that needs downloads, if so prioritize that chat
      if (ChatsSvc.activeChat != null && _downloaders.containsKey(ChatsSvc.activeChat!.chat.guid)) {
        activeChatDownloader = _downloaders[ChatsSvc.activeChat!.chat.guid]!
            .firstWhereOrNull((e) => e.state.value == AttachmentDownloadState.queued);
        activeChatDownloader?.fetchAttachment();
      }
      // otherwise just grab a random attachment that needs fetching
      if (activeChatDownloader == null) {
        _downloaders.values.flattened
            .firstWhereOrNull((e) => e.state.value == AttachmentDownloadState.queued)
            ?.fetchAttachment();
      }
    }
  }
}

class AttachmentDownloadController extends GetxController {
  final Attachment attachment;
  bool _isExplicitDownload;
  int? _requestedMaxSize;
  bool _suppressAutoSave;
  bool get _needsFullResolution =>
      _isExplicitDownload && _requestedMaxSize != null && attachment.metadata?['_lowRes'] == true;

  final List<Function(PlatformFile)> completeFuncs = [];
  final List<Function> errorFuncs = [];
  final RxnNum progress = RxnNum();
  final Rxn<PlatformFile> file = Rxn<PlatformFile>();
  final Rx<AttachmentDownloadState> state = Rx<AttachmentDownloadState>(AttachmentDownloadState.queued);
  Stopwatch stopwatch = Stopwatch();
  CancelToken? _cancelToken;

  /// Guards against [fetchAttachment] running twice for this instance. Every
  /// caller (both branches of [AttachmentDownloadService._fetchNext]) already
  /// checks `state.value == queued` before calling, but that check and the
  /// synchronous `state.value = downloading` assignment below aren't the same
  /// operation -- if two call sites both observe `queued` in the same tick,
  /// they'd otherwise both proceed to issue their own GET for the same file.
  bool _fetchStarted = false;

  /// Set once this download has been failed, so the request-level `catchError`
  /// and the checks that follow it can't run the error path twice.
  bool _failed = false;

  /// A 404 tries [_repairStaleGuid] once per controller.
  bool _repairTried = false;

  AttachmentDownloadController({
    required this.attachment,
    this._isExplicitDownload = false,
    this._suppressAutoSave = false,
    Function(PlatformFile)? onComplete,
    Function? onError,
  }) {
    if (onComplete != null) completeFuncs.add(onComplete);
    if (onError != null) errorFuncs.add(onError);
  }

  @override
  void onInit() {
    AttachmentDownloader._addToQueue(this);
    super.onInit();
  }

  /// Aborts an in-flight request. Called when a newer controller for the same
  /// attachment is about to reuse this one's deterministic `.part` path (see
  /// [AttachmentDownloadService.clearControllerForGuid]).
  void cancel() {
    if (_failed || state.value == AttachmentDownloadState.complete) return;
    _failed = true;
    _cancelToken?.cancel('superseded');
    state.value = AttachmentDownloadState.error;
    _notifyErrors();
  }

  /// Every abnormal exit from [fetchAttachment] must come here, or its queue slot is never freed and the queue stalls.
  Future<void> _failDownload(String? tempPath, String reason, {Object? error, StackTrace? trace}) async {
    if (_failed) return;
    _failed = true;

    Logger.error(
      "Attachment download failed for ${attachment.guid} ($reason)",
      error: error,
      trace: trace,
    );

    // A newer controller for this guid streams into the same `.part` path, so leave it alone.
    final superseded = Get.isRegistered<AttachmentDownloadController>(tag: attachment.guid) &&
        !identical(Get.find<AttachmentDownloadController>(tag: attachment.guid), this);
    if (!kIsWeb && tempPath != null && !superseded) {
      try {
        final tempFile = File(tempPath);
        if (await tempFile.exists()) await tempFile.delete();
      } catch (_) {}
    }

    state.value = AttachmentDownloadState.error;
    _notifyErrors();
    AttachmentDownloader._removeFromQueue(this);
  }

  void _notifyErrors() {
    for (Function f in errorFuncs) {
      try {
        f.call();
      } catch (e, s) {
        Logger.error("Attachment download error callback threw", error: e, trace: s);
      }
    }
  }

  /// Swaps a stored GUID the server no longer knows for the current one. Messages renames some attachments
  /// (stickers) after announcing them, keeping the old GUID as `originalGuid`.
  Future<bool> _repairStaleGuid() async {
    final oldGuid = attachment.guid!;
    final messageGuid = attachment.message.target?.guid;
    if (messageGuid == null) return false;
    try {
      final response = await HttpSvc.message.fetchOne(messageGuid, withQuery: "attachment");
      final attachments = ((response.data['data']?['attachments'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => e.cast<String, dynamic>())
          .toList();
      final match = attachments.firstWhereOrNull((a) => a['originalGuid'] == oldGuid) ??
          (attachments.length == 1 ? attachments.single : null);
      final newGuid = match?['guid'] as String?;
      if (newGuid == null || newGuid == oldGuid) return false;

      await Attachment.replaceAttachmentAsync(oldGuid, Attachment.fromMap(match!));
      attachment.guid = newGuid;
      Logger.info("Repaired stale attachment GUID $oldGuid -> $newGuid");
      return true;
    } catch (e, s) {
      Logger.warn("Couldn't repair attachment GUID $oldGuid", error: e, trace: s);
      return false;
    }
  }

  Future<void> fetchAttachment() async {
    if (attachment.guid == null || attachment.guid!.contains("temp")) {
      // First call runs inside Get.put -> onInit; failing synchronously would Get.delete mid-registration.
      await Future.microtask(() {});
      await _failDownload(null, "attachment has no server GUID");
      return;
    }
    if (_failed || _fetchStarted) return;
    _fetchStarted = true;
    state.value = AttachmentDownloadState.downloading;
    stopwatch.start();
    _cancelToken = CancelToken();

    // Mark as not downloaded while downloading (handles re-downloads)
    attachment.isDownloaded = false;

    // For web, download to memory. For native platforms, write to disk.
    //
    // Native downloads stream into a temporary `.part` file and are renamed into the
    // final path only after being fully written (and post-processed). This preserves the
    // invariant "file exists at attachment.path <=> file is complete" — consumers like
    // AttachmentsSvc.getContent and the gallery's image-size prober treat file presence
    // as readiness, and decoding a partially-written image poisons Flutter's ImageCache
    // with a failure that sticks until the widget is disposed ("Failed to display image").
    final savePath = kIsWeb ? null : attachment.path;
    final tempPath = savePath == null ? null : "$savePath.part";
    final Response response;
    try {
      if (!_isExplicitDownload &&
          AttachmentDownloader._lowQualityImagesOnCellular() &&
          !kIsWeb &&
          attachment.mimeStart == "image" &&
          attachment.mimeType != "image/gif") {
        final connectivity = await AttachmentDownloader._checkConnectivity();
        if (!_isExplicitDownload &&
            !connectivity.contains(ConnectivityResult.wifi) &&
            !connectivity.contains(ConnectivityResult.ethernet)) {
          _requestedMaxSize = 1280;
        }
      } else {
        _requestedMaxSize = null;
      }
      if (_failed) return;
      response = await AttachmentDownloader._downloadRequest(
        attachment.guid!,
        savePath: tempPath,
        maxSize: _requestedMaxSize,
        cancelToken: _cancelToken,
        onReceiveProgress: (count, total) {
          final int denominator = kIsWeb ? total : (attachment.totalBytes ?? total);
          setProgress(denominator > 0 ? count / denominator : 0);
        },
      );
    } catch (err, stack) {
      if (_failed) return;
      if (!_repairTried && err is DioException && err.response?.statusCode == 404) {
        _repairTried = true;
        if (await _repairStaleGuid()) {
          if (_failed) return;
          _fetchStarted = false;
          return fetchAttachment();
        }
      }
      await _failDownload(tempPath, "request failed", error: err, trace: stack);
      return;
    }
    if (_failed) return;

    Logger.info("Finished downloading attachment");
    if (response.statusCode != 200) {
      await _failDownload(tempPath, "server returned status ${response.statusCode}");
      return;
    }

    if (response.headers.value("x-bb-resized") != null) {
      attachment.metadata = {...?attachment.metadata, '_lowRes': true};
      try {
        await AttachmentDownloader._saveAttachment(attachment);
      } catch (e, s) {
        await _failDownload(tempPath, "saving resized status failed", error: e, trace: s);
        return;
      }
      if (_failed) return;
    }

    PlatformFile? processed;
    try {
      processed = await _processDownloadedFile(response, savePath, tempPath);
      if (!_failed && processed != null && !_needsFullResolution) {
        attachment.isDownloaded = true;
        await AttachmentDownloader._saveAttachment(attachment);
      }
    } catch (e, s) {
      await _failDownload(tempPath, "post-processing failed", error: e, trace: s);
      return;
    }

    if (_failed || processed == null) return;
    if (_needsFullResolution) {
      _fetchStarted = false;
      progress.value = null;
      stopwatch.reset();
      await fetchAttachment();
      return;
    }

    file.value = processed;
    state.value = AttachmentDownloadState.complete;

    // The download is complete and the state machine has said so. Everything
    // past this point is best-effort -- a failure here must not walk that back.
    for (Function f in completeFuncs) {
      try {
        f.call(file.value);
      } catch (e, s) {
        Logger.error("Attachment download completion callback threw", error: e, trace: s);
      }
    }

    // Finally, remove the downloader from queue
    AttachmentDownloader._removeFromQueue(this);

    try {
      await _runPostCompletionHandling();
    } catch (e, s) {
      Logger.error("Post-download handling failed for ${attachment.guid}", error: e, trace: s);
    }
  }

  Future<PlatformFile?> _processDownloadedFile(Response response, String? savePath, String? tempPath) async {
    attachment.webUrl = response.requestOptions.path;
    stopwatch.stop();
    Logger.info("Attachment downloaded in ${stopwatch.elapsedMilliseconds} ms");

    // Set processing state to show indeterminate spinner
    progress.value = 1.0;
    state.value = AttachmentDownloadState.processing;

    // Handle web-specific processing (bytes in memory)
    Uint8List? bytes;
    if (kIsWeb) {
      if (attachment.mimeType == "image/gif") {
        bytes = await fixSpeedyGifs(response.data);
      } else {
        bytes = response.data;
      }
      attachment.bytes = bytes;
    } else {
      // For native platforms, the temp file is fully written to disk.
      // Handle GIF optimization on the temp file so the rewrite is covered by the
      // atomic rename below.
      if (attachment.mimeType == "image/gif" && tempPath != null) {
        final fileBytes = await File(tempPath).readAsBytes();
        final optimizedBytes = await fixSpeedyGifs(fileBytes);
        await File(tempPath).writeAsBytes(optimizedBytes);
      }
      if (_failed) return null;

      // Atomically move the completed file into its final path. Only now does
      // attachment.path exist, so readers can never observe partial content.
      // (moveFile drops to a copy when the two paths are on different volumes —
      // a save location on another drive — which readers can observe partially.)
      if (tempPath != null && savePath != null) {
        try {
          await moveFile(File(tempPath), savePath);
        } on PathNotFoundException {
          // The `.part` file is gone. cancel() closes most of this race, but a
          // download that had already finished writing (just not renamed yet)
          // when a newer request superseded it can still lose it. If savePath
          // exists, the newer request already won and renamed its own copy in
          // -- there's nothing left for this one to do. Otherwise this really
          // is a lost file, so fail the same way the request-level catchError
          // above does rather than letting this escape as an unhandled Future
          // rejection (fetchAttachment() is fired off without being awaited).
          if (!await File(savePath).exists()) {
            await _failDownload(tempPath, "temp file lost before rename");
            return null;
          }
        }
      }
    }

    final isLowRes = response.headers.value("x-bb-resized") != null;
    final wasLowRes = attachment.metadata?['_lowRes'] == true;
    if (!isLowRes) {
      if (wasLowRes) {
        await AttachmentsSvc.prepareAttachmentReplacement(attachment, deleteOriginal: false);
        if (_failed) return null;
      }
      attachment.metadata?.remove('_lowRes');
    }

    // Load image properties before displaying (so UI shows correct dimensions immediately)
    if (!kIsWeb && attachment.mimeStart == "image") {
      try {
        await AttachmentsSvc.loadImageProperties(attachment, actualPath: attachment.path);
        if (_failed) return null;
      } catch (ex) {
        Logger.warn("Failed to load image properties", error: ex);
      }
    }

    return PlatformFile(
      name: attachment.transferName!,
      path: kIsWeb ? null : attachment.path,
      size: kIsWeb ? bytes!.length : await File(attachment.path).length(),
      bytes: kIsWeb ? bytes : null,
    );
  }

  /// Optional work that runs after the download has already been marked
  /// complete: mirroring bytes to disk on desktop, and the auto-save setting.
  Future<void> _runPostCompletionHandling() async {
    // Desktop-specific handling
    if (kIsDesktop && attachment.bytes != null) {
      File _file = await File(attachment.path).create(recursive: true);
      await _file.writeAsBytes(attachment.bytes!.toList());
    }

    // Auto-save handling
    if (SettingsSvc.settings.autoSave.value &&
        !_suppressAutoSave &&
        attachment.metadata?['_lowRes'] != true &&
        !kIsWeb &&
        !kIsDesktop &&
        !(attachment.isOutgoing ?? false) &&
        !(attachment.message.target?.isInteractive ?? false) &&
        (await Attachment.findOneAsync(attachment.guid!))?.metadata?['_autoSaved'] != true) {
      // Set before saving: a re-download must never add a second gallery copy, even if this save fails.
      attachment.metadata = {...?attachment.metadata, '_autoSaved': true};
      await attachment.saveAsync(attachment.message.target);
      final mime = attachment.mimeType ?? '';
      await AttachmentsSvc.saveToDisk(
        file.value!,
        isAutoDownload: true,
        isDocument: !mime.startsWith('image/') && !mime.startsWith('video/'),
      );
    }
  }

  void setProgress(double value) {
    if (value.isNaN) {
      value = 0;
    } else if (value.isInfinite) {
      value = 1.0;
    } else if (value.isNegative) {
      value = 0;
    }

    progress.value = value.clamp(0, 1);
  }
}
