// Can two phones link, in each way they can be connected? Skibo's real node
// and DHT code runs over a simulated internet (netsim.dart) with home
// routers and mobile networks that filter packets like real ones.
//
// "Linked" here means: each phone reached the other directly (a knock got
// through both ways) and each received the other's offer ring. That is what
// the WebRTC link needs; ICE then uses the same openings.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:skibo/core/dht.dart';
import 'package:skibo/core/node.dart';
import 'package:skibo/core/store.dart';

import 'netsim.dart';

class World {
  final net = SimNet();
  late final Directory tmp;
  final nodes = <SkiboNode>[];
  final dhts = <Dht>[];

  Future<void> init() async => tmp = await Directory.systemTemp.createTemp('skibonet');

  Future<SkiboNode> phone(String name, SimHost h) async {
    final n = SkiboNode(Store(Directory('${tmp.path}/$name')), MemoryVault(), port: 0, lan: false)
      ..debugConfigure = (d) => net.add(h, d);
    await n.load();
    await n.createIdentity(name);
    await n.start();
    nodes.add(n);
    return n;
  }

  /// A device anyone can reach: another Skibo user's phone on an open
  /// mobile network, or your own computer with its port opened.
  Future<List<String>> reachableDevice() async {
    final h = SimHost('R', 1, SimNetwork.public('reachable', 1));
    final d = Dht(preferredPort: 0, lan: false);
    net.add(h, d);
    await d.start();
    dhts.add(d);
    return ['[${InternetAddress(h.v6On(h.net)!).address}]:$kPort', '${h.v4On(h.net)}:$kPort'];
  }

  Future<void> close() async {
    for (final n in nodes) {
      await n.stop();
    }
    for (final d in dhts) {
      await d.stop();
    }
    await tmp.delete(recursive: true);
  }
}

/// Two people meet on the same Wi-Fi ([meet]) and add each other, then go
/// wherever [go] puts them. Returns whether their phones link again.
Future<bool> scenario({
  required SimNetwork meet,
  required SimNetwork aMobile,
  required SimNetwork bMobile,
  required void Function(SimNet net, SimHost a, SimHost b) go,
  bool reachable = false,
  Future<void> Function(SkiboNode a, SkiboNode b)? beforeMove,
  Future<void> Function(SkiboNode a, SkiboNode b)? afterMove,
  Duration wait = const Duration(seconds: 6),
}) async {
  final w = World();
  await w.init();
  try {
    final ha = SimHost('A', 5, meet, mobile: aMobile);
    final hb = SimHost('B', 6, meet, mobile: bMobile);
    final a = await w.phone('Alice', ha);
    final b = await w.phone('Bob', hb);

    final added = a.events.firstWhere((e) => e.type == 'contact-added');
    await b.addFromInvite(await a.inviteLink());
    await added.timeout(const Duration(seconds: 5));
    await Future.doWhile(() async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      return b.isUnconfirmed(a.me!.id);
    }).timeout(const Duration(seconds: 5));

    if (reachable) {
      final r = await w.reachableDevice();
      for (final n in [a, b]) {
        expect((await Future.wait(r.map(n.addHome))).contains(true), isTrue);
      }
    }

    await beforeMove?.call(a, b);
    go(w.net, ha, hb);
    await Future.wait([a.rejoin(networkChanged: true), b.rejoin(networkChanged: true)]);
    return await linkUp(a, b, wait, onStart: afterMove);
  } finally {
    await w.close();
  }
}

/// Does what the app's link layer does: knock while not linked, ring an
/// offer, and ring again at once when the contact is heard from.
Future<bool> linkUp(SkiboNode a, SkiboNode b, Duration wait,
    {Future<void> Function(SkiboNode a, SkiboNode b)? onStart}) async {
  final ia = a.me!.id, ib = b.me!.id;
  var aGot = false, bGot = false, aReached = false, bReached = false, n = 0;
  final subs = [
    a.events.listen((e) {
      if (e.cid != ib) return;
      if (e.type == 'offer') aGot = true;
      if (e.type == 'reach') {
        aReached = true;
        a.sendRing(ib, 'offer', {'sid': 'a${n++}', 'sdp': 'v=0'});
      }
    }),
    b.events.listen((e) {
      if (e.cid != ia) return;
      if (e.type == 'offer') bGot = true;
      if (e.type == 'reach') {
        bReached = true;
        b.sendRing(ia, 'offer', {'sid': 'b${n++}', 'sdp': 'v=0'});
      }
    }),
  ];
  await onStart?.call(a, b);
  final end = DateTime.now().add(wait);
  bool done() => aGot && bGot && aReached && bReached;
  while (!done() && DateTime.now().isBefore(end)) {
    unawaited(a.knock(ib));
    unawaited(b.knock(ia));
    unawaited(a.sendRing(ib, 'offer', {'sid': 'a${n++}', 'sdp': 'v=0'}));
    unawaited(b.sendRing(ia, 'offer', {'sid': 'b${n++}', 'sdp': 'v=0'}));
    await Future<void>.delayed(const Duration(milliseconds: 600));
  }
  for (final s in subs) {
    await s.cancel();
  }
  return done();
}

