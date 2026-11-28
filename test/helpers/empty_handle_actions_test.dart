import 'package:bluebubbles/app/layouts/conversation_details/widgets/chat_info.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('contact and video actions are hidden without a handle', (tester) async {
    final chat = Chat(guid: 'empty');
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: Row(children: [
        InfoButton(tileColor: const Color(0xFFFFFFFF), chat: chat, iOS: true),
        VideoCallButton(tileColor: const Color(0xFFFFFFFF), chat: chat, iOS: true),
      ]),
    ));
    expect(find.text('Add Contact'), findsNothing);
    expect(find.text('Video Call'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
