import 'package:bluebubbles/app/layouts/conversation_details/conversation_details.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/header/header_widgets.dart';
import 'package:bluebubbles/app/layouts/conversation_list/pages/search/search_view.dart';
import 'package:bluebubbles/app/components/avatars/contact_avatar_group_widget.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/reply/reply_thread_popup.dart';
import 'package:bluebubbles/app/state/chat_state_scope.dart';
import 'package:bluebubbles/app/wrappers/theme_switcher.dart';
import 'package:bluebubbles/app/wrappers/stateful_boilerplate.dart';
import 'package:bluebubbles/app/wrappers/titlebar_wrapper.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter/material.dart' hide BackButton;
import 'package:flutter/services.dart';
import 'package:flutter_acrylic/flutter_acrylic.dart';
import 'package:get/get.dart';
import 'package:universal_io/io.dart';
import 'package:url_launcher/url_launcher.dart';

class MaterialHeader extends StatelessWidget implements PreferredSizeWidget {
  const MaterialHeader({super.key, required this.controller});

  final ConversationViewController controller;

  @override
  Widget build(BuildContext context) {
    final handle = controller.chat.handles.firstOrNull;
    final headerColor = context.material
        ? context.theme.colorScheme.surfaceContainer
        : context.theme.colorScheme.surfaceContainerHighest;
    final Rx<Color> _backgroundColor = headerColor
        .withValues(alpha: (kIsDesktop && SettingsSvc.settings.windowEffect.value != WindowEffect.disabled) ? 0.4 : 1)
        .obs;
    final Color _foregroundColor = context.theme.colorScheme.onSurfaceVariant;

    return Stack(children: [
      Obx(() => AppBar(
            backgroundColor: _backgroundColor.value,
            surfaceTintColor: Colors.transparent,
            scrolledUnderElevation: 0,
            systemOverlayStyle: context.systemUiOverlayStyle(
              statusBarColor: _backgroundColor.value,
              backgroundBrightness: ThemeData.estimateBrightnessForColor(_backgroundColor.value),
            ),
            automaticallyImplyLeading: false,
            toolbarHeight: (hasCustomTitleBar ? 25 : 0) + kToolbarHeight,
            leadingWidth: 48,
            titleSpacing: 0,
            leading: Padding(
              padding: EdgeInsets.only(top: hasCustomTitleBar ? 20 : 0),
              child: BackButton(
                color: _foregroundColor,
                onPressed: () {
                  if (controller.inSelectMode.value) {
                    controller.inSelectMode.value = false;
                    controller.selected.clear();
                    return true;
                  }
                  if (LifecycleSvc.isBubble) {
                    SystemNavigator.pop();
                    return true;
                  }
                  return false;
                },
              ),
            ),
            title: Padding(
              padding: EdgeInsets.only(top: hasCustomTitleBar ? 20 : 0, right: NavigationToolbar.kMiddleSpacing),
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () {
                  Navigator.of(context).push(
                    ThemeSwitcher.buildPageRoute(
                      builder: (context) => ConversationDetails(
                        chat: controller.chat,
                      ),
                    ),
                  );
                },
                child: Padding(
                  padding: const EdgeInsets.all(5.0),
                  child: _ChatIconAndTitle(parentController: controller),
                ),
              ),
            ),
            actions: [
              Padding(
                padding: EdgeInsets.only(top: hasCustomTitleBar ? 20 : 0),
                child: ManualMark(controller: controller),
              ),
              if (Platform.isAndroid && !controller.chat.isGroup && handle != null && handle.address.isPhoneNumber)
                IconButton(
                  tooltip: "Call",
                  icon: Icon(Icons.call_outlined, color: _foregroundColor),
                  onPressed: () {
                    launchUrl(Uri(scheme: "tel", path: handle.address));
                  },
                ),
              if (Platform.isAndroid && !controller.chat.isGroup && handle != null && handle.address.isEmail)
                IconButton(
                  tooltip: "Send email",
                  icon: Icon(Icons.mail_outlined, color: _foregroundColor),
                  onPressed: () {
                    launchUrl(Uri(scheme: "mailto", path: handle.address));
                  },
                ),
              Padding(
                padding: EdgeInsets.only(top: hasCustomTitleBar ? 20 : 0),
                child: PopupMenuButton<int>(
                  color: context.theme.colorScheme.surfaceContainerHighest,
                  shape: SettingsSvc.settings.skin.value != Skins.Material
                      ? const RoundedRectangleBorder(
                          borderRadius: BorderRadius.all(
                            Radius.circular(20.0),
                          ),
                        )
                      : null,
                  onSelected: (int value) {
                    if (value == 0) {
                      Navigator.of(context).push(
                        ThemeSwitcher.buildPageRoute(
                          builder: (context) => ConversationDetails(
                            chat: controller.chat,
                          ),
                        ),
                      );
                    } else if (value == 1) {
                      ChatsSvc.setChatArchived(controller.chat, !controller.chat.isArchived!);
                      if (Get.isSnackbarOpen) {
                        Get.closeAllSnackbars();
                      }
                      Navigator.of(context).pop();
                    } else if (value == 2) {
                      showBBDialog(
                        barrierDismissible: false,
                        context: context,
                        title: "Are you sure?",
                        body: "This chat will be deleted from this device only",
                        actions: <BBDialogAction>[
                          BBDialogAction(
                            text: "No",
                            onPressed: () {
                              if (Get.isSnackbarOpen) {
                                Get.closeAllSnackbars();
                              }
                              Navigator.of(context, rootNavigator: true).pop();
                            },
                          ),
                          BBDialogAction(
                            text: "Yes",
                            isDestructive: true,
                            onPressed: () async {
                              final chat = controller.chat;
                              if (Get.isSnackbarOpen) {
                                Get.closeAllSnackbars();
                              }
                              Navigator.of(context, rootNavigator: true).pop();
                              // Popping runs controller.close() via ConversationView's PopScope, clearing the active
                              // chat before softDeleteChat, so it has no open view to tear down.
                              Navigator.of(context).pop();
                              ChatsSvc.removeChat(chat);
                              ChatsSvc.softDeleteChat(chat);
                            },
                          ),
                        ],
                      );
                    } else if (value == 3) {
                      showBookmarksThread(controller, context);
                    } else if (value == 4) {
                      NavigationSvc.push(context, SearchView(initialChat: controller.chat));
                    }
                  },
                  itemBuilder: (context) {
                    return <PopupMenuItem<int>>[
                      PopupMenuItem(
                        value: 0,
                        child: Text(
                          'Details',
                          style: context.textTheme.bodyLarge!.apply(color: context.theme.colorScheme.onSurfaceVariant),
                        ),
                      ),
                      PopupMenuItem(
                        value: 4,
                        child: Text(
                          'Search',
                          style: context.textTheme.bodyLarge!.apply(color: context.theme.colorScheme.onSurfaceVariant),
                        ),
                      ),
                      if (!LifecycleSvc.isBubble)
                        PopupMenuItem(
                          value: 1,
                          child: Text(
                            controller.chat.isArchived! ? 'Unarchive' : 'Archive',
                            style:
                                context.textTheme.bodyLarge!.apply(color: context.theme.colorScheme.onSurfaceVariant),
                          ),
                        ),
                      if (!LifecycleSvc.isBubble)
                        PopupMenuItem(
                          value: 2,
                          child: Text(
                            'Delete',
                            style:
                                context.textTheme.bodyLarge!.apply(color: context.theme.colorScheme.onSurfaceVariant),
                          ),
                        ),
                      PopupMenuItem(
                        value: 3,
                        child: Text(
                          'Bookmarks',
                          style: context.textTheme.bodyLarge!.apply(color: context.theme.colorScheme.onSurfaceVariant),
                        ),
                      ),
                    ];
                  },
                  icon: Icon(
                    Icons.more_vert,
                    color: _foregroundColor,
                  ),
                ),
              )
            ],
          )),
      const Positioned(
        bottom: 0,
        left: 0,
        right: 0,
        child: HeaderProgressIndicator(),
      ),
    ]);
  }

  @override
  Size get preferredSize => Size.fromHeight(hasCustomTitleBar ? 90 : kToolbarHeight);
}

