import 'dart:async';

import 'package:bluebubbles/app/components/custom_text_editing_controllers.dart';
import 'package:bluebubbles/app/layouts/chat_creator/chat_creator.dart' show SelectedContact;
import 'package:bluebubbles/app/layouts/chat_creator/chat_creator_controller.dart';
import 'package:bluebubbles/app/state/chat_state.dart';
import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/types/classes/chat_service_type.dart';
import 'package:bluebubbles/services/backend/settings/settings_service.dart';
import 'package:bluebubbles/services/isolates/global_isolate.dart';
import 'package:bluebubbles/services/network/api/chat_api.dart';
import 'package:bluebubbles/services/network/api/handle_api.dart';
import 'package:bluebubbles/services/network/http_service.dart';
import 'package:bluebubbles/services/ui/chat/chats_service.dart';
import 'package:bluebubbles/services/ui/chat/conversation_view_controller.dart';
import 'package:bluebubbles/services/ui/navigator/navigator_service.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' hide Response;
import 'package:get_it/get_it.dart';

import 'helpers/test_database.dart';

class _Handles extends Fake implements HandleApi {
  late final available = Completer<bool>();

  @override
  Future<Response> handleiMessageState(String address, {CancelToken? cancelToken}) async => Response(
        requestOptions: RequestOptions(path: address),
        data: {'data': {'available': await available.future}},
      );
}

class _Chats extends ChatsService {
  @override
  Future<void> setAllInactive() async => activeChat = null;
}

class _SendingChats extends _Chats {
  final lookup = Completer<Chat?>();
  String? lookupGuid;

  @override
  Future<Chat?> fetchChat(String chatGuid, {withParticipants = true, withLastMessage = false}) {
    lookupGuid = chatGuid;
    return lookup.future;
  }

  @override
  bool updateChat(Chat updated, {bool override = false, bool immediate = true}) => true;

  @override
  Future<void> setActiveChat(Chat chat, {bool clearNotifications = true}) async {
    activeChat = _ChatState(chat);
  }

  @override
  Future<void> setChatTextFieldText(Chat chat, String? value, {List<Run> runs = const []}) async {}

  @override
  Future<void> setChatTextFieldAttachments(Chat chat, List<String> value) async {}
}

class _ChatState extends Fake implements ChatState {
  _ChatState(this.chat);

  @override
  final Chat chat;

  @override
  ConversationViewController? controller;

  @override
  void dispose() {}
}

class _ChatApi extends Fake implements ChatApi {
  final List<({List<String> addresses, String? text, String service})> creations = [];

  @override
  Future<Response> create(List<String> addresses, String? message, String service, {CancelToken? cancelToken}) async {
    creations.add((addresses: addresses, text: message, service: service));
    return Response(
      requestOptions: RequestOptions(path: '/chat/new'),
      data: {'data': Chat(guid: '$service;-;${addresses.first}').toMap()},
    );
  }

  @override
  Future<Response> getMessages(String guid,
          {String withQuery = '', String sort = 'DESC', int? before, int? after, int offset = 0,
          int limit = 100, CancelToken? cancelToken}) async =>
      Response(requestOptions: RequestOptions(path: ''), data: {'data': []});
}

class _SyncIsolate extends Fake implements GlobalIsolate {
  @override
  Future<T> send<T>(IsolateRequestType type, {dynamic input, Duration? customTimeout}) async {
    final data = (input['chatsData'] as List).single as Map<String, dynamic>;
    final id = Database.chats.put(Chat.fromMap(data));
    return {'chatIds': [id], 'affectedHandleIds': <int>[]} as T;
  }
}

class _Navigator extends NavigatorService {
  @override
  Future<void> pushAndRemoveUntil(BuildContext context, Widget widget, bool Function(Route) predicate,
      {bool closeActiveChat = true, bool animate = true}) async {}
}

class _ConversationController extends ConversationViewController {
  _ConversationController(super.chat);

