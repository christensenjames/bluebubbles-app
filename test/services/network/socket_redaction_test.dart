import 'package:bluebubbles/services/network/socket_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('SocketService.redactPassword', () {
    test('redacts a plain guid query value', () {
      expect(
        SocketService.redactPassword('Connection not upgraded: https://host.example/socket.io/?guid=secret'),
        'Connection not upgraded: https://host.example/socket.io/?guid=***',
      );
    });

    test('keeps the parameters around a mid-query guid', () {
      expect(
        SocketService.redactPassword('https://host.example/socket.io/?EIO=4&guid=secret&transport=websocket'),
        'https://host.example/socket.io/?EIO=4&guid=***&transport=websocket',
      );
    });

    test('redacts a URL-encoded value', () {
      expect(
        SocketService.redactPassword('https://host.example/?guid=p%40ss%2Fw%3Drd%26x&transport=websocket'),
        'https://host.example/?guid=***&transport=websocket',
      );
    });

    test('stops at a fragment, whitespace, or double quote', () {
      expect(SocketService.redactPassword('/?guid=secret#frag'), '/?guid=***#frag');
      expect(SocketService.redactPassword('/?guid=secret was rejected'), '/?guid=*** was rejected');
      expect(SocketService.redactPassword('"/?guid=secret"'), '"/?guid=***"');
    });

    test('redacts a password containing a single quote, which Uri.encodeComponent leaves unencoded', () {
      expect(SocketService.redactPassword("'/?guid=it's&x=1"), "'/?guid=***&x=1");
      expect(SocketService.redactPassword("/?guid=it's#frag"), '/?guid=***#frag');
    });

    test('redacts every guid parameter', () {
      expect(SocketService.redactPassword('/?guid=one&x=1 retry /?guid=two'), '/?guid=***&x=1 retry /?guid=***');
    });

    test('leaves text without a guid unchanged', () {
      const text = 'Connection refused - https://host.example/socket.io/?EIO=4&transport=websocket';
      expect(SocketService.redactPassword(text), text);
    });
  });
}