class _ChatIconAndTitle extends CustomStateful<ConversationViewController> {
  const _ChatIconAndTitle({required super.parentController});

  @override
  State<StatefulWidget> createState() => _ChatIconAndTitleState();
}

class _ChatIconAndTitleState extends CustomState<_ChatIconAndTitle, void, ConversationViewController> {
  @override
  void initState() {
    super.initState();
    tag = controller.chat.guid;
    // keep controller in memory since the widget is part of a list
    // (it will be disposed when scrolled out of view)
    forceDelete = false;
  }

  @override
  Widget build(BuildContext context) {
    final chatState = ChatStateScope.of(context);

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(right: 12.5),
          child: IgnorePointer(
            ignoring: true,
            child: ContactAvatarGroupWidget(
              size: !controller.chat.isGroup ? 35 : 40,
            ),
          ),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Obx(() {
                // Get title from ChatState - it handles all title logic including redacted mode
                final _title = controller.inSelectMode.value
                    ? "${controller.selected.length} selected"
                    : chatState.title.value ?? controller.chat.getTitle();
                return Text.rich(
                  TextSpan(
                    children: MessageHelper.buildEmojiText(
                      _title,
                      context.theme.textTheme.titleLarge!
                          .apply(color: context.theme.colorScheme.onSurfaceVariant, fontSizeFactor: 0.85),
                    ),
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.fade,
                );
              }),
              Obx(() {
                final hideAddress =
                    SettingsSvc.settings.redactedMode.value && SettingsSvc.settings.hideContactInfo.value;
                final style = context.theme.textTheme.labelLarge!.apply(color: context.theme.colorScheme.outline);
                final title = controller.chat.getTitle();
                if (samsung && controller.chat.isGroup) {
                  return Text("${controller.chat.people.length} recipients",
                      style: style, maxLines: 1, overflow: TextOverflow.fade);
                }
                if (hideAddress) return const SizedBox.shrink();
                if (samsung && !controller.chat.isGroup && !title.isPhoneNumber && !title.isEmail) {
                  return Text(controller.chat.handles.firstOrNull?.address ?? "Unknown",
                      style: style, maxLines: 1, overflow: TextOverflow.fade);
                }
                if (material &&
                    !controller.chat.isGroup &&
                    controller.chat.people.length == 1 &&
                    controller.chat.people.first.address.isEmail) {
                  return LayoutBuilder(
                    // Reversed so a long address opens on its end: the domain is what exposes a spoofed sender.
                    builder: (context, constraints) => SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      reverse: true,
                      child: ConstrainedBox(
                        constraints: BoxConstraints(minWidth: constraints.maxWidth),
                        child: Text(controller.chat.people.first.address, style: style),
                      ),
                    ),
                  );
                }
                return const SizedBox.shrink();
              }),
            ],
          ),
        ),
      ],
    );
  }
}
