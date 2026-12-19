import 'dart:async';

import 'package:bluebubbles/app/layouts/conversation_list/widgets/server_v2_migration_banner.dart';
import 'package:bluebubbles/app/components/avatars/contact_avatar_widget.dart';
import 'package:bluebubbles/app/components/m3e/m3e_motion.dart';
import 'package:bluebubbles/app/layouts/chat_creator/new_chat_creator.dart';
import 'package:bluebubbles/app/layouts/conversation_list/widgets/conversation_list_fab.dart';
import 'package:bluebubbles/app/layouts/conversation_list/widgets/footer/samsung_footer.dart';
import 'package:bluebubbles/app/layouts/conversation_list/widgets/header/material_header.dart';
import 'package:bluebubbles/app/layouts/conversation_list/widgets/header/samsung_header.dart';
import 'package:bluebubbles/app/layouts/conversation_list/widgets/initial_widget_right.dart';
import 'package:bluebubbles/app/layouts/conversation_list/widgets/pin_drag/pin_drag_controller.dart';
import 'package:bluebubbles/app/layouts/conversation_list/widgets/tile/conversation_tile.dart';
import 'package:bluebubbles/app/layouts/conversation_list/widgets/tile/material_conversation_tile.dart';
import 'package:bluebubbles/app/layouts/conversation_list/widgets/tile/samsung_conversation_tile.dart';
import 'package:bluebubbles/app/layouts/conversation_list/widgets/tile/pinned_conversation_tile.dart';
import 'package:bluebubbles/app/layouts/conversation_view/pages/conversation_view.dart';
import 'package:bluebubbles/app/wrappers/bb_scaffold.dart';
import 'package:bluebubbles/app/wrappers/stateful_boilerplate.dart';
import 'package:bluebubbles/app/wrappers/tablet_mode_wrapper.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' hide context;
import 'package:permission_handler/permission_handler.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/app/layouts/conversation_list/pages/cupertino_conversation_list.dart';
import 'package:bluebubbles/app/layouts/conversation_list/pages/material_conversation_list.dart';
import 'package:bluebubbles/app/layouts/conversation_list/pages/samsung_conversation_list.dart';
import 'package:bluebubbles/app/wrappers/theme_switcher.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';

class ConversationListController extends StatefulController {
  final bool showArchivedChats;
  final bool showUnknownSenders;
  final bool showSpam;
  final ScrollController iosScrollController = ScrollController();
  final ScrollController materialScrollController = ScrollController();
  final ScrollController samsungScrollController = ScrollController();
  final List<Chat> selectedChats = [];
  final RxBool hasSelection = false.obs;
  bool showMaterialFABText = true;
  double materialScrollStartPosition = 0;
  // Set from scroll notifications rather than rebuilding the FAB on each, because a lazily built list reports new
  // metrics nearly every frame while scrolling.
  final RxBool materialNearTop = true.obs;

  void updateMaterialNearTop() => materialNearTop.value = materialScrollController.offset <= 75;

  ConversationListController({required this.showArchivedChats, required this.showUnknownSenders, this.showSpam = false});
  /// This list's pin drag: one per list, so a list pushed over another (Archived, Unknown Senders) drags on its own.
  final PinDragController pinDrag = PinDragController();


  @override
  void onClose() {
    iosScrollController.dispose();
    materialScrollController.dispose();
    samsungScrollController.dispose();
    pinDrag.dispose();
    super.onClose();
  }

  void updateSelectedChats() {
    hasSelection.value = selectedChats.isNotEmpty;
    if (SettingsSvc.settings.skin.value == Skins.Material) {
      updateWidgets<MaterialHeader>(null);
      updateMaterialFAB();
    } else if (SettingsSvc.settings.skin.value == Skins.Samsung) {
      updateWidgets<SamsungFooter>(null);
      updateWidgets<ExpandedHeaderText>(null);
    }
  }

  void clearSelectedChats() {
    final copy = List<Chat>.from(selectedChats);
    selectedChats.clear();
    for (Chat c in copy) {
      _updateTile(c);
    }
    updateSelectedChats();
  }

