import 'dart:async';

import 'package:bluebubbles/services/isolates/global_isolate.dart';
import 'package:bluebubbles/services/isolates/incremental_sync_isolate.dart';
import 'package:bluebubbles/services/isolates/isolate_event.dart';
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
      IsolateRequestType.performIncrementalSync: (_) {
        IsolateEventEmitter.emit(IsolateEvent.incrementalSyncPageComplete, {});
        return Completer<void>().future;
      },
    });
  }
}

void main() {
  setUpAll(registerTestLogger);

  test('stopping the isolate fails a sync that is still running', () async {
    final isolate = _StalledSyncIsolate();
    addTearDown(isolate.stop);

    final started = Completer<void>();
    isolate.addEventListener(IsolateEvent.incrementalSyncPageComplete, (_) => started.complete());
    final failure = expectLater(
      isolate.send<List<int>>(IsolateRequestType.performIncrementalSync, input: {}),
      throwsA('Isolate was stopped'),
    );
    await started.future;

    isolate.stop();

    await failure;
    expect(isolate.isRunning, isFalse);
  });
}
