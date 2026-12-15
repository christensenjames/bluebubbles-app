import 'dart:async';
import 'dart:convert';
import 'package:bluebubbles/helpers/ui/recent_emojis.dart';

import 'package:audio_waveforms/audio_waveforms.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/interactive/open_pigeon_view.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/media_picker/text_field_attachment_picker.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/send_animation.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/conversation_text_field_local_controller.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/helpers/text_field_match_helper.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/text_field_component.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/text_effect_picker.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/text_field_icon_bar.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/text_field_recording_overlay.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/text_field/text_field_suffix.dart';
import 'package:bluebubbles/app/wrappers/stateful_boilerplate.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/services/ui/chat/draft_reconcile.dart';
import 'package:bluebubbles/services/ui/chat/send_data.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart' hide Response;
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' hide context;
import 'package:permission_handler/permission_handler.dart';
import 'package:universal_io/io.dart';

export 'text_field_component.dart' show TextFieldComponent, TextFieldComponentState;

class ConversationTextField extends CustomStateful<ConversationViewController> {
  const ConversationTextField({
    super.key,
    required super.parentController,
  });

  static ConversationTextFieldState? of(BuildContext context) {
    return context.findAncestorStateOfType<ConversationTextFieldState>();
  }

  @override
  ConversationTextFieldState createState() => ConversationTextFieldState();
}