  List<Chat> get shownChats => ChatsSvc.getFilteredChats(
        showArchived: showSpam ? null : showArchivedChats,
        showUnknown: showSpam ? null : showUnknownSenders,
        showSpam: showSpam,
        filters: showSpam ? null : ChatsSvc.chatListFilters.value,
      );

  bool get allShownSelected {
    final shown = shownChats;
    final selected = selectedChats.map((c) => c.guid).toSet();
    return shown.isNotEmpty && shown.every((c) => selected.contains(c.guid));
  }

  // Same date the list sorts by (ChatsService._sortCompare); chats with no message count as inactive.
  List<Chat> shownChatsInactiveFor(int days) {
    final cutoff = DateTime.now().subtract(Duration(days: days));
    return shownChats.where((c) {
      final date = ChatsSvc.getChatState(c.guid)?.latestMessage.value?.dateCreated ?? c.dbOnlyLatestMessageDate;
      return date == null || date.isBefore(cutoff);
    }).toList();
  }

  void selectChats(Iterable<Chat> chats) {
    final selected = selectedChats.map((c) => c.guid).toSet();
    for (Chat c in chats) {
      if (!selected.add(c.guid)) continue;
      selectedChats.add(c);
      _updateTile(c);
    }
    updateSelectedChats();
  }

  // A tile that was never built has no controller yet; it reads the selection when it builds.
  void _updateTile(Chat c) {
    for (final tag in [c.guid, "${c.guid}-pinned"]) {
      if (!Get.isRegistered<ConversationTileController>(tag: tag)) continue;
      final tile = Get.find<ConversationTileController>(tag: tag);
      tile.updateWidgets<MaterialConversationTile>(null);
      tile.updateWidgets<SamsungConversationTile>(null);
      tile.updateWidgets<PinnedConversationTile>(null);
    }
  }

  void updateMaterialFAB() {
    updateWidgets<ConversationListFAB>(null);
  }

  ScrollController get _skinScrollController => switch (SettingsSvc.settings.skin.value) {
        Skins.iOS => iosScrollController,
        Skins.Material => materialScrollController,
        Skins.Samsung => samsungScrollController,
      };

  int shownIndexOf(Chat chat) => shownChats.indexWhere((c) => c.guid == chat.guid);

  // A send re-sorts the open chat to the top while this list keeps its old offset, hiding the chat just left.
  void revealIfMovedUp(Chat chat, int indexBefore) {
    final index = shownIndexOf(chat);
    final scroll = _skinScrollController;
    if (index == -1 || index >= indexBefore || !scroll.hasClients) return;
    scrollToTop(scroll);
  }

  // Far down a long list, jump to one screen from the top so the animation stays short.
  Future<void> scrollToTop(ScrollController scroll) async {
    if (MediaQuery.disableAnimationsOf(scroll.position.context.storageContext)) {
      scroll.jumpTo(0);
      return;
    }
    final viewport = scroll.position.viewportDimension;
    if (scroll.offset > viewport * 2) scroll.jumpTo(viewport);
    await scroll.animateTo(0, duration: const Duration(milliseconds: 300), curve: M3EMotion.strongEaseOut);
  }

  void openCamera(BuildContext context) async {
    bool camera = await Permission.camera.isGranted;
    if (!camera) {
      bool granted = (await Permission.camera.request()) == PermissionStatus.granted;
      if (!granted) {
        showSnackbar("Error", "Camera was denied", type: SnackbarType.error);
        return;
      }
    }

    final XFile? file = await ImagePicker().pickImage(source: ImageSource.camera);
    if (file == null) return;

    final bytes = await file.readAsBytes();
    final size = await file.length();
    if (!context.mounted) return;

    openNewChatCreator(context, existing: [
      PlatformFile(
        name: basename(file.path),
        path: file.path,
        bytes: bytes,
        size: size,
      )
    ]);
  }

  void openNewChatCreator(BuildContext context, {List<PlatformFile>? existing}) async {
    NavigationSvc.pushAndRemoveUntil(
      context,
      NewChatCreator(initialAttachments: existing ?? []),
      (route) => route.isFirst,
    );
  }
}

