import 'dart:io';

import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/network/network_error_handler.dart';
import 'package:bluebubbles/services/backend/settings/settings_service.dart';
import 'package:bluebubbles/services/network/http_service.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:logger/logger.dart' show MemoryOutput;

void main() {
  final output = MemoryOutput(bufferSize: 50);

  setUpAll(() {
    GetIt.I.registerSingleton<BaseLogger>(
      BaseLogger()
        ..currentOutput = output
        ..showColors = false,
    );
  });

  setUp(output.buffer.clear);

  final stack = StackTrace.fromString('#0 request');

  DioException failure(ResponseType responseType) => DioException(
        requestOptions: RequestOptions(path: 'https://x.example/api/v1/ping', responseType: responseType),
        type: DioExceptionType.unknown,
        message: 'failed for https://x.example/api/v1/ping?guid=secret',
        error: HttpException(
          'Connection closed before full header was received',
          uri: Uri.parse('https://x.example/api/v1/ping?guid=secret'),
        ),
        stackTrace: stack,
      );

  Future<DioException> passedOn(DioException err) {
    final handler = _CapturingHandler();
    ApiInterceptor().onError(err, handler);
    return handler.passedOn();
  }

  for (final responseType in [ResponseType.json, ResponseType.bytes]) {
    test('hands callers an error without the password (${responseType.name} request)', () async {
      final result = await passedOn(failure(responseType));

      expect(result.toString(), isNot(contains('secret')));
      expect(result.message, 'failed for https://x.example/api/v1/ping?guid=***');
      final cause = result.error as HttpException;
      expect(cause.uri.toString(), 'https://x.example/api/v1/ping?guid=***');
      expect(cause.message, 'Connection closed before full header was received');
      expect(result.type, DioExceptionType.unknown);
      expect(result.stackTrace, same(stack));
    });
  }

  test('logs the failed request without the password', () async {
    await passedOn(failure(ResponseType.json));

    final printed = output.buffer.expand((event) => event.lines).join('\n');
    expect(printed, contains('Failed Request'));
    expect(printed, isNot(contains('secret')));
  });

  test('redacts nested JSON error bodies before returning them to send callers', () async {
    final options = RequestOptions(path: 'https://x.example/send', responseType: ResponseType.json);
    final handler = _CapturingHandler();
    ApiInterceptor().onError(
      DioException(
        requestOptions: options,
        response: Response(requestOptions: options, statusCode: 500, data: {
          'error': {
            'type': 'Error',
            'message': 'failed https://x.example/send?guid=secret',
            'details': ['https://x.example/?guid=secret'],
          },
        }),
      ),
      handler,
    );
    final response = await handler.resolved();
    expect(response.data.toString(), isNot(contains('secret')));
    expect(handleSendError(response, Message()).errorMessage, contains('guid=***'));
  });

  test('redacts plain error bodies in the JSON envelope', () async {
    final options = RequestOptions(path: 'https://x.example/send', responseType: ResponseType.json);
    final handler = _CapturingHandler();
    ApiInterceptor().onError(
      DioException(
        requestOptions: options,
        response: Response(requestOptions: options, statusCode: 500, data: 'https://x.example/?guid=secret'),
      ),
      handler,
    );
    final response = await handler.resolved();
    expect(response.data['error']['message'], 'https://x.example/?guid=***');
    expect(handleSendError(response, Message()).errorMessage, contains('guid=***'));
  });

  group('server auth on requests', () {
    const remote = 'https://remote.example';
    const lan = 'http://192.168.0.105:1234';

    setUp(() {
      GetIt.I.registerSingleton<SettingsService>(
        SettingsService()
          ..settings = (Settings()
            ..serverAddress.value = remote
            ..guidAuthKey.value = 'pw'),
      );
      GetIt.I.registerSingleton<HttpService>(HttpService());
    });

    tearDown(() {
      GetIt.I.unregister<HttpService>();
      GetIt.I.unregister<SettingsService>();
    });

    Map<String, dynamic> interceptedQuery(String url, {Map<String, dynamic>? query}) {
      final options = RequestOptions(path: url, queryParameters: query);
      ApiInterceptor().onRequest(options, RequestInterceptorHandler());
      return options.queryParameters;
    }

    test('keeps the password on a remote request when the LAN address lands after it was built', () {
      final url = '${HttpSvc.apiRoot}/message/query';
      HttpSvc.originOverride = lan;

      expect(interceptedQuery(url)['guid'], 'pw');
    });

    test('drops the password for a LAN address once the override is cleared', () {
      HttpSvc.originOverride = lan;
      final url = '${HttpSvc.apiRoot}/message/query';
      HttpSvc.originOverride = null;

      expect(interceptedQuery(url), isNot(contains('guid')));
    });

    test('sends the password only to the new address after a server switch', () {
      HttpSvc.originOverride = lan;
      HttpSvc.originOverride = null;
      SettingsSvc.settings.serverAddress.value = 'https://new.example';

      expect(interceptedQuery('$remote/api/v1/ping'), isNot(contains('guid')));
      expect(interceptedQuery('$lan/api/v1/ping'), isNot(contains('guid')));
      expect(interceptedQuery('https://new.example/api/v1/ping')['guid'], 'pw');
    });

    test('never sends the password to an empty origin or a relative URL', () {
      SettingsSvc.settings.serverAddress.value = '';

      expect(HttpSvc.isServerOrigin(''), isFalse);
      expect(interceptedQuery('/api/v1/ping'), isNot(contains('guid')));
    });

    test('strips the password from third-party requests', () {
      HttpSvc.originOverride = lan;

      expect(interceptedQuery('https://evil.example/file', query: {'guid': 'pw'}), isNot(contains('guid')));
    });
  });
}

class _CapturingHandler extends ErrorInterceptorHandler {
  Future<Response> resolved() async => (await future).data as Response;

  // dio completes the handler's future with an error that carries the next interceptor state.
  Future<DioException> passedOn() async {
    try {
      await future;
    } catch (state) {
      return (state as dynamic).data as DioException;
    }
    throw StateError('The interceptor resolved the error instead of passing it on');
  }
}
