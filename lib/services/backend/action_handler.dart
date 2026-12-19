import 'dart:async';

import 'package:bluebubbles/helpers/ui/facetime_helpers.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/foundation.dart';
import 'package:get/get.dart' hide Response;
import 'package:get_it/get_it.dart';

// ignore: non_constant_identifier_names
ActionHandler MessageHandlerSvc =
    Get.isRegistered<ActionHandler>() ? Get.find<ActionHandler>() : Get.put(ActionHandler());

class InvalidEventChat extends FormatException {
  const InvalidEventChat() : super('Unable to decode event chat');
}

class ActionHandler extends GetxService {
  /// Tracks delayed from-me `new-message` GUIDs until a `tempGuid` echo or the delay ends.
  final Set<String> outOfOrderTempGuids = {};

  Future<Chat> handleNewOrUpdatedChat(Chat partialData) async {
    final chat = await ChatsSvc.fetchChat(partialData.guid) ?? partialData;

    // Push the updated chat into reactive state so the UI refreshes without
    // requiring an app restart.
    ChatsSvc.updateChat(chat);
    return chat;
  }

  // Not routed through IncomingMsgHandler: its replace keeps the stored row, dropping the error, when the payload
  // isn't newer by date (a late failure carries the same GUID and dates).
  Future<void> handleMessageSendError(Map<String, dynamic> data) async {
    if (isNullOrEmpty(data)) return;
    final payload = ServerPayload.fromJson(data);
    final failed = Message.fromMap(payload.data);
    final tempGuid = payload.data['tempGuid'] as String?;
    final existing = (tempGuid != null ? Message.findOne(guid: tempGuid) : null) ?? Message.findOne(guid: failed.guid);
    if (existing == null) return;
    if (failed.error > 0) failed.errorMessage = serverErrorMessage(failed.error);
    await Message.replaceMessage(existing.guid, failed);
    final chatGuid = existing.chat.target?.guid;
    if (chatGuid != null && Get.isRegistered<MessagesService>(tag: chatGuid)) {
      MessagesSvc(chatGuid).updateMessage(failed, oldGuid: existing.guid != failed.guid ? existing.guid : null);
    }
  }

  Future<void> handleFaceTimeStatusChange(Map<String, dynamic> data) async {
    final status = data["status_id"];
    final statusId = switch (status) {
      int value => value,
      double value when value.isFinite && value == value.truncateToDouble() => value.toInt(),
      String value => int.tryParse(value),
      _ => null,
    };
    if (statusId == null) {
      Logger.warn("Invalid FaceTime status_id", tag: 'ActionHandler');
      return;
    }
    if (statusId == 4) {
      await handleIncomingFaceTimeCall(data);
    } else if (statusId == 6) {
      final uuid = data["uuid"];
      if (uuid is! String || uuid.trim().isEmpty) {
        Logger.warn("Invalid FaceTime uuid", tag: 'ActionHandler');
        return;
      }
      hideFaceTimeOverlay(uuid);
    }
  }

  Future<void> handleIncomingFaceTimeCall(Map<String, dynamic> data) async {
    Logger.info("Handling incoming FaceTime call");
    final callUuid = data["uuid"];
    if (callUuid is! String || callUuid.trim().isEmpty) {
      Logger.warn("Invalid FaceTime uuid", tag: 'ActionHandler');
      return;
    }
    final isAudio = switch (data["is_audio"]) {
      bool value => value,
      0 || '0' || 'false' => false,
      1 || '1' || 'true' => true,
      _ => null,
    };
    if (isAudio == null) {
      Logger.warn("Invalid FaceTime is_audio", tag: 'ActionHandler');
      return;
    }
    final handle = data["handle"];
    final address = handle is Map ? handle["address"] : null;
    String caller = data["address"] is String ? data["address"] : "Unknown Number";
    Uint8List? chatIcon;

    if (address is String && address.isNotEmpty) {
      ContactV2? contact = await ContactsSvcV2.getContact(address);
      if (contact?.avatarPath != null) {
        chatIcon = await ContactsSvcV2.getContactAvatar(contact!.nativeContactId);
      }
      caller = contact?.displayName ?? caller;
    }

    if (!LifecycleSvc.isAlive) {
      if (kIsDesktop) {
        await showFaceTimeOverlay(callUuid, caller, chatIcon, isAudio);
      }
      await NotificationsSvc.createIncomingFaceTimeNotification(callUuid, caller, chatIcon, isAudio);
    } else {
      await showFaceTimeOverlay(callUuid, caller, chatIcon, isAudio);
    }
  }

