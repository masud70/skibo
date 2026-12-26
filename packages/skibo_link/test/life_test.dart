// What happens to two phones, or to many, in the course of a day.
import 'package:flutter_test/flutter_test.dart';
import 'package:skibo_link/skibo_link.dart';

import 'fake_rtc.dart';
import 'sim.dart';
import 'support.dart';
import 'world.dart';

void main() {
  late World w;
  setUp(() => w = World());
  tearDown(() async {
    final all = [for (final p in w.phones) ...p.log]
      ..sort((a, b) => int.parse(a.split(' ').first) - int.parse(b.split(' ').first));
    printOnFailure(all.join('\n'));
    await w.close();
  });

  Future<void> linked(Phone a, Phone b, {int ms = 5000}) =>
      until(() => a.linkedTo(b) && b.linkedTo(a), what: 'a link ${a.host.name} – ${b.host.name}', ms: ms);

  Future<int> time(Future<void> Function() f) async {
    final s = Stopwatch()..start();
    await f();
    return s.elapsedMilliseconds;
  }

  test('the same Wi-Fi: a direct link; then each phone goes elsewhere, and it comes back', () async {
    final home = Net.home();
    final a = await w.phone('Anna', home), b = await w.phone('Ben', home);
    w.friends([a, b]);
    await Future.wait([a.on(), b.on()]);
    await linked(a, b);
    await until(() => a.status(b).kind == PathKind.sameWifi, what: 'the direct way');

    // Ben leaves the house. What Anna writes meanwhile must arrive.
    await b.move(Net.mobile(ipv6: V6.open), wifi: false);
    final m1 = await a.send(b, 'where are you?');
    var took = await time(() => until(() => a.delivered.contains(m1), what: 'the first message', ms: 6000));
    await linked(a, b);
    expect(a.status(b).kind, PathKind.ipv6);
    // ignore: avoid_print
    print('one moved: a message arrived after ${took / 100} s');

    // Now both are somewhere else at the same moment.
    await Future.wait([a.move(Net.home()), b.move(Net.mobile(), wifi: false)]);
    final m2 = await b.send(a, 'on the train');
    took = await time(() => until(() => b.delivered.contains(m2), what: 'the second message', ms: 6000));
    await linked(a, b);
    expect(b.status(a).kind, PathKind.ipv4);
    // ignore: avoid_print
    print('both moved: a message arrived after ${took / 100} s');
    expect([for (final g in a.got) g.$3['x']], ['on the train']);
    expect([for (final g in b.got) g.$3['x']], ['where are you?']);
  });

  // Everything a phone sends or gets takes a second or two there and back.
  for (final (slow, limit) in [(0.5, 15), (1.0, 25)]) {
    test('weak mobile data, ${(slow * 2).round()} s for every answer: a link and messages all the same', () async {
      final a = await w.phone('Anna', Net.home()), b = await w.phone('Ben', Net.mobile(ipv6: V6.open)..slow = slow);
      w.friends([a, b]);
      await Future.wait([a.on(), b.on(wifi: false)]);
      final m = await a.send(b, 'are you there?');
      final got = await time(() => until(() => a.delivered.contains(m), what: 'the message', ms: limit * 100));
      final link = await time(() => linked(a, b, ms: limit * 100));
      // ignore: avoid_print
      print('$slow: a message arrived after ${got / 100} s, the link ${link / 100} s later');
      // It holds, and carries messages both ways.
      await ms(1500);
      // One link each, never lost or made again. While its answer is awaited,
      // which takes long here, it says "connecting" now and then.
      for (final p in [a, b]) {
        expect(p.log.where((l) => l.contains('linked to ') || l.endsWith(' lost')), hasLength(1));
      }
      await linked(a, b);
      final back = await b.send(a, 'yes');
      await until(() => b.delivered.contains(back), what: 'the answer', ms: 1500);
    });
  }

  test('a phone that is off: messages wait in the phone book, and it finds them', () async {
    final a = await w.phone('Anna', Net.home()), b = await w.phone('Ben', Net.home());
    w.friends([a, b]);
    await a.on();
    final m = await a.send(b, 'call me when you are up');
    expect(a.status(b).phase, LinkPhase.connecting);
    await until(() => a.sent.contains(m), what: 'the message to be left', ms: 4000);
    await until(() => a.status(b).phase == LinkPhase.messagesOnly, what: 'the status', ms: 3000);
    final next = a.status(b).nextTry!.difference(DateTime.now()).inMilliseconds / 100;
    expect(next, inInclusiveRange(40, 95), reason: 'the next try, in seconds');
    expect(a.status(b).canCall, isFalse);
    expect(a.delivered, isEmpty);
    // Anna goes away too. Hours of a day later Ben turns his phone on.
    await a.link.stop();
    await b.on();
    await until(() => b.got.isNotEmpty, what: 'the message', ms: 4000);
    expect(b.got.single.$3['x'], 'call me when you are up');
  });

  test('nothing gets out: offline, with the time of the next try', () async {
    final a = await w.phone('Anna', Net.blocked()), b = await w.phone('Ben', Net.home());
    w.friends([a, b]);
    await a.on();
    await until(() => a.status(b).phase == LinkPhase.offline && a.status(b).nextTry != null, what: 'offline');
    final m = await a.send(b, 'anyone there?');
    await ms(3500);
    expect(a.sent, isNot(contains(m)));
    // The network gets better: at once, without waiting for the next try.
    await b.on();
    await a.move(Net.home());
    await until(() => a.delivered.contains(m), what: 'delivery');
  });

  test('a contact at home keeps messages for a phone that is off', () async {
    final a = await w.phone('Anna', Net.mobile()), b = await w.phone('Ben', Net.mobile());
    final c = await w.phone('Cleo', Net.home());
    w.friends([a, b, c]);
    await Future.wait([a.on(wifi: false), b.on(wifi: false), c.on()]);
    await Future.wait([linked(a, c), linked(b, c)]);
    await until(() => a.link.helpers.forContact(b.id).isNotEmpty, what: 'Cleo to know that they know each other');
    expect(a.link.helpers.forContact(c.id), isEmpty);
    await b.link.stop();
    await until(() => !c.linkedTo(b), what: 'Ben to be gone', ms: 8000);
    // Far too long for the phone book.
    final m = await a.send(b, 'long ' * 3000);
    await until(() => a.sent.contains(m), what: 'Cleo to take it', ms: 8000);
    expect(c.link.keptPages, 1);
    expect(c.got, isEmpty);
  });

  test('a call through a contact\'s phone: one at a time, and only while it helps', () async {
    final a = await w.phone('Anna', Net.mobile()), b = await w.phone('Ben', Net.mobile());
    final d = await w.phone('Dora', Net.mobile()), e = await w.phone('Emil', Net.mobile());
    final c = await w.phone('Cleo', Net.home());
    w.friends([a, b, c]);
    w.friends([d, e, c]);
    await c.on();
    await Future.wait([for (final p in [a, b, d, e]) p.on(wifi: false)]);
    await Future.wait([linked(a, b), linked(d, e)]);
    expect((a.status(b).kind, a.status(b).via), (PathKind.contact, c.id));
    expect(c.link.lanes, 2);
    expect(await a.link.helpers.lane(b.id, true), isTrue);
    expect(await d.link.helpers.lane(e.id, true), isFalse);
    expect(await a.link.helpers.lane(b.id, false), isTrue);
    expect(await d.link.helpers.lane(e.id, true), isTrue);
    // Strangers to each other are not brought together, whatever they ask.
    a.host.meet(d.host);
    await a.link.contactsChanged(d.id);
    await ms(300);
    expect(a.link.helpers.forContact(d.id), isEmpty);
    // Cleo's battery runs low.
    c.link.setPower(percent: 20, charging: false);
    await until(() => c.link.lanes == 0, what: 'Cleo to stop');
    await until(() => !a.linkedTo(b), what: 'the link to end', ms: 4000);
    expect(a.linkedTo(c), isTrue);
  });

  test('someone new with my invite, far away', () async {
    final a = await w.phone('Anna', Net.home()), b = await w.phone('Ben', Net.mobile());
    await Future.wait([a.on(), b.on(wifi: false)]);
    await ms(200);
    await b.add(a);
    await until(() => a.host.people.containsKey(b.id), what: 'the hello');
    await linked(a, b);
    await until(() => b.host.people[a.id]!.token == null, what: 'the welcome');
    // With a guessed secret nothing happens.
    final x = await w.phone('Xaver', Net.home());
    await x.on();
    x.host.meet(a.host).token = newId(9);
    await x.link.contactsChanged(a.id);
    await x.link.sendRing(a.id, 'hello', {'tok': newId(9)});
    await ms(2500);
    expect(a.host.people.containsKey(x.id), isFalse);
    expect(x.linkedTo(a), isFalse);
  });

  test('someone with my invite says that they are Ben; then the real Ben comes', () async {
    final a = await w.phone('Anna', Net.home()), b = await w.phone('Ben', Net.home());
    final m = await w.phone('Mallory', Net.home());
    final evil = m.host.me;
    m.host.me = LinkIdentity(edSeed: evil.edSeed, ed: b.host.me.ed, xSeed: evil.xSeed, x: evil.x, bell: evil.bell);
    await Future.wait([a.on(), b.on(), m.on()]);
    await ms(200);
    // At the same moment, and Mallory again and again.
    await Future.wait([m.add(a), b.add(a)]);
    for (var i = 0; i < 6; i++) {
      await ms(150);
      m.link.retry(a.id);
    }
    await until(() => a.host.people.containsKey(b.id), what: 'the real one');
    await linked(a, b);
    await until(() => a.rung.any((r) => r.$1 == 'hello'), what: 'the hello');
    expect([for (final r in a.rung) if (r.$1 == 'hello') r.$2['by']], everyElement('Ben'));
    final id = await a.send(b, 'is it you?');
    await until(() => a.delivered.contains(id), what: 'the message');
    expect(b.got.single.$3['x'], 'is it you?');
    expect(m.got, isEmpty);
    expect(m.linkedTo(a), isFalse);
  });

  test('someone blocked: no answer, no link, no mail', () async {
    final a = await w.phone('Anna', Net.home()), b = await w.phone('Ben', Net.home());
    w.friends([a, b]);
    a.host.people[b.id]!.blocked = true;
    await Future.wait([a.on(), b.on()]);
    await b.send(a, 'why?');
    await ms(3500);
    expect(a.got, isEmpty);
    expect(b.linkedTo(a), isFalse);
    expect(b.delivered, isEmpty);
    a.host.people[b.id]!.blocked = false;
    await a.link.contactsChanged(b.id);
    await linked(a, b);
  });

  test('many contacts: a few links, the others within a moment', () async {
    final a = await w.phone('Anna', Net.home());
    a.link.finder.maxOpen = 5;
    final all = [for (var i = 0; i < 9; i++) await w.phone('P$i', i.isEven ? Net.home() : Net.mobile(ipv6: V6.open))];
    for (final (i, p) in all.indexed) {
      w.friends([a, p]);
      a.host.people[p.id]!.lastActive = 1000 - i;
    }
    for (var i = 0; i < 60; i++) {
      a.host.meet(await TestHost.create('Q$i')).lastActive = 500 - i; // never there
    }
    await Future.wait([a.on(), for (final p in all) p.on()]);
    await ms(3000);
    final open = [for (final p in all) if (a.linkedTo(p)) p];
    expect(open.length, lessThanOrEqualTo(5));
    for (final p in all.take(5)) {
      expect(a.linkedTo(p), isTrue, reason: '${p.host.name} is among the five I wrote to last');
    }
    expect(a.status(all[8]).phase, isNot(LinkPhase.active));
    // Attempts do not pile up: at most four at a time.
    final trying = [for (final p in a.host.people.keys) if (a.link.finder.connecting(p)) p];
    expect(trying.length, lessThanOrEqualTo(4));
    // A message to one of the others arrives in about a second or two.
    final took = await time(() async {
      final m = await a.send(all[8], 'hi, long time no see');
      await until(() => a.delivered.contains(m), what: 'the message to the ninth');
    });
    // ignore: avoid_print
    print('a contact without a link: a message arrived after ${took / 100} s; ${FakePeer.alive} connections in all');
  });

  test('no way between two phones: a talk by mail, and what can wait goes along', () async {
    final a = await w.phone('Anna', Net.mobile()), b = await w.phone('Ben', Net.mobile());
    w.friends([a, b]);
    await Future.wait([a.on(wifi: false), b.on(wifi: false)]);
    final m = await a.send(b, 'are you coming?');
    await until(() => a.delivered.contains(m), what: 'the message and word of it', ms: 6000);
    expect(a.status(b).canCall, isFalse);
    // Ben reads it later. That starts nothing, but Anna is still listening.
    await ms(500);
    await b.link.sendRing(a.id, 'seen', {'ids': [m]}, id: 'seen-1', quiet: true);
    await until(() => a.rung.any((r) => r.$1 == 'seen'), what: 'word that he read it', ms: 4000);
    expect(a.rung.last.$2['ids'], [m]);
    await until(() => b.delivered.contains('seen-1'), what: 'word of that', ms: 6000);
  });

  test('what can wait is left for a phone that is off, with the next attempt', () async {
    final a = await w.phone('Anna', Net.home()), b = await w.phone('Ben', Net.home());
    w.friends([a, b]);
    await a.on();
    await a.link.sendRing(b.id, 'card', {'n': 'Anna B.'}, id: 'card-1', quiet: true);
    await ms(2500);
    await a.link.stop();
    await b.on();
    await until(() => b.rung.any((r) => r.$1 == 'card'), what: 'the card', ms: 5000);
  });

  test('no phone book anywhere: a word sent by hand brings two phones together', () async {
    await w.close();
    w = World(members: 0);
    final home = Net.home();
    final a = await w.phone('Anna', home), b = await w.phone('Ben', home);
    a.host.meet(b.host, addrs: ['${b.at.v4}:$kPort']);
    b.host.meet(a.host, addrs: ['${a.at.v4}:$kPort']);
    await Future.wait([a.on(), b.on()]);
    await linked(a, b);
    await Future.wait([a.move(Net.mobile(ipv6: V6.replies), wifi: false), b.move(Net.home())]);
    await until(() => !a.linkedTo(b) && !b.linkedTo(a), what: 'the link to break', ms: 4000);
    await ms(1000);
    expect(a.linkedTo(b), isFalse);
    final forB = (await a.link.introduction(b.id))!, forA = (await b.link.introduction(a.id))!;
    // Only the one it was made for can read it.
    expect(await a.link.readIntroduction(forB), isNull);
    expect(await a.link.readIntroduction('${forA.substring(0, 40)}AAAA'), isNull);
    final fromA = (await b.link.readIntroduction(forB))!, fromB = (await a.link.readIntroduction(forA))!;
    expect((b64(fromA.from), b64(fromB.from)), (a.id, b.id));
    b.link.introduced(fromA);
    a.link.introduced(fromB);
    await linked(a, b);
  });

  test('too many links: the one whose chat is open over there stays', () async {
    final a = await w.phone('Anna', Net.home());
    a.link.finder.maxOpen = 2;
    final all = [for (var i = 0; i < 4; i++) await w.phone('P$i', Net.home())];
    for (final (i, p) in all.indexed) {
      w.friends([a, p]);
      a.host.people[p.id]!.lastActive = 1000 - i;
    }
    await Future.wait([a.on(), for (final p in all.take(3)) p.on()]);
    await Future.wait([linked(a, all[0]), linked(a, all[1])]);
    // The one Anna wrote to longest ago looks at their chat.
    all[3].link.openChat = a.id;
    await all[3].on();
    await linked(a, all[3]);
    for (var i = 0; i < 12; i++) {
      await ms(500);
      expect(all[3].linkedTo(a), isTrue, reason: 'after ${i * 5} s');
    }
    expect([for (final p in all) if (a.linkedTo(p)) p.host.name], hasLength(lessThanOrEqualTo(2)));
    // Nobody came and went meanwhile: each had one link, or none.
    int links(Phone p) => p.log.where((l) => l.contains('linked to Anna')).length;
    expect([for (final p in all) links(p)], everyElement(lessThanOrEqualTo(2)));
    // A message to one at rest, and it is there again.
    final resting = all.firstWhere((p) => p != all[3] && !a.linkedTo(p));
    if (resting != all[3]) await resting.on();
    final m = await a.send(resting, 'still there?');
    await until(() => a.delivered.contains(m), what: 'the message');
  });
}
