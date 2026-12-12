import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/services/network/api/message_api.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart' hide EventDispatcher;
import 'package:get/get.dart' show ever;
import 'package:get_it/get_it.dart';

const _schedulePath = '/api/v1/message/schedule';

void main() {
  late _FakeServer server;
  late ScheduledMessagesService service;

  setUp(() {
    GetIt.I.registerSingleton<BaseLogger>(_SilentLogger());
    GetIt.I.registerSingleton<SettingsService>(
      SettingsService()..settings = (Settings()..serverAddress.value = 'https://scheduled.example'),
    );
    GetIt.I.registerSingleton<EventDispatcher>(EventDispatcher());
    GetIt.I.registerSingleton<SocketService>(SocketService());
    server = _FakeServer();
    final http = HttpService()
      ..dio = (Dio()
        ..httpClientAdapter = server
        ..interceptors.add(ApiInterceptor()));
    http.message = MessageApi(http);
    GetIt.I.registerSingleton<HttpService>(http);
    service = ScheduledMessagesService();
  });

  tearDown(() async {
    service.dispose();
    EventDispatcherSvc.close();
    await GetIt.I.reset();
  });

  Future<void> seed(List<Map<String, dynamic>> items) async {
    final loading = service.refresh();
    (await server.take()).reply(_list(items));
    await loading;
  }

  test('a canceled message stays gone when a list fetched before the cancel lands afterwards', () async {
    const chat = 'iMessage;-;james@example.com';
    final callMom = _item(1, chatGuid: chat, message: 'Call mom', scheduledFor: DateTime.utc(2027, 1, 4, 9));
    final payRent = _item(2, chatGuid: chat, message: 'Pay rent', scheduledFor: DateTime.utc(2027, 1, 5, 9));
    final gym = _item(3, chatGuid: chat, message: 'Gym', scheduledFor: DateTime.utc(2027, 1, 6, 9));
    await seed([callMom, payRent]);
    expect(_ids(service.pendingFor(chat)), [1, 2]);

    final exposed = <List<int>>[];
    final refreshed = Completer<void>();
    final watcher = ever(service.scheduled, (_) {
      final pending = _ids(service.pendingFor(chat));
      exposed.add(pending);
      if (pending.contains(3) && !refreshed.isCompleted) refreshed.complete();
    });
    addTearDown(watcher.dispose);

    final staleRefresh = service.refresh();
    final staleList = await server.take();

    final canceled = service.delete(service.pendingFor(chat).first);
    final deleteCall = await server.take();
    expect(deleteCall.route, 'DELETE $_schedulePath/1');
    deleteCall.reply({'status': 200, 'message': 'Success'});
    expect(await canceled, isTrue);
    expect(_ids(service.pendingFor(chat)), [2]);

    staleList.reply(_list([callMom, payRent]));
    await staleRefresh;
    expect(_ids(service.pendingFor(chat)), [2]);

    (await server.take()).reply(_list([payRent, gym]));
    await refreshed.future;

    expect(_ids(service.pendingFor(chat)), [2, 3]);
    expect(_ids(service.scheduled), [2, 3]);
    expect(service.fetching.value, isFalse);
    expect(exposed, isNotEmpty);
    expect(exposed, everyElement(isNot(contains(1))));
    expect(server.routes, [
      'GET $_schedulePath',
      'GET $_schedulePath',
      'DELETE $_schedulePath/1',
      'GET $_schedulePath',
    ]);
  });

  test(
      'rescheduling a recurring message keeps its chat, text, send method and recurrence '
      'when the server echoes only part of it', () async {
    const chat = 'iMessage;+;chat-family';
    const text = 'Take out the trash';
    const recurrence = {'type': 'recurring', 'interval': 2, 'intervalType': 'weekly'};
    final moved = DateTime.utc(2027, 2, 3, 18, 30);
    await seed([
      _item(
        7,
        chatGuid: chat,
        message: text,
        method: 'private-api',
        schedule: recurrence,
        scheduledFor: DateTime.utc(2027, 1, 27, 18, 30),
      ),
    ]);

    final rescheduling = service.update(service.pendingFor(chat).single, date: moved);
    final put = await server.take();
    expect(put.route, 'PUT $_schedulePath/7');
    expect(put.body, {
      'type': 'send-message',
      'payload': {'chatGuid': chat, 'message': text, 'method': 'private-api'},
      'scheduledFor': moved.millisecondsSinceEpoch,
      'schedule': recurrence,
    });
    put.reply({
      'status': 200,
      'message': 'Success',
      'data': {'id': 7, 'status': 'pending'},
    });
    final updated = await rescheduling;

    void expectPreserved(ScheduledMessage? item) {
      expect(item, isNotNull);
      expect(item!.id, 7);
      expect(item.payload.chatGuid, chat);
      expect(item.payload.message, text);
      expect(item.payload.method, 'private-api');
      expect(item.schedule.toJson(), recurrence);
      expect(item.scheduledFor.toUtc(), moved);
      expect(item.status, 'pending');
    }

    expectPreserved(updated);
    expectPreserved(service.pendingFor(chat).single);
    expect(service.scheduled, hasLength(1));
    expect(server.routes, ['GET $_schedulePath', 'PUT $_schedulePath/7']);
  });
}

