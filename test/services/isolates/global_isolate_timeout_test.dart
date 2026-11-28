import 'dart:io';

import 'package:bluebubbles/services/isolates/global_isolate.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_database.dart';

class _SlowSyncIsolate extends GlobalIsolate {
  _SlowSyncIsolate({required super.taskTimeout}) : super(idleTimeout: Duration.zero);

  @override
  String get isolatePortName => 'SlowSyncIsolateTest';

  @override
  Function get getIsolateEntryPoint => _entryPoint;

  static Future<void> _entryPoint(List<dynamic> args) {
    registerTestLogger();
    return GlobalIsolate.sharedIsolateEntryPoint(args, (_) async {}, {
      IsolateRequestType.performIncrementalSync: (data) async {
        await Future<void>.delayed(const Duration(seconds: 2));
        File(data['marker'] as String).writeAsStringSync('done');
        return <int>[];
      },
    });
  }
}

void main() {
  late Directory tmp;
  late File marker;

  setUpAll(registerTestLogger);

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('isolate_timeout_test');
    marker = File('${tmp.path}/marker');
  });

  tearDown(() {
    tmp.deleteSync(recursive: true);
  });

  test('a task timeout on a zero-idle isolate kills it before the task finishes', () async {
    final isolate = _SlowSyncIsolate(taskTimeout: const Duration(milliseconds: 500));

    await expectLater(
      isolate.send<List<int>>(IsolateRequestType.performIncrementalSync, input: {'marker': marker.path}),
      throwsA(contains('Request timeout')),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(isolate.isRunning, isFalse);

    await Future<void>.delayed(const Duration(seconds: 3));
    expect(marker.existsSync(), isFalse);
  });

  test('customTimeout of zero lets the task run to completion', () async {
    final isolate = _SlowSyncIsolate(taskTimeout: const Duration(milliseconds: 500));

    await isolate.send<List<int>>(
      IsolateRequestType.performIncrementalSync,
      input: {'marker': marker.path},
      customTimeout: Duration.zero,
    );
    expect(marker.existsSync(), isTrue);

    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(isolate.isRunning, isFalse);
  });
}
