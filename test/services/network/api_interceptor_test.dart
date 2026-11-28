import 'dart:io';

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
}

class _CapturingHandler extends ErrorInterceptorHandler {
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
