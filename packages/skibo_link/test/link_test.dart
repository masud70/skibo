// The whole protocol: two phones find each other in every pair of networks.
import 'package:flutter_test/flutter_test.dart';

import 'sim.dart';
import 'support.dart';
import 'world.dart';

void main() {
  test('two phones that know nothing of each other\'s whereabouts link', () async {
    final w = World();
    addTearDown(w.close);
    final a = await w.phone('Anna', Net.home()), b = await w.phone('Ben', Net.home());
    w.friends([a, b]);
    await Future.wait([a.on(), b.on()]);
    final since = Stopwatch()..start();
    try {
      await until(() => a.linkedTo(b) && b.linkedTo(a), what: 'the link');
    } finally {
      printOnFailure([...a.log, ...b.log].join('\n'));
    }
    // ignore: avoid_print
    print('linked after ${since.elapsedMilliseconds} ms (ten times faster than life): ${a.status(b).kind}');
    final id = await a.send(b, 'hello');
    await until(() => a.delivered.contains(id), what: 'delivery');
    expect(b.got.single.$3['x'], 'hello');
    expect(a.link.sendData(b.id, {'k': 'wave'}), isTrue);
    await until(() => b.data.isNotEmpty, what: 'data');
    expect(b.data.single, {'k': 'wave'});
  });
}
