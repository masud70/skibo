// The phone book, the doorbell and mail, over a pretend internet.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:skibo_link/core.dart';
import 'package:skibo_link/src/bell.dart';
import 'package:skibo_link/src/book.dart';
import 'package:skibo_link/src/host.dart';
import 'package:skibo_link/src/mail.dart';
import 'package:skibo_link/src/note.dart';
import 'package:skibo_link/src/pairs.dart';
import 'package:skibo_link/src/seen.dart';

import 'sim.dart';
import 'support.dart';

/// A phone with the lower layers only.
class Phone {
  final Sim sim;
  final TestHost host;
  final Host at;
  final door = Door(preferredPort: 0);
  late final SeenAs seen = SeenAs(sim.t);
  late final Book book = Book(door, sim.t, members: sim.starters);
  late final Pairs pairs = Pairs(host);
  late final Bell bell = Bell(host: host, pairs: pairs, book: book, t: sim.t, here: here);
  late final Mail mail = Mail(pairs: pairs, book: book, t: sim.t);
  final lines = <(String, Line)>[], newLines = <NewLine>[];
  final got = <(String, MailItem)>[], sent = <String>[], delivered = <String>[];
  Phone(this.sim, this.host, this.at);

  static Future<Phone> make(Sim sim, String name, int n, Net net) async {
    final p = Phone(sim, await TestHost.create(name), Host(name, n, net));
    sim.add(p.at, p.door);
    await p.door.open();
    p.book.onSeenAs = p.seen.add;
    p.bell
      ..onLine = ((pair, line) {
        p.lines.add((pair.id, line));
        if (line.hasMail) unawaited(p.mail.check(pair.id));
      })
      ..onNewLine = p.newLines.add;
    p.mail
      ..onItem = ((from, item) async {
        if (!p.got.any((g) => g.$2.id == item.id)) p.got.add((from, item));
        return true;
      })
      ..onSent = ((to, i) => p.sent.add(i.id))
      ..onDelivered = ((to, i) => p.delivered.add(i.id))
      ..ring = ((to) {
        final c = p.host.people[to]!;
        return p.bell.ring(c, Line(Line.mail, now, p.here()), token: c.token);
      });
    return p;
  }

  static int get now => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  Whereabouts here() => Whereabouts(
    v6: [if (at.v6 != null) (InternetAddress(at.v6!), kPort)],
    v4: seen.ip,
    ports: seen.ports,
    strict: seen.strict,
    lan: (InternetAddress(at.v4!), kPort),
  );

  void stop() {
    bell.stop();
    mail.stop();
    book.stop();
    door.close();
  }
}

