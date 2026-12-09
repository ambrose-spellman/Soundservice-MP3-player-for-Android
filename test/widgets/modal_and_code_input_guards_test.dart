// Regression tests for /code-review findings on the mobile-redesign branch.
//
// 3. An open modal crashed (ArgumentError from num.clamp) when the Windows
//    window was minimized: Flutter reports 0x0, "screen minus padding" goes
//    negative and clamp(0, negative) throws (RModalCard.clampToAvailable).
// 8. Fixing one character of a fully entered access code moved focus to the
//    submit button (and hid the phone keyboard): onCompleted fired on every
//    change of a complete code. Now it fires only when the code becomes
//    complete by typing into the last cell (SegmentedCodeInput).
//
// Findings 6 (empty-tracks screen inside the navigation shell) and 7 (toast
// height) are layout changes covered by redesign_layout_test.dart / visual QA.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/widgets/redesign/r_modal.dart';
import 'package:sound_service/widgets/redesign/segmented_code_input.dart';

void main() {
  group('RModalCard.clampToAvailable', () {
    test('minimized window (negative available space) does not throw', () {
      expect(RModalCard.clampToAvailable(476, -96), 0);
    });

    test('normal window keeps the design size or shrinks to fit', () {
      expect(RModalCard.clampToAvailable(476, 800), 476);
      expect(RModalCard.clampToAvailable(476, 300), 300);
    });
  });

  group('SegmentedCodeInput completion', () {
    test('fires only on the transition into complete via the last cell', () {
      expect(
        SegmentedCodeInput.shouldFireCompleted(
          previous: 'AAAAA',
          current: 'AAAAA7',
          length: 6,
          editedIndex: 5,
        ),
        isTrue,
      );
      // Correcting a middle cell: erase then retype → complete again via cell 2.
      expect(
        SegmentedCodeInput.shouldFireCompleted(
          previous: 'AAAA7',
          current: 'AABAA7',
          length: 6,
          editedIndex: 2,
        ),
        isFalse,
      );
    });

    testWidgets('fixing a middle character does not re-submit', (tester) async {
      final completed = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SegmentedCodeInput(
              onChanged: (_) {},
              onCompleted: completed.add,
            ),
          ),
        ),
      );
      final fields = find.byType(TextField);
      for (var i = 0; i < 6; i++) {
        await tester.enterText(fields.at(i), 'a');
        await tester.pump();
      }
      expect(completed, ['AAAAAA']);

      await tester.enterText(fields.at(2), '');
      await tester.pump();
      await tester.enterText(fields.at(2), 'b');
      await tester.pump();
      expect(completed, ['AAAAAA'], reason: 'no second submit after a fix');
    });
  });
}
