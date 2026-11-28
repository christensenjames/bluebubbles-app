import 'dart:io';

import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logger/logger.dart' show Level, MemoryOutput;

void main() {
  late MemoryOutput output;
  late BaseLogger logger;

  String printed() => output.buffer.expand((event) => event.lines).join('\n');

  setUp(() {
    output = MemoryOutput();
    logger = BaseLogger()
      ..currentOutput = output
      ..showColors = false;
  });

  HttpException failure() => HttpException('closed', uri: Uri.parse('https://x.example/p?a=1&guid=secret'));

  test('masks the message, the error and the stack trace', () {
    logger.error(
      'GET /x?guid=secret failed',
      error: failure(),
      trace: StackTrace.fromString('#0 f (https://x.example/?guid=secret)'),
    );

    expect(printed(), isNot(contains('secret')));
    expect(printed(), contains('guid=***'));
  });

  test('masks a boxed event', () {
    logger.excludeBoxes = {Level.error: false};

    logger.error('GET /x?guid=secret failed', error: failure());

    expect(printed(), contains('│'));
    expect(printed(), isNot(contains('secret')));
  });

  test('leaves message GUIDs in log text alone', () {
    logger.info('[new-message] START guid=abc tempGuid=def');

    expect(printed(), contains('[new-message] START guid=abc tempGuid=def'));
  });

  test('keeps the color reset after a masked value', () {
    logger.showColors = true;

    logger.warn('failed /x?guid=secret');

    expect(printed(), contains('guid=***\x1B[0m'));
    expect(printed(), isNot(contains('secret')));
  });
}
