// Regression test for "a 20-minute mix plays twice; after Stop another copy
// keeps playing in the background" (1.4.32).
//
// SoLoudCrossfadeController._playInternal() checks "no current handle yet",
// then awaits (audio session, SoLoud.play) before storing the new handle.
// Two near-simultaneous play() calls both passed the check and both started
// the same track; the first handle was overwritten and leaked — still audible,
// unreachable by Stop. Long mixes made the window seconds wide (slow loadFile
// while autostart/recovery calls piled up). setSource()/play() now go through
// SerialTaskQueue. This test reproduces the exact check-await-assign shape;
// the native SoLoud calls themselves are not unit-testable and are verified
// on a device (log: no second "[SoLoud] Playing at volume" for one track).

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/utils/serial_task_queue.dart';

void main() {
  test('check → await → create: concurrent calls create exactly one handle',
      () async {
    final queue = SerialTaskQueue();
    int? currentHandle;
    var created = 0;

    Future<void> play() async {
      if (currentHandle != null) return; // "resume existing handle"
      await Future<void>.delayed(const Duration(milliseconds: 10)); // SoLoud.play
      currentHandle = ++created;
    }

    await Future.wait([
      for (var i = 0; i < 5; i++) queue.run(play),
    ]);
    expect(created, 1);
  });

  test('without the queue the same code leaks handles (documents the bug)',
      () async {
    int? currentHandle;
    var created = 0;
    Future<void> play() async {
      if (currentHandle != null) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
      currentHandle = ++created;
    }

    await Future.wait([play(), play()]);
    expect(created, 2);
  });

  test('tasks run strictly in call order, one at a time', () async {
    final queue = SerialTaskQueue();
    final log = <String>[];
    final first = Completer<void>();

    final a = queue.run(() async {
      log.add('a start');
      await first.future;
      log.add('a end');
    });
    final b = queue.run(() async => log.add('b'));
    await Future<void>.delayed(Duration.zero);
    expect(log, ['a start']);
    first.complete();
    await Future.wait([a, b]);
    expect(log, ['a start', 'a end', 'b']);
  });

  test('a failing task reports to its caller and does not block the next',
      () async {
    final queue = SerialTaskQueue();
    await expectLater(queue.run<void>(() async => throw 'boom'), throwsA('boom'));
    expect(await queue.run(() async => 42), 42);
  });
}
