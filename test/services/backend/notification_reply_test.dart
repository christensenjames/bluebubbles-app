import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_handlers.dart';
import 'package:bluebubbles/services/backend/settings/actions/shared_preferences_messaging_actions.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

import '../../helpers/test_database.dart';

class _Notifications extends NotificationsService {
  final failures = <String>[];

  @override
  Future<void> createFailedToSend(Chat chat, {bool scheduled = false}) async {
    failures.add(chat.guid);
  }
}

void main() {
  const chatGuid = 'iMessage;-;friend@example.com';
  final handlers = MethodChannelHandlers(MethodChannelService());
  final notifications = _Notifications();
  final sent = <String>[];
  var offline = false;

  setUpAll(() async {
    await openTestDatabase();
    Database.initComplete.complete();
    isIsolateOverride = true;
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    GetIt.I.registerSingleton<ChatsService>(ChatsService());
    GetIt.I.registerSingleton<LifecycleService>(LifecycleService());
    GetIt.I.registerSingleton<NotificationsService>(notifications);
    GetIt.I.registerSingleton<OutgoingMessageHandler>(OutgoingMessageHandler());
    final http = HttpService()
      ..originOverride = 'http://localhost'
      ..dio = Dio();
    http.message = MessageApi(http);
    http.dio.interceptors.add(InterceptorsWrapper(onRequest: (request, handler) {
      final text = request.data['message'] as String;
      sent.add(text);
      if (offline) {
        handler.reject(DioException(requestOptions: request, type: DioExceptionType.connectionError));
        return;
      }
      handler.resolve(Response(requestOptions: request, statusCode: 200, data: {
        'data': {'guid': 'sent-${sent.length}', 'text': text, 'isFromMe': true},
      }));
    }));
    GetIt.I.registerSingleton<HttpService>(http);
  });

  setUp(() async {
    Database.reset();
    Database.chats.put(Chat(guid: chatGuid));
    offline = false;
    sent.clear();
    notifications.failures.clear();
    SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.empty();
    final prefs = SharedPreferencesService();
    prefs.i = await SharedPreferencesWithCache.create(cacheOptions: const SharedPreferencesWithCacheOptions());
    prefs.messaging = SharedPreferencesMessagingActions(prefs);
    GetIt.I.registerSingleton<SharedPreferencesService>(prefs);
  });
  tearDown(() => GetIt.I.unregister<SharedPreferencesService>());

  Future<bool> reply(String? id, {String text = 'ok'}) => handlers.handle(const MethodCall('ReplyChat'), {
        'chatGuid': chatGuid,
        'messageGuid': 'incoming',
        'text': text,
        'replyId': ?id,
      });

  test('two identical notification replies send twice but redelivery of the same submission does not', () async {
    expect(await reply('first'), isTrue);
    expect(await reply('second'), isTrue);
    expect(await reply('first'), isTrue);
    expect(await reply('second'), isTrue);
    expect(sent, ['ok', 'ok']);
    expect(Database.messages.getAll().map((m) => m.guid), unorderedEquals(['sent-1', 'sent-2']));
  });

  test('pre-upgrade work recognizes the old reply record without suppressing a new submission', () async {
    await PrefsSvc.i.setString('recent-reply', 'incoming/ok');
    expect(await reply(null), isTrue);
    expect(await reply('new'), isTrue);
    expect(await reply(null), isTrue);
    expect(sent, ['ok']);
  });

  test('offline retries keep a single failed reply and recovery replaces that same bubble', () async {
    offline = true;
    for (var attempt = 0; attempt < 6; attempt++) {
      expect(await reply('offline'), isFalse);
    }
    final failed = Database.messages.getAll().single;
    expect(failed.error, isNot(0));
    expect(notifications.failures, List.filled(6, chatGuid));
    offline = false;
    expect(await reply('offline'), isTrue);
    final delivered = Database.messages.getAll().single;
    expect(delivered.id, failed.id);
    expect(delivered.error, 0);
    expect(delivered.guid, 'sent-7');
  });

  test('retrying a split reply reuses both failed rows', () async {
    offline = true;
    const text = 'see https://example.com';
    expect(await reply('split', text: text), isFalse);
    expect(await reply('split', text: text), isFalse);
    expect(sent, ['see', 'https://example.com', 'see', 'https://example.com']);
    expect(Database.messages.getAll().map((m) => m.text), unorderedEquals(['see', 'https://example.com']));
  });
}