List<int> _ids(Iterable<ScheduledMessage> items) => items.map((item) => item.id).toList();

Map<String, dynamic> _list(List<Map<String, dynamic>> items) => {'status': 200, 'message': 'Success', 'data': items};

Map<String, dynamic> _item(
  int id, {
  required String chatGuid,
  required String message,
  required DateTime scheduledFor,
  String method = 'apple-script',
  Map<String, dynamic> schedule = const {'type': 'once'},
}) =>
    {
      'id': id,
      'type': 'send-message',
      'payload': {'chatGuid': chatGuid, 'message': message, 'method': method},
      'scheduledFor': scheduledFor.toIso8601String(),
      'schedule': schedule,
      'status': 'pending',
      'error': null,
      'sentAt': null,
      'created': DateTime.utc(2026, 12, 1).toIso8601String(),
    };

/// Stands in for the socket layer under Dio: holds every request until the test answers it, so nothing leaves the
/// process and response order is chosen by the test.
class _FakeServer implements HttpClientAdapter {
  final calls = <_Call>[];
  final _unclaimed = Queue<_Call>();
  final _waiting = Queue<Completer<_Call>>();

  List<String> get routes => calls.map((call) => call.route).toList();

  Future<_Call> take() {
    if (_unclaimed.isNotEmpty) return Future.value(_unclaimed.removeFirst());
    final next = Completer<_Call>();
    _waiting.add(next);
    return next.future.timeout(const Duration(seconds: 5));
  }

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final bytes = requestStream == null ? const <int>[] : await requestStream.expand((chunk) => chunk).toList();
    final call = _Call(options, bytes.isEmpty ? null : jsonDecode(utf8.decode(bytes)));
    calls.add(call);
    if (_waiting.isNotEmpty) {
      _waiting.removeFirst().complete(call);
    } else {
      _unclaimed.add(call);
    }
    return call._response.future;
  }

  @override
  void close({bool force = false}) {}
}

class _Call {
  _Call(this.options, this.body);

  final RequestOptions options;
  final Object? body;
  final _response = Completer<ResponseBody>();

  String get route => '${options.method} ${options.uri.path}';

  void reply(Map<String, dynamic> json) => _response.complete(ResponseBody.fromString(
        jsonEncode(json),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      ));
}

class _SilentLogger extends Fake implements BaseLogger {
  @override
  void info(dynamic log, {String? tag, Object? error, StackTrace? trace}) {}

  @override
  void warn(dynamic log, {String? tag, Object? error, StackTrace? trace}) {}

  @override
  void error(dynamic log, {String? tag, Object? error, StackTrace? trace}) {}

  @override
  void debug(dynamic log, {String? tag, Object? error, StackTrace? trace}) {}
}