  Future<void> handleIncomingFaceTimeCallLegacy(Map<String, dynamic> data) async {
    Logger.info("Handling incoming FaceTime call (legacy)");
    String? address = data["caller"];
    String? caller = address;
    Uint8List? chatIcon;

    if (address != null) {
      ContactV2? contact = await ContactsSvcV2.getContact(address);
      if (contact?.avatarPath != null) {
        chatIcon = await ContactsSvcV2.getContactAvatar(contact!.nativeContactId);
      }
      caller = contact?.displayName ?? caller;
      await NotificationsSvc.createIncomingFaceTimeNotification(null, caller!, chatIcon, false);
    }
  }

  Future<bool> handleChatSpamVerdictChanged(Map<String, dynamic> data) async {
    final String? guid = data['chatGuid'];
    final String? verdict = data['spamVerdict'];
    if (guid == null || (verdict != 'spam' && verdict != 'not_spam')) return true;
    final chatsRegistered = GetIt.I.isRegistered<ChatsService>();
    final chat = (chatsRegistered ? ChatsSvc.findChatByGuid(guid) : null) ?? Chat.findOne(guid: guid);
    if (chat == null) return false;
    chat.spamVerdict = verdict;
    await chat.saveAsync(updateSpamVerdict: true);
    if (chatsRegistered) ChatsSvc.updateChat(chat, override: true);
    return true;
  }

  Future<void> handleChatDraftUpdated(Map<String, dynamic> data) => ChatsSvc.receiveRemoteDraft(data);

  Chat _eventChat(String event, Object? chats, {Object? messageGuid}) {
    (String, StackTrace)? firstFailure;
    if (chats is List) {
      for (final item in chats) {
        if (item is! Map) continue;
        final guid = item['guid'];
        if (guid is! String || guid.trim().isEmpty) continue;
        try {
          return Chat.fromMap(item.cast<String, dynamic>());
        } on Object catch (error, trace) {
          if (error is! TypeError &&
              error is! FormatException &&
              error is! ArgumentError &&
              error is! NoSuchMethodError) {
            rethrow;
          }
          final errorType = error.runtimeType.toString();
          firstFailure ??= (errorType, trace);
          Logger.warn(
            "Couldn't decode chat #${guid.hashCode} for $event (message ${messageGuid is String ? messageGuid : '?'})",
            tag: 'ActionHandler',
            error: errorType,
            trace: trace,
          );
        }
      }
    }
    if (firstFailure != null) {
      Error.throwWithStackTrace(FormatException('Unable to decode event chat: ${firstFailure.$1}'), firstFailure.$2);
    }
    Logger.warn("Invalid or missing chats for $event", tag: 'ActionHandler');
    throw const InvalidEventChat();
  }

  Future<void> handleSocketEvent(String event, Map<String, dynamic> data) async {
    try {
      await handleEvent(event, data, 'DartSocket');
    } on InvalidEventChat {
      return;
    }
  }

