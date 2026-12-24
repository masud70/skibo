// Every pair of networks two phones can be in: do they link, and how?
// Neither knows where the other is; the public phone book is all they have.
import 'package:flutter_test/flutter_test.dart';
import 'package:skibo_link/skibo_link.dart';

import 'sim.dart';
import 'support.dart';
import 'world.dart';

typedef Make = Net Function();
final Map<String, Make> kinds = {
  'Wi-Fi': Net.home,
  'Wi-Fi, IPv4 only': () => Net.home(ipv6: false),
  'mobile, open IPv6': () => Net.mobile(ipv6: V6.open),
  'mobile, IPv6 replies only': () => Net.mobile(ipv6: V6.replies),
  'mobile, strict IPv4 only': Net.mobile,
  'Wi-Fi that blocks Skibo': Net.blocked,
};

final pairs = [
  for (final (i, a) in kinds.keys.indexed)
    for (final b in kinds.keys.skip(i)) (a, b),
];

class Result {
  final String a, b;
  final LinkPhase phase;
  final PathKind? kind;
  final int ms, ports;
  final List<String> log;
  Result(this.a, this.b, this.phase, this.kind, this.ms, this.ports, this.log);
  @override
  String toString() =>
      '${a.padRight(26)} ${b.padRight(26)} ${phase == LinkPhase.active ? kind!.name : phase.name} after ${(ms / 1000).toStringAsFixed(1)} s, $ports ports';
}

Future<Result> meet(String a, String b, {bool helper = false}) async {
  // The matrix runs seven worlds concurrently. The loopback sockets and
  // signature checks use real CPU time, even as protocol clocks speed up.
  // Keep the same 33 protocol seconds on a loaded CI machine.
  final w = World(scale: 0.2);
  final wait = w.sim.t.s(33);
  final na = kinds[a]!(), nb = kinds[b]!();
  final x = await w.phone('Anna', na), y = await w.phone('Ben', nb);
  final c = helper ? await w.phone('Cleo', Net.home()) : null;
  w.friends([x, y, ?c]);
  if (c != null) {
    await c.on();
    await Future<void>.delayed(w.sim.t.s(3));
  }
  await Future.wait([x.on(wifi: a.startsWith('Wi')), y.on(wifi: b.startsWith('Wi'))]);
  final since = Stopwatch()..start();
  while (since.elapsed < wait && !(x.linkedTo(y) && y.linkedTo(x))) {
    await ms(5);
  }
  final took = (since.elapsedMilliseconds / w.scale).round(), s = x.status(y);
  if (s.phase == LinkPhase.active) {
    // What counts: a message and its receipt.
    final id = await x.send(y, 'over the link');
    await until(() => x.delivered.contains(id) && y.got.isNotEmpty, what: 'a message $a – $b');
    if (s.kind == PathKind.contact) expect(s.via, c!.id);
  }
  await w.close();
  return Result(a, b, s.phase, s.kind, took, w.sim.portsTried, [...x.log, ...y.log]);
}

void main() {
  void check(Result r, LinkPhase phase, PathKind? kind) {
    // ignore: avoid_print
    print(r);
    expect((r.phase, r.kind), (phase, kind), reason: '$r\n${r.log.join('\n')}');
    expect(r.ports, lessThanOrEqualTo(128 + 3));
  }

  bool six(String k) => k == 'Wi-Fi' || k.contains('open') || k.contains('replies');
  bool strict(String k) => k.startsWith('mobile');
  PathKind? expected(String a, String b, {required bool helper}) {
    if (a.contains('blocks') || b.contains('blocks')) return null;
    if (six(a) && six(b)) return PathKind.ipv6;
    if (!strict(a) || !strict(b)) return PathKind.ipv4;
    return helper ? PathKind.contact : null;
  }

  for (var part = 0; part < 3; part++) {
    test('pairs of networks, part ${part + 1}', () async {
      final mine = [for (final (i, p) in pairs.indexed) if (i % 3 == part) p];
      for (final r in await Future.wait([for (final (a, b) in mine) meet(a, b)])) {
        final kind = expected(r.a, r.b, helper: false);
        final blocked = r.a.contains('blocks') || r.b.contains('blocks');
        // Without a link the phone book still carries messages, unless one
        // of them cannot reach that either.
        final none = r.a.contains('blocks') ? LinkPhase.offline : LinkPhase.messagesOnly;
        check(r, kind != null ? LinkPhase.active : none, kind);
        if (blocked) expect(r.kind, isNull);
      }
    });
  }

  test('both on strict mobile data: through a contact\'s phone at home', () async {
    final mine = [for (final p in pairs) if (expected(p.$1, p.$2, helper: true) == PathKind.contact) p];
    expect(mine, hasLength(3));
    for (final r in await Future.wait([for (final (a, b) in mine) meet(a, b, helper: true)])) {
      check(r, LinkPhase.active, PathKind.contact);
    }
  });
}
