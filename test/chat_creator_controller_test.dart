import 'dart:async';

import 'package:bluebubbles/app/layouts/chat_creator/chat_creator.dart' show SelectedContact;
import 'package:bluebubbles/app/layouts/chat_creator/chat_creator_controller.dart';
import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/types/classes/chat_service_type.dart';
import 'package:bluebubbles/services/network/api/handle_api.dart';
import 'package:bluebubbles/services/network/http_service.dart';
import 'package:bluebubbles/services/ui/chat/chats_service.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import 'helpers/test_database.dart';

class _Handles extends Fake implements HandleApi {
  final available = Completer<bool>();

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
    GetIt.I.registerSingleton<ChatsService>(chats);
    GetIt.I.registerSingleton<HttpService>(HttpService()..handle = handles);
    controller = ChatCreatorController();
  });
  tearDown(() async {
    controller.addressNode.dispose();
    controller.messageNode.dispose();
    controller.addressController.dispose();
    await GetIt.I.unregister<HttpService>();
    await GetIt.I.unregister<ChatsService>();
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
}
