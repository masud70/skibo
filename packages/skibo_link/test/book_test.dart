import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:skibo_link/core.dart';
import 'package:skibo_link/src/book.dart';
import 'package:skibo_link/src/spot.dart';

import 'sim.dart';

/// Which of two IDs is nearer to a place in the phone book.
int nearer(List<int> to, List<int> a, List<int> b) {
  for (var i = 0; i < 20; i++) {
    final d = (a[i] ^ to[i]) - (b[i] ^ to[i]);
    if (d != 0) return d;
  }
  return 0;
}

void main() {
  late Sim sim;
  Future<Book> phone(int n, LinkTimes t, List<SimMember> knows, {Net? at}) async {
    final d = Door(preferredPort: 0);
    sim.add(Host('phone $n', n, at ?? Net.home()), d);
    await d.open();
    addTearDown(d.close);
    final b = Book(d, t, members: [for (final m in knows) Member(m.id, m.ip, m.port)]);
    addTearDown(b.stop);
    return b;
  }

  test('a fresh install shares bootstrap lookups and only asks public routers', () async {
    const t = LinkTimes(0.1);
    sim = Sim(t)..members(40, gone: 0);
    final d = Door(preferredPort: 0);
    sim.add(Host('new', 5, Net.home()), d);
    await d.open();
    addTearDown(d.close);
    final names = <String>[];
    final b = Book(
      d,
      t,
      resolve: (name) async {
        names.add(name);
        if (name == 'dht.libtorrent.org') throw const SocketException('DNS offline');
        return [InternetAddress.loopbackIPv4, sim.book.values.first.ip];
      },
    );
    addTearDown(b.stop);
    final results = await Future.wait([b.lookup(randomBytes(20)), b.lookup(randomBytes(20))]);
    expect(results, everyElement(hasLength(8)));
    expect(names, hasLength(3));
    expect(names, everyElement(predicate<String>((s) => InternetAddress.tryParse(s) == null)));
    expect(sim.dropped, 0);
    await b.lookup(randomBytes(20));
    expect(names, hasLength(3));
  });

  test('blocked bootstrap switches to mail, then recovers after a network change', () async {
    const t = LinkTimes(0.1);
    sim = Sim(t)..members(40, gone: 0);
    final d = Door(preferredPort: 0);
    sim.add(Host('new', 5, Net.home()), d);
    await d.open();
    addTearDown(d.close);
    var offline = true;
    final b = Book(d, t, resolve: (_) async => offline ? [] : [sim.book.values.first.ip]);
    addTearDown(b.stop);
    expect(await b.lookup(randomBytes(20)), isEmpty);
    expect(b.works, isFalse);
    offline = false;
    b.networkChanged();
    expect(b.works, isNull);
    expect(await b.lookup(randomBytes(20)), hasLength(8));
    expect(b.works, isTrue);
  });

  test('a full cache of silent members cannot hide fresh bootstrap referrals', () async {
    const t = LinkTimes(0.1);
    sim = Sim(t)..members(240, gone: 0);
    final d = Door(preferredPort: 0);
    sim.add(Host('returning', 5, Net.home()), d);
    await d.open();
    addTearDown(d.close);
    final stale = sim.book.values.take(200).toList();
    final live = sim.book.values.skip(200).toList();
    for (final m in stale) {
      m.alive = false;
    }
    for (final m in live) {
      m.others = live;
    }
    final b = Book(
      d,
      t,
      members: [for (final m in stale) Member(m.id, m.ip, m.port)..good = DateTime(2024)],
      resolve: (_) async => [live.first.ip],
    );
    addTearDown(b.stop);
    final results = await Future.wait([b.lookup(randomBytes(20)), b.lookup(randomBytes(20))]);
    expect(results, everyElement(hasLength(8)));
    expect(b.works, isTrue);
  });

  test('unsigned, altered or misdirected values cannot advance a writer', () async {
    const t = LinkTimes(0.2);
    sim = Sim(t)..members(8, gone: 0);
    final b = await phone(5, t, sim.book.values.toList());
    final place = await NotePlace.of(randomBytes(32)), w = Spot(place);
    await w.ask(b);
    final value = randomBytes(728);
    await w.write(b, 7, value);
    final target = hex(place.target), nodes = sim.book.values.toList();
    final (key, seq, sig, v) = nodes.first.notes[target]!;
    nodes[0].notes[target] = (key, seq, randomBytes(64), v);
    nodes[1].notes[target] = (key, seq, sig, randomBytes(728));
    nodes[2].notes[target] = (key, 9999999, sig, v);
    nodes[3].notes[target] = (randomBytes(32), seq, sig, v);
    final got = await b.ask(w.members, place.target, need: 8);
    expect(got.where((r) => r.value != null), hasLength(4));
    expect(got.where((r) => r.seq != null).map((r) => r.seq), everyElement(7));
    expect((await b.ask(w.members, randomBytes(20))).every((r) => r.value == null), isTrue);
  });

  test('two phones find the same members, though a third is silent and nobody knows everyone', () async {
    const t = LinkTimes(0.2);
    sim = Sim(t)..members(400, gone: 0.35);
    final all = sim.book.values.toList(), rng = Random(5);
    for (final m in all) {
      final by = [...all]..sort((a, b) => nearer(m.id, a.id, b.id));
      m.others = [...by.skip(1).take(16), for (var i = 0; i < 24; i++) all[rng.nextInt(all.length)]];
    }
    final writer = await phone(5, t, all.sublist(0, 24)), reader = await phone(6, t, all.sublist(200, 224));
    final same = <int>[];
    for (var i = 0; i < 12; i++) {
      final place = await NotePlace.of(randomBytes(32)), w = Spot(place), r = Spot(place);
      await w.ask(writer);
      expect(await w.write(writer, w.next, randomBytes(728), alone: true), greaterThanOrEqualTo(5));
      await r.ask(reader);
      same.add(r.members.where((m) => w.members.any((x) => x.key == m.key)).length);
    }
    same.sort();
    expect(same.first, greaterThanOrEqualTo(4), reason: '$same');
    expect(same[6], greaterThanOrEqualTo(7), reason: '$same');
  });

  test('silent members hold nobody up, and the first copy of a note counts', () async {
    const t = LinkTimes(0.5);
    sim = Sim(t)..members(60, gone: 0);
    final place = await NotePlace.of(randomBytes(32));
    final by = sim.book.values.toList()..sort((a, b) => nearer(place.target, a.id, b.id));
    final w = Spot(place), writer = await phone(5, t, by.sublist(14, 40));
    // The nearest fourteen are gone, and nobody has noticed yet.
    for (final m in by.take(14)) {
      m.alive = false;
    }
    await w.ask(writer);
    expect(await w.write(writer, w.next, randomBytes(728), alone: true), 8);

    final reader = await phone(6, t, by), sw = Stopwatch()..start();
    int? first;
    await Spot(place).ask(reader, early: (_) => first ??= sw.elapsedMilliseconds);
    final whole = sw.elapsedMilliseconds;
    // In real seconds: silence is only certain after 1.5.
    expect(first! / t.scale, lessThan(1200), reason: 'first copy after $first of $whole ms');
    expect(first!, lessThan(whole));
  });

  test('weak mobile data: answers take two seconds, and it still finds the same members', () async {
    const t = LinkTimes(0.1);
    sim = Sim(t)..members(300, gone: 0);
    final all = sim.book.values.toList();
    final writer = await phone(5, t, all.sublist(0, 24));
    final reader = await phone(6, t, all.sublist(100, 124), at: Net.mobile()..slow = 1);
    final same = <int>[];
    for (var i = 0; i < 6; i++) {
      final place = await NotePlace.of(randomBytes(32)), w = Spot(place), r = Spot(place);
      await w.ask(writer);
      expect(await w.write(writer, w.next, randomBytes(728), alone: true), greaterThanOrEqualTo(5));
      expect((await r.ask(reader)).where((x) => x.value != null), isNotEmpty);
      same.add(r.members.where((m) => w.members.any((x) => x.key == m.key)).length);
    }
    expect(same.reduce(min), greaterThanOrEqualTo(7), reason: '$same');
    expect(reader.works, isTrue);
  });

  test('the phone freezes the app for a moment: that is not the members\' silence', () async {
    const t = LinkTimes(0.2);
    sim = Sim(t)..members(200, gone: 0);
    final all = sim.book.values.toList();
    for (var i = 0; i < 6; i++) {
      final b = await phone(5 + i, t, all.sublist(i * 30, i * 30 + 24)), target = randomBytes(20);
      final by = [...all]..sort((a, b) => nearer(target, a.id, b.id));
      // Longer than anyone waits for an answer, in the middle of the search.
      Timer(t.s(0.12), () => sleep(t.s(1.4)));
      final got = await b.lookup(target);
      expect(
        {for (final r in got) r.member.port == 6881 ? r.member.ip.address : ''},
        {for (final m in by.take(8)) m.ip.address},
      );
    }
  });
}
