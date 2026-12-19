import 'dart:io';
import 'dart:typed_data';

import 'package:bluebubbles/services/backend/java_dart_interop/method_channel_service.dart';
import 'package:bluebubbles/services/backend/notifications/notifications_service.dart';
import 'package:bluebubbles/services/network/method_channel_actions.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

class _Channel extends Fake implements MethodChannelService {
  @override
  late final MethodChannelActions actions = MethodChannelActions(this);
  final calls = <MapEntry<String, Map<String, dynamic>>>[];

  @override
  Future<dynamic> invokeMethod(String method, [dynamic arguments]) async {
    calls.add(MapEntry(method, Map<String, dynamic>.from(arguments as Map)));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('mobile FaceTime notifications with nonnumeric IDs can be cleared', () async {
    final channel = _Channel();
    GetIt.I.registerSingleton<MethodChannelService>(channel);
    addTearDown(() => GetIt.I.reset());
    final notifications = NotificationsService();

    for (final uuid in ['call', 'another', 'abc123456789']) {
      await notifications.createIncomingFaceTimeNotification(uuid, 'Caller', Uint8List(0), false);
      await notifications.clearFaceTimeNotification(uuid);
    }

    final ids = <int>[];
    for (var i = 0; i < channel.calls.length; i += 2) {
      final created = channel.calls[i];
      final cleared = channel.calls[i + 1];
      expect(created.key, 'create-incoming-facetime-notification');
      expect(cleared.key, 'delete-notification');
      expect(cleared.value['notification_id'], created.value['notification_id']);
      expect(cleared.value['tag'], NotificationsService.NEW_FACETIME_TAG);
      ids.add(created.value['notification_id'] as int);
    }
    expect(ids, hasLength(3));
    expect(ids[0], isNot(ids[1]));
    expect(ids[2], 12345678);
  }, skip: !Platform.isAndroid);
}
