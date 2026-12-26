import 'package:bluebubbles/app/layouts/conversation_list/pages/conversation_list.dart';
import 'package:bluebubbles/app/layouts/conversation_list/widgets/tile/conversation_tile.dart';
import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/ui/chat/chats_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:get_it/get_it.dart';

class _State extends Fake implements ChatState {
  @override
  final chat = Chat(guid: 'same-chat');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  ConversationListController list() => ConversationListController(showArchivedChats: true, showUnknownSenders: true);

  test('closing a panel releases all three scroll controllers and leaves another list usable', () {
    final panel = list();
    final active = list();
    addTearDown(() => active.onDelete());
    panel.onDelete();
    for (final scroll in [panel.iosScrollController, panel.materialScrollController, panel.samsungScrollController]) {
      expect(() => scroll.addListener(() {}), throwsFlutterError);
    }
    expect(ChangeNotifier.debugAssertNotDisposed(active.materialScrollController), isTrue);
  });

  test('a reopened list does not inherit the closed list through its cached tile', () {
    final state = _State();
    final chats = ChatsService()..chatStates[state.chat.guid] = state;
    GetIt.I.registerSingleton<ChatsService>(chats);
    addTearDown(() => GetIt.I.reset());
    addTearDown(() => Get.reset());
    final old = list();
    final active = list();
    addTearDown(() => active.onDelete());
    ConversationTile(chat: state.chat, controller: old);
    old.onDelete();
    final tile = ConversationTile(chat: state.chat, controller: active);
    expect(tile.parentController.listController, same(active));
  });

  test('select-mode tiles never enter the global registry or replace the normal tile for the same chat', () async {
    final state = _State();
    final chats = ChatsService()..chatStates[state.chat.guid] = state;
    GetIt.I.registerSingleton<ChatsService>(chats);
    addTearDown(() => GetIt.I.reset());
    addTearDown(() => Get.reset());
    final active = list();
    final panel = list();
    addTearDown(() => active.onDelete());
    addTearDown(() => panel.onDelete());
    final normal = ConversationTile(chat: state.chat, controller: active).parentController;
    final selections = [
      for (var i = 0; i < 3; i++)
        ConversationTile(chat: state.chat, controller: panel, inSelectMode: true).parentController,
    ];
    expect(Get.find<ConversationTileController>(tag: state.chat.guid), same(normal));
    expect(normal.listController, same(active));
    await Get.deleteAll(force: true);
    expect(normal.isClosed, isTrue);
    expect(selections.map((tile) => tile.isClosed), everyElement(isFalse));
  });
}
