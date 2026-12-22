import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:skibo/core/backup.dart';
import 'package:skibo/core/bytes.dart';
import 'package:skibo/core/crypto.dart';
import 'package:skibo/core/dht.dart';
import 'package:skibo/core/doorbell.dart';
import 'package:skibo/core/invite.dart';
import 'package:skibo/core/node.dart';
import 'package:skibo/core/ratchet.dart';
import 'package:skibo/core/store.dart';
import 'package:skibo/core/stun.dart';

Future<T> within<T>(Future<T> f, [int s = 10]) => f.timeout(Duration(seconds: s));

void main() {
  test('a conversation can grow while a delivery receipt is written', () async {
    final temp = await Directory.systemTemp.createTemp('skibo-receipt');
    addTearDown(() => temp.delete(recursive: true));
    final node = SkiboNode(Store(temp), MemoryVault());
    await node.load();
    final history = await node.messages('contact');
    history.add(Msg('first', true, 1, 'Hello', 'text', 'pending'));
    await Future.wait([
      node.markSent('contact', 'first'),
      node.logCall('contact', out: false, video: false, result: CallResult.missed),
    ]);
    await node.ack('contact', 'first');
    expect(history.first.st, 'delivered');
    expect(history.last.text, 'Missed voice call');
  });

  group('crypto', () {
    test('sign, verify and sealed boxes', () async {
      final seed = randomBytes(32);
      final pub = await Crypto.edPub(seed);
      final sig = await Crypto.sign(seed, utf8b('hi'));
      expect(await Crypto.verify(pub, utf8b('hi'), sig), isTrue);
      expect(await Crypto.verify(pub, utf8b('ho'), sig), isFalse);

      final xs = randomBytes(32);
      final xp = await Crypto.xPub(xs);
      final sealed = await Crypto.sealTo(xp, utf8b('secret'), 'test');
      expect(utf8.decode(await Crypto.openSealed(xs, xp, sealed, 'test')), 'secret');
      sealed[sealed.length - 1] ^= 1;
      expect(() => Crypto.openSealed(xs, xp, sealed, 'test'), throwsA(anything));
    });
  });

  group('ratchet', () {
    Future<(Ratchet, Ratchet, List<int>, List<int>)> pair() async {
      final as = randomBytes(32), bs = randomBytes(32);
      final ap = await Crypto.xPub(as), bp = await Crypto.xPub(bs);
      final ae = randomBytes(32), be = randomBytes(32);
      final sk = Ratchet.sharedSecret(await Crypto.dh(as, bp), ae, be);
      expect(sk, Ratchet.sharedSecret(await Crypto.dh(bs, ap), be, ae));
      final a = await Ratchet.start(initiator: true, sk: sk, myStaticSeed: as, myStaticPub: ap, theirStaticPub: bp);
      final b = await Ratchet.start(initiator: false, sk: sk, myStaticSeed: bs, myStaticPub: bp, theirStaticPub: ap);
      return (a, b, [...ae, ...be], [...be, ...ae]);
    }

    Future<String> dec(Ratchet r, Map<String, dynamic> m, List<int> ad) async =>
        utf8.decode(await r.decrypt(jsonDecode(jsonEncode(m)), ad));

    test('either side can send first, then they alternate', () async {
      final (a, b, ab, ba) = await pair();
      final b1 = await b.encrypt(utf8b('responder first'), ba);
      final b2 = await b.encrypt(utf8b('responder again'), ba);
      expect(await dec(a, b2, ba), 'responder again');
      expect(await dec(a, b1, ba), 'responder first');
      for (var i = 0; i < 5; i++) {
        expect(await dec(b, await a.encrypt(utf8b('a$i'), ab), ab), 'a$i');
        expect(await dec(a, await b.encrypt(utf8b('b$i'), ba), ba), 'b$i');
      }
    });

    test('out of order, survives a restore, rejects tampering', () async {
      var (a, b, ab, ba) = await pair();
      final ms = [for (var i = 0; i < 6; i++) await a.encrypt(utf8b('m$i'), ab)];
      expect(await dec(b, ms[3], ab), 'm3');
      b = Ratchet.fromJson(jsonDecode(jsonEncode(b.toJson())));
      expect(await dec(b, ms[0], ab), 'm0');
      final bad = jsonDecode(jsonEncode(ms[5])) as Map<String, dynamic>;
      final c = unb64(bad['c']);
      c[30] ^= 1;
      bad['c'] = b64(c);
      await expectLater(b.decrypt(bad, ab), throwsA(anything));
      expect(await dec(b, ms[5], ab), 'm5');
      expect(await dec(b, ms[4], ab), 'm4');
      expect(await dec(a, await b.encrypt(utf8b('back'), ba), ba), 'back');
    });
  });

  test('invite link round trip and safety numbers', () async {
    final card = PeerCard('Alice', randomBytes(32), randomBytes(32), randomBytes(32), [
      '10.0.0.2:47801',
      '[2001:db8::1]:47801',
    ]);
    final link = Invite(card, 'tok', ['1.2.3.4:47801']).toLink();
    // A web address, so messaging apps make it tappable; the code after "#"
    // stays on the phone.
    expect(link, startsWith('https://masud70.github.io/skibo/add/#'));
    expect(link.substring(link.indexOf('#') + 1), matches(RegExp(r'^[A-Za-z0-9_-]+$')));
    final code = link.substring(link.indexOf('#') + 1);
    // Without "https://", as some apps show it, and the skibo:// links of 1.0.0.
    for (final old in ['masud70.github.io/skibo/add/#$code', 'skibo://add/$code']) {
      expect(Invite.parse('Add me: $old')?.card.name, 'Alice', reason: old);
    }
    expect(hasSkiboLink('see $link'), isTrue);
    expect(hasSkiboLink('https://masud70.github.io/skibo/'), isFalse);
    final inv = Invite.parse('Add me on Skibo: $link thanks')!;
    expect(inv.card.name, 'Alice');
    expect(inv.card.ed, card.ed);
    expect(inv.card.addrs, card.addrs);
    expect(inv.peers, ['1.2.3.4:47801']);
    expect(Invite.parse('skibo://add/garbage'), isNull);
    expect(Invite.parse('https://masud70.github.io/skibo/add/#garbage'), isNull);
    final x = randomBytes(32), y = randomBytes(32);
    expect(safetyNumber(x, y), safetyNumber(y, x));
    expect(safetyNumber(x, y).split(' ').length, 12);
  });

  test('every node answers STUN with the address it sees', () async {
    final d = Dht(preferredPort: 0, lan: false);
    await d.start();
    final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    final got = Completer<String?>();
    s.listen((e) {
      final dg = s.receive();
      if (dg != null && !got.isCompleted) got.complete(parseStunResponse(dg.data));
    });
    s.send(stunBindingRequest(), InternetAddress.loopbackIPv4, d.port);
    expect(await within(got.future, 3), '127.0.0.1:${s.port}');
    s.close();
    await d.stop();
  });

  test('a backup file opens only with its password and shows nothing without it', () async {
    final key = await BackupKey.fromPassword('blue kite 42', memory: 8192, iterations: 1);
    final archive = {'v': 1, 'identity': 'secret keys', 'logs': {'m-1': [{'x': 'Meet at noon'}]}};
    final file = await sealBackup(archive, key);
    expect(isBackup(file), isTrue);
    expect(utf8.decode(file, allowMalformed: true), isNot(contains('noon')));
    expect(utf8.decode(file, allowMalformed: true), isNot(contains('secret')));
    expect(await openBackup(file, 'blue kite 42'), archive);
    await expectLater(openBackup(file, 'blue kite 43'),
        throwsA(isA<BackupError>().having((e) => e.reason, 'reason', BackupError.wrongPassword)));
    // The same password and salt give the same key: the daily backup needs no password.
    expect((await BackupKey.fromPassword('blue kite 42', salt: key.salt, memory: 8192, iterations: 1)).key, key.key);
    // Any other file is refused before any work.
    expect(isBackup(Uint8List.fromList(utf8.encode('hello\nworld\n'))), isFalse);
    await expectLater(openBackup(Uint8List.fromList([1, 2, 3]), 'x'),
        throwsA(isA<BackupError>().having((e) => e.reason, 'reason', BackupError.notBackup)));
  });

  test('only Skibo counts as a device: untagged packets (older builds, other apps) are ignored', () async {
    final d = Dht(preferredPort: 0, lan: false);
    await d.start();
    final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    final replies = <Map>[];
    s.listen((e) {
      final dg = s.receive();
      if (dg != null) replies.add(jsonDecode(utf8.decode(dg.data)) as Map);
    });
    void ping(String? net) => s.send(
      utf8.encode(jsonEncode({'n': ?net, 'y': 'q', 't': 'aa', 'q': 'ping', 'id': b64(randomBytes(20)), 'a': {}})),
      InternetAddress.loopbackIPv4,
      d.port,
    );

    ping(null); // an older build, or another app using the same format
    ping('other/1');
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(replies, isEmpty);
    expect(d.peers, isEmpty);

    ping(kNet);
    for (var i = 0; i < 40 && replies.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(replies.single['n'], kNet);
    expect(d.peers, hasLength(1));
    s.close();
    await d.stop();
  });

  test('DHT of 12 devices: lookup, put, listen and notify', () async {
    final nodes = [for (var i = 0; i < 12; i++) Dht(preferredPort: 0, lan: false)];
    for (final n in nodes) {
      await n.start();
    }
    for (var i = 1; i < nodes.length; i++) {
      await n0Bootstrap(nodes[i], nodes[i - 1]);
    }
    await nodes.first.lookup(nodes.first.id);
    expect(nodes.every((n) => n.peers.isNotEmpty), isTrue);

    final key = randomBytes(20);
    final got = Completer<String>();
    nodes[3].listen(key, (vid, data) {
      if (!got.isCompleted) got.complete(utf8.decode(data));
    });
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final stored = await nodes[9].put(key, utf8b('ding'), vid: 'v1');
    expect(stored, greaterThan(0));
    expect(await within(got.future, 5), 'ding');

    // A late listener still gets values already stored.
    final late = Completer<String>();
    nodes[6].listen(key, (vid, data) => late.isCompleted ? null : late.complete(vid));
    expect(await within(late.future, 5), 'v1');
    for (final n in nodes) {
      await n.stop();
    }
  });

  test('doorbell rings are sealed, chunked and verified', () async {
    final a = await Identity.create('A'), b = await Identity.create('B');
    final sdp = b64(randomBytes(2000));
    final chunks = await buildRing(
      myEdSeed: a.edSeed,
      myEd: a.ed,
      toEd: b.ed,
      toX: b.x,
      msg: {'t': 'offer', 'sdp': sdp},
    );
    expect(chunks.length, greaterThan(1));
    final asm = RingAssembler(b.xSeed, b.x, b.ed);
    Ring? r;
    for (final (_, data) in chunks.reversed) {
      r = await asm.add(data) ?? r;
    }
    expect(r, isNotNull);
    expect(b64(r!.from), a.id);
    expect(r.msg['sdp'], sdp);
    // Someone else cannot open it.
    final c = await Identity.create('C');
    final other = RingAssembler(c.xSeed, c.x, c.ed);
    Ring? r2;
    for (final (_, data) in chunks) {
      r2 = await other.add(data) ?? r2;
    }
    expect(r2, isNull);
    expect(doorbellKey(a.doorbell, 1), isNot(doorbellKey(a.doorbell, 2)));
  });

  test('two phones: invite, hello, ring, chat, restart', () async {
    final tmp = await Directory.systemTemp.createTemp('skibo');
    final va = MemoryVault(), vb = MemoryVault();
    var alice = SkiboNode(Store(Directory('${tmp.path}/a')), va, port: 0, lan: false);
    final bob = SkiboNode(Store(Directory('${tmp.path}/b')), vb, port: 0, lan: false);
    for (final n in [alice, bob]) {
      await n.load();
    }
    await alice.createIdentity('Alice');
    await bob.createIdentity('Bob');
    await alice.start();
    await bob.start();

    final added = alice.events.firstWhere((e) => e.type == 'contact-added');
    final link = await alice.inviteLink();
    final c = await bob.addFromInvite(link);
    expect(c.name, 'Alice');
    final ev = await within(added);
    expect(alice.contacts[ev.cid]!.name, 'Bob');
    await within(
      Future.doWhile(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        return bob.contacts[alice.me!.id]!.addrs.isEmpty;
      }),
    );

    final update = await alice.connectionLink(bob.me!.id);
    expect(update, startsWith('https://masud70.github.io/skibo/connect/#'));
    expect(hasSkiboLink(update), isTrue);
    await expectLater(alice.applyConnectionLink(update), throwsFormatException);
    await expectLater(bob.applyConnectionLink('${update.substring(0, 45)}A'), throwsFormatException);
    expect((await bob.applyConnectionLink('Open $update now')).id, alice.me!.id);
    // The skibo:// form of 1.0.0 still works.
    final old = 'skibo://connect/${update.substring(update.indexOf('#') + 1)}';
    expect((await bob.applyConnectionLink(old)).id, alice.me!.id);
    expect(bob.contacts, hasLength(1));

    // Bob rings Alice's doorbell with a call offer.
    final offer = alice.events.firstWhere((e) => e.type == 'offer');
    expect(await bob.sendRing(alice.me!.id, 'offer', {'sid': 's1', 'sdp': 'v=0 ' * 400}), isTrue);
    final o = await within(offer);
    expect(o.cid, bob.me!.id);
    expect((o.data as Map)['sid'], 's1');

    // Chat, passing envelopes as the data channel would.
    Future<void> deliver(SkiboNode from, SkiboNode to) async {
      for (final env in from.pending(to.me!.id)) {
        final wire = jsonDecode(jsonEncode(env)) as Map<String, dynamic>;
        final id = await to.receive(from.me!.id, wire);
        expect(id, isNotNull);
        await from.ack(to.me!.id, id!);
      }
    }

    await bob.sendText(alice.me!.id, 'Hi Alice, no servers!');
    await alice.sendText(bob.me!.id, 'Hello Bob');
    await deliver(bob, alice);
    await deliver(alice, bob);
    expect((await alice.messages(bob.me!.id)).map((m) => m.text), containsAll(['Hello Bob', 'Hi Alice, no servers!']));
    expect((await bob.messages(alice.me!.id)).firstWhere((m) => m.out).st, 'delivered');

    // Alice restarts: identity, contacts, history and session survive.
    await alice.stop();
    alice = SkiboNode(Store(Directory('${tmp.path}/a')), va, port: 0, lan: false);
    await alice.load();
    expect(alice.me!.name, 'Alice');
    expect(alice.contacts.length, 1);
    expect((await alice.messages(bob.me!.id)).length, 2);
    await alice.start();
    await bob.sendText(alice.me!.id, 'Still there?');
    await deliver(bob, alice);
    expect((await alice.messages(bob.me!.id)).last.text, 'Still there?');
    expect(alice.safetyNumberWith(bob.me!.id), bob.safetyNumberWith(alice.me!.id));

    await alice.stop();
    await bob.stop();
    await tmp.delete(recursive: true);
  });

  test('contacts knock on each other; strangers learn nothing', () async {
    final tmp = await Directory.systemTemp.createTemp('skibo');
    final alice = SkiboNode(Store(Directory('${tmp.path}/a')), MemoryVault(), port: 0, lan: false);
    final bob = SkiboNode(Store(Directory('${tmp.path}/b')), MemoryVault(), port: 0, lan: false);
    for (final (n, name) in [(alice, 'Alice'), (bob, 'Bob')]) {
      await n.load();
      await n.createIdentity(name);
      await n.start();
    }
    final added = alice.events.firstWhere((e) => e.type == 'contact-added');
    await bob.addFromInvite(await alice.inviteLink());
    await within(added);
    final a = alice.me!.id, b = bob.me!.id;

    // Bob only has a dead address for Alice, as when her phone changed
    // network. Alice knows where Bob is and knocks.
    alice.contacts[b]!.addrs = ['127.0.0.1:9', '127.0.0.1:${bob.dht.port}'];
    bob.contacts[a]!.addrs = ['127.0.0.1:9'];
    final reached = bob.events.firstWhere((e) => e.type == 'reach' && e.cid == a);
    expect(await alice.knock(b), isTrue);
    await within(reached);
    // The newest address is one Alice really knocked from (loopback, or
    // this machine's own IPv6 address if it has one).
    expect(bob.contacts[a]!.addrs.first, endsWith(':${alice.dht.port}'));
    // ...so Bob can ring her again.
    final offer = alice.events.firstWhere((e) => e.type == 'offer');
    expect(await bob.sendRing(a, 'offer', {'sid': 's3', 'sdp': 'v=0'}), isTrue);
    expect((await within(offer)).cid, b);

    // A device that is not a contact gets a plain ping reply, nothing more.
    final stranger = Dht(preferredPort: 0, lan: false);
    await stranger.start();
    final r = await stranger.knock('127.0.0.1:${bob.dht.port}', 'AAAAAAAAAAAAAAAA');
    expect(r, isNotNull);
    expect(r!['kn'], isNull);
    expect(await bob.knock('nobody'), isFalse);

    await stranger.stop();
    await alice.stop();
    await bob.stop();
    await tmp.delete(recursive: true);
  });

  test('a second node never shares a busy port', () async {
    // Guards Linux/Android, where Dart's default reuseAddress let a second
    // socket bind the same UDP port and take its packets. macOS refuses anyway.
    final a = Dht(preferredPort: 47901, lan: false), b = Dht(preferredPort: 47901, lan: false);
    await a.start();
    await b.start();
    expect(b.port, isNot(a.port));
    expect(await b.bootstrap(['127.0.0.1:${a.port}']), 1);
    expect(await a.bootstrap(['127.0.0.1:${b.port}']), 1);
    await a.stop();
    await b.stop();
  });

  test('pinned home device carries signaling without routing-table neighbors', () async {
    final home = Dht(preferredPort: 0, lan: false);
    final a = Dht(preferredPort: 0, lan: false);
    final b = Dht(preferredPort: 0, lan: false);
    for (final n in [home, a, b]) {
      await n.start();
      addTearDown(n.stop);
    }
    final addr = '127.0.0.1:${home.port}';
    a.homes.add(addr);
    b.homes.add(addr);
    final key = randomBytes(20);
    final heard = Completer<String>();
    a.listen(key, (_, data) => heard.complete(utf8.decode(data)));
    expect(await b.put(key, utf8b('hello'), vid: 'one'), greaterThan(0));
    expect(await within(heard.future, 3), 'hello');
    expect(a.observed, isNotEmpty);
    a.resetRoutes(networkChanged: true);
    expect(a.observed, isEmpty);
  });

  test('a node whose socket the system closed reopens it and keeps listening', () async {
    // Dart closes a UDP socket after any failed send. Seen on a real phone:
    // the node went deaf until the app restarted.
    final a = Dht(preferredPort: 0, lan: false), b = Dht(preferredPort: 0, lan: false);
    await a.start();
    await b.start();
    expect(await b.bootstrap(['127.0.0.1:${a.port}']), 1);
    final key = Crypto.sha256(utf8b('door'));
    final heard = Completer<String>();
    a.listen(key, (vid, _) => heard.isCompleted ? null : heard.complete(vid));
    await Future<void>.delayed(const Duration(milliseconds: 300));

    final port = a.port;
    a.debugKillSocket();
    await Future<void>.delayed(const Duration(milliseconds: 800));
    expect(a.running, isTrue);
    expect(a.port, port); // same port, so contacts' saved addresses still work
    expect(await b.bootstrap(['127.0.0.1:$port']), 1);
    await b.put(key, utf8b('ding'), vid: 'after');
    expect(await heard.future.timeout(const Duration(seconds: 5)), 'after');

    // Addresses no other device can use are never sent to.
    expect(Dht.sendable(InternetAddress('fe80::1')), isFalse);
    expect(Dht.sendable(InternetAddress('192.0.0.4')), isFalse);
    expect(Dht.sendable(InternetAddress('255.255.255.255')), isFalse);
    expect(Dht.sendable(InternetAddress('::')), isFalse);
    expect(Dht.sendable(InternetAddress('2001:db8::1')), isTrue);
    expect(Dht.sendable(InternetAddress('10.0.0.5')), isTrue);
    await a.stop();
    await b.stop();
  });

  test('a refused send costs one address, not the socket', () async {
    // Seen on a phone whose Wi-Fi had no IPv6 way out: every knock towards a
    // contact's mobile IPv6 address closed the socket again.
    final a = Dht(preferredPort: 0, lan: false), b = Dht(preferredPort: 0, lan: false);
    final lines = <String>[];
    a.log = lines.add;
    await a.start();
    await b.start();
    expect(await a.bootstrap(['127.0.0.1:${b.port}']), 1);
    final key = Crypto.sha256(utf8b('door2'));
    final heard = Completer<String>();
    a.listen(key, (vid, _) => heard.isCompleted ? null : heard.complete(vid));
    await Future<void>.delayed(const Duration(milliseconds: 300));

    a.debugRefuse = (ip) => ip.address == '10.9.9.9'
        ? 113 // host unreachable: a contact's old Wi-Fi address
        : ip.address.startsWith('2001:db8:')
        ? 101
        : null; // no IPv6 route
    int refused() => lines.where((l) => l.startsWith('send refused')).length;
    Future<void> tryAddr(String addr) async {
      unawaited(a.bootstrap([addr]));
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }

    final port = a.port;
    await tryAddr('10.9.9.9:47801');
    expect(refused(), 1);
    expect(a.running, isTrue);
    expect(a.port, port);
    await tryAddr('10.9.9.9:47801'); // skipped now, so no second close
    expect(refused(), 1);
    expect(a.noIpv6Route, isFalse);
    await tryAddr('[2001:db8::1]:47801');
    expect(refused(), 2);
    expect(a.noIpv6Route, isTrue); // shown on the Network screen
    await tryAddr('[2001:db8::2]:47801'); // no IPv6 route: all of IPv6 waits
    expect(refused(), 2);

    // Still hears everything, on the same port.
    await b.put(key, utf8b('ding'), vid: 'still');
    expect(await heard.future.timeout(const Duration(seconds: 5)), 'still');
    expect(lines.where((l) => l.startsWith('socket closed')), isEmpty);

    a.resetRoutes(); // the phone changed network: try those again
    expect(a.noIpv6Route, isFalse);
    await tryAddr('10.9.9.9:47801');
    expect(refused(), 3);
    await a.stop();
    await b.stop();
  });

  test('a lost IPv6 route during a burst does not suppress working IPv4', () async {
    final a = Dht(preferredPort: 0, lan: false);
    final b = Dht(preferredPort: 0, lan: false);
    for (final d in [a, b]) {
      await d.start();
      addTearDown(d.stop);
    }
    final v4 = '127.0.0.1:${b.port}';
    final reopened = Completer<void>();
    a.log = (s) {
      if (s.startsWith('send refused') && !reopened.isCompleted) reopened.complete();
    };
    // The second send to a good LAN destination also fails on the dying
    // socket, before Dart dispatches the closed event for the first send.
    a.debugRefuse = (_) => 101;
    unawaited(a.bootstrap(['[2001:db8::1]:47801', v4]));
    await within(reopened.future, 2);
    a.debugRefuse = null;
    await within(
      Future.doWhile(() async {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        return !a.running;
      }),
      2,
    );
    expect(a.noIpv6Route, isTrue);
    expect(await a.bootstrap([v4]), 1);
  });

  test('a refused IPv6 send is still blamed when IPv4 works in the same burst', () async {
    // A phone with no IPv6 route: the IPv6 send is refused, the IPv4 send
    // right after it still goes out, then Dart closes the socket. Contacts
    // list IPv6 first, so this is the usual order.
    final a = Dht(preferredPort: 0, lan: false);
    final b = Dht(preferredPort: 0, lan: false);
    for (final d in [a, b]) {
      await d.start();
      addTearDown(d.stop);
    }
    final v4 = '127.0.0.1:${b.port}';
    final logs = <String>[];
    a.log = logs.add;
    a.debugRefuse = (ip) => ip.type == InternetAddressType.IPv6 ? 101 : null;
    for (var i = 0; i < 2; i++) {
      await a.bootstrap(['[2001:db8::1]:47801', v4]);
    }
    expect(logs.where((l) => l.startsWith('socket closed by the system')), isEmpty);
    expect(logs.where((l) => l.startsWith('send refused')), hasLength(1));
    expect(a.noIpv6Route, isTrue);
    expect(await a.bootstrap(['[2001:db8::1]:47801', v4]), 1);
  });

  test('an invite still lands when the inviter was offline', () async {
    final tmp = await Directory.systemTemp.createTemp('skibo');
    final home = Dht(preferredPort: 0, lan: false);
    await home.start();
    final homeAddr = '127.0.0.1:${home.port}';
    final va = MemoryVault(), vb = MemoryVault();
    var alice = SkiboNode(Store(Directory('${tmp.path}/a')), va, port: 0, lan: false);
    final bob = SkiboNode(Store(Directory('${tmp.path}/b')), vb, port: 0, lan: false);
    await alice.load();
    await bob.load();
    await alice.createIdentity('Alice');
    await bob.createIdentity('Bob');
    await alice.start();
    final link = await alice.inviteLink();
    await alice.stop(); // Alice's phone is off when Bob opens her link

    await bob.start();
    await bob.addFromInvite(link); // this hello reaches nobody
    expect(bob.isUnconfirmed(alice.me!.id), isTrue);

    // Later both are online through a home device; Bob just rings as usual.
    alice = SkiboNode(Store(Directory('${tmp.path}/a')), va, port: 0, lan: false);
    await alice.load();
    await alice.start();
    expect(alice.contacts, isEmpty);
    await alice.dht.bootstrap([homeAddr]);
    await bob.dht.bootstrap([homeAddr]);
    final added = alice.events.firstWhere((e) => e.type == 'contact-added');
    final offer = alice.events.firstWhere((e) => e.type == 'offer');
    await bob.sendRing(alice.me!.id, 'offer', {'sid': 's2', 'sdp': 'v=0'});
    expect((await within(added)).cid, bob.me!.id);
    expect((await within(offer)).cid, bob.me!.id);
    expect(alice.contacts[bob.me!.id]!.name, 'Bob');
    // Alice's welcome reaches Bob, who stops sending the token.
    await within(
      Future.doWhile(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        return bob.isUnconfirmed(alice.me!.id);
      }),
    );
    await alice.stop();
    await bob.stop();
    await home.stop();
    await tmp.delete(recursive: true);
  });
}

Future<void> n0Bootstrap(Dht n, Dht to) async {
  final ok = await n.bootstrap(['127.0.0.1:${to.port}']);
  expect(ok, 1);
}
