import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:app_links/app_links.dart';
import 'package:bluebubbles/app/components/wallpaper/chat_wallpaper_type.dart';
import 'package:bluebubbles/app/components/wallpaper/wallpaper_config_codec.dart';
import 'package:bluebubbles/app/layouts/chat_creator/chat_creator.dart';
import 'package:bluebubbles/app/layouts/chat_creator/new_chat_creator.dart';
import 'package:bluebubbles/app/layouts/conversation_list/widgets/filters/chat_list_filters.dart';
import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/helpers/backend/startup_tasks.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/backend/interfaces/chat_interface.dart';
import 'package:bluebubbles/services/backend/interfaces/prefs_interface.dart';
import 'package:bluebubbles/services/backend/notifications/desktop_notification.dart';
import 'package:bluebubbles/services/ui/chat/draft_reconcile.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:collection/collection.dart';
import 'package:bluebubbles/models/models.dart' show HandleLookupKey, MessageSaveResult;
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:get/get.dart' hide Response;
import 'package:universal_io/io.dart';
import 'package:bluebubbles/database/database.dart';
import 'package:get_it/get_it.dart';

// ignore: non_constant_identifier_names
ChatsService get ChatsSvc => GetIt.I<ChatsService>();

class ChatsService {
  static const batchSize = 100;
  int currentCount = 0;
  StreamSubscription? countSub;
  bool headless = false;

  final RxBool hasChats = false.obs;
  Completer<void> loadedAllChats = Completer();
  final RxBool loadedFirstChatBatch = false.obs;

  /// Global unread count across all chats
  final RxInt unreadCount = 0.obs;

  /// Map of chat states for granular reactivity
  /// Key is the chat GUID, value is the ChatState
  /// The map itself doesn't need to be Rx because the underlying ChatState fields are
  final Map<String, ChatState> chatStates = {};
  final Set<ChatState> _chatStatesWithListeners = {};

  ChatState? _activeChat;
  ChatState? get activeChat => _activeChat;
  set activeChat(ChatState? value) {
    final previous = _activeChat;
    if (previous != null &&
        !identical(previous, value) &&
        !identical(chatStates[previous.chat.guid], previous)) {
      _disposeChatState(previous);
    }
    _activeChat = value;
    final guid = value?.chat.guid;
    if (activeChatGuid.value != guid) activeChatGuid.value = guid;
  }

  /// Reactive guid of the active chat. Tiles observe this for highlighting instead
  /// of a ChatState instance — it survives chatStates being cleared/rebuilt (reset,
  /// reload) and never diverges from a permanent tile controller's captured state.
  final RxnString activeChatGuid = RxnString();

  /// Sorted list of chats maintained for efficient access
  /// Updated on add/update using binary search insertion O(log n + n)
  /// instead of sorting entire list O(n log n) on every access
  final List<Chat> _sortedChats = [];

  /// Reactive counter that increments when chat list order changes
  /// Used to trigger UI rebuilds when chats are repositioned
  final RxInt chatListVersion = 0.obs;

  /// Currently selected conversation-list filter dimensions. Persisted to
  /// [Settings] only via an explicit "Save as Default" action in the filter
  /// sheet — see [saveChatListFiltersAsDefault].
  final Rx<ChatListFilters> chatListFilters = const ChatListFilters().obs;

  /// Filter selection captured the last time the "other chats" (ungrouped) chip
  /// was activated via [toggleUngroupedOnly], restored when it's toggled back
  /// off. Session-only — never persisted, and dropped once used.
  ChatListFilters? _filtersBeforeUngroupedOnly;

  /// The exact filter value [toggleUngroupedOnly] wrote when it activated the
  /// ungrouped chip. If the current selection no longer matches it, the user
  /// changed filters some other way in the meantime, so the snapshot above is
  /// discarded instead of clobbering that newer selection.
  ChatListFilters? _ungroupedOnlyApplied;

  /// Timer for debouncing chatListVersion updates to prevent rapid UI rebuilds
  Timer? _listVersionUpdateTimer;

  /// Listeners for redacted mode settings to update all ChatStates
  StreamSubscription? _redactedModeListener;
  StreamSubscription? _hideContactInfoListener;
  StreamSubscription? _hideMessageContentListener;
  StreamSubscription? _generateFakeAvatarsListener;
  StreamSubscription? _hideAttachmentsListener;

  /// Rebuilds the chat list whenever [CustomGroupsSvc.groups] changes (e.g.
  /// a chat added to/removed from a group via the conversation peek view),
  /// since the `customGroupIds` filter branch in [getFilteredChats] reads
  /// membership from there.
  StreamSubscription? _customGroupsListener;

  // ========== Helper Getters (replacing direct chats access) ==========

  /// Get all chats as a list (non-reactive), sorted by pin index and latest message date
  /// Returns the pre-sorted list for O(1) access instead of O(n log n) sorting
  List<Chat> get allChats {
    return _sortedChats;
  }

  /// Check if chats list is empty
  bool get isEmpty {
    return chatStates.isEmpty;
  }

  /// Get number of chats
  int get length {
    return chatStates.length;
  }

  /// Find chat by GUID
  Chat? findChatByGuid(String guid) {
    return chatStates[guid]?.chat;
  }

  /// Find chat by chat identifier
  Chat? findChatByChatIdentifier(String chatIdentifier) {
    return chatStates.values.map((state) => state.chat).firstWhereOrNull((c) => c.chatIdentifier == chatIdentifier);
  }

  /// Get chat at specific index (from sorted list)
  Chat? getChatAtIndex(int index) {
    final sortedChats = getSortedChats();
    if (index < 0 || index >= sortedChats.length) return null;
    return sortedChats[index];
  }

  /// Get filtered chats (archived, unknown senders, pinned)
  List<Chat> getFilteredChats({
    bool? showArchived,
    bool? showUnknown,
    bool? showSpam,
    bool? pinnedOnly,
    bool? excludePinned,
    ChatListFilters? filters,
  }) {
    var chats = allChats;

    if (showSpam != null) {
      chats = chats.where((e) => ((getChatState(e.guid)?.spamVerdict.value ?? e.spamVerdict) == 'spam') == showSpam).toList();
    }

    // Apply archived filter
    if (showArchived != null) {
      if (showArchived) {
        chats = chats.where((e) => e.isArchived ?? false).toList();
      } else {
        chats = chats.where((e) => !(e.isArchived ?? false)).toList();
      }
    }

    // Apply unknown senders filter
    if (showUnknown != null && SettingsSvc.settings.filterUnknownSenders.value) {
      if (showUnknown) {
        chats = chats.where((e) => !e.isGroup && e.handles.firstOrNull?.contactsV2.isEmpty != false).toList();
      } else {
        chats = chats
            .where((e) => e.isGroup || (!e.isGroup && e.handles.firstOrNull?.contactsV2.isNotEmpty == true))
            .toList();
      }
    }

    // Apply conversation-list filter dimensions (chip selections) — these combine with AND semantics.
    if (filters != null) {
      if (filters.readFilter == ChatReadFilter.unread) {
        // Read from ChatState rather than the Chat model directly — markAllAsRead()
        // updates ChatState.hasUnreadMessage instantly but writes the underlying
        // Chat.hasUnreadMessage field asynchronously via a background DB/HTTP call,
        // so the model field can briefly lag behind the reactive state.
        chats = chats.where((e) => getChatState(e.guid)?.hasUnreadMessage.value ?? (e.hasUnreadMessage ?? false)).toList();
      }

      // The legacy "Filter Unknown Senders" setting already siphons unknown-sender
      // chats into their own separate list (see the showUnknown block above and
      // Chat.shouldMuteNotification) — when it's on, it takes precedence over this
      // chip so the two mechanisms can't fight and produce a confusing empty list.
      if (!SettingsSvc.settings.filterUnknownSenders.value) {
        if (filters.senderFilter == ChatSenderFilter.known) {
          chats = chats
              .where((e) => e.isGroup || (!e.isGroup && e.handles.firstOrNull?.contactsV2.isNotEmpty == true))
              .toList();
        } else if (filters.senderFilter == ChatSenderFilter.unknown) {
          chats = chats.where((e) => !e.isGroup && e.handles.firstOrNull?.contactsV2.isEmpty != false).toList();
        }
      }

      if (filters.typeFilter == ChatTypeFilter.group) {
        chats = chats.where((e) => e.isGroup).toList();
      } else if (filters.typeFilter == ChatTypeFilter.direct) {
        chats = chats.where((e) => !e.isGroup).toList();
      }

      if (filters.muteFilter == ChatMuteFilter.muted) {
        chats = chats.where((e) => e.muteType != null).toList();
      } else if (filters.muteFilter == ChatMuteFilter.unmuted) {
        chats = chats.where((e) => e.muteType == null).toList();
      }

      if (filters.serviceFilter == ChatServiceFilter.iMessage) {
        chats = chats.where((e) => e.isIMessage).toList();
      } else if (filters.serviceFilter == ChatServiceFilter.other) {
        chats = chats.where((e) => !e.isIMessage).toList();
      }

      if (filters.customGroupIds.isNotEmpty) {
        // Sourced from CustomGroupsSvc.groups (refreshed on every
        // 'custom-groups-updated' event) rather than `e.customGroups` —
        // that backlink ToMany is lazily loaded and cached per Chat instance
        // (e.g. by CustomGroupFilterChipRow's unread-count badges), so it
        // goes stale as soon as a chat is added to/removed from a group and
        // never picks up the change without this.
        final matchingGuids = CustomGroupsSvc.groups
            .where((g) => filters.customGroupIds.contains(g.id))
            .expand((g) => g.chats)
            .map((c) => c.guid)
            .toSet();
        chats = chats.where((e) => matchingGuids.contains(e.guid)).toList();
      } else if (filters.showUngroupedOnly) {
        final groupedGuids = CustomGroupsSvc.groups.expand((g) => g.chats).map((c) => c.guid).toSet();
        chats = chats.where((e) => !groupedGuids.contains(e.guid)).toList();
      }
    }

    // Apply pinned filter
    if (pinnedOnly == true) {
      chats = chats.where((e) => e.isPinned ?? false).toList();
    } else if (excludePinned == true) {
      chats = chats.where((e) => !(e.isPinned ?? false)).toList();
    }

    return chats;
  }

  /// Get only group chats
  List<Chat> get groupChats {
    return allChats.where((c) => c.isGroup).toList();
  }

  /// Pinned chats in pin order ([getSortedChats] already puts them first, ordered).
  List<Chat> get pinnedChats => getSortedChats().where((c) => c.isPinned ?? false).toList();

