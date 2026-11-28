import 'package:bluebubbles/app/components/charts/charts.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final scale in [1.0, 1.3]) {
    testWidgets('stat grid fits long labels at text scale $scale', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 780);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      await tester.pumpWidget(MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(size: const Size(360, 780), textScaler: TextScaler.linear(scale)),
          child: const Scaffold(
            body: StatTileGrid(tiles: [
              StatTile(
                value: '1000',
                label: 'Christopher Montgomery-Fitzwilliam Correction Rate',
                caption: 'edited or unsent',
              ),
              StatTile(value: '100', label: 'A Correction Rate', caption: 'edited or unsent'),
            ]),
          ),
        ),
      ));
      expect(tester.takeException(), isNull);
    });
  }
}