void main() {
  SimNetwork home1() => SimNetwork.home('home 1', 1);
  SimNetwork home2() => SimNetwork.home('home 2', 2);
  SimNetwork openCarrier(int n) => SimNetwork.mobile('carrier $n', n, ipv6: V6.open);
  SimNetwork closedCarrier(int n) => SimNetwork.mobile('carrier $n', n, ipv6: V6.replies);
  SimNetwork v4Carrier(int n) => SimNetwork.mobile('carrier $n', n, ipv6: V6.none);

  group('1. both on Wi-Fi, same router', () {
    test('links', () async {
      expect(await scenario(meet: home1(), aMobile: openCarrier(1), bMobile: openCarrier(2),
          go: (net, a, b) {}), isTrue);
    });
  });

  group('2. both on Wi-Fi, different routers', () {
    test('IPv6, with a reachable device on the network: links', () async {
      expect(await scenario(meet: home1(), aMobile: openCarrier(1), bMobile: openCarrier(2), reachable: true,
          go: (net, a, b) => net.move(b, home2())), isTrue);
    });
    test('IPv4 only, with a reachable device on the network: links', () async {
      final h1 = SimNetwork.home('home 1', 1, ipv6: false);
      expect(await scenario(meet: h1, aMobile: v4Carrier(1), bMobile: v4Carrier(2), reachable: true,
          go: (net, a, b) => net.move(b, SimNetwork.home('home 2', 2, ipv6: false))), isTrue);
    });
    test('with no reachable device at all: cannot find each other', () async {
      // Each router drops the other's first packet, and neither phone knows
      // where the other is now. There is no automatic rendezvous here.
      expect(await scenario(meet: home1(), aMobile: closedCarrier(1), bMobile: closedCarrier(2),
          go: (net, a, b) => net.move(b, home2()), wait: const Duration(seconds: 4)), isFalse);
    });
  });

  // A phone's mobile address may carry over when it leaves the Wi-Fi (seen
  // once on the Samsung) or be a new one (seen on the same phone later).
  void toMobile(SimNet net, SimHost h, SimNetwork carrier, {required bool newAddress}) {
    if (newAddress) h.mobile = SimNetwork.mobile('${carrier.name}, new session', 10 + h.n, ipv6: carrier.v6);
    net.move(h, h.mobile!);
  }

  group('3. both on mobile data', () {
    test('carriers let IPv6 in, addresses carried over: links', () async {
      final ma = openCarrier(1), mb = openCarrier(2);
      expect(await scenario(meet: home1(), aMobile: ma, bMobile: mb, go: (net, a, b) {
        toMobile(net, a, ma, newAddress: false);
        toMobile(net, b, mb, newAddress: false);
      }), isTrue);
    });
    test('carriers let in replies only, addresses carried over: links (both knock at once)', () async {
      final ma = closedCarrier(1), mb = closedCarrier(2);
      expect(await scenario(meet: home1(), aMobile: ma, bMobile: mb, go: (net, a, b) {
        toMobile(net, a, ma, newAddress: false);
        toMobile(net, b, mb, newAddress: false);
      }), isTrue);
    });
    test('both got new addresses, no help: cannot find each other', () async {
      final ma = openCarrier(1), mb = openCarrier(2);
      expect(await scenario(meet: home1(), aMobile: ma, bMobile: mb, wait: const Duration(seconds: 4),
          go: (net, a, b) {
        toMobile(net, a, ma, newAddress: true);
        toMobile(net, b, mb, newAddress: true);
      }), isFalse);
    });
    test('both got new addresses, with a reachable device: links', () async {
      final ma = closedCarrier(1), mb = closedCarrier(2);
      expect(await scenario(meet: home1(), aMobile: ma, bMobile: mb, reachable: true, go: (net, a, b) {
        toMobile(net, a, ma, newAddress: true);
        toMobile(net, b, mb, newAddress: true);
      }), isTrue);
    });
    test('IPv4 only behind carrier NAT: no direct path, even with help', () async {
      // Carrier NAT gives a new public port for every destination, so no
      // address learned from a third device works for anyone else.
      final ma = v4Carrier(1), mb = v4Carrier(2);
      expect(await scenario(meet: SimNetwork.home('home 1', 1, ipv6: false), aMobile: ma, bMobile: mb,
          reachable: true, wait: const Duration(seconds: 4), go: (net, a, b) {
        toMobile(net, a, ma, newAddress: false);
        toMobile(net, b, mb, newAddress: false);
      }), isFalse);
    });
  });

  group('4. one on Wi-Fi, one on mobile data', () {
    test('mobile address carried over: links (the real-phone test)', () async {
      final mb = openCarrier(2);
      expect(await scenario(meet: home1(), aMobile: openCarrier(1), bMobile: mb,
          go: (net, a, b) => toMobile(net, b, mb, newAddress: false)), isTrue);
    });
    test('carrier lets in replies only, address carried over: links', () async {
      final mb = closedCarrier(2);
      expect(await scenario(meet: home1(), aMobile: closedCarrier(1), bMobile: mb,
          go: (net, a, b) => toMobile(net, b, mb, newAddress: false)), isTrue);
    });
    test('new mobile address, no help: cannot find each other', () async {
      final mb = openCarrier(2);
      expect(await scenario(meet: home1(), aMobile: openCarrier(1), bMobile: mb,
          wait: const Duration(seconds: 4), go: (net, a, b) => toMobile(net, b, mb, newAddress: true)), isFalse);
    });
    test('new mobile address, with a reachable device: links', () async {
      final mb = openCarrier(2);
      expect(await scenario(meet: home1(), aMobile: openCarrier(1), bMobile: mb, reachable: true,
          go: (net, a, b) => toMobile(net, b, mb, newAddress: true)), isTrue);
    });
  });

  group('direct recovery without a reachable third device', () {
    test('different routers: a private return link finishes a first invitation', () async {
      final w = World();
      await w.init();
      addTearDown(w.close);
      final a = await w.phone('Alice', SimHost('A', 5, home1()));
      final b = await w.phone('Bob', SimHost('B', 6, home2()));
      await b.addFromInvite(await a.inviteLink());
      expect(a.contacts, isEmpty);
      final reply = await b.connectionLink(a.me!.id);
      final c = await a.applyConnectionLink(reply);
      expect(c.id, b.me!.id);
      expect(await linkUp(a, b, const Duration(seconds: 6)), isTrue);
      expect(b.isUnconfirmed(a.me!.id), isFalse);
    });

    test('two new cellular addresses behind reply-only IPv6 filters', () async {
      final ma = closedCarrier(1), mb = closedCarrier(2);
      expect(await scenario(meet: home1(), aMobile: ma, bMobile: mb, go: (net, a, b) {
        toMobile(net, a, ma, newAddress: true);
        toMobile(net, b, mb, newAddress: true);
      }, afterMove: (a, b) async {
        final toB = await a.connectionLink(b.me!.id);
        final toA = await b.connectionLink(a.me!.id);
        await a.applyConnectionLink(toA);
        await b.applyConnectionLink(toB);
      }), isTrue);
    });

    test('one new mobile address: a single update to the home phone', () async {
      final mb = closedCarrier(2);
      expect(await scenario(meet: home1(), aMobile: openCarrier(1), bMobile: mb,
          go: (net, a, b) => toMobile(net, b, mb, newAddress: true),
          afterMove: (a, b) async {
            await a.applyConnectionLink(await b.connectionLink(a.me!.id));
          }), isTrue);
    });

    test('secondary cellular address shared while Wi-Fi still works', () async {
      final mb = openCarrier(2);
      expect(await scenario(meet: home1(), aMobile: openCarrier(1), bMobile: mb,
          beforeMove: (a, b) async {
            // The phone acquires a new cellular address after pairing.
            final fresh = '[2001:db8:116::6]:$kPort';
            expect(await a.rememberAddresses(b.me!.id, [fresh]), isTrue);
            expect(await a.rememberAddresses(b.me!.id, [fresh]), isFalse);
          },
          go: (net, a, b) => toMobile(net, b, mb, newAddress: true)), isTrue);
    });
  });
}