class ConversationTextFieldState extends CustomState<ConversationTextField, void, ConversationViewController>
    with TickerProviderStateMixin {
  final recorderController = kIsWeb ? null : RecorderController();
  final localController = ConversationTextFieldLocalController();
  bool _sending = false;
  late String _savedDraftText;
  late List<Run> _savedDraftRuns;
  bool _restoringDraft = false;
  bool _remoteDraftDeferred = false;
  late final StreamSubscription _draftSubscription;

  Chat get chat => controller.chat;

  String get chatGuid => chat.guid;

  bool get showAttachmentPicker => controller.showAttachmentPicker.value;

  @override
  void initState() {
    super.initState();
    forceDelete = false;

    // Load the initial chat drafts
    getDrafts();
    _rememberDraft();
    _draftSubscription = EventDispatcherSvc.stream.listen((event) {
      if (event.type == 'remote-draft-applied' && event.data == chatGuid && mounted) _applyRemoteDraft();
    });

    // Save state
    localController.oldTextFieldSelection.value = controller.textController.selection;

    if (controller.fromChatCreator) {
      controller.focusNode.requestFocus();
    } else if (SettingsSvc.settings.autoOpenKeyboard.value && !controller.fromSearchResult) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        controller.focusNode.requestFocus();
      });
    }

    controller.focusNode.addListener(_onFocusChange);
    controller.subjectFocusNode.addListener(_onSubjectFocusChange);

    controller.textController.addListener(_onTextChange);
    controller.subjectTextController.addListener(_onSubjectTextChange);
    _matchDraft();
  }

  /// A draft loads before the text listener that suggests for a partial :emoji or @mention
  void _matchDraft() {
    final text = controller.textController;
    if (text.text.contains(":")) {
      TextFieldMatchHelper.processEmojiMatches(controller, text, false);
    } else {
      controller.emojiMatches.setIfChanged([]);
      controller.emojiSelectedIndex.value = 0;
    }
    if (SettingsSvc.settings.enablePrivateAPI.value) TextFieldMatchHelper.processMentionMatches(controller, text, false);
  }

  void getDrafts() async {
    getTextDraft();
    await getAttachmentDrafts();
  }

  void getTextDraft() {
    if (controller.fromChatCreator) return;
    final draft = ChatsSvc.getChatDraft(chat);
    if (draft.text.isNotEmpty) _restoreDraft(draft);
  }

  bool get _draftDirty =>
      controller.textController.text != _savedDraftText || !listEquals(controller.textController.runs, _savedDraftRuns);

  bool get _isComposing =>
      controller.textController.value.isComposingRangeValid && !controller.textController.value.composing.isCollapsed;

  void _rememberDraft() {
    _savedDraftText = controller.textController.text;
    _savedDraftRuns = controller.textController.runs;
  }

  void _applyRemoteDraft() {
    if (_draftDirty || _isComposing) {
      _remoteDraftDeferred = true;
      return;
    }
    _remoteDraftDeferred = false;
    _restoringDraft = true;
    try {
      _restoreDraft(ChatsSvc.getChatDraft(chat), replace: true);
      _rememberDraft();
      localController.oldText.value = "${controller.subjectTextController.text}\n$_savedDraftText";
      localController.oldTextFieldSelection.value = controller.textController.selection;
    } finally {
      _restoringDraft = false;
    }
    _matchDraft();
  }

  void _restoreDraft(DraftContent draft, {bool replace = false}) {
    final runs = draft.runs;
    controller.textController.restoreDraft(
      draft.text,
      runs == null ? null : (jsonDecode(runs) as List).map((r) => Run.fromMap((r as Map).cast())).toList(),
      ChatsSvc.getChatState(chatGuid)?.participants.map((hs) => hs.handle) ?? chat.people,
      replace: replace,
    );
  }

  Future<void> getAttachmentDrafts({List<String> attachments = const []}) async {
    // Read from ChatState — it is the source of truth and is always up-to-date.
    // Fall back to chat.textFieldAttachments for the first load after a cold start
    // (before ChatState has been updated by any setChatTextFieldAttachments call).
    final incomingAttachments = attachments.isNotEmpty
        ? attachments
        : (ChatsSvc.getChatState(chatGuid)?.textFieldAttachments.toList() ?? chat.textFieldAttachments);
    final currentPicked = controller.pickedAttachments.map((element) => element.path).toList();
    if (incomingAttachments.any((element) => !currentPicked.contains(element))) {
      controller.pickedAttachments.clear();
    }

    for (String s in incomingAttachments) {
      final file = File(s);
      if (!currentPicked.contains(s) && await file.exists()) {
        final bytes = await file.readAsBytes();
        controller.pickedAttachments.add(PlatformFile(
          name: basename(file.path),
          bytes: bytes,
          size: bytes.length,
          path: s,
        ));
      }
    }
  }

  // Named methods rather than inline closures so dispose() can remove them: tear-offs of the same method on the
  // same object compare ==, which is how removeListener matches. The focus nodes and text controllers belong to
  // the ConversationViewController, which can outlive this widget and hand them to the next one.
  void _onFocusChange() => focusListener(false);
  void _onSubjectFocusChange() => focusListener(true);

  void _onTextChange() {
    if (!_restoringDraft) textListener(false);
  }

  void _onSubjectTextChange() => textListener(true);

  void focusListener(bool subject) async {
    final _focusNode = subject ? controller.subjectFocusNode : controller.focusNode;
    // OPTIMIZATION: Only update if state actually needs to change
    if (_focusNode.hasFocus && controller.showAttachmentPicker.value) {
      controller.showAttachmentPicker.value = false;
    }
    if (_focusNode.hasFocus && controller.showGamePicker.value) controller.showGamePicker.value = false;
    if (!subject && !_focusNode.hasFocus) controller.showTextFormattingPanel.value = false;
  }

  void textListener(bool subject) {
    // OPTIMIZATION: Debounce draft saving to avoid database writes on every keystroke
    if (!subject) {
      localController.debounceDraftSave?.cancel();
      localController.debounceDraftSave = Timer(const Duration(milliseconds: 500), () {
        if (_draftDirty) {
          _remoteDraftDeferred = false;
          _rememberDraft();
          unawaited(ChatsSvc.setChatTextFieldText(chat, _savedDraftText, runs: _savedDraftRuns));
        } else if (_remoteDraftDeferred) {
          _applyRemoteDraft();
        }
      });
    }

    // typing indicators and text change detection
    final newText = "${controller.subjectTextController.text}\n${controller.textController.text}";

    // OPTIMIZATION: Early exit if only selection changed (cursor moved), not text content
    if (newText == localController.oldText.value) {
      // Text unchanged, only update selection tracking for mentions
      if (!subject) {
        localController.oldTextFieldSelection.value = controller.textController.selection;
      }
      return;
    }

    if (!subject) {
      // Handle people arrow-keying or clicking into mentions
      TextSelection selection = controller.textController.selection;

      // Work around an Android IME quirk where tapping the field while it already has
      // a collapsed cursor can report the new selection as a range anchored at the old
      // cursor position instead of collapsing to the tapped location. A plain tap should
      // never turn a collapsed cursor into a range, so treat this specific shape (base
      // pinned at the previous collapsed offset) as spurious and collapse it to the tap point.
      if (!selection.isCollapsed &&
          localController.oldTextFieldSelection.value.isCollapsed &&
          localController.oldTextFieldSelection.value.baseOffset == selection.baseOffset) {
        selection = TextSelection.collapsed(offset: selection.extentOffset);
        controller.textController.selection = selection;
      }

      localController.oldTextFieldSelection.value = controller.textController.selection;
    }

    localController.debounceTyping?.cancel();
    localController.oldText.value = newText;
    // don't send a bunch of duplicate events for every typing change
    if (SettingsSvc.settings.enablePrivateAPI.value &&
        (chat.autoSendTypingIndicators ?? SettingsSvc.settings.privateSendTypingIndicators.value)) {
      if (localController.debounceTyping == null) {
        unawaited(TypingIndicatorSvc.startTyping(chatGuid));
      }
      localController.debounceTyping = Timer(const Duration(seconds: 3), () {
        unawaited(TypingIndicatorSvc.stopTyping(chatGuid));
        localController.debounceTyping = null;
      });
    }

    // OPTIMIZATION: Only run expensive emoji/mention matching if relevant characters present
    final _controller = subject ? controller.subjectTextController : controller.textController;
    final newEmojiText = _controller.text;

    // Debounce emoji search to avoid running regex on every keystroke
    if (newEmojiText.contains(":")) {
      localController.debounceEmojiSearch?.cancel();
      localController.debounceEmojiSearch = Timer(const Duration(milliseconds: 150), () {
        TextFieldMatchHelper.processEmojiMatches(controller, _controller, subject);
      });
    } else {
      localController.debounceEmojiSearch?.cancel();
      controller.emojiMatches.setIfChanged([]);
      controller.emojiSelectedIndex.value = 0;
    }

    // Debounce mention search to avoid running regex on every keystroke
    if (SettingsSvc.settings.enablePrivateAPI.value && !subject) {
      localController.debounceMentionSearch?.cancel();
      localController.debounceMentionSearch = Timer(const Duration(milliseconds: 150), () {
        TextFieldMatchHelper.processMentionMatches(controller, _controller, subject);
      });
    } else {
      localController.debounceMentionSearch?.cancel();
      controller.mentionMatches.setIfChanged([]);
      controller.mentionSelectedIndex.value = 0;
    }
  }

  @override
  void dispose() {
    final draftAttachments = controller.pickedAttachments.where((e) => e.path != null).map((e) => e.path!).toList();
    final draftDirty = _draftDirty;
    final draftText = controller.textController.text;
    final draftRuns = controller.textController.runs;
    final draftChat = chat;
    // The tree is locked during dispose, and updating ChatState here would rebuild Obx widgets (the chat tile's
    // draft line) mid-finalize, so defer the update until after the frame's teardown.
    Future.microtask(() {
      if (draftDirty) unawaited(ChatsSvc.setChatTextFieldText(draftChat, draftText, runs: draftRuns));
      unawaited(ChatsSvc.setChatTextFieldAttachments(draftChat, draftAttachments));
    });
    Logger.debug('Saved composer draft for ${chat.guid} (${controller.composerIds}, has text: ${draftText.isNotEmpty})',
        tag: 'Composer');

    unawaited(_draftSubscription.cancel());
    controller.focusNode.removeListener(_onFocusChange);
    controller.subjectFocusNode.removeListener(_onSubjectFocusChange);
    controller.textController.removeListener(_onTextChange);
    controller.subjectTextController.removeListener(_onSubjectTextChange);
    recorderController?.dispose();
    controller.showAttachmentPicker.value = false;
    localController.cancelAllTimers();
    Get.delete<ConversationTextFieldLocalController>();
    if (chat.autoSendTypingIndicators ?? SettingsSvc.settings.privateSendTypingIndicators.value) {
      unawaited(TypingIndicatorSvc.stopTyping(chatGuid));
    }

    super.dispose();
  }

  Future<void> sendMessage({String? effect}) async {
    final text = controller.textController.text;
    final game = controller.pendingGame.value;
    if (game != null && controller.scheduledDate.value != null) {
      return showSnackbar("Error", "Games can't be scheduled!", type: SnackbarType.error);
    }
    if (game != null) {
      controller.pendingGame.value = null;
      // Queued like any send, so it's drawn sending at once and a failure can be retried
      unawaited(OpenPigeon.sendGame(chat, game));
      if (text.isEmpty && controller.subjectTextController.text.isEmpty && controller.pickedAttachments.isEmpty) {
        // Nothing else to send, but the send is still done with whatever it was replying to, as a text send is
        controller.replyToMessage = null;
        return;
      }
    }
    if (controller.scheduledDate.value != null) {
      final date = controller.scheduledDate.value!;
      if (date.isBefore(DateTime.now())) {
        return showSnackbar("Error", "Pick a date in the future!", type: SnackbarType.error);
      }
      if (controller.textController.mentionRuns.isNotEmpty) {
        return showSnackbar("Error", "Mentions are not allowed in scheduled messages!", type: SnackbarType.error);
      }
      if (controller.textController.sendableRuns.isNotEmpty) {
        return showSnackbar("Error", "Formatting is not allowed in scheduled messages!", type: SnackbarType.error);
      }
      final rootNav = Navigator.of(context, rootNavigator: true);
      final route = DialogRoute(
        context: context,
        themes: InheritedTheme.capture(from: context, to: rootNav.context),
        traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
        barrierDismissible: true,
        barrierColor: context.theme.dialogTheme.barrierColor ?? Colors.black54,
        builder: (BuildContext context) {
          return AlertDialog(
            backgroundColor: context.theme.colorScheme.surfaceContainerHighest,
            title: Text(
              "Scheduling message...",
              style: context.theme.textTheme.titleLarge,
            ),
            content: SizedBox(
              height: 70,
              child: Center(
                child: CircularProgressIndicator(
                  backgroundColor: context.theme.colorScheme.surfaceContainerHighest,
                  valueColor: AlwaysStoppedAnimation<Color>(context.theme.colorScheme.primary),
                ),
              ),
            ),
          );
        },
      );
      rootNav.push(route);
      final scheduled = await ScheduledMsgsSvc.create(chat.guid, text, date.toUtc(), {"type": "once"});
      NavigationSvc.closeRoute(route);
      if (scheduled != null) {
        showSnackbar("Notice", "Message scheduled successfully for ${buildFullDate(date)}");
      } else {
        showSnackbar("Error", "Something went wrong!", type: SnackbarType.error);
      }
    } else {
      if (text.isEmpty &&
          controller.subjectTextController.text.isEmpty &&
          !SettingsSvc.settings.privateAPIAttachmentSend.value) {
        if (controller.replyToMessage != null) {
          return showSnackbar("Error", "Turn on Private API Attachment Send to send replies with media!",
              type: SnackbarType.error);
        } else if (effect != null) {
          return showSnackbar("Error", "Turn on Private API Attachment Send to send effects with media!",
              type: SnackbarType.error);
        }
      }
      if (effect == null && SettingsSvc.settings.enablePrivateAPI.value) {
        final cleansed = text.replaceAll("!", "").toLowerCase();
        switch (cleansed) {
          case "congratulations":
          case "congrats":
            effect = effectMap["confetti"];
            break;
          case "happy birthday":
            effect = effectMap["balloons"];
            break;
          case "happy new year":
            effect = effectMap["fireworks"];
            break;
          case "happy chinese new year":
          case "happy lunar new year":
            effect = effectMap["celebration"];
            break;
          case "pew pew":
            effect = effectMap["lasers"];
            break;
        }
      }
      if (_sending) return;
      _sending = true;
      try {
        final matches = emojiRegex.allMatches(text);
        SettingsSvc.settings.addRecentEmojis(matches.map((m) => m[0]!));
        await controller.send(SendData(
          attachments: controller.pickedAttachments,
          text: text,
          runs: controller.textController.sendableRuns,
          subject: controller.subjectTextController.text,
          replyGuid: controller.replyToMessage?.message.threadOriginatorGuid ?? controller.replyToMessage?.message.guid,
          replyPart: controller.replyToMessage?.partIndex,
          effectId: effect,
        ));
      } finally {
        _sending = false;
      }
    }
    // The composer's picker records what's picked in it; typed and pasted emoji only get here
    unawaited(RecentEmojis.addFromText("${controller.subjectTextController.text} $text"));
    controller.pickedAttachments.clear();
    controller.textController.clear();
    controller.subjectTextController.clear();
    controller.replyToMessage = null;
    controller.scheduledDate.value = null;
    localController.debounceTyping = null;
    // Clear the draft now that the message has been sent.
    _remoteDraftDeferred = false;
    _rememberDraft();
    unawaited(ChatsSvc.setChatTextFieldText(chat, ''));
    unawaited(ChatsSvc.setChatTextFieldAttachments(chat, []));
  }

  Future<void> openFullCamera({String type = 'camera'}) async {
    bool granted = (await Permission.camera.request()).isGranted;
    if (!granted) {
      showSnackbar("Error", "Camera access was denied!", type: SnackbarType.error);
      return;
    }

    if (type == 'video') {
      final micGranted = (await Permission.microphone.request()).isGranted;
      if (!micGranted) {
        showSnackbar("Error", "Microphone access was denied!", type: SnackbarType.error);
        return;
      }
    }

    final XFile? file;
    if (type == 'video') {
      file = await ImagePicker().pickVideo(source: ImageSource.camera);
    } else {
      file = await ImagePicker().pickImage(source: ImageSource.camera);
    }

    if (file != null) {
      controller.pickedAttachments.add(PlatformFile(
        path: file.path,
        name: file.path.split('/').last,
        size: await file.length(),
        bytes: await file.readAsBytes(),
      ));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final materialComposer = Platform.isAndroid && material;
      return Padding(
          padding: EdgeInsets.only(
            bottom: showAttachmentPicker ? 0 : 10.0,
            left: materialComposer ? 8 : 0,
            right: materialComposer ? 8 : 0,
            top: 10.0,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                if (!materialComposer) TextFieldIconBar(controller: controller, localController: localController),
                Expanded(
                  child: Stack(
                    alignment: Alignment.centerLeft,
                    clipBehavior: Clip.none,
                    children: [
                      TextFieldComponent(
                        key: controller.textFieldKey,
                        subjectTextController: controller.subjectTextController,
                        textController: controller.textController,
                        controller: controller,
                        recorderController: recorderController,
                        sendMessage: sendMessage,
                        localController: localController,
                      ),
                      if (!kIsWeb)
                        Positioned(
                          top: 0,
                          bottom: 0,
                          child: TextFieldRecordingOverlay(
                            controller: controller,
                            recorderController: recorderController,
                          ),
                        ),
                      SendAnimation(parentController: controller),
                    ],
                  ),
                ),
                if (materialComposer) const SizedBox(width: 8),
                if (materialComposer)
                  TextFieldMaterialSendButton(
                    subjectTextController: controller.subjectTextController,
                    textController: controller.textController,
                    controller: controller,
                    sendMessage: sendMessage,
                  ),
                if (!materialComposer && (iOS || material)) const SizedBox(width: 10),
                if (samsung)
                  Padding(
                    padding: const EdgeInsets.only(right: 5.0),
                    child: TextFieldSuffix(
                      subjectTextController: controller.subjectTextController,
                      textController: controller.textController,
                      controller: controller,
                      recorderController: recorderController,
                      sendMessage: sendMessage,
                    ),
                  ),
              ]),
              Builder(builder: (context) {
                // Capture width outside the Obx lambda so the reactive builder does not
                // register a MediaQuery.of dependency and rebuild on keyboard animation frames.
                // sizeOf only notifies on actual display-size changes (rotation / resize).
                final pickerWidth = MediaQuery.sizeOf(context).width;
                return Obx(() => AnimatedSize(
                      duration: Durations.medium1,
                      curve: Easing.emphasizedDecelerate,
                      alignment: Alignment.bottomCenter,
                      child: controller.showGamePicker.value
                          ? OpenPigeonKeyboard(controller: controller)
                          : controller.showTextFormattingPanel.value
                          ? TextFormattingPanel(
                              controller: controller.textController,
                              height: controller.textFormattingPanelHeight,
                            )
                          : !showAttachmentPicker
                              ? SizedBox(width: pickerWidth)
                              : Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const SizedBox(height: 8),
                                    AttachmentPicker(
                                      controller: controller,
                                      sendMessage: sendMessage,
                                    ),
                                  ],
                                ),
                    ));
              }),
            ],
          ),
      );
    });
  }
}
