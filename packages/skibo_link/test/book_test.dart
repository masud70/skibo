import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:skibo_link/core.dart';
import 'package:skibo_link/src/book.dart';
import 'package:skibo_link/src/spot.dart';
import 'package:skibo_link/src/starters.dart';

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
  test('the starter list is whole: ordinary public addresses from many networks', () {
    final all = Member.unpackAll(kStarters);
    expect(all.length, greaterThan(100));
    expect({for (final m in all) m.key}, hasLength(all.length));
    final corners = <String, int>{};
    for (final m in all) {
      final c = m.ip.rawAddress.take(2).join('.');
      corners[c] = (corners[c] ?? 0) + 1;
    }
    expect(corners.values.reduce(max), lessThanOrEqualTo(2));
  });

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
      expect({for (final r in got) r.member.port == 6881 ? r.member.ip.address : ''}, {for (final m in by.take(8)) m.ip.address});
    }
  });
}
