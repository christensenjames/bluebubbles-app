import 'dart:async';

import 'package:bluebubbles/services/isolates/global_isolate.dart';
import 'package:bluebubbles/services/isolates/incremental_sync_isolate.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_database.dart';

class _StalledSyncIsolate extends IncrementalSyncIsolate {
  @override
  String get isolatePortName => 'StalledSyncIsolateTest';

  @override
  Function get getIsolateEntryPoint => _entryPoint;

  static Future<void> _entryPoint(List<dynamic> args) {
    registerTestLogger();
    return GlobalIsolate.sharedIsolateEntryPoint(args, (_) async {}, {
      IsolateRequestType.performIncrementalSync: (_) => Completer<void>().future,
    });
  }
}

void main() {
  setUpAll(registerTestLogger);

  test('the sync isolate has no task timeout, so a long sync is not cut off', () {
    expect(IncrementalSyncIsolate().taskTimeout, Duration.zero);
  });

  test('stopping the isolate fails a sync that is still running', () async {
    final isolate = _StalledSyncIsolate();
    addTearDown(isolate.stop);

    final result = isolate.send<List<int>>(IsolateRequestType.performIncrementalSync, input: {});
    final failure = expectLater(result, throwsA('Isolate was stopped'));
    await pumpEventQueue();

    isolate.stop();

    await failure;
    expect(isolate.isRunning, isFalse);
  });
}