  @override
  // ignore: must_call_super
  void onInit() {}

  @override
  void onClose() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(openTestDatabase);
  const phone = '+15555550123';
  late ChatCreatorController controller;
  late _Handles handles;
  late _Chats chats;

  setUp(() {
    Database.reset();
    handles = _Handles();
    chats = _Chats();
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = (Settings()..spellcheck.value = false));
    GetIt.I.registerSingleton<ChatsService>(chats);
    GetIt.I.registerSingleton<HttpService>(HttpService()..handle = handles);
    controller = ChatCreatorController();
  });
  tearDown(() async {
    controller.addressNode.dispose();
    controller.messageNode.dispose();
    controller.addressController.dispose();
    await GetIt.I.unregister<SettingsService>();
    await GetIt.I.unregister<HttpService>();
    await GetIt.I.unregister<ChatsService>();
  });

  test('sharing a file lists RCS groups under SMS without routing an explicit SMS to RCS', () async {
    const other = '+15555550456';
    final group = Chat(guid: 'RCS;+;chat123')
      ..handles.addAll([Handle(address: phone, service: 'RCS'), Handle(address: other, service: 'RCS')]);
    final sms = Chat(guid: 'SMS;-;$phone');
    final imessage = Chat(guid: 'iMessage;-;$phone');
    chats.allChats.addAll([group, sms, imessage]);
    chats.loadedAllChats.complete();
    final share = ChatCreatorController(initialAttachments: [
      PlatformFile(name: 'photo.jpg', size: 42, path: '/shared/photo.jpg'),
    ])..onInit();
    addTearDown(share.onClose);

    expect(share.filteredChats, [imessage]);
    await share.onServiceChanged(ChatServiceType.sms);
    expect(share.filteredChats, [group, sms]);
    share.selectedContacts.addAll([
      SelectedContact(displayName: phone, address: phone),
      SelectedContact(displayName: other, address: other),
    ]);
    expect(await share.findExistingChat(update: false), isNull);
    expect(await share.findExistingChat(checkDeleted: true, update: false), isNull);
  });

  testWidgets('selecting an RCS group under SMS sends a photo to that group, not its SMS counterpart', (tester) async {
    await GetIt.I.unregister<ChatsService>();
    final sendingChats = _SendingChats();
    GetIt.I.registerSingleton<ChatsService>(sendingChats);
    Get.put<NavigatorService>(_Navigator());
    addTearDown(() => Get.reset());
    const other = '+15555550456';
    final sms = Chat(guid: 'SMS;+;chat123')
      ..handles.addAll([Handle(address: phone, service: 'SMS'), Handle(address: other, service: 'SMS')]);
    final rcs = Chat(guid: 'RCS;+;chat456')
      ..handles.addAll([Handle(address: phone, service: 'RCS'), Handle(address: other, service: 'RCS')]);
    sendingChats.allChats.addAll([sms, rcs]);
    sendingChats.loadedAllChats.complete();
    final conversation = _ConversationController(rcs);
    Get.put<ConversationViewController>(conversation, tag: rcs.guid);
    final file = PlatformFile(name: 'photo.jpg', size: 42, path: '/shared/photo.jpg');
    final share = ChatCreatorController(initialAttachments: [file])..onInit();
    addTearDown(share.onClose);
    await tester.pumpWidget(GetMaterialApp(home: const SizedBox()));

    await share.onServiceChanged(ChatServiceType.sms);
    share.addressController.text = phone;
    await share.addSelectedFromChat(share.filteredChats.singleWhere((chat) => chat.guid == rcs.guid));
    handles.available.complete(true);
    await tester.pump(const Duration(milliseconds: 300));
    expect(share.activeController.value?.chat.guid, rcs.guid);
    await share.sendMessage(Get.context!);

    expect(conversation.pendingSend?.text, '');
    expect(conversation.pendingSend?.attachments, [file]);

    await share.removeSelected(share.selectedContacts.last);
    expect(await share.findExistingChat(checkDeleted: true, update: false), isNull,
        reason: 'Removing a person must drop the picked group');
  });

  test('automatic SMS selection can reuse an existing RCS conversation', () async {
    final rcs = Chat(guid: 'RCS;-;$phone')..handles.add(Handle(address: phone, service: 'RCS'));
    chats.allChats.add(rcs);
    final recipient = SelectedContact(displayName: phone, address: phone)..serviceType.value = ChatServiceType.sms;
    controller.selectedContacts.add(recipient);
    expect(await controller.findExistingChat(checkDeleted: true, update: false), same(rcs));
  });

  test('explicit SMS survives pending and positive availability and excludes iMessage matches at send', () async {
    final imessage = Chat(guid: 'iMessage;-;$phone', chatIdentifier: '15555550123')..handles.add(Handle(address: phone));
    final sms = Chat(guid: 'SMS;-;$phone')..handles.add(Handle(address: phone, service: 'SMS'));
    Database.chats.put(imessage);
    chats.allChats.addAll([imessage, sms]);
    await controller.onServiceChanged(ChatServiceType.sms);
    final recipient = SelectedContact(displayName: phone, address: phone);
    await controller.addSelected(recipient);
    expect(controller.selectedService.value.method, 'SMS');
    expect(await controller.findExistingChat(checkDeleted: true, update: false), same(sms));
    final checked = recipient.serviceType.stream.first;
    handles.available.complete(true);
    expect(await checked, ChatServiceType.iMessage);
    expect(controller.selectedService.value.method, 'SMS');
    expect(await controller.findExistingChat(checkDeleted: true, update: false), same(sms));
    await controller.onServiceChanged(ChatServiceType.iMessage);
    controller.selectedContacts.add(recipient);
    expect((await controller.findExistingChat(update: false))?.guid, imessage.guid);
  });

  test('explicit SMS reuses a chat whose any; GUID names no service', () async {
    final chat = Chat(guid: 'any;-;$phone')..handles.add(Handle(address: phone));
    chats.allChats.add(chat);
    await controller.onServiceChanged(ChatServiceType.sms);
    controller.selectedContacts.add(SelectedContact(displayName: phone, address: phone));
    expect(await controller.findExistingChat(checkDeleted: true, update: false), same(chat));
  });

  test('automatic send reuses an SMS participant match while availability is pending', () async {
    final sms = Chat(guid: 'SMS;-;$phone')..handles.add(Handle(address: phone, service: 'SMS'));
    chats.allChats.add(sms);
    controller.addressController.text = phone;
    expect(await controller.addressOnSubmitted(), isTrue);
    expect(await controller.findExistingChat(checkDeleted: true, update: false), same(sms));
    handles.available.complete(true);
  });

  test('automatic send retains an SMS identifier match after availability fails', () async {
    await controller.addSelected(SelectedContact(displayName: phone, address: phone));
    handles.available.completeError(StateError('offline'));
    await Future<void>.delayed(Duration.zero);
    final sms = Chat(guid: 'SMS;-;$phone', chatIdentifier: '15555550123');
    Database.chats.put(sms);
    expect((await controller.findExistingChat(checkDeleted: true, update: false))?.guid, sms.guid);
  });

  test('automatic selection still switches to SMS for an unavailable recipient', () async {
    final recipient = SelectedContact(displayName: phone, address: phone);
    await controller.addSelected(recipient);
    final checked = recipient.serviceType.stream.first;
    handles.available.complete(false);
    expect(await checked, ChatServiceType.sms);
    expect(controller.selectedService.value.method, 'SMS');
  });
  testWidgets('availability change during server lookup keeps the original service decision', (tester) async {
    await GetIt.I.unregister<ChatsService>();
    final sendingChats = _SendingChats();
    GetIt.I.registerSingleton<ChatsService>(sendingChats);
    GetIt.I.registerSingleton<GlobalIsolate>(_SyncIsolate());
    addTearDown(() async {
      await GetIt.I.unregister<GlobalIsolate>();
      Get.reset();
    });
    final api = _ChatApi();
    GetIt.I<HttpService>().chat = api;
    Get.put<NavigatorService>(_Navigator());
    final conversation = _ConversationController(Chat(guid: 'iMessage;-;$phone'));
    Get.put<ConversationViewController>(conversation, tag: conversation.chat.guid);
    controller.textController = MentionTextEditingController(text: 'hello', focusNode: controller.messageNode);
    final recipient = SelectedContact(displayName: phone, address: phone);
    await controller.addSelected(recipient);
    late BuildContext context;
    await tester.pumpWidget(GetMaterialApp(home: Builder(builder: (ctx) {
      context = ctx;
      return const SizedBox();
    })));

    var sendCompleted = false;
    Object? sendError;
    controller.sendMessage(context).then((_) {
      sendCompleted = true;
    }, onError: (Object error) {
      sendError = error;
    });
    await tester.pump();
    expect(sendingChats.lookupGuid, 'iMessage;-;$phone');
    handles.available.complete(false);
    await tester.pump();
    expect(recipient.serviceType.value, ChatServiceType.sms);
    expect(controller.selectedService.value, ChatServiceType.sms);
    sendingChats.lookup.complete(Chat(guid: 'iMessage;-;$phone'));
    await tester.pump();
    expect(sendError, isNull);
    expect(sendCompleted, isTrue, reason: 'Sending should complete after the server lookup resolves');

    expect(api.creations, isEmpty);
    expect(conversation.pendingSend?.text, 'hello');
    controller.textController.dispose();
  });

  testWidgets('new SMS chat sends shared attachments without repeating creation text', (tester) async {
    await GetIt.I.unregister<ChatsService>();
    final sendingChats = _SendingChats();
    GetIt.I.registerSingleton<ChatsService>(sendingChats);
    GetIt.I.registerSingleton<GlobalIsolate>(_SyncIsolate());
    addTearDown(() async {
      await GetIt.I.unregister<GlobalIsolate>();
      Get.reset();
    });
    final api = _ChatApi();
    GetIt.I<HttpService>().chat = api;
    Get.put<NavigatorService>(_Navigator());
    final file = PlatformFile(name: 'photo.jpg', size: 42, path: '/shared/photo.jpg');
    controller.addressNode.dispose();
    controller.messageNode.dispose();
    controller.addressController.dispose();
    controller = ChatCreatorController(initialAttachments: [file]);
    controller.textController = MentionTextEditingController(text: 'shared text', focusNode: controller.messageNode);
    controller.selectedService.value = ChatServiceType.sms;
    final recipient = SelectedContact(displayName: phone, address: phone)..serviceType.value = ChatServiceType.sms;
    controller.selectedContacts.add(recipient);
    final conversation = _ConversationController(Chat(guid: 'SMS;-;$phone'));
    Get.put<ConversationViewController>(conversation, tag: conversation.chat.guid);
    late BuildContext context;
    await tester.pumpWidget(GetMaterialApp(home: Builder(builder: (ctx) {
      context = ctx;
      return const SizedBox();
    })));

    var sendCompleted = false;
    Object? sendError;
    controller.sendMessage(context).then((_) {
      sendCompleted = true;
    }, onError: (Object error) {
      sendError = error;
    });
    await tester.pump();
    sendingChats.lookup.complete(null);
    await tester.pump();
    expect(sendError, isNull);
    expect(sendCompleted, isTrue, reason: 'Sending should complete after the server lookup resolves');

    expect(api.creations.single.text, 'shared text');
    expect(api.creations.single.service, 'SMS');
    expect(conversation.pendingSend?.text, '');
    expect(conversation.pendingSend?.runs, isEmpty);
    expect(conversation.pendingSend?.attachments, [file]);
    controller.textController.dispose();
  });
}
