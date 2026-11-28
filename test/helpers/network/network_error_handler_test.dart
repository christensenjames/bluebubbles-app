import 'dart:io';

import 'package:bluebubbles/helpers/network/network_error_handler.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('redactPassword', () {
    test('redacts a plain guid query value', () {
      expect(
        redactPassword('Connection not upgraded: https://host.example/socket.io/?guid=secret'),
        'Connection not upgraded: https://host.example/socket.io/?guid=***',
      );
    });

    test('keeps the parameters around a mid-query guid', () {
      expect(
        redactPassword('https://host.example/socket.io/?EIO=4&guid=secret&transport=websocket'),
        'https://host.example/socket.io/?EIO=4&guid=***&transport=websocket',
      );
    });

    test('redacts a URL-encoded value', () {
      expect(
        redactPassword('https://host.example/?guid=p%40ss%2Fw%3Drd%26x&transport=websocket'),
        'https://host.example/?guid=***&transport=websocket',
      );
    });

    test('redacts a guid inside a percent-encoded nested URL', () {
      expect(
        redactPassword('https://proxy.example/login?rd=https%3A%2F%2Fhost.example%2Fapi%3Fguid%3Dsecret&x=1'),
        'https://proxy.example/login?rd=https%3A%2F%2Fhost.example%2Fapi%3Fguid=***&x=1',
      );
      expect(redactPassword('%3Fguid%3Dsecret'), '%3Fguid=***');
      expect(redactPassword('%3FGUID%3Dsecret'), '%3Fguid=***');
    });

    test('stops at a fragment, whitespace, or double quote', () {
      expect(redactPassword('/?guid=secret#frag'), '/?guid=***#frag');
      expect(redactPassword('/?guid=secret was rejected'), '/?guid=*** was rejected');
      expect(redactPassword('"/?guid=secret"'), '"/?guid=***"');
    });

    test('masks a guid after ? or & but not message GUIDs in log text', () {
      expect(redactPassword('?guid=secret'), '?guid=***');
      expect(redactPassword('&guid=secret'), '&guid=***');
      expect(redactPassword('%26guid%3Dsecret'), '%26guid=***');
      expect(redactPassword('[new-message] START guid=abc tempGuid=def'), '[new-message] START guid=abc tempGuid=def');
      expect(redactPassword('Guid=abc'), 'Guid=abc');
    });

    test('masks a guid after an escaped ampersand or a double-encoded separator', () {
      expect(redactPassword('?a=1&amp;guid=secret&amp;b=2'), '?a=1&amp;guid=***&amp;b=2');
      expect(redactPassword('?a=1&#38;guid=secret'), '?a=1&#38;guid=***');
      expect(redactPassword(r'"url":"/x?a=1\u0026guid=secret"'), r'"url":"/x?a=1\u0026guid=***"');
      expect(redactPassword('rd=%2Fx%2526guid%253Dsecret'), 'rd=%2Fx%2526guid=***');
      expect(redactPassword('rd=%2Fx%253Fguid%253Dsecret'), 'rd=%2Fx%253Fguid=***');
    });

    test('leaves the ANSI reset code after a masked value', () {
      expect(
        redactPassword('\x1B[38;5;196mfailed /?guid=secret\x1B[0m'),
        '\x1B[38;5;196mfailed /?guid=***\x1B[0m',
      );
    });

    test('redacts a password containing a single quote, which Uri.encodeComponent leaves unencoded', () {
      expect(redactPassword("'/?guid=it's&x=1"), "'/?guid=***&x=1");
      expect(redactPassword("/?guid=it's#frag"), '/?guid=***#frag');
    });

    test('redacts every guid parameter', () {
      expect(redactPassword('/?guid=one&x=1 retry /?guid=two'), '/?guid=***&x=1 retry /?guid=***');
    });

    test('leaves text without a guid unchanged', () {
      const text = 'Connection refused - https://host.example/socket.io/?EIO=4&transport=websocket';
      expect(redactPassword(text), text);
    });

    test('redacts the uri of an HttpException message', () {
      expect(
        redactPassword(
          'HttpException: Connection closed before full header was received, '
          'uri = https://x.example/api/v1/ping?guid=secret',
        ),
        'HttpException: Connection closed before full header was received, '
        'uri = https://x.example/api/v1/ping?guid=***',
      );
    });

    test('redacts a DioException wrapping an HttpException', () {
      final error = DioException(
        requestOptions: RequestOptions(path: 'https://x.example/api/v1/ping'),
        type: DioExceptionType.unknown,
        error: HttpException(
          'Connection closed before full header was received',
          uri: Uri.parse('https://x.example/api/v1/ping?guid=secret'),
        ),
      );

      expect(error.toString(), contains('guid=secret'));
      final redacted = redactPassword(error.toString());
      expect(redacted, isNot(contains('secret')));
      expect(redacted, contains('uri = https://x.example/api/v1/ping?guid=***'));
    });
  });
}