void main() {
  const t = LinkTimes(0.1);
  late Sim sim;
  final phones = <Phone>[];
  setUp(() => sim = Sim(t)..members(60));
  tearDown(() {
    for (final p in phones) {
      p.stop();
    }
    phones.clear();
  });

  Future<Phone> phone(String name, {Net? net}) async {
    final p = await Phone.make(sim, name, 5 + phones.length, net ?? Net.home());
    phones.add(p);
    return p;
  }

  Future<void> friends(List<Phone> all) async {
    for (final a in all) {
      for (final b in all) {
        if (a != b) a.host.meet(b.host);
      }
    }
    for (final a in all) {
      await a.pairs.prepare();
    }
  }

  test('small JSON gets smaller, and comes back the same', () {
    final id = newId(), sealed = b64(randomBytes(200));
    final v = {
      'n': 1766480000,
      'neg': -5,
      'x': 1.5,
      'yes': true,
      'no': false,
      'none': null,
      'a': [id, 'hello', 'Größe', '', 'a-b_c'],
      'm': [
        [
          id,
          'm',
          {'c': sealed, 'n': 0},
        ],
      ],
    };
    final p = pack(v);
    expect(unpack(p), v);
    // Words that look like base64 and are none: names, and kinds of rings.
    for (final word in ['Aleksander', 'strand-seen', 'delete-message', 'group-state', 'ABCDEFGHIJ', 'ABCDEFGHIJK']) {
      expect(unpack(pack({'k': word})), {'k': word});
    }
    expect(p.length, lessThan(330));
    for (var i = 0; i < p.length; i++) {
      expect(() => unpack(p.sublist(0, i)), throwsFormatException);
    }
    expect(() => unpack(Uint8List.fromList([5 << 5 | 1, 0, 0])), throwsFormatException);
    expect(() => unpack(Uint8List.fromList(List.filled(40, 4 << 5 | 1))), throwsFormatException);
  });

  test('how the network sees this phone: one port, or a strict one', () {
    final s = SeenAs(t);
    InternetAddress by(int i) => InternetAddress('51.15.0.$i');
    final me = InternetAddress('81.2.0.9');
    expect((s.ip, s.strict), (null, false));
    expect(s.ports, isEmpty);
    for (var i = 1; i < 6; i++) {
      s.add(by(i), me, 47801);
    }
    s.add(by(9), InternetAddress('10.0.0.4'), 47801); // a private address says nothing
    expect((s.ip, s.strict), (me, false));
    expect(s.ports, [47801]);
    s.clear();
    for (var i = 1; i < 6; i++) {
      s.add(by(i), me, 6400 + i);
    }
    expect((s.ip, s.strict), (me, true));
    expect(s.ports, [6401, 6402, 6403, 6404, 6405]);
    expect(Whereabouts(v4: me, ports: s.ports, strict: true).groups, [100]);
    expect(Whereabouts(v4: me, ports: const [6400, 7000, 8000], strict: true).groups, isEmpty);
  });

  test('sparse reports preserve strict classification but expire old port hints', () async {
    final s = SeenAs(const LinkTimes(0.001)), me = InternetAddress('81.2.0.9');
    InternetAddress by(int i) => InternetAddress('51.15.0.$i');
    for (var i = 1; i <= 5; i++) {
      s.add(by(i), me, 6400 + i);
    }
    expect(s.strict, isTrue);
    await ms(210);
    s.add(by(1), me, 6490);
    expect(s.strict, isTrue);
    expect(s.ports, isEmpty);
    s.clear();
    expect(s.ip, isNull);
  });

  test('one noisy observer cannot change the published address or NAT type', () {
    final s = SeenAs(t), me = InternetAddress('81.2.0.9');
    InternetAddress by(int i) => InternetAddress('51.15.0.$i');
    for (var i = 1; i <= 5; i++) {
      s.add(by(i), me, kPort);
    }
    for (var i = 0; i < 120; i++) {
      s.add(by(6), InternetAddress('81.2.0.8'), kPort + i);
    }
    expect(s.ip, me);
    expect(s.strict, isFalse);
    s.add(by(6), me, kPort + 1);
    expect(s.strict, isFalse);
    expect(s.ports, [kPort]);
    s.clear();
    expect(s.ip, isNull);
  });

  test('missing conditional sequence and one lost replica cause no new writes', () async {
    final a = await phone('Anna');
    await a.bell.publish();
    int writes() => sim.book.values.fold(0, (n, m) => n + m.puts);
    final before = writes();
    for (final m in sim.book.values) {
      m.omitUnchanged = true;
    }
    sim.book.values.firstWhere((m) => m.notes.isNotEmpty).notes.clear();
    for (var i = 0; i < 5; i++) {
      await a.bell.look();
    }
    await ms(200);
    expect(writes(), before);
  });

  test('a ringer leaves old lines removed by the owner out of a new note', () async {
    final a = await phone('Anna'), b = await phone('Ben'), c = await phone('Cleo');
    await friends([a, b, c]);
    await a.bell.publish();
    final secret = a.host.me.bell;
    final box = await NoteBox.of(secret, NoteBox.dayOf(secret, DateTime.now()));
    final target = hex(box.place.target);
    final holders = sim.book.values.where((m) => m.notes.containsKey(target)).toList();
    await c.bell.ring(c.host.people[a.host.id]!, Line(Line.meet, Phone.now, c.here()));
    await ms(250);
    final stale = holders.first.notes[target]!;
    await a.bell.look();
    await ms(6200);
    await a.bell.publish();
    // One replica is still showing the consumed line. The others have
    // the owner's sweep. A different contact must use the newest version.
    holders.first.notes[target] = stale;
    final anna = b.host.people[a.host.id]!;
    await b.bell.read(anna);
    expect(await b.bell.ring(anna, Line(Line.meet, Phone.now, b.here())), isTrue);
    await ms(300);
    final latest = holders.map((m) => m.notes[target]!).reduce((x, y) => x.$2 > y.$2 ? x : y);
    expect((await box.open(latest.$4, latest.$2))!.used, hasLength(1));
  });

  test('a phone writes where it is; its contacts read it', () async {
    final a = await phone('Anna'), b = await phone('Ben', net: Net.mobile());
    await friends([a, b]);
    expect(await a.bell.publish(), isTrue);
    expect(a.bell.copies, greaterThanOrEqualTo(5));
    final own = (await b.bell.read(b.host.people[a.host.id]!))!;
    expect(own.at.v6.single.$1.address, a.at.v6);
    expect((own.at.v4?.address, own.at.strict), (a.at.net.v4Public, false));
    expect(own.at.ports, [kPort]);
    expect(await b.bell.publish(), isTrue);
    final his = (await a.bell.read(a.host.people[b.host.id]!))!;
    expect(his.at.v6, isEmpty);
    expect(his.at.strict, isTrue);
    expect(his.at.groups, hasLength(1));
    expect(his.at.ports.length, greaterThan(3));
    // Someone who is not a contact finds nothing they can read.
    final c = await phone('Carl');
    expect(await c.bell.read(c.host.meet(await TestHost.create('Nobody'))), isNull);
  });

  test('a contact rings; two at once are both heard', () async {
    final a = await phone('Anna'), b = await phone('Ben'), c = await phone('Cleo');
    await friends([a, b, c]);
    await a.bell.publish();
    for (var round = 0; round < 4; round++) {
      a.lines.clear();
      final before = Phone.now;
      while (Phone.now == before) {
        await ms(20); // lines count seconds
      }
      final rang = await Future.wait([
        b.bell.ring(b.host.people[a.host.id]!, Line(Line.meet, Phone.now, b.here())),
        c.bell.ring(c.host.people[a.host.id]!, Line(Line.call | Line.meet, Phone.now, c.here())),
      ]);
      expect(rang, [true, true]);
      for (var i = 0; i < 40 && a.lines.length < 2; i++) {
        await a.bell.look();
        await ms(50);
      }
      expect({for (final l in a.lines) l.$1}, {b.host.id, c.host.id}, reason: 'round $round');
      expect(a.lines.firstWhere((l) => l.$1 == c.host.id).$2.wantsCall, isTrue);
    }
    // A line that was heard is not heard again, not even after a new note.
    a.lines.clear();
    await a.bell.publish();
    await a.bell.look();
    expect(a.lines, isEmpty);
  });

  test('ringing twice in a row: the second line stays, and they do not fight', () async {
    final a = await phone('Anna'), b = await phone('Ben');
    await friends([a, b]);
    await a.bell.publish();
    final anna = b.host.people[a.host.id]!, log = <String>[];
    b.bell.log = log.add;
    for (var round = 0; round < 3; round++) {
      a.lines.clear();
      log.clear();
      await b.bell.ring(anna, Line(Line.meet, Phone.now, b.here()));
      await Future<void>.delayed(t.s(0.7));
      await b.bell.ring(anna, Line(Line.meet | Line.mail, Phone.now, b.here()));
      await Future<void>.delayed(t.s(5)); // both would have looked again
      await a.bell.look();
      expect([for (final l in a.lines) l.$2.hasMail], [true]);
      expect(log.where((l) => l.startsWith('someone')), isEmpty);
    }
  });

  test('someone rings while I write down where I am: the ring is not lost', () async {
    // Anna's mobile data is weak: between reading and writing her note, others
    // have time to write there.
    final a = await phone('Anna', net: Net.mobile()..slow = 1), b = await phone('Ben');
    await friends([a, b]);
    await a.bell.publish();
    for (final wait in [0.4, 1.0, 1.6, 2.2, 2.8, 3.4]) {
      a.lines.clear();
      final writing = a.bell.publish();
      await Future<void>.delayed(t.s(wait));
      expect(await b.bell.ring(b.host.people[a.host.id]!, Line(Line.meet, Phone.now, b.here())), isTrue);
      await writing;
      await Future<void>.delayed(t.s(4)); // Ben's own look is over
      for (var i = 0; i < 4 && a.lines.isEmpty; i++) {
        await a.bell.look();
      }
      expect(a.lines, isNotEmpty, reason: 'Ben rang after $wait s');
    }
  });

  test('members forget: the note is written again', () async {
    final a = await phone('Anna'), b = await phone('Ben');
    await friends([a, b]);
    await a.bell.publish();
    for (final m in sim.book.values) {
      m.notes.clear();
    }
    expect(await b.bell.read(b.host.people[a.host.id]!), isNull);
    await a.bell.look();
    await ms(600);
    expect(await b.bell.read(b.host.people[a.host.id]!), isNotNull);
  });

  test('members leave: others are found', () async {
    final a = await phone('Anna'), b = await phone('Ben');
    await friends([a, b]);
    await a.bell.publish();
    expect(await b.bell.read(b.host.people[a.host.id]!), isNotNull);
    for (final m in sim.book.values) {
      if (m.notes.isNotEmpty) m.alive = false;
    }
    for (var i = 0; i < 4; i++) {
      await a.bell.look();
    }
    await a.bell.publish();
    expect(a.bell.copies, greaterThanOrEqualTo(4));
    expect(await b.bell.read(b.host.people[a.host.id]!), isNotNull);
  });

  test('the place changes every day, without a gap', () async {
    final now = DateTime.now();
    for (final justBefore in [true, false]) {
      final a = await phone('Anna'), b = await phone('Ben');
      Uint8List bell;
      do {
        bell = randomBytes(32);
      } while (justBefore ? NoteBox.intoDay(bell, now) < 86400 - 1800 : NoteBox.intoDay(bell, now) > 1800);
      final me = a.host.me;
      a.host.me = LinkIdentity(edSeed: me.edSeed, ed: me.ed, xSeed: me.xSeed, x: me.x, bell: bell);
      await friends([a, b]);
      final day = NoteBox.dayOf(bell, now);
      if (justBefore) {
        // The next place is ready before anyone looks there.
        await a.bell.publish();
        final next = await NoteBox.of(bell, day + 1);
        final there = await b.book.lookup(next.place.target);
        final r = there.firstWhere((r) => r.value != null);
        final note = (await next.open(r.value, r.seq))!;
        expect(await OwnPart.open(note.own, me.ed, day + 1), isNotNull);
      } else {
        // A line left at yesterday's place is still heard.
        final old = await NoteBox.of(bell, day - 1), pair = b.pairs.ready(a.host.id)!;
        final note = Note.empty().withLine(
          await Line(Line.meet, Phone.now, b.here()).seal(pair, b.host.me.ed, me.ed, day - 1),
        );
        final at = await b.book.lookup(old.place.target);
        await b.book.put(old.place, 7, await old.seal(note, 7), at, guarded: true);
        for (var i = 0; i < 4; i++) {
          await a.bell.look();
        }
        expect([for (final l in a.lines) l.$1], [b.host.id]);
      }
    }
  });

  test('someone with my invite rings, though I do not know them', () async {
    final a = await phone('Anna'), b = await phone('Ben');
    b.host.meet(a.host);
    await a.bell.publish();
    final token = newId(9);
    expect(await b.bell.ring(b.host.people[a.host.id]!, Line(Line.meet, Phone.now, b.here()), token: token), isTrue);
    await a.bell.look();
    final l = a.newLines.single;
    expect((b64(l.token), b64(l.ed), b64(l.x)), (token, b.host.id, b64(b.host.me.x)));
    expect(l.line.at.v6.single.$1.address, b.at.v6);
    // They ring again: heard, and still only one line of theirs in the note.
    await b.bell.ring(b.host.people[a.host.id]!, Line(Line.meet, Phone.now + 1, b.here()), token: token);
    await a.bell.look();
    expect(a.newLines, hasLength(2));
    await a.pairs.with_(l.ed, l.x);
    expect(a.pairs.ready(b.host.id)!.key, b.pairs.ready(a.host.id)!.key);
  });

  MailItem text(String x) => MailItem(newId(), {'id': 'x', 'c': b64(randomBytes(40)), 't': x});

  test('a message goes through the phone book, and the word that it arrived comes back', () async {
    final a = await phone('Anna'), b = await phone('Ben', net: Net.mobile());
    await friends([a, b]);
    await Future.wait([a.bell.publish(), b.bell.publish()]);
    final m = text('hi');
    await a.mail.add(b.host.id, m);
    expect(a.sent, isEmpty);
    await a.mail.leave(b.host.id);
    await until(() => a.sent.isNotEmpty, what: 'sent');
    expect(a.mail.waiting(b.host.id), isTrue);
    await ms(300);
    await b.bell.look();
    await until(() => b.got.isNotEmpty, what: 'arrival');
    expect(b.got.single.$1, a.host.id);
    expect(b.got.single.$2.body, m.body);
    await until(() {
      unawaited(a.mail.check(b.host.id, quick: true));
      return a.delivered.isNotEmpty;
    }, what: 'receipt');
    expect(a.delivered, [m.id]);
    expect(a.mail.waiting(b.host.id), isFalse);
    // An answer, then three more in a row, in order.
    final back = [for (var i = 0; i < 4; i++) text('answer $i')];
    for (final x in back) {
      await b.mail.add(a.host.id, x);
    }
    await until(() => b.sent.length == 4, what: 'four sent');
    await ms(300);
    await a.bell.look();
    await until(() {
      unawaited(a.mail.check(b.host.id));
      return a.got.length == 4;
    }, what: 'four arrivals');
    expect([for (final g in a.got) g.$2.body['t']], [for (final x in back) x.body['t']]);
  });

  test('nobody can write in the name of someone else', () async {
    final a = await phone('Anna'), b = await phone('Ben'), m = await phone('Mallory');
    // Mallory has Anna's invite and knows Ben's name key, but not its secret.
    final evil = m.host.me, token = newId(9);
    m.host.me = LinkIdentity(edSeed: evil.edSeed, ed: b.host.me.ed, xSeed: evil.xSeed, x: evil.x, bell: evil.bell);
    Future<bool> writes(Phone from) async {
      from.host.meet(a.host).token = token;
      await from.pairs.prepare();
      a.newLines.clear();
      await a.bell.publish();
      expect(
        await from.bell.ring(from.host.people[a.host.id]!, Line(Line.meet, Phone.now, from.here()), token: token),
        isTrue,
      );
      await from.mail.add(a.host.id, MailItem('hello', {'n': 'Ben'}, kind: 'hello'));
      await from.mail.leave(a.host.id);
      await until(() => from.sent.contains('hello'), what: 'the page');
      await a.bell.look();
      // Mallory's second ring may still come in when Ben rings.
      final l = a.newLines.firstWhere((l) => bytesEqual(l.x, from.host.me.x));
      expect((b64(l.ed), b64(l.token)), (b.host.id, token), reason: 'both say that they are Ben');
      await a.pairs.with_(l.ed, l.x);
      return a.mail.check(b.host.id);
    }

    expect(await writes(m), isFalse);
    expect(a.got, isEmpty);
    expect(await writes(b), isTrue);
    expect((a.got.single.$1, a.got.single.$2.kind), (b.host.id, 'hello'));
    // Once Anna knows Ben, Mallory's line changes nothing any more.
    a.host.meet(b.host);
    expect(a.pairs.ready(b.host.id)!.x, b.host.me.x);

    // And from an invite whose second key nobody vouched for: no mail to them.
    b.host.people[a.host.id]!.proven = false;
    await b.mail.add(a.host.id, text('for Anna only'));
    await b.mail.leave(a.host.id);
    await ms(600);
    expect(b.sent, hasLength(1));
    b.host.people[a.host.id]!.proven = true;
    await b.mail.leave(a.host.id);
    await until(() => b.sent.length == 2, what: 'the message');
  });

  test('all of it still works when one packet in ten gets lost', () async {
    final a = await phone('Anna'), b = await phone('Ben', net: Net.mobile());
    await friends([a, b]);
    sim.loss = 0.1;
    await Future.wait([a.bell.publish(), b.bell.publish()]);
    final all = [text('one'), text('two ' * 600), text('three')];
    for (final m in all) {
      await a.mail.add(b.host.id, m);
    }
    await a.mail.leave(b.host.id);
    await until(() => a.sent.length == 3, what: 'sent', ms: 9000);
    final looking = Timer.periodic(const Duration(milliseconds: 500), (_) {
      unawaited(b.bell.look());
      unawaited(a.mail.check(b.host.id, quick: true));
    });
    await until(() => a.delivered.length == 3, what: 'receipts', ms: 9000);
    looking.cancel();
    expect([for (final g in b.got) g.$2.id], [for (final m in all) m.id]);
  });

  test('a long message is cut into several notes; a very long one waits for another way', () async {
    final a = await phone('Anna'), b = await phone('Ben');
    await friends([a, b]);
    final long = text('long ' * 1000), giant = text('giant ' * 2000);
    await a.mail.add(b.host.id, giant);
    await a.mail.add(b.host.id, long);
    await a.mail.leave(b.host.id);
    await until(() => a.sent.isNotEmpty, what: 'sent');
    expect(a.sent, [long.id]);
    expect(await b.mail.check(a.host.id), isTrue);
    expect(b.got.single.$2.body, long.body);
    // A contact's phone takes more.
    Uint8List? held;
    a.mail.hold = (to, page) async {
      held = page;
      return false;
    };
    await a.mail.leave(b.host.id);
    await until(() => a.sent.length == 2, what: 'held');
    expect(await b.mail.onBlob(held!), isTrue);
    expect(b.got.last.$2.body, giant.body);
    expect(b.got, hasLength(2)); // the long one came again and was known
    held![held!.length - 1] ^= 1;
    expect(await b.mail.onBlob(held!), isFalse);
  });

  test('nothing gets out: mail stays, and goes when a link comes up', () async {
    final a = await phone('Anna', net: Net.blocked()), b = await phone('Ben');
    await friends([a, b]);
    final over = <Map>[];
    final m = text('patience');
    await a.mail.add(b.host.id, m);
    await a.mail.leave(b.host.id);
    await ms(800);
    expect(a.sent, isEmpty);
    expect(a.book.works, isFalse);
    a.mail
      ..linked = ((_) => true)
      ..overLink = ((_, x) {
        over.add(x);
        return true;
      });
    await a.mail.linkUp(b.host.id);
    expect(over.single, {'k': 'msg', 'env': m.body});
    expect(a.sent, [m.id]);
    await a.mail.onLink(b.host.id, {'k': 'ack', 'id': m.id});
    expect(a.delivered, [m.id]);
  });
}