  /// Saves a new pin order. [visible] may be a filtered subset of the pins: the pins it leaves out keep their
  /// positions, and the visible ones fill the remaining positions in the new order.
  Future<void> reorderPins(List<Chat> visible) async {
    final pins = pinnedChats;
    final byGuid = {for (final chat in pins) chat.guid: chat};
    final ordered = mergePinOrder(
      pins.map((c) => c.guid).toList(),
      visible.where((c) => c.isPinned ?? false).map((c) => c.guid).toList(),
    ).map((guid) => byGuid[guid]!).toList();
    // Each changed chat's index before this reorder, to put back if the save fails.
    final previous = <Chat, int?>{};
    ordered.forEachIndexed((i, chat) {
      if (chat.pinIndex == i) return;
      previous[chat] = chat.pinIndex;
      _setPinIndex(chat, i);
    });
    if (previous.isEmpty) return;
    // Re-sort before saving so the grid shows the new order without waiting on the DB.
    refreshSortOrder();
    // All of them, even past a failure, so one bad write doesn't leave the rest of the order unsaved.
    final saved = <Chat>[];
    Object? error;
    StackTrace? trace;
    await Future.wait(previous.keys.map((chat) async {
      try {
        await chat.saveAsync(updatePinIndex: true);
        saved.add(chat);
      } catch (e, s) {
        error ??= e;
        trace ??= s;
      }
    }));
    if (error == null) return;

    Logger.error("Failed to save the pin order", error: error, trace: trace, tag: "ChatsService");
    showToast("Failed to save the pin order!", isError: true);
    // Back to the order before the drag, so the pins show what the database has: the writes that did land are
    // written back too.
    previous.forEach(_setPinIndex);
    refreshSortOrder();
    await Future.wait(saved.map((chat) => chat.saveAsync(updatePinIndex: true).then<void>((_) {}, onError: (e, s) {
          Logger.error("Failed to restore a pin's index", error: e, trace: s, tag: "ChatsService");
        })));
  }

  void _setPinIndex(Chat chat, int? index) {
    chat.pinIndex = index;
    chatStates[chat.guid]?.updatePinIndexInternal(index);
  }

  int get _nextPinIndex => pinnedChats.fold<int>(-1, (m, c) => max(m, c.pinIndex ?? -1)) + 1;

  /// Search chats by title
  List<Chat> searchChats(String query) {
    return allChats
        .where((element) => element.getTitle().toLowerCase().replaceAll(" ", "").contains(query.toLowerCase()))
        .toList();
  }

  /// Get next chat in sorted list (for keyboard navigation)
  Chat? getNextChat(String currentGuid) {
    final sortedChats = getSortedChats();
    final index = sortedChats.indexWhere((e) => e.guid == currentGuid);
    if (index > -1 && index < sortedChats.length - 1) {
      return sortedChats[index + 1];
    }
    return null;
  }

  /// Get previous chat in sorted list (for keyboard navigation)
  Chat? getPreviousChat(String currentGuid) {
    final sortedChats = getSortedChats();
    final index = sortedChats.indexWhere((e) => e.guid == currentGuid);
    if (index > 0 && index < sortedChats.length) {
      return sortedChats[index - 1];
    }
    return null;
  }

  final List<Handle> webCachedHandles = [];

  void initDbWatchers() {
    if (headless) return;
    if (!kIsWeb) {
      // watch for new chats
      final countQuery = (Database.chats.query(Chat_.dateDeleted.isNull())..order(Chat_.id, flags: Order.descending))
          .watch(triggerImmediately: true);
      var initialDelivery = true;
      var highestChatId = 0;
      countSub = countQuery.listen((event) async {
        final isInitialDelivery = initialDelivery;
        initialDelivery = false;
        if (!SettingsSvc.settings.finishedSetup.value) return;
        final newCount = event.count();
        final countIncreased = newCount > currentCount;
        currentCount = newCount;
        if (isInitialDelivery) {
          highestChatId = event.findFirst()?.id ?? 0;
        } else if (countIncreased) {
          final newChats = Database.runInTransaction(TxMode.read, () {
            final query = (Database.chats
                  .query(Chat_.id.greaterThan(highestChatId).and(Chat_.dateDeleted.isNull()))
                ..order(Chat_.id, flags: Order.descending))
                .build();
            final chats = query.find();
            query.close();
            return chats;
          });
          if (newChats.isEmpty) return;
          highestChatId = newChats.first.id!;
          if (newChats.any((chat) =>
              chat.dbOnlyLatestMessageDate == null || chat.dbOnlyLatestMessageDate!.millisecondsSinceEpoch == 0)) {
            // Wait for chat.addMessage to go through for the whole batch.
            await Future.delayed(const Duration(milliseconds: 500));
          }
          final listedGuids = _sortedChats.map((chat) => chat.guid).toSet();
          for (final chat in newChats) {
            if (chatStates.containsKey(chat.guid) && listedGuids.contains(chat.guid)) continue;
            await addChat(chat, immediate: true);
          }
        }
      });
    } else {
      countSub = WebListeners.newChat.listen((chat) async {
        if (!SettingsSvc.settings.finishedSetup.value) return;
        await addChat(chat, immediate: true);
      });
    }
  }

  Future<void> init({bool force = false, bool headless = false}) async {
    this.headless = headless;
    if ((!force && !SettingsSvc.settings.finishedSetup.value) || headless) return;
    Logger.info("Fetching chats...", tag: "ChatBloc");

    reset();

    // Preload the saved default filter selection (if any) — independent of
    // chat count, so set this up unconditionally.
    _loadDefaultChatListFilters();

    // Get current count from database or server
    currentCount = getChatCount() ??
        (await HttpSvc.chat.getCount().catchError((err) {
          Logger.info("Error when fetching chat count!", tag: "ChatBloc");
          return Response(requestOptions: RequestOptions(path: ''));
        }))
            .data['data']['total'] ??
        0;

    loadedAllChats = Completer();
    if (currentCount != 0) {
      hasChats.value = true;
    } else {
      loadedFirstChatBatch.value = true;
      initDbWatchers();
      return;
    }

    final batches = (currentCount / batchSize).ceil();
    for (int i = 0; i < batches; i++) {
      final chatBatch = await Chat.getChatsAsync(limit: batchSize, offset: i * batchSize);
      if (kIsWeb) {
        webCachedHandles.addAll(chatBatch.map((e) => e.handles).flattened.toList());
        final ids = webCachedHandles.map((e) => e.address).toSet();
        webCachedHandles.retainWhere((element) => ids.remove(element.address));
      }

      // Insert each chat at the correct position using binary search
      // This maintains proper ordering including pinIndex which DB queries cannot handle
      for (Chat c in chatBatch) {
        // Concurrent adds and offset-paging repeats can deliver a chat already in the list.
        final existing = chatStates[c.guid];
        if (existing != null && _sortedChats.any((s) => s.guid == c.guid)) continue;

        // A chat opened before the list loads already has a bare state from getOrCreateChatState.
        final state = existing ?? (chatStates[c.guid] = ChatState(c));
        if (existing != null) state.updateFromChat(c);
        _setupChatStateListeners(state);

        if (activeChatGuid.value == c.guid) {
          activeChat = state;
          state.updateActiveAndAliveInternal(true);
        }

        // Add to sorted list
        _insertChatSorted(state.chat);
      }
      loadedFirstChatBatch.value = true;
      // Increment chatListVersion after every batch so the UI rebuilds for each batch,
      // not just the first. loadedFirstChatBatch only fires once (false→true), so
      // subsequent batches would otherwise silently mutate _sortedChats with no Obx signal.
      _scheduleListVersionUpdate();
    }

    loadedAllChats.complete();
    Logger.info("Finished fetching chats (${chatStates.length}).", tag: "ChatBloc");

    // Calculate initial unread count now that all chat states are populated.
    // The listener only fires on changes, so we need an explicit call here to
    // seed the badge with the correct value before any message is received.
    _recalculateUnreadCount();

    if (kIsDesktop) {
      unawaited(
        DesktopNotifications.cancelStale(
          keepGroups: chatStates.values.where((s) => s.hasUnreadMessage.value).map((s) => s.chat.guid).toList(),
          keep: NotificationsService.isReminderId,
        )
      );
    }

    // Initialize watchers AFTER loading all chats to avoid duplicates
    initDbWatchers();

    // Set up global listeners for redacted mode settings
    _setupRedactedModeListeners();

    // Rebuild the chat list whenever custom-group membership changes. Listens
    // to CustomGroupsSvc.groups directly (rather than the raw
    // 'custom-groups-updated' event) so it only fires once CustomGroupsSvc has
    // already re-fetched — no redundant DB query here — and debounces via
    // _scheduleListVersionUpdate so a burst of changes (e.g. restoring many
    // groups from a backup, each of which fires its own event) collapses into
    // a single rebuild instead of one per group.
    _customGroupsListener?.cancel();
    _customGroupsListener = CustomGroupsSvc.groups.listen((_) => _scheduleListVersionUpdate());

    if (kIsDesktop && Platform.isWindows) {
      /* ----- IMESSAGE:// HANDLER ----- */
      final _appLinks = AppLinks();
      _appLinks.stringLinkStream.listen((String string) async {
        // Second instances forward their argument here, including COM launches the toast forwarder couldn't handle.
        Logger.info("Received app link: $string", tag: "ChatsService");
        if (!string.startsWith("imessage://")) return;
        final uri = Uri.tryParse(string
            .replaceFirst("imessage://", "imessage:")
            .replaceFirst("&body=", "?body=")
            .replaceFirst(RegExp(r'/$'), ''));
        if (uri == null) return;

        final address = uri.path;
        final handle = Handle.findOne(addressAndService: HandleLookupKey(address, "iMessage"));
        await NavigationSvc.pushAndRemoveUntil(
          Get.context!,
          NewChatCreator(
            initialSelected: [SelectedContact(displayName: handle?.displayName ?? address, address: address)],
            initialText: uri.queryParameters['body'],
          ),
          (route) => route.isFirst,
        );
      });
    }
  }

  /// Get ChatState for a specific chat GUID
  ChatState? getChatState(String guid) {
    return chatStates[guid];
  }

  /// Returns the [ChatState] for [chat], creating a bare one if it doesn't exist yet.
  ///
  /// Used by [ConversationView] to obtain a state instance before the chat list
  /// has fully loaded (e.g. opened via deep-link or chat creator). The returned
  /// state is cached in [chatStates] so subsequent lookups return the same instance.
  ChatState getOrCreateChatState(Chat chat) {
    return chatStates.putIfAbsent(chat.guid, () => ChatState(chat));
  }

