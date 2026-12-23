import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:messenger/util/work_loop.dart';

/// The single-run-with-rerun-flag pattern behind flushOutbox, fetchInbox,
/// markRead and push registration (Ф-21).
void main() {
  late List<Completer<int>> gates;
  late int passes;
  late bool stopped;
  late WorkLoop<int> loop;

  setUp(() {
    gates = [];
    passes = 0;
    stopped = false;
    loop = WorkLoop<int>(() {
      passes++;
      final c = Completer<int>();
      gates.add(c);
      return c.future;
    }, initial: 0, combine: (a, b) => a + b, stopped: () => stopped);
  });

  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 20));

  test('a call during a pass makes one more pass; the result sums both',
      () async {
    final first = loop.run();
    await settle();
    expect(passes, 1);
    final second = loop.run();
    gates[0].complete(2);
    await settle();
    expect(passes, 2);
    gates[1].complete(3);
    expect(await first, 5);
    expect(await second, 5);
    expect(loop.current, isNull);
  });

  test('two calls during one pass give exactly one more pass', () async {
    final first = loop.run();
    await settle();
    final second = loop.run();
    final third = loop.run();
    gates[0].complete(1);
    await settle();
    gates[1].complete(1);
    await Future.wait([first, second, third]);
    await settle();
    expect(passes, 2);
  });

  test('without new calls there is no extra pass', () async {
    final first = loop.run();
    await settle();
    gates[0].complete(1);
    expect(await first, 1);
    await settle();
    expect(passes, 1);
    // Idle again: a new call starts a new run.
    final next = loop.run();
    await settle();
    gates[1].complete(4);
    expect(await next, 4);
    expect(passes, 2);
  });

  test('an error in the second pass reaches the waiting callers, no spin',
      () async {
    final first = loop.run();
    await settle();
    final second = loop.run();
    gates[0].complete(1);
    await settle();
    gates[1].completeError(StateError('offline'));
    await expectLater(first, throwsStateError);
    await expectLater(second, throwsStateError);
    await settle();
    expect(passes, 2);
    expect(loop.current, isNull);
    // The next call starts a fresh run.
    final next = loop.run();
    await settle();
    gates[2].complete(7);
    expect(await next, 7);
  });

  test('stopping during a pass ends the run before the next pass', () async {
    final first = loop.run();
    await settle();
    loop.run();
    stopped = true;
    gates[0].complete(1);
    expect(await first, 1);
    await settle();
    expect(passes, 1);
  });

  test('a call after a run has ended starts a new run', () async {
    final first = loop.run();
    await settle();
    gates[0].complete(1);
    // Completes the pass; the run ends in the same microtask chain.
    await first;
    final next = loop.run();
    await settle();
    expect(passes, 2);
    gates[1].complete(1);
    await next;
  });
}
