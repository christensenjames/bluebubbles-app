import 'package:bluebubbles/app/state/message_state.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/env.dart';
import 'package:bluebubbles/services/backend/settings/settings_service.dart';
import 'package:bluebubbles/services/ui/chat/chats_service.dart';
import 'package:bluebubbles/services/ui/message/messages_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';

import '../helpers/test_database.dart';

void main() {
  setUpAll(() {
    isIsolateOverride = true;
    registerTestLogger();
    GetIt.I.registerSingleton<SettingsService>(SettingsService()..settings = Settings());
    GetIt.I.registerSingleton<ChatsService>(ChatsService());
  });

  MessagesService serviceFor(Message message) {
    final service = MessagesService('chat');
    service.updateFunc = (Message message, {String? oldGuid}) {};
    service.struct.addMessages([message]);
    final state = MessageState(message)..onInit();
    service.messageStates[message.guid!] = state;
    return service;
  }

  test('same-date attributed body fills rebuild message parts', () {
    final created = DateTime.utc(2024);
    final service = serviceFor(Message(guid: 'message', text: 'hello', dateCreated: created));
    final state = service.messageStates['message']!;
    expect(state.parts.single.runs, isEmpty);
    Message replacement() => Message(
          guid: 'message',
          text: 'hello',
          dateCreated: created,
          attributedBody: [
            AttributedBody(string: 'hello', runs: [
              Run(range: [0, 5], attributes: Attributes(messagePart: 0, rawAttributes: {'__kIMTextBoldAttributeName': 1})),
            ]),
          ],
        );

    service.updateMessage(replacement());
    expect(state.parts.single.runs.single.attributes!.isBold, isTrue);
    final part = state.parts.single;
    service.updateMessage(replacement());
    expect(identical(state.parts.single, part), isTrue);
  });

  test('same-date summary fills rebuild message parts', () {
    final created = DateTime.utc(2024);
    final service = serviceFor(Message(guid: 'message', text: 'hello', dateCreated: created));
    final state = service.messageStates['message']!;
    expect(state.parts.single.isUnsent, isFalse);

    Message replacement() => Message(
          guid: 'message',
          text: 'hello',
          dateCreated: created,
          messageSummaryInfo: [
            MessageSummaryInfo(retractedParts: [0], editedContent: {}, originalTextRange: {}, editedParts: []),
          ],
        );
    service.updateMessage(replacement());

    expect(state.parts.single.isUnsent, isTrue);
    final part = state.parts.single;
    service.updateMessage(replacement());
    expect(identical(state.parts.single, part), isTrue);
  });

  test('same-guid update keeps loaded replies', () {
    final parent = Message(guid: 'parent', text: 'hello');
    final service = serviceFor(parent);
    final reply = Message(guid: 'reply', text: 'reply', threadOriginatorGuid: 'parent', threadOriginatorPart: '0:0');
    service.struct.addMessages([reply]);

    service.updateMessage(Message(guid: 'parent', text: 'hello', country: 'US'));

    expect(service.struct.threads('parent', 0, returnOriginator: false).map((m) => m.guid), ['reply']);
    expect(service.struct.getThreadOriginator('parent'), same(service.struct.getMessage('parent')));
  });
}