  /// Set up listeners on a ChatState to track unread count changes
  void _setupChatStateListeners(ChatState chatState) {
    if (!_chatStatesWithListeners.add(chatState)) return;
    // Listen to hasUnreadMessage and muteType changes to update global unread count
    chatState.hasUnreadMessage.listen((hasUnread) {
      _recalculateUnreadCount();
    });
    chatState.muteType.listen((_) {
      _recalculateUnreadCount();
    });
  }

  void _disposeChatState(ChatState state) {
    state.dispose();
    _chatStatesWithListeners.remove(state);
  }

  /// The filter selection currently saved as default (see
  /// [saveChatListFiltersAsDefault]). Falls back to [ChatListFilters]'s
  /// built-in defaults if nothing has been explicitly saved.
  ChatListFilters get savedDefaultChatListFilters {
    final saved = SettingsSvc.settings.savedChatFilters.value;
    return saved.isEmpty ? const ChatListFilters() : ChatListFilters.fromSettingsMap(saved);
  }

  /// Loads the saved default filter selection (if one was explicitly saved via
  /// [saveChatListFiltersAsDefault]). If nothing has been saved, the chat list
  /// opens with no active filter, same as a fresh install. Also prunes any
  /// custom-group ids that no longer exist — this runs after
  /// [CustomGroupsSvc] has already loaded (see [CustomGroupsService.init]),
  /// unlike [pruneStaleCustomGroupIds]'s other call site during that same
  /// boot sequence, which runs before this filter is loaded and so has
  /// nothing yet to prune.
  void _loadDefaultChatListFilters() {
    chatListFilters.value = savedDefaultChatListFilters;
    pruneStaleCustomGroupIds();
  }

  /// Persists the current [chatListFilters] selection as the default applied on
  /// every future launch, overriding whatever was previously saved. If nothing
  /// is actively filtered (every dimension at its default value), clears the
  /// saved default instead, since there's nothing meaningful to restore.
  void saveChatListFiltersAsDefault() {
    final filters = chatListFilters.value;
    SettingsSvc.settings.savedChatFilters.value = filters.hasActiveFilter ? filters.toSettingsMap() : {};
    unawaited(SettingsSvc.settings.saveOneAsync('savedChatFilters'));
  }

  /// Drops any [ChatListFilters.customGroupIds] that no longer correspond to
  /// an existing [CustomGroup] (e.g. the group was deleted). Called once at
  /// boot (after [CustomGroupsSvc] has loaded) and every time
  /// [CustomGroupsSvc] refreshes in response to a `custom-groups-updated`
  /// event, so a deleted group's id can never sit "active" in the filter.
  void pruneStaleCustomGroupIds() {
    final validIds = CustomGroupsSvc.groups.map((g) => g.id!).toSet();
    final current = chatListFilters.value;
    final pruned = current.customGroupIds.intersection(validIds);
    if (pruned.length != current.customGroupIds.length) {
      chatListFilters.value = current.copyWith(customGroupIds: pruned);
    }
    // The stash held for the ungrouped chip isn't in `chatListFilters` yet, so
    // prune it separately — otherwise toggling the chip back off could restore
    // a group that has since been deleted.
    final stash = _filtersBeforeUngroupedOnly;
    if (stash != null) {
      final prunedStash = stash.customGroupIds.intersection(validIds);
      if (prunedStash.length != stash.customGroupIds.length) {
        _filtersBeforeUngroupedOnly = stash.copyWith(customGroupIds: prunedStash);
      }
    }
  }

  /// Toggles the "other chats" (ungrouped) filter used by the custom group
  /// chip row.
  ///
  /// Turning it on stashes whatever was selected beforehand (typically one or
  /// more custom groups) and replaces it with the ungrouped-only selection;
  /// turning it back off restores that stash, so a quick peek at ungrouped
  /// chats doesn't cost the user their previous filter. The stash is only
  /// honored if the filters still match what was applied on activation — any
  /// change made elsewhere (the filter sheet, another chip, "Clear Filters")
  /// wins, and toggling off then just drops the ungrouped flag.
  void toggleUngroupedOnly() {
    final current = chatListFilters.value;
    if (current.showUngroupedOnly) {
      final restore = current == _ungroupedOnlyApplied ? _filtersBeforeUngroupedOnly : null;
      _filtersBeforeUngroupedOnly = null;
      _ungroupedOnlyApplied = null;
      chatListFilters.value = restore ?? current.copyWith(showUngroupedOnly: false);
    } else {
      _filtersBeforeUngroupedOnly = current;
      final applied = current.copyWith(customGroupIds: <int>{}, showUngroupedOnly: true);
      _ungroupedOnlyApplied = applied;
      chatListFilters.value = applied;
    }
  }

  /// Set up global listeners for redacted mode settings that update all chat states
  void _setupRedactedModeListeners() {
    // Cancel existing listeners if any
    _redactedModeListener?.cancel();
    _hideContactInfoListener?.cancel();
    _hideMessageContentListener?.cancel();
    _generateFakeAvatarsListener?.cancel();
    _hideAttachmentsListener?.cancel();

    // Listen to redacted mode master toggle - when enabled, redact all chats; when disabled, unredact all
    _redactedModeListener = SettingsSvc.settings.redactedMode.listen((enabled) {
      for (final chatState in chatStates.values) {
        if (enabled) {
          chatState.redactFields();
        } else {
          chatState.unredactFields();
        }
      }
    });

    // Listen to hideContactInfo toggle - only affects contact info fields
    _hideContactInfoListener = SettingsSvc.settings.hideContactInfo.listen((enabled) {
      for (final chatState in chatStates.values) {
        if (enabled) {
          chatState.redactContactInfo();
        } else {
          chatState.unredactContactInfo();
        }
      }
    });

    // Listen to hideMessageContent toggle - only affects subtitle/message text
    _hideMessageContentListener = SettingsSvc.settings.hideMessageContent.listen((enabled) {
      for (final chatState in chatStates.values) {
        if (enabled) {
          chatState.redactMessageContent();
        } else {
          chatState.unredactMessageContent();
        }
      }
    });

    // Listen to generateFakeAvatars toggle - only affects avatar field
    _generateFakeAvatarsListener = SettingsSvc.settings.generateFakeAvatars.listen((enabled) {
      for (final chatState in chatStates.values) {
        if (enabled) {
          chatState.redactAvatars();
        } else {
          chatState.unredactAvatars();
        }
      }
    });

    // Listen to hideAttachments toggle - updates shouldHideAttachments on all chat states
    _hideAttachmentsListener = SettingsSvc.settings.hideAttachments.listen((enabled) {
      final rm = SettingsSvc.settings.redactedMode.value;
      for (final chatState in chatStates.values) {
        chatState.updateShouldHideAttachmentsInternal(rm && enabled);
      }
    });
  }

  /// Recalculate the global unread count based on all chat states, leaving out fully muted chats
  void _recalculateUnreadCount() {
    final count =
        chatStates.values.where((state) => state.hasUnreadMessage.value && state.muteType.value != "mute").length;
    if (unreadCount.value != count) {
      unreadCount.value = count;
    }
  }

  /// Schedule a debounced update to chatListVersion to prevent rapid UI rebuilds
  /// Debounces updates by 150ms - if multiple updates occur in rapid succession,
  /// only the last one will trigger a UI rebuild
  /// If [immediate] is true, bypasses debouncing and updates immediately (for new messages)
  void _scheduleListVersionUpdate({bool immediate = false}) {
    if (immediate) {
      _listVersionUpdateTimer?.cancel();
      chatListVersion.value++;
    } else {
      _listVersionUpdateTimer?.cancel();
      _listVersionUpdateTimer = Timer(const Duration(milliseconds: 250), () {
        chatListVersion.value++;
      });
    }
  }