  Future<void> handleEvent(String event, Map<String, dynamic> data, String source, {bool useQueue = true}) async {
    Logger.info("Received $event from $source");
    switch (event) {
      case "new-message":
      case "updated-message":
        final payload = ServerPayload.fromJson(data);
        final chat = _eventChat(event, payload.data['chats'], messageGuid: payload.data['guid']);
        final message = Message.fromMap(payload.data);
        if (message.error > 0) message.errorMessage = serverErrorMessage(message.error);
        final isNew = event == "new-message";
        if (isNew && message.isFromMe!) {
          if (payload.data['tempGuid'] == null) {
            // Wait for a tempGuid echo to reconcile the local message first.
            MessageHandlerSvc.outOfOrderTempGuids.add(message.guid!);
            await Future.delayed(const Duration(milliseconds: 500));
            if (!MessageHandlerSvc.outOfOrderTempGuids.remove(message.guid!)) return;
          } else {
            MessageHandlerSvc.outOfOrderTempGuids.remove(message.guid!);
          }
        }
        await IncomingMsgHandler.handle(
            IncomingPayload(
              type: isNew ? MessageEventType.newMessage : MessageEventType.updatedMessage,
              source: MessageSource.socket,
              chat: chat,
              message: message,
              attachments: ((payload.data['attachments'] as List?) ?? const [])
                  .whereType<Map>()
                  .map((e) => Attachment.fromMap(e.cast<String, dynamic>()))
                  .toList(),
              tempGuid: payload.data['tempGuid'],
            ),
            front: !useQueue);
        return;
      case "message-send-error":
        await handleMessageSendError(data);
        return;
      case "group-name-change":
      case "participant-removed":
      case "participant-added":
      case "participant-left":
        final chat = _eventChat(event, data['chats']);
        await handleNewOrUpdatedChat(chat);
        return;
      case "chat-spam-verdict-changed":
        await handleChatSpamVerdictChanged(data);
        return;
      case "chat-draft-updated":
        await handleChatDraftUpdated(data);
        return;
      case "chat-read-status-changed":
        final String? chatGuid = data["chatGuid"];
        Chat? chat = (chatGuid != null ? ChatsSvc.findChatByGuid(chatGuid) : null) ?? Chat.findOne(guid: chatGuid);
        final int? readBefore = (data["lastReadMessageTimestamp"] as num?)?.toInt();
        if (chat != null && data["read"] == true && await chat.clearNotificationsForPartialRead(readBefore)) return;
        if (chat != null && (data["read"] == true || data["read"] == false)) {
          if (data["read"] == false && ChatsSvc.isChatActive(chat.guid)) {
            // Keep the open chat's unread dot clear, but let its header offer Mark Read again.
            chat.syncLatestIncomingRead(false);
            return;
          }
          // Route through ChatsService so the ChatState the conversation list
          // renders from is updated too. Writing only to the DB row leaves the
          // unread dot stale until the state is rebuilt (open chat / restart).
          await ChatsSvc.setChatHasUnread(chat, !data["read"]!,
              force: data["read"] == true, privateMark: false, readBefore: readBefore);
          chat.syncLatestIncomingRead(data["read"]);
        }
        return;
      case "typing-indicator":
        final chat = ChatsSvc.findChatByGuid(data["guid"]);
        if (chat != null) {
          // Gated (inside setTypingIndicator): the typing indicator row sits between the message list and
          // the text field, so toggling it mid-send moves the target
          // SendAnimation is flying toward. Runs inline when no send is in
          // flight, which is the overwhelmingly common case.
          cvc(chat).setTypingIndicator(data["display"]);
        }
        return;
      case "incoming-facetime":
        Logger.info("Received legacy incoming FaceTime call");
        await handleIncomingFaceTimeCallLegacy(data);
        return;
      case "ft-call-status-changed":
        Logger.info("Received FaceTime call status change");
        await handleFaceTimeStatusChange(data);
        return;
      case "imessage-aliases-removed":
        final raw = data["aliases"];
        final aliases = raw is List ? raw.whereType<String>().where((alias) => alias.trim().isNotEmpty).toList() : null;
        if (aliases == null || aliases.isEmpty) {
          Logger.warn("Invalid or missing aliases for $event", tag: 'ActionHandler');
          return;
        }
        await NotificationsSvc.createAliasesRemovedNotification(aliases);
        return;
      default:
        return;
    }
  }
}