class ConversationList extends CustomStateful<ConversationListController> {
  final String _tag;

  factory ConversationList({
    Key? key,
    required bool showArchivedChats,
    required bool showUnknownSenders,
    bool showSpam = false,
  }) {
    final tag = showArchivedChats
        ? "Archived"
        : showUnknownSenders
            ? "Unknown"
            : showSpam ? "Spam" : "Messages";
    final controller = Get.isRegistered<ConversationListController>(tag: tag)
        ? Get.find<ConversationListController>(tag: tag)
        : Get.put(
            ConversationListController(
              showArchivedChats: showArchivedChats,
              showUnknownSenders: showUnknownSenders,
              showSpam: showSpam,
            ),
            tag: tag);
    return ConversationList._(tag, key: key, parentController: controller);
  }

  const ConversationList._(this._tag, {super.key, required super.parentController});

  @override
  State<StatefulWidget> createState() => _ConversationListState();
}

class _ConversationListState extends CustomState<ConversationList, void, ConversationListController>
    with WidgetsBindingObserver {
  Timer? _initTimer;
  bool? _wasAltLayout;
  Worker? _tabletModeWorker;

  bool get _isMainList => !controller.showArchivedChats && !controller.showUnknownSenders && !controller.showSpam;

  /// Folding while Settings or Find My covers the chat closes it, so leaving them lands on the list.
  /// Runs when the window size or the tablet mode setting changes, the two things that switch the layout.
  void _closeChatIfFoldedBehindSection() {
    if (!mounted) return;
    final altLayout = showAltLayout;
    final folded = _wasAltLayout == true && !altLayout;
    _wasAltLayout = altLayout;
    if (!folded || NavigationSvc.openSection.value == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (ChatsSvc.activeChat != null) cvc(ChatsSvc.activeChat!.chat).close();
      NavigationSvc.closeAllConversationView(context);
      unawaited(ChatsSvc.setAllInactive());
    });
  }

  @override
  void initState() {
    super.initState();
    tag = widget._tag;

    if (!kIsWeb && _isMainList) {
      NavigationSvc.chatPaneObserver.reset();
      _tabletModeWorker = ever(SettingsSvc.settings.tabletMode, (_) => _closeChatIfFoldedBehindSection());
      WidgetsBinding.instance.addObserver(this);
      ChatsSvc.loadedAllChats.future.then((_) => _precacheAvatars());
    }

    if (!SettingsSvc.settings.reachedConversationList.value) {
      _initTimer = Timer.periodic(const Duration(seconds: 1), (Timer t) {
        if (!mounted) {
          t.cancel();
          return;
        }

        // This only runs once
        if (NavigationSvc.openSection.value != AppSection.settings) {
          SettingsSvc.settings.reachedConversationList.value = true;
          SettingsSvc.settings.saveOneAsync('reachedConversationList');
          t.cancel();
          SettingsSvc.showPrivateApiTipIfNeeded();
        }
      });
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) => SettingsSvc.showPrivateApiTipIfNeeded());
    }

    // Extra safety check to make sure Android doesn't open the last chat when opening the app
    if (kIsDesktop || kIsWeb) {
      final lastOpenedChat = PrefsSvc.messaging.getLastOpenedChat();
      if (lastOpenedChat != null &&
          showAltLayoutContextless &&
          ChatsSvc.activeChat?.chat.guid != lastOpenedChat &&
          !LifecycleSvc.isBubble) {
        WidgetsBinding.instance.addPostFrameCallback((_) async {
          if (kIsWeb) {
            await ChatsSvc.loadedAllChats.future;
          }
          final chat = kIsWeb ? (await Chat.findOneWeb(guid: lastOpenedChat))! : Chat.findOne(guid: lastOpenedChat)!;
          if (!mounted) return;
          NavigationSvc.pushAndRemoveUntil(
            context,
            ConversationView(chat: chat),
            (route) => route.isFirst,
          );
        });
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Re-warm the avatar image cache after a resume — the OS may have cleared
    // Flutter's ImageCache (memory trim) while the app was backgrounded.
    if (state == AppLifecycleState.resumed) _precacheAvatars();
  }

  /// Decodes the avatars for the top chats into Flutter's ImageCache so tiles
  /// render them synchronously instead of falling back to initials while the
  /// file decodes. Uses [ContactAvatarWidget.avatarImage], the same provider the
  /// avatar widgets draw with, so the warmed entries are hit.
  void _precacheAvatars() {
    if (!mounted) return;
    for (final chat in ChatsSvc.allChats.take(30)) {
      final state = ChatsSvc.getChatState(chat.guid);
      if (state == null) continue;
      final customPath = state.customAvatarPath.value;
      if (customPath != null) {
        // Same provider as ContactAvatarGroupWidget, or the warmed entry is
        // never hit and the photo decodes a second time.
        unawaited(precacheImage(
          ContactAvatarWidget.avatarImage(customPath),
          context,
        ));
        continue;
      }
      for (final hs in state.participants) {
        final path = hs.avatarPath.value;
        if (path == null) continue;
        unawaited(precacheImage(
          ContactAvatarWidget.avatarImage(path),
          context,
        ));
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_isMainList) return;
    // Depend on the size explicitly: showAltLayout skips reading it while tablet mode is off
    MediaQuery.sizeOf(context);
    _closeChatIfFoldedBehindSection();
  }

  @override
  void dispose() {
    _initTimer?.cancel();
    // A replacement route can mount with the same tag before the old route leaves.
    forceDelete = controller.updateWidgetFunctions[ConversationList]?.length == 1 &&
        Get.isRegistered<ConversationListController>(tag: widget._tag) &&
        identical(Get.find<ConversationListController>(tag: widget._tag), controller);
    _tabletModeWorker?.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final child = ThemeSwitcher(
      iOSSkin: CupertinoConversationList(parentController: controller),
      materialSkin: MaterialConversationList(parentController: controller),
      samsungSkin: SamsungConversationList(parentController: controller),
    );

    if (!_isMainList) return child;

    final chatList = Stack(
      fit: StackFit.expand,
      children: [
        child,
        const Positioned(
          top: 16,
          left: 16,
          right: 16,
          child: SafeArea(
            bottom: false,
            child: Align(alignment: Alignment.topRight, child: ServerV2MigrationBanner()),
          ),
        ),
      ],
    );

    return BBScaffold(
      safeAreaLeft: false,
      safeAreaRight: false,
      // Resizing the panes for the keyboard would resize the chat pane's overlay under the composer
      safeAreaBottom: false,
      resizeToAvoidBottomInset: false,
      body: TabletModeWrapper(
        initialRatio: 0.4,
        minWidthLeft: kIsDesktop || kIsWeb ? 150 : null,
        minRatio: kIsDesktop || kIsWeb ? 0.1 : 0.33,
        maxRatio: 0.5,
        allowResize: true,
        rightPane: NavigationSvc.chatPaneObserver,
        left: LayoutBuilder(builder: (context, constraints) {
          NavigationSvc.maxWidthLeft = constraints.maxWidth;
          return PopScope(
            canPop: false,
            onPopInvokedWithResult: <T>(bool _, T? _) {
              if (!NavigationSvc.back()) SystemNavigator.pop();
            },
            child: SafeArea(
              top: false,
              left: false,
              right: false,
              child: Navigator(
                key: Get.nestedKey(1),
                requestFocus: false,
                onPopPage: (route, _) {
                  return false;
                },
                pages: [
                  MaterialPage(
                    name: "initial",
                    child: chatList,
                  )
                ],
              ),
            ),
          );
        }),
        right: LayoutBuilder(
          builder: (context, constraints) {
            NavigationSvc.maxWidthRight = constraints.maxWidth;
            // Back is handled by the left pane's PopScope, which pops this navigator first
            return Navigator(
              key: Get.nestedKey(2),
              observers: [NavigationSvc.chatPaneObserver, NavigationSvc.paneRouteObserver],
              onPopPage: (route, _) {
                return false;
              },
              pages: const [PaneBasePage(child: InitialWidgetRight())],
            );
          },
        ),
      ),
    );
  }
}