  /// Re-sort [_sortedChats] in-place and notify the chat list UI.
  ///
  /// Call this after bulk pin-index changes that were applied outside of the
  /// normal [updateChat] / [_repositionChat] path (e.g. pinned-order panel).
  /// The UI notification is deferred to the next frame so this is safe to call
  /// from [State.dispose] (while the widget tree may still be locked).
  void refreshSortOrder() {
    _sortedChats.sort(_sortCompare);
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _scheduleListVersionUpdate(immediate: true);
    });
  }

  void close() {
    countSub?.cancel();
    _listVersionUpdateTimer?.cancel();
    _redactedModeListener?.cancel();
    _hideContactInfoListener?.cancel();
    _hideMessageContentListener?.cancel();
    _generateFakeAvatarsListener?.cancel();
    _hideAttachmentsListener?.cancel();
    _customGroupsListener?.cancel();
  }

  /// Get sorted chats (pin index first, then by latest message date)
  /// Returns the pre-sorted list - sorting is maintained on add/update
  List<Chat> getSortedChats() {
    return _sortedChats;
  }

  /// State-aware sort comparison used by [_findInsertionIndex] and [refreshSortOrder].
  ///
  /// Pins first in [Chat.pinIndex] order, then everything else by latest message. The date comes from
  /// [chatStates] rather than [Chat.dbOnlyLatestMessageDate], because the DB write for a new message may not
  /// have landed yet when the list is repositioned.
  int _sortCompare(Chat a, Chat b) {
    final byPin = comparePinOrder(
      aPinned: a.isPinned ?? false,
      aIndex: a.pinIndex,
      bPinned: b.isPinned ?? false,
      bIndex: b.pinIndex,
    );
    if (byPin != 0) return byPin;

    final aDate = chatStates[a.guid]?.latestMessage.value?.dateCreated ??
        a.dbOnlyLatestMessageDate ??
        DateTime.fromMillisecondsSinceEpoch(0);
    final bDate = chatStates[b.guid]?.latestMessage.value?.dateCreated ??
        b.dbOnlyLatestMessageDate ??
        DateTime.fromMillisecondsSinceEpoch(0);
    return -aDate.compareTo(bDate);
  }

  /// Find the correct insertion index for a chat using binary search
  /// Returns the index where the chat should be inserted to maintain sort order
  int _findInsertionIndex(Chat chat) {
    int left = 0;
    int right = _sortedChats.length;

    while (left < right) {
      final mid = (left + right) ~/ 2;
      final midChat = _sortedChats[mid];
      final comparison = _sortCompare(chat, midChat);

      if (comparison < 0) {
        right = mid;
      } else {
        left = mid + 1;
      }
    }

    return left;
  }

  /// Insert a chat into the sorted list at the correct position
  void _insertChatSorted(Chat chat) {
    final index = _findInsertionIndex(chat);
    _sortedChats.insert(index, chat);
  }

  /// Reposition a chat in the sorted list (used when chat is updated)
  /// If [immediate] is true, UI updates immediately; otherwise debounced (default: true for new messages)
  void _repositionChat(Chat chat, {bool immediate = true}) {
    // Find current position
    final currentIndex = _sortedChats.indexWhere((c) => c.guid == chat.guid);

    if (currentIndex == -1) {
      // Chat not found, just insert it
      _insertChatSorted(chat);
      _setupChatStateListeners(chatStates[chat.guid]!);
      _scheduleListVersionUpdate(immediate: immediate);
      return;
    }

    // Find where it should be (excluding current position)
    _sortedChats.removeAt(currentIndex);
    final newIndex = _findInsertionIndex(chat);

    // Only reposition if the index actually changed
    if (newIndex != currentIndex) {
      _sortedChats.insert(newIndex, chat);
      // Schedule UI rebuild (immediate for new messages, debounced for batch loads)
      _scheduleListVersionUpdate(immediate: immediate);
    } else {
      // Put it back in the same position
      _sortedChats.insert(currentIndex, chat);
    }
  }

  bool updateChat(Chat updated, {bool override = false, bool immediate = true}) {
    if (headless) return false;

    final state = chatStates[updated.guid];
    if (state != null) {
      final currentLatestMessage = state.latestMessage.value;
      final currentPinIndex = state.pinIndex.value;
      final currentIsPinned = state.isPinned.value;
      final spamVerdictChanged = state.spamVerdict.value != updated.spamVerdict;

      // Check if sort-order-relevant fields have changed
      final latestMessageChanged = updated.dbLatestMessage.target?.guid != currentLatestMessage?.guid ||
          updated.dbOnlyLatestMessageDate != currentLatestMessage?.dateCreated;
      final latestMessageTimestampChanged = updated.dbOnlyLatestMessageDate != currentLatestMessage?.dateCreated;
      final pinIndexChanged = updated.pinIndex != currentPinIndex;
      final isPinnedChanged = (updated.isPinned ?? false) != currentIsPinned;
      final sortOrderChanged =
          latestMessageChanged || latestMessageTimestampChanged || pinIndexChanged || isPinnedChanged;

      if (updated != state.chat || override || spamVerdictChanged) {
        state.updateFromChat(updated);
      }

      if (sortOrderChanged || override) {
        _repositionChat(state.chat, immediate: immediate);
      }
      if (spamVerdictChanged) _scheduleListVersionUpdate(immediate: immediate);

      return true;
    }

    return false;
  }

  void updateChats(List<Chat> updatedChats, {bool override = false}) {
    for (Chat c in updatedChats) {
      updateChat(c, override: override);
    }
  }

  Future<void> addChat(Chat toAdd, {bool immediate = false}) async {
    if (headless) return;
    // Check if chat already exists
    if (chatStates.containsKey(toAdd.guid)) {
      // Update existing chat instead (debounced during init, immediate for new chats)
      updateChat(toAdd, override: true, immediate: immediate);
      return;
    }

    // Create new ChatState and add to map
    chatStates[toAdd.guid] = ChatState(toAdd);
    _setupChatStateListeners(chatStates[toAdd.guid]!);

    // Insert into sorted list at correct position
    _insertChatSorted(toAdd);

    // _sortedChats isn't reactive; bump the list version so the UI rebuilds.
    _scheduleListVersionUpdate(immediate: immediate);
  }

  void removeChat(Chat toRemove) {
    if (headless) return;
    final state = chatStates[toRemove.guid];
    if (state != null && !identical(state, _activeChat)) {
      _disposeChatState(state);
    }
    chatStates.remove(toRemove.guid);
    _sortedChats.removeWhere((c) => c.guid == toRemove.guid);
    _scheduleListVersionUpdate(immediate: true);
  }

  /// Marks unread chats as read. When [chatGuids] is provided, only chats in
  /// that set are affected (e.g. the currently filtered/visible subset) —
  /// otherwise every unread chat is marked, regardless of any active filter.
  Future<void> markAllAsRead({Set<String>? chatGuids}) async {
    final unreadStates = chatStates.values
        .where((s) => s.hasUnreadMessage.value && (chatGuids == null || chatGuids.contains(s.chat.guid)))
        .toList();
    final chatIds = <int>[];

    for (final state in unreadStates) {
      state.hasUnreadMessage.value = false;
      final id = state.chat.id;
      if (id != null) {
        chatIds.add(id);
        if (!kIsDesktop && !kIsWeb) {
          MethodChannelSvc.actions.deleteNotification(
            notificationId: id,
            tag: NotificationsService.NEW_MESSAGE_TAG,
            keepBubble: true,
          );
        }
      }
    }

    if (chatIds.isEmpty) return;

    // Phase 2: DB write + HTTP calls dispatched to background isolate
    final shouldMark =
        SettingsSvc.settings.enablePrivateAPI.value && SettingsSvc.settings.privateMarkChatAsRead.value;
    final List<String> failedGuids;
    try {
      failedGuids = await ChatInterface.markAllChatsRead(chatIds: chatIds, shouldMarkOnServer: shouldMark);
    } catch (e, stack) {
      Logger.error("Error marking all chats as read", error: e, trace: stack, tag: "ChatsService");
      // The local write failed, so restore the badges Phase 1 optimistically cleared.
      for (final state in unreadStates) {
        state.hasUnreadMessage.value = true;
      }
      showToast("Failed to mark all chats as read!", isError: true);
      return;
    }

    if (failedGuids.isNotEmpty) {
      Logger.warn("Failed to sync ${failedGuids.length} chat(s) as read to the server: ${failedGuids.join(", ")}",
          tag: "ChatsService");
      showToast("Marked as read, but ${failedGuids.length} chat(s) failed to sync to your Mac", isError: true);
    }
  }

  Future<void> updateShareTargets() async {
    if (Platform.isAndroid) {
      StartupTasks.waitForUI().then((_) async {
        // Create a snapshot to avoid concurrent modification during iteration
        final chatList = getSortedChats();
        final chatSnapshot = chatList.where((e) => !isNullOrEmpty(e.displayName ?? e.chatIdentifier)).take(4).toList();
        for (Chat c in chatSnapshot) {
          await MethodChannelSvc.actions.pushShareTarget(
            title: c.getTitle(),
            guid: c.guid,
            icon: await avatarAsBytes(chat: c, quality: 256),
          );
        }
      });
    }
  }

  /// Fetch chat information from the server
  Future<Chat?> fetchChat(String chatGuid, {withParticipants = true, withLastMessage = false}) async {
    Logger.info("Fetching full chat metadata from server.", tag: "Fetch-Chat");

    final withQuery = <String>[];
    if (withParticipants) withQuery.add("participants");
    if (withLastMessage) withQuery.add("lastmessage");

    final response = await HttpSvc.chat.fetchOne(chatGuid, withQuery: withQuery.join(",")).catchError((err, stack) {
      Logger.error("Failed to fetch chat metadata!", error: err, trace: stack, tag: "Fetch-Chat");
      return Response(requestOptions: RequestOptions(path: ''));
    });

    if (response.statusCode == 200 && response.data["data"] != null) {
      Map<String, dynamic> chatData = response.data["data"];

      Logger.info("Got updated chat metadata from server. Saving.", tag: "Fetch-Chat");
      return (await ChatInterface.bulkSyncChats(chatsData: [chatData])).chats.first;
    }

    return null;
  }

  Future<List<Chat>> getChats({
    bool withParticipants = false,
    bool withLastMessage = false,
    int offset = 0,
    int limit = 100,
  }) async {
    final withQuery = <String>[];
    if (withParticipants) withQuery.add("participants");
    if (withLastMessage) withQuery.add("lastmessage");

    final response = await HttpSvc.chat
        .query(withQuery: withQuery, offset: offset, limit: limit, sort: withLastMessage ? "lastmessage" : null)
        .catchError((err, stack) {
      Logger.error("Failed to fetch chats!", error: err, trace: stack, tag: "Fetch-Chat");
      return Response(requestOptions: RequestOptions(path: ''));
    });

    // parse chats from the response
    final chats = <Chat>[];
    for (var item in response.data["data"]) {
      try {
        var chat = Chat.fromMap(item);
        chats.add(chat);
      } catch (ex) {
        chats.add(Chat(guid: "ERROR", displayName: item.toString()));
      }
    }

    return chats;
  }

  Future<List<dynamic>> getMessages(String guid,
      {bool withAttachment = true,
      bool withHandle = true,
      int offset = 0,
      int limit = 25,
      String sort = "DESC",
      int? after,
      int? before}) async {
    Completer<List<dynamic>> completer = Completer();
    final withQuery = <String>[
      "message.attributedBody",
      "message.messageSummaryInfo",
      "message.payloadData",
      if (SettingsSvc.serverDetails.isV2Server) "message.appPayload",
    ];
    if (withAttachment) withQuery.add("attachment");
    if (withHandle) withQuery.add("handle");

    HttpSvc.chat
        .getMessages(guid,
            withQuery: withQuery.join(","), offset: offset, limit: limit, sort: sort, after: after, before: before)
        .then((response) {
      if (!completer.isCompleted) completer.complete(response.data["data"]);
    }).catchError((err) {
      // completeError rejects null, so this must never resolve to one — a
      // server error body without a `message` key used to crash here rather
      // than surfacing the failure.
      final Object error = (err is Response ? err.data?["error"]?["message"] : null) ?? err?.toString() ?? 'Unknown error';
      if (!completer.isCompleted) completer.completeError(error);
    });

    return completer.future;
  }

  // ========== Chat Lifecycle Management Methods (migrated from ChatManager) ==========

  /// Set all chats to inactive synchronously
  void setAllInactiveSync({bool save = true, bool clearActive = true}) {
    Logger.debug('Setting chats to inactive (save: $save, clearActive: $clearActive)');

    String? skip;
    if (clearActive) {
      activeChat?.controller = null;
      activeChat = null;
    } else {
      skip = activeChat?.chat.guid;
    }

    chatStates.forEach((key, state) {
      if (key == skip) return;
      state.updateActiveInternal(false);
      state.updateAliveInternal(false);
    });

    if (save) {
      unawaited(PrefsSvc.messaging.clearLastOpenedChat());
    }
  }

  /// Set all chats to inactive asynchronously
  Future<void> setAllInactive() async {
    Logger.debug('Setting all chats to inactive');
    await PrefsSvc.messaging.clearLastOpenedChat();
    setAllInactiveSync(save: false);
  }

  /// Set a chat as the active chat
  Future<void> setActiveChat(Chat chat, {bool clearNotifications = true}) async {
    await PrefsSvc.messaging.setLastOpenedChat(chat.guid);
    setActiveChatSync(chat, clearNotifications: clearNotifications, save: false);
  }

  /// Set a chat as the active chat synchronously
  void setActiveChatSync(Chat chat, {bool clearNotifications = true, bool save = true}) {
    Logger.debug('Setting active chat to ${chat.guid} (${chat.displayName})');

    // Get or create the chat state
    final chatState = getOrCreateChatState(chat);

    // Set this chat as active
    activeChat = chatState;
    chatState.updateActiveAndAliveInternal(true);

    // Clear all other chats to inactive
    setAllInactiveSync(save: false, clearActive: false);

    if (clearNotifications) {
      // Defer the observable update to avoid updating during build phase
      Future.microtask(() {
        setChatHasUnread(chatState.chat, false, force: true);
      });
    }

    if (save) {
      unawaited(PrefsSvc.messaging.setLastOpenedChat(chat.guid));
    }
  }

  /// Set the active chat to dead (not alive)
  void setActiveToDead() {
    Logger.debug('Setting active chat to dead: ${activeChat?.chat.guid}');
    activeChat?.updateAliveInternal(false);
  }

  /// Set the active chat to alive
  void setActiveToAlive() {
    Logger.info('Setting active chat to alive: ${activeChat?.chat.guid}');
    activeChat?.updateAliveInternal(true);
  }

  /// Show or hide the typing indicator on a chat's list tile
  void setTyping(String guid, bool value) => getChatState(guid)?.updateTypingInternal(value);

  /// Check if a chat is currently active (both active and alive)
  bool isChatActive(String guid) {
    final state = getChatState(guid);
    return state?.isChatActive ?? false;
  }

  /// Get the chat controller for a specific chat
  ChatState? getChatController(String guid) {
    return getChatState(guid);
  }

  // ========== End Chat Lifecycle Management ==========

  // ========== Chat Operations with Service Orchestration ==========

  /// Get chat count
  int? getChatCount() {
    return Database.chats.count();
  }

  /// Delete a chat with full UI cleanup and service state management.
  /// Set [deleteHandles] to true to also remove the chat's participant handles.
  Future<void> deleteChat(Chat chat, {bool deleteHandles = false}) async {
    if (kIsWeb) return;

    // Handle active chat cleanup
    if (activeChat?.chat.guid == chat.guid) {
      NavigationSvc.closeAllConversationView(Get.context!);
      await setAllInactive();
      await Future.delayed(const Duration(milliseconds: 500));
    }

    // Collect handle IDs before deleting the chat (handles are lazy-loaded via ToMany).
    // Only include handles that are not shared with any other chat — if a handle
    // participates in multiple chats, removing it would break those other chats.
    List<int> handleIds = <int>[];
    if (deleteHandles) {
      final otherChats = allChats.where((c) => c.guid != chat.guid).toList();
      final otherHandleIds = otherChats.expand((c) => c.handles).map((h) => h.id).whereType<int>().toSet();
      handleIds = chat.handles.map((e) => e.id).whereType<int>().where((id) => !otherHandleIds.contains(id)).toList();
    }

    // Perform the actual DB deletion
    await ChatInterface.deleteChat(
      chatId: chat.id!,
      handleIds: handleIds,
      attachmentsPath: FilesystemSvc.attachmentsPath,
    );
    await _clearChatPrefs(chat.guid);

    // Remove from service state
    removeChat(chat);
    await _clearChatNotifications(chat);
  }

  Future<void> mergeLegacyChats() async {
    if (kIsWeb) return;
    // A merge during the initial load could re-add a deleted chat from an in-flight batch.
    if (!loadedAllChats.isCompleted) {
      Logger.debug("Skipping legacy chat merge until the chat list has loaded", tag: "ChatBloc");
      return;
    }

    // A sync that succeeded must not be reported as failed because this cleanup threw.
    try {
      final merged = await ChatInterface.mergeLegacyChats(skipGuid: activeChat?.chat.guid);
      if (merged.isEmpty) return;
      Logger.info("Merged ${merged.length} legacy chat(s) into their any; chats", tag: "ChatBloc");

      for (final entry in merged.entries) {
        // Only chats that aren't deleted are listed, so a missing state means the legacy chat was deleted.
        final legacy = chatStates[entry.key]?.chat;
        if (legacy != null) {
          removeChat(legacy);
          await _clearChatNotifications(legacy);
          // ChatState reads the background from the GUID's folder, not from the Chat row.
          FilesystemSvc.moveChatBackground(entry.key, entry.value);
        }

        final target = Chat.findOne(guid: entry.value);
        if (target == null || target.dateDeleted != null) continue;
        await addChat(target, immediate: true);
        // updateFromChat leaves drafts alone, so the merged draft must be pushed into the state.
        final state = chatStates[target.guid];
        if (state != null) {
          state.chat.textFieldText = target.textFieldText;
          state.chat.textFieldRuns = target.textFieldRuns;
          state.chat.textFieldPendingSync = target.textFieldPendingSync;
          state.chat.textFieldSyncedAt = target.textFieldSyncedAt;
          state.updateTextFieldTextInternal(target.textFieldText, target.textFieldRuns);
          state.updateTextFieldAttachmentsInternal(target.textFieldAttachments);
        }
      }
      _recalculateUnreadCount();
      EventDispatcherSvc.emit('custom-groups-updated', null);
    } catch (e, s) {
      Logger.error("Failed to merge legacy chats", error: e, trace: s, tag: "ChatBloc");
    }
  }

  /// Forgets the prefs kept for [chatGuid]: its tapback emoji, its saved reply and being the chat to reopen.
  Future<void> _clearChatPrefs(String chatGuid) async {
    await PrefsSvc.messaging.clearChat(chatGuid);
    await PrefsInterface.saveReplyToMessageState(chatGuid, null, null);
  }

  /// Performs a full messaging reset: wipes all Messages, Attachments, Chats,
  /// Handles, and Contacts (ContactV2) from the database, deletes all
  /// associated files from disk, and flushes every in-memory service cache
  /// tied to that data.
  ///
  /// Does NOT touch Settings, themes, FCM data, or scheduled messages. Does
  /// NOT show any confirmation UI — callers must confirm with the user
  /// before invoking this.
  Future<void> deleteAllMessagingData() async {
    if (kIsWeb) return;

    // Close any active conversation view first (mirrors deleteChat() above).
    if (activeChat != null) {
      NavigationSvc.closeAllConversationView(Get.context!);
      setAllInactive();
      await Future.delayed(const Duration(milliseconds: 500));
    }

    // Capture currently-registered per-chat MessagesService tags before
    // init() below clears chatStates — it's our only enumeration source.
    final chatGuids = chatStates.keys.toList();

    Database.resetMessagingData();
    await FilesystemSvc.deleteCacheDirectories(keepUserAvatar: true);

    for (final guid in chatGuids) {
      maybeFindMessagesSvc(guid)?.close(force: true);
    }
    // By key, so chats that were never loaded (or were deleted before their prefs were cleared) go too
    await PrefsSvc.messaging.clearAllChats();
    await PrefsInterface.clearAllReplyToMessageStates();
    HandleSvc.reset();

    // Use init() rather than reset() so the empty-database case is handled
    // correctly: reset() alone leaves loadedFirstChatBatch=false forever since
    // there are no chats left to trigger the "batch loaded" codepath, which
    // left the conversation list stuck on "Loading chats..." indefinitely.
    // init(force: true) calls reset() internally and then, for a zero-chat
    // database, sets loadedFirstChatBatch=true and re-initializes DB watchers
    // (same codepath FullSyncManager.complete() uses after a full resync).
    await init(force: true);
  }

  /// Soft delete a chat with full UI cleanup and service state management
  Future<void> softDeleteChat(Chat chat) async {
    if (kIsWeb) return;

    // Handle active chat cleanup
    if (activeChat?.chat.guid == chat.guid) {
      NavigationSvc.closeAllConversationView(Get.context!);
      await setAllInactive();
      await Future.delayed(const Duration(milliseconds: 500));
    }

    // Perform the actual DB soft delete
    await ChatInterface.softDeleteChat(chatData: chat.toMap());
    chat.clearTranscript();
    // The DB row's draft is cleared, but this object can be reused if the chat comes back
    chat.textFieldText = null;
    chat.textFieldRuns = null;
    chat.textFieldPendingSync = false;
    chat.textFieldSyncedAt = null;
    chat.textFieldAttachments = [];
    // Its transcript is gone, so what was kept for it goes too
    await _clearChatPrefs(chat.guid);

    // Propagate dateDeleted to ChatState before removing it so any live
    // listeners (e.g. ConversationTileController) can react reactively.
    getChatState(chat.guid)?.updateDateDeletedInternal(DateTime.now().toUtc());

    // Remove from service state
    removeChat(chat);
    await _clearChatNotifications(chat);
  }

  Future<void> _clearChatNotifications(Chat chat) async {
    if (kIsDesktop) {
      await NotificationsSvc.clearDesktopNotificationsForChat(chat.guid);
    } else {
      await ChatInterface.clearNotificationForChat(chatId: chat.id!, chatGuid: chat.guid);
    }
  }

  /// Undelete a chat. [restoreHistory] also revives the messages hidden by the chat's delete.
  Future<void> unDeleteChat(Chat chat, {bool restoreHistory = false}) async {
    if (kIsWeb) return;
    await ChatInterface.unDeleteChat(chatData: chat.toMap(), restoreHistory: restoreHistory);
    if (restoreHistory) {
      final latest = Chat.getMessages(chat, limit: 1);
      if (latest.isNotEmpty) chat.setLatestMessage(latest.first);
    }
  }

  /// Toggle chat pin status with service updates
  Future<Chat> _toggleChatPin(Chat chat, bool isPinned) async {
    // A new pin goes at the end, like Messages on the Mac.
    await chat.togglePinAsync(isPinned, pinIndex: isPinned ? _nextPinIndex : null);

    // Update service state
    updateChat(chat);

    // Pin status changes the filtered list (pinned vs non-pinned), so we must
    // explicitly trigger a list version update so all conversation list views re-filter.
    _scheduleListVersionUpdate(immediate: true);

    return chat;
  }

  /// Toggle chat archive status with service updates
  Future<Chat> _toggleChatArchive(Chat chat, bool isArchived) async {
    // Perform DB operation
    await chat.toggleArchivedAsync(isArchived);

    // Update service state
    updateChat(chat);

    // Archive status changes the filtered list (not sort order), so we must
    // explicitly trigger a list version update so all conversation list views re-filter.
    _scheduleListVersionUpdate(immediate: true);

    return chat;
  }

  /// Toggle chat unread status with active chat awareness
  Future<Chat> _toggleChatHasUnread(Chat chat, bool hasUnread,
      {bool force = false, bool clearLocalNotifications = true, bool privateMark = true, int? readBefore}) async {
    // Check if chat is active and adjust behavior
    final isActive = isChatActive(chat.guid);

    if (isActive && hasUnread && !force) {
      // Don't mark as unread if chat is active (unless forced)
      return chat;
    }

    // Determine actual parameters based on active status
    bool actualClearNotifications = clearLocalNotifications;
    bool actualPrivateMark = privateMark;
    bool actualForce = force;

    if (isActive) {
      // Force mark as read if chat is active
      actualForce = true;
      actualPrivateMark = true;
    }

    // Perform DB operation with adjusted parameters
    await chat.toggleHasUnreadAsync(hasUnread,
        force: actualForce,
        clearLocalNotifications: actualClearNotifications,
        privateMark: actualPrivateMark,
        readBefore: readBefore);

    // Update service state
    updateChat(chat);

    return chat;
  }

  /// Add message to chat with full service orchestration
  Future<MessageSaveResult> addMessageToChat(Chat chat, Message message,
      {bool changeUnreadStatus = true, bool checkForMessageText = true, bool clearNotificationsIfFromMe = true}) async {
    // Perform the DB operation to add the message
    final result = await chat.addMessage(message,
        changeUnreadStatus: false, // We'll handle this with service awareness
        checkForMessageText: checkForMessageText,
        clearNotificationsIfFromMe: clearNotificationsIfFromMe);

    final isNewer = result.isNewer;

    // Handle service-level operations if this is a newer message
    if (isNewer) {
      // Add chat to service if it was previously deleted
      if (chat.dateDeleted != null) {
        await addChat(chat);
      } else {
        // Just update the existing chat in service
        updateChat(chat);
      }
    }

    // Handle unread status with active chat awareness
    if (checkForMessageText && changeUnreadStatus && isNewer) {
      final isActive = isChatActive(chat.guid);

      if (message.isFromMe! || isActive) {
        // Mark as read if from me or chat is active
        await _toggleChatHasUnread(chat, false,
            clearLocalNotifications: clearNotificationsIfFromMe, force: isActive, privateMark: isActive);
      } else {
        // Mark as unread if not from me and chat is not active
        await _toggleChatHasUnread(chat, true, privateMark: false);
      }
    }

    return result;
  }

  // ========== Chat Property Setters ==========
  // These update both the Chat model (DB) and ChatState (UI reactivity)

  /// Set chat pinned status
  Future<void> setChatPinned(Chat chat, bool value) async {
    final state = getChatState(chat.guid);

    if ((state?.isPinned.value ?? chat.isPinned ?? false) == value) return;

    // Update DB
    await _toggleChatPin(chat, value);

    // Update state if available
    state?.updateIsPinnedInternal(value);
    state?.updatePinIndexInternal(chat.pinIndex);
  }

  /// Set chat unread status
  Future<void> setChatHasUnread(
    Chat chat,
    bool value, {
    bool force = false,
    bool clearLocalNotifications = true,
    bool privateMark = true,
    int? readBefore,
  }) async {
    final state = getChatState(chat.guid);

    if (state != null && state.hasUnreadMessage.value == value && !force) return;

    // Update DB with active chat awareness
    await _toggleChatHasUnread(chat, value,
        force: force,
        clearLocalNotifications: clearLocalNotifications,
        privateMark: privateMark,
        readBefore: readBefore);

    // Update state if available
    state?.updateHasUnreadInternal(value);
  }

  /// Set chat muted status
  Future<void> setChatMuted(Chat chat, bool isMuted) async {
    final state = getChatState(chat.guid);

    final newMuteType = isMuted ? "mute" : null;
    if (state != null && state.muteType.value == newMuteType) return;

    // Update Chat model (use state.chat if available, otherwise use passed in chat)
    final chatToUpdate = state?.chat ?? chat;
    await chatToUpdate.toggleMuteAsync(isMuted);

    // Update state if available
    state?.updateMutedInternal(newMuteType, null);
  }

  /// Set chat archived status
  Future<void> setChatArchived(Chat chat, bool value) async {
    final state = getChatState(chat.guid);

    if (state != null && state.isArchived.value == value) return;

    // Update DB
    await _toggleChatArchive(chat, value);

    // Update state if available
    state?.updateArchivedInternal(value);
    // Archiving unpins.
    state?.updateIsPinnedInternal(chat.isPinned ?? false);
    state?.updatePinIndexInternal(chat.pinIndex);
  }

  /// Set chat auto send read receipts
  Future<void> setChatAutoSendReadReceipts(Chat chat, bool? value) async {
    final state = getChatState(chat.guid);

    if (state != null && state.autoSendReadReceipts.value == value) return;

    // Update Chat model (use state.chat if available, otherwise use passed in chat)
    final chatToUpdate = state?.chat ?? chat;
    await chatToUpdate.toggleAutoReadAsync(value);

    // Update state if available
    state?.updateAutoSendReadReceiptsInternal(value);
  }

  /// Set chat auto send typing indicators
  Future<void> setChatAutoSendTypingIndicators(Chat chat, bool? value) async {
    final state = getChatState(chat.guid);

    if (state != null && state.autoSendTypingIndicators.value == value) return;

    // Update Chat model (use state.chat if available, otherwise use passed in chat)
    final chatToUpdate = state?.chat ?? chat;
    await chatToUpdate.toggleAutoTypeAsync(value);

    // Update state if available
    state?.updateAutoSendTypingIndicatorsInternal(value);
  }

  /// Set chat lock name status
  Future<void> setChatLockName(Chat chat, bool value) async {
    final state = getChatState(chat.guid);

    if (state != null && state.lockChatName.value == value) return;

    // Update Chat model (use state.chat if available, otherwise use passed in chat)
    final chatToUpdate = state?.chat ?? chat;
    chatToUpdate.lockChatName = value;
    await chatToUpdate.saveAsync(updateLockChatName: true);

    // Update state if available
    state?.updateLockChatNameInternal(value);
  }

  /// Set chat lock icon status
  Future<void> setChatLockIcon(Chat chat, bool value) async {
    final state = getChatState(chat.guid);

    if (state != null && state.lockChatIcon.value == value) return;

    // Update Chat model (use state.chat if available, otherwise use passed in chat)
    final chatToUpdate = state?.chat ?? chat;
    chatToUpdate.lockChatIcon = value;
    await chatToUpdate.saveAsync(updateLockChatIcon: true);

    // Update state if available
    state?.updateLockChatIconInternal(value);
  }

  /// Set chat display name
  Future<void> setChatDisplayName(Chat chat, String? value) async {
    final state = getChatState(chat.guid);

    if (state != null && state.displayName.value == value) return;

    // Update Chat model (use state.chat if available, otherwise use passed in chat)
    final chatToUpdate = state?.chat ?? chat;
    chatToUpdate.displayName = value;

    // Update state eagerly so the UI reflects the change immediately
    state?.updateDisplayNameInternal(value);

    await chatToUpdate.saveAsync(updateDisplayName: true);
  }

  /// Set chat custom avatar path
  Future<void> setChatCustomAvatarPath(Chat chat, String? value) async {
    final state = getChatState(chat.guid);
    final chatToUpdate = state?.chat ?? chat;
    final oldPath = chatToUpdate.customAvatarPath;

    if (oldPath == value) return;

    chatToUpdate.customAvatarPath = value;
    await chatToUpdate.saveAsync(updateCustomAvatarPath: true);

    // Update state if available
    state?.updateCustomAvatarPathInternal(value);

    if (!kIsWeb && oldPath != null && oldPath != value) {
      try {
        final file = File(oldPath);
        if (await file.exists()) {
          await file.delete();
        }
      } catch (_) {}
    }
  }

  /// Set chat custom background path. Also updates [Chat.wallpaperType] to
  /// "image" (a path was set) or "none" (cleared) — use
  /// [setChatDynamicWallpaper] to switch to an animated wallpaper instead.
  Future<void> setChatCustomBackgroundPath(Chat chat, String? value) async {
    final state = getChatState(chat.guid);
    final resolvedPath = value ?? FilesystemSvc.getExistingChatBackgroundPath(chat.guid);
    final oldPath = state?.customBackgroundPath.value ?? FilesystemSvc.getExistingChatBackgroundPath(chat.guid);
    final newWallpaperType = resolvedPath != null ? ChatWallpaperType.image : ChatWallpaperType.none;
    if (state != null &&
        state.customBackgroundPath.value == resolvedPath &&
        state.wallpaperType.value == newWallpaperType) {
      return;
    }

    if (oldPath != null && oldPath != resolvedPath) {
      ThemesService.clearAdaptiveThemeCache(oldPath);
    }

    final lightThemeName = state?.customThemeLight.value ?? chat.customThemeLight;
    final darkThemeName = state?.customThemeDark.value ?? chat.customThemeDark;
    final usesAdaptiveBackgroundTheme =
        (lightThemeName != null && ThemesService.isAdaptiveBackgroundThemeName(lightThemeName)) ||
            (darkThemeName != null && ThemesService.isAdaptiveBackgroundThemeName(darkThemeName));
    if (resolvedPath != null && usesAdaptiveBackgroundTheme) {
      await ThemesService.upsertAdaptiveBackgroundThemesFromImage(resolvedPath, scopeKey: chat.guid);
    }

    state?.updateCustomBackgroundPathInternal(resolvedPath);
    state?.updateWallpaperTypeInternal(newWallpaperType);
    if (newWallpaperType == ChatWallpaperType.image) {
      state?.updateDynamicWallpaperInternal(null, null);
    }

    final chatToUpdate = state?.chat ?? chat;
    chatToUpdate.wallpaperType = newWallpaperType == ChatWallpaperType.none ? null : newWallpaperType.name;
    if (newWallpaperType == ChatWallpaperType.image) {
      chatToUpdate.dynamicWallpaperId = null;
      chatToUpdate.dynamicWallpaperConfig = null;
    }
    await chatToUpdate.saveAsync(updateWallpaperSettings: true);
  }

  /// Selects a dynamic (animated) wallpaper for [chat] — sets
  /// [Chat.wallpaperType] to "dynamic" and stores [wallpaperId] +
  /// JSON-encoded [config]. Leaves any existing custom background image file
  /// on disk untouched (switching back to "image" reuses it).
  Future<void> setChatDynamicWallpaper(Chat chat, String wallpaperId, Map<String, dynamic> config) async {
    final state = getChatState(chat.guid);

    state?.updateWallpaperTypeInternal(ChatWallpaperType.dynamic);
    state?.updateDynamicWallpaperInternal(wallpaperId, config);

    final chatToUpdate = state?.chat ?? chat;
    chatToUpdate.wallpaperType = ChatWallpaperType.dynamic.name;
    chatToUpdate.dynamicWallpaperId = wallpaperId;
    chatToUpdate.dynamicWallpaperConfig = WallpaperConfigCodec.encode(config);
    await chatToUpdate.saveAsync(updateWallpaperSettings: true);
  }

  /// Clears any wallpaper (image or dynamic) back to the default app-wide
  /// background. Deletes the on-disk custom background file, if any.
  Future<void> clearChatWallpaper(Chat chat) async {
    final state = getChatState(chat.guid);
    final existingImagePath =
        state?.customBackgroundPath.value ?? FilesystemSvc.getExistingChatBackgroundPath(chat.guid);

    if (existingImagePath != null) {
      ThemesService.clearAdaptiveThemeCache(existingImagePath);
      final file = File(existingImagePath);
      if (await file.exists()) {
        await file.delete();
      }
    }

    state?.updateCustomBackgroundPathInternal(null);
    state?.updateWallpaperTypeInternal(ChatWallpaperType.none);
    state?.updateDynamicWallpaperInternal(null, null);

    final chatToUpdate = state?.chat ?? chat;
    chatToUpdate.wallpaperType = null;
    chatToUpdate.dynamicWallpaperId = null;
    chatToUpdate.dynamicWallpaperConfig = null;
    await chatToUpdate.saveAsync(updateWallpaperSettings: true);
  }

  /// Set the custom light and dark themes for a specific chat.
  Future<void> setChatCustomThemes(
    Chat chat, {
    String? lightTheme,
    String? darkTheme,
  }) async {
    final state = getChatState(chat.guid);
    final changed =
        state == null || state.customThemeLight.value != lightTheme || state.customThemeDark.value != darkTheme;
    final chatToUpdate = state?.chat ?? chat;
    chatToUpdate.customThemeLight = lightTheme;
    chatToUpdate.customThemeDark = darkTheme;
    await chatToUpdate.saveAsync(updateCustomThemes: true);

    state?.updateCustomThemeLightInternal(lightTheme);
    state?.updateCustomThemeDarkInternal(darkTheme);
    if (!changed) {
      state.bumpThemeVersion();
    }
  }

  /// Set chat latest message
  Future<void> setChatLatestMessage(Chat chat, Message value) async {
    final state = getChatState(chat.guid);
    if (state == null) return;

    // Update Chat model (use state.chat if available, otherwise use passed in chat)
    final chatToUpdate = state.chat;

    // Only save in the DB if it's not already the same latest message.
    if (state.latestMessage.value?.guid != value.guid) {
      chatToUpdate.setLatestMessage(value);
    }

    // Update state if available
    state.updateLatestMessageInternal(value);
  }

  /// Update chat latest message and subtitle in response to a new or updated message.
  /// Called by IncomingMessageHandler and SyncService to keep ChatState as the single
  /// source of truth for the conversation tile subtitle.
  ///
  /// Only moves the latest-message pointer forward in time — sync can report an
  /// older delta message as a chat's latest, which would rewind its sort order.
  /// The 2s tolerance allows a temp->real GUID swap. [allowOlder] opts out for the
  /// post-deletion recompute, which must fall back to an older surviving message.
  /// [repositionImmediate] controls the chat list rebuild only — the ChatState update is always
  /// synchronous. Pass false when updating many chats in a row so the rebuilds coalesce.
  /// [markReadIfFromMe] is for sync, which skips the read marking `Chat.addMessage`
  /// does for a message sent from another device.
  void updateChatLatestMessage(String chatGuid, Message message,
      {bool allowOlder = false, bool repositionImmediate = true, bool markReadIfFromMe = false}) {
    final state = getChatState(chatGuid);
    if (state == null) return;

    final current = state.latestMessage.value;
    if (!allowOlder) {
      final currentDate = current?.dateCreated;
      final incomingDate = message.dateCreated;
      const staleTolerance = Duration(seconds: 2);
      if (current != null &&
          current.guid != message.guid &&
          currentDate != null &&
          currentDate.millisecondsSinceEpoch > 0 &&
          incomingDate != null &&
          incomingDate.isBefore(currentDate.subtract(staleTolerance))) {
        return;
      }
    }
    // The stale tolerance above still admits a slightly older message, and sync re-reports the same one.
    final advanced = current == null ||
        (current.guid != message.guid &&
            !(message.dateCreated ?? DateTime(0)).isBefore(current.dateCreated ?? DateTime(0)));

    state.updateLatestMessageInternal(message);
    final redacted = SettingsSvc.settings.redactedMode.value;
    final hideContactInfo = redacted && SettingsSvc.settings.hideContactInfo.value;
    final hideMessageContent = redacted && SettingsSvc.settings.hideMessageContent.value;
    state.updateSubtitleInternal(message.getNotificationText(
        hideContactInfo: hideContactInfo, hideMessageContent: hideMessageContent, keepInlineAttachments: true));
    state.chat.setLatestMessage(message);
    _repositionChat(state.chat, immediate: repositionImmediate);
    if (markReadIfFromMe && advanced && message.isFromMe == true && state.hasUnreadMessage.value) {
      unawaited(setChatHasUnread(state.chat, false,
          clearLocalNotifications: message.associatedMessageGuid == null, privateMark: false));
    }
  }

  /// The composer replaces its runs list on every change to it, so the same list is the same runs: a draft saved
  /// again after only typing plain text reuses the JSON from last time instead of encoding it again.
  final _encodedDraftRuns = Expando<String>('encodedDraftRuns');

  final _draftTimers = <String, Timer>{};
  final _draftRetries = <String, Timer>{};
  final _draftRetryAttempts = <String, int>{};
  final _draftSaves = <String, ({Chat chat, Future<Chat> write})>{};
  final _draftPushes = <String>{};
  final _draftPushesReady = <String>{};
  Set<String>? _draftsChangedDuringPull;
  String? _draftPullServer;
  String? _draftServer;
  bool _draftSyncUnavailable = false;
  final _deferredDraftEvents = <String, RemoteChatDraft>{};

  String? _encodeDraftRuns(List<Run> runs) {
    if (runs.isEmpty) return null;
    return _encodedDraftRuns[runs] ??= jsonEncode(runs.map((r) => r.toMap()).toList());
  }

  Chat? _draftChat(String guid) => _draftSaves[guid]?.chat ?? findChatByGuid(guid) ?? Chat.findOne(guid: guid);

  DraftContent _draftContent(Chat chat) {
    final text = chat.textFieldText ?? '';
    return text.isEmpty ? emptyDraft : (text: text, runs: chat.textFieldRuns);
  }

  DraftContent getChatDraft(Chat chat) => _draftContent(_draftChat(chat.guid) ?? chat);

  Future<void> setChatTextFieldText(Chat chat, String? value, {List<Run> runs = const []}) async {
    final current = _draftChat(chat.guid) ?? chat;
    final content = value == null || value.isEmpty ? emptyDraft : (text: value, runs: _encodeDraftRuns(runs));
    if (_draftContent(current) == content) return;

    final saved = _saveDraft(current, content, pending: true, syncedAt: _draftBaseline(current));
    _cancelDraftRetry(chat.guid);
    _draftTimers.remove(chat.guid)?.cancel();
    _draftPushesReady.remove(chat.guid);
    if (!_isDraftSyncUnavailable(SettingsSvc.settings.serverAddress.value)) {
      _draftTimers[chat.guid] = Timer(const Duration(seconds: 1), () {
        _draftTimers.remove(chat.guid);
        unawaited(_pushDraft(chat.guid));
      });
    }
    await saved;
  }

  int? _draftBaseline(Chat chat) =>
      PrefsSvc.messaging.draftSyncServer == SettingsSvc.settings.serverAddress.value ? chat.textFieldSyncedAt : null;

  Future<void> _saveDraft(Chat chat, DraftContent content, {required bool pending, required int? syncedAt}) async {
    final guid = chat.guid;
    _draftsChangedDuringPull?.add(guid);
    chat.textFieldText = content.text.isEmpty ? null : content.text;
    chat.textFieldRuns = content.runs;
    chat.textFieldPendingSync = pending;
    chat.textFieldSyncedAt = syncedAt;
    getChatState(guid)?.updateTextFieldTextInternal(chat.textFieldText, content.runs);
    final write = chat.saveAsync(updateTextFieldText: true);
    _draftSaves[guid] = (chat: chat, write: write);
    try {
      await write;
    } finally {
      if (_draftSaves[guid]?.write == write) _draftSaves.remove(guid);
    }
  }

  bool _isDraftSyncUnavailable(String server) {
    if (_draftServer != server) {
      _draftServer = server;
      _draftSyncUnavailable = false;
      _deferredDraftEvents.clear();
      _cancelDraftRetries();
    }
    return _draftSyncUnavailable;
  }

  /// Whether the request is worth retrying: a 4xx answer will not change on its own.
  bool _handleDraftRequestFailure(String server, Object error) {
    if (server != SettingsSvc.settings.serverAddress.value) return false;
    final status = httpStatusCodeOf(error);
    if (status == 404) {
      if (!_isDraftSyncUnavailable(server)) Logger.info('Draft sync unavailable', tag: 'DraftSync');
      _draftSyncUnavailable = true;
      _cancelDraftRetries();
      return false;
    }
    Logger.warn('Draft sync request failed (${status ?? error.runtimeType})', tag: 'DraftSync');
    return status == null || status >= 500;
  }

  bool get _draftSocketConnected =>
      GetIt.I.isRegistered<SocketService>() && SocketSvc.state.value == SocketState.connected;

  void _cancelDraftRetries() {
    for (final timer in _draftRetries.values) {
      timer.cancel();
    }
    _draftRetries.clear();
    _draftRetryAttempts.clear();
  }

  void _cancelDraftRetry(String guid) {
    _draftRetries.remove(guid)?.cancel();
    _draftRetryAttempts.remove(guid);
  }

  void _retryDraftPush(String guid, String server) {
    if (server != SettingsSvc.settings.serverAddress.value ||
        _isDraftSyncUnavailable(server) ||
        !_draftSocketConnected ||
        _draftTimers.containsKey(guid) ||
        _draftPushesReady.contains(guid) ||
        _draftChat(guid)?.textFieldPendingSync != true) {
      return;
    }
    const delays = [Duration(seconds: 5), Duration(seconds: 30), Duration(minutes: 2)];
    final attempt = min(_draftRetryAttempts[guid] ?? 0, delays.length - 1);
    _draftRetryAttempts[guid] = attempt + 1;
    _draftRetries[guid] = Timer(delays[attempt], () {
      _draftRetries.remove(guid);
      if (_draftSocketConnected && server == SettingsSvc.settings.serverAddress.value) unawaited(_pushDraft(guid));
    });
  }

  Future<void> _pushDraft(String guid, {bool bootstrap = false}) async {
    final server = SettingsSvc.settings.serverAddress.value;
    if (_isDraftSyncUnavailable(server) || _draftTimers.containsKey(guid) || server.isEmpty) return;
    final baselineServer = PrefsSvc.messaging.draftSyncServer;
    if (baselineServer != null && baselineServer != server) return;
    _draftRetries.remove(guid)?.cancel();
    if (!_draftPushes.add(guid)) {
      _draftPushesReady.add(guid);
      return;
    }
    try {
      final origin = await PrefsSvc.messaging.getOrCreateDraftOrigin();
      await _draftSaves[guid]?.write;
      if (server != SettingsSvc.settings.serverAddress.value ||
          _isDraftSyncUnavailable(server) ||
          _draftTimers.containsKey(guid)) {
        return;
      }
      final chat = _draftChat(guid);
      if (chat == null || chat.dateDeleted != null || (!chat.textFieldPendingSync && !bootstrap)) return;
      final content = _draftContent(chat);
      if (!chat.textFieldPendingSync) {
        await _saveDraft(chat, content, pending: true, syncedAt: null);
        if (server != SettingsSvc.settings.serverAddress.value || _draftTimers.containsKey(guid)) return;
      }
      final response = await HttpSvc.chat.setDraft(guid, text: content.text, runs: content.runs, origin: origin);
      if (server != SettingsSvc.settings.serverAddress.value) return;
      _cancelDraftRetry(guid);
      if (PrefsSvc.messaging.draftSyncServer == null) await PrefsSvc.messaging.setDraftSyncServer(server);
      if (server != SettingsSvc.settings.serverAddress.value) return;
      final receipt = RemoteChatDraft.fromMap((response.data['data'] as Map).cast());
      final current = _draftChat(guid);
      if (current != null && current.textFieldPendingSync && _draftContent(current) == content) {
        await _saveDraft(current, content, pending: false, syncedAt: receipt.updatedAt);
        if (server != SettingsSvc.settings.serverAddress.value) return;
        final deferred = _deferredDraftEvents.remove(guid);
        if (deferred != null && deferred.isNewerThan(receipt.updatedAt)) {
          await _applyDraftEvent(deferred);
        }
      }
    } catch (error) {
      if (_handleDraftRequestFailure(server, error)) _retryDraftPush(guid, server);
    } finally {
      _draftPushes.remove(guid);
      if (_draftPushesReady.remove(guid)) unawaited(_pushDraft(guid));
    }
  }

  void _deferDraftEvent(RemoteChatDraft draft) {
    if (draft.isNewerThan(_deferredDraftEvents[draft.chatGuid]?.updatedAt)) {
      _deferredDraftEvents[draft.chatGuid] = draft;
    }
  }

  Future<void> receiveRemoteDraft(Map<String, dynamic> data) async {
    final draft = RemoteChatDraft.fromMap(data);
    final server = SettingsSvc.settings.serverAddress.value;
    if (_isDraftSyncUnavailable(server)) return;
    if (draft.origin != null && draft.origin == await PrefsSvc.messaging.readDraftOrigin()) return;
    if (server != SettingsSvc.settings.serverAddress.value) return;
    final baselineServer = PrefsSvc.messaging.draftSyncServer;
    if (baselineServer != null && baselineServer != server) {
      _deferDraftEvent(draft);
      await pullDrafts();
      return;
    }
    if (baselineServer == null) await PrefsSvc.messaging.setDraftSyncServer(server);
    if (server == SettingsSvc.settings.serverAddress.value) await _applyDraftEvent(draft);
  }

  Future<void> _applyDraftEvent(RemoteChatDraft draft) =>
      applyRemoteDraft(draft.chatGuid, (content: draft.content, syncedAt: draft.updatedAt), event: draft);

  Future<void> applyRemoteDraft(String guid, DraftUpdate update, {RemoteChatDraft? event}) async {
    final stored = kIsWeb ? null : Chat.findOne(guid: guid);
    if (!kIsWeb && (stored == null || stored.dateDeleted != null)) return;
    final chat = _draftSaves[guid]?.chat ?? findChatByGuid(guid) ?? stored;
    if (chat == null || chat.dateDeleted != null) return;
    final syncedAt = max(chat.textFieldSyncedAt ?? -1, stored?.textFieldSyncedAt ?? -1);
    if (event != null && !event.isNewerThan(syncedAt)) return;
    if (event != null) _draftsChangedDuringPull?.add(guid);
    if (chat.textFieldPendingSync || (_draftSaves[guid] == null && (stored?.textFieldPendingSync ?? false))) {
      if (event != null) _deferDraftEvent(event);
      return;
    }
    final contentChanged = _draftContent(chat) != update.content;
    if (!contentChanged &&
        chat.textFieldSyncedAt == update.syncedAt &&
        (stored == null || (_draftContent(stored) == update.content && stored.textFieldSyncedAt == update.syncedAt))) {
      return;
    }
    final saved = _saveDraft(chat, update.content, pending: false, syncedAt: update.syncedAt);
    // 'remote-draft-applied' (data: chat guid) tells that chat's open composer to show the new draft.
    if (contentChanged && GetIt.I.isRegistered<EventDispatcher>()) EventDispatcherSvc.emit('remote-draft-applied', guid);
    await saved;
  }

  void _resetDraftBaselines() {
    if (!kIsWeb) {
      Database.runInTransaction(TxMode.write, () {
        final query = Database.chats.query(Chat_.textFieldSyncedAt.notNull()).build();
        final chats = query.find();
        query.close();
        for (final chat in chats) {
          chat.textFieldSyncedAt = null;
        }
        Database.chats.putMany(chats);
      });
    }
    for (final state in chatStates.values) {
      state.chat.textFieldSyncedAt = null;
    }
    for (final save in _draftSaves.values) {
      save.chat.textFieldSyncedAt = null;
    }
  }

  Future<void> pullDrafts() async {
    final server = SettingsSvc.settings.serverAddress.value;
    if (_draftsChangedDuringPull != null && _draftPullServer == server) return;
    _draftPullServer = server;
    _isDraftSyncUnavailable(server);
    final changed = _draftsChangedDuringPull = <String>{};
    try {
      final response = await HttpSvc.chat.getDrafts();
      if (server != SettingsSvc.settings.serverAddress.value) return;
      _draftSyncUnavailable = false;
      final remote = (response.data['data'] as List)
          .map((data) => RemoteChatDraft.fromMap((data as Map).cast()))
          .toList();
      final baselineServer = PrefsSvc.messaging.draftSyncServer;
      if (baselineServer != server) {
        if (baselineServer != null) {
          await Future.wait([for (final save in _draftSaves.values) save.write]);
          if (server != SettingsSvc.settings.serverAddress.value) return;
          _resetDraftBaselines();
        }
        await PrefsSvc.messaging.setDraftSyncServer(server);
        if (server != SettingsSvc.settings.serverAddress.value) return;
        final serverTimes = {for (final draft in remote) draft.chatGuid: draft.updatedAt};
        for (final draft in _deferredDraftEvents.values.toList()) {
          if (server != SettingsSvc.settings.serverAddress.value) return;
          _deferredDraftEvents.remove(draft.chatGuid);
          if (draft.isNewerThan(serverTimes[draft.chatGuid])) await _applyDraftEvent(draft);
        }
      }
      final Iterable<Chat> candidates;
      if (kIsWeb) {
        candidates = allChats;
      } else {
        var condition = Chat_.textFieldPendingSync.equals(true) |
            (Chat_.textFieldText.notNull() & Chat_.textFieldText.notEquals(''));
        if (remote.isNotEmpty) condition = condition | Chat_.guid.oneOf(remote.map((draft) => draft.chatGuid).toList());
        final query = Database.chats.query(condition & Chat_.dateDeleted.isNull()).build();
        try {
          candidates = await query.findAsync();
        } finally {
          query.close();
        }
      }
      if (server != SettingsSvc.settings.serverAddress.value) return;
      final local = <String, LocalDraft>{};
      for (final candidate in candidates) {
        final chat = _draftSaves[candidate.guid]?.chat ?? findChatByGuid(candidate.guid) ?? candidate;
        local[chat.guid] = (
          content: _draftContent(chat),
          pending: chat.textFieldPendingSync,
          syncedAt: chat.textFieldSyncedAt,
        );
      }
      for (final (:chat, write: _) in _draftSaves.values) {
        if (chat.textFieldPendingSync) {
          local[chat.guid] = (content: _draftContent(chat), pending: true, syncedAt: chat.textFieldSyncedAt);
        }
      }
      final plan = reconcileDrafts(local, remote, sameServer: baselineServer == server);
      await Future.wait([
        for (final entry in plan.updates.entries)
          if (!changed.contains(entry.key)) applyRemoteDraft(entry.key, entry.value),
        for (final guid in plan.pushes)
          if (local[guid]!.pending || !changed.contains(guid)) _pushDraft(guid, bootstrap: !local[guid]!.pending),
      ]);
    } catch (error) {
      _handleDraftRequestFailure(server, error);
    } finally {
      if (identical(_draftsChangedDuringPull, changed)) _draftsChangedDuringPull = null;
    }
  }

  /// Set chat text field attachments
  /// ChatState is updated synchronously and is the source of truth for the UI.
  /// The DB write is fire-and-forget so callers never need to await this.
  Future<void> setChatTextFieldAttachments(Chat chat, List<String> value) async {
    final state = getChatState(chat.guid);

    if (state != null && listEquals(state.textFieldAttachments, value)) return;

    // Update ChatState first — this is the source of truth for the text field UI.
    state?.updateTextFieldAttachmentsInternal(value);

    // Persist to the chat model and DB asynchronously (fire-and-forget).
    final chatToUpdate = state?.chat ?? chat;
    chatToUpdate.textFieldAttachments = value;
    unawaited(chatToUpdate.saveAsync(updateTextFieldAttachments: true));
  }

  // ========== End Chat Property Setters ==========

  // ========== End Chat Operations ==========

  void reset({bool reinitWatchers = false}) {
    currentCount = 0;
    hasChats.value = false;
    chatStates.removeWhere((guid, state) {
      if (identical(state, _activeChat)) return false;
      _disposeChatState(state);
      return true;
    });
    _sortedChats.clear();
    loadedAllChats = Completer();
    loadedFirstChatBatch.value = false;
    webCachedHandles.clear();

    countSub?.cancel();
    if (reinitWatchers) {
      initDbWatchers();
    }
  }
}
