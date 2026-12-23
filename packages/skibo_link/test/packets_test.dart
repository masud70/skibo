import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hc;
import 'package:flutter_test/flutter_test.dart';
import 'package:skibo_link/core.dart';
import 'package:skibo_link/src/bencode.dart';
import 'package:skibo_link/src/entrance.dart';
import 'package:skibo_link/src/note.dart';
import 'package:skibo_link/src/pairs.dart';
import 'package:skibo_link/src/paths.dart';

import 'support.dart';

InternetAddress ip(String a) => InternetAddress(a);

void main() {
  test('bencode reads back what it writes, and refuses rubbish', () {
    final m = <String, Object>{
      'a': 1,
      'b': -20,
      'list': <Object>[
        'x',
        <String, Object>{'k': Uint8List.fromList([0, 255])},
      ],
    };
    final b = bencode(m);
    expect(latin1.decode(b), 'd1:ai1e1:bi-20e4:listl1:xd1:k2:\u0000\u00ffeee');
    final back = bdecode(b) as Map<String, Object>;
    expect(back['b'], -20);
    expect((back['list'] as List)[0], ascii.encode('x'));
    for (final bad in ['', 'i12', 'ie', 'd1:a', '5:abc', 'l1:a', 'i99999999999999999999e', '-1:', 'x', 'l' * 50]) {
      expect(() => bdecode(ascii.encode(bad)), throwsFormatException, reason: bad);
    }
  });

  group('the sealed note', () {
    late TestHost anna, ben;
    late Pair ab, ba;
    setUp(() async {
      anna = await TestHost.create('Anna');
      ben = await TestHost.create('Ben');
      anna.meet(ben);
      ben.meet(anna);
      ab = (await Pairs(anna).of(ben.id))!;
      ba = (await Pairs(ben).of(anna.id))!;
      expect(ab.key, ba.key);
    });

    test('contacts read where its owner is; nobody else can, or can pretend', () async {
      final day = NoteBox.dayOf(anna.me.bell, DateTime.now());
      final box = await NoteBox.of(anna.me.bell, day);
      final at = Whereabouts(
        v6: [(ip('2001:db8::1'), 47801), (ip('2001:db8::2'), 47801)],
        v4: ip('203.0.113.9'),
        ports: const [4000, 4001, 4070],
        lan: (ip('192.168.1.5'), 47801),
        strict: true,
      );
      final note = Note.empty().withOwn(await OwnPart(7, 1766480000, at).seal(anna.me.edSeed, day));
      final sealed = await box.seal(note, 41);
      expect(sealed, hasLength(Note.sealedSize));

      final read = (await box.open(sealed, 41))!;
      final own = (await OwnPart.open(read.own, anna.me.ed, day))!;
      expect((own.counter, own.time, own.at.strict), (7, 1766480000, true));
      expect(own.at.v6, at.v6);
      expect((own.at.v4, own.at.lan), (at.v4, at.lan));
      expect(own.at.ports, at.ports);
      expect(own.at.groups, [62, 63]);
      // Served again under a newer number, or on another day, it is refused.
      expect(await box.open(sealed, 42), isNull);
      expect(await (await NoteBox.of(anna.me.bell, day + 1)).open(sealed, 41), isNull);
      expect(await OwnPart.open(read.own, anna.me.ed, day + 1), isNull);
      // A contact can write in the note, but not sign for its owner.
      final forged = await OwnPart(8, 1766480001, at).seal(ben.me.edSeed, day);
      expect(await OwnPart.open(forged, anna.me.ed, day), isNull);
      expect(await OwnPart.open(Note.empty().own, anna.me.ed, day), isNull);
    });

    test('a line is recognised and opened by the owner alone', () async {
      const day = 20445;
      final line = Line(Line.mail | Line.meet, 1766480000, Whereabouts(v6: [(ip('2001:db8::7'), 47801)], v4: ip('198.51.100.2'), ports: const [5000, 5001]));
      final slot = await line.seal(ba, ben.me.ed, anna.me.ed, day);
      expect(slot, hasLength(Note.lineSize));
      final pairs = Pairs(anna);
      await pairs.prepare();
      final who = pairs.who(Pairs.line, slot.sublist(0, 8), day);
      expect(who?.id, ben.id);
      final got = (await Line.open(who!, slot, anna.me.ed, day))!;
      expect((got.hasMail, got.wantsLink, got.wantsCall, got.time), (true, true, false, 1766480000));
      expect((got.at.v6.single.$1, got.at.v4), (ip('2001:db8::7'), ip('198.51.100.2')));
      expect(got.at.ports, [5000, 5001]);
      anna.people[ben.id]!.blocked = true;
      expect(pairs.who(Pairs.line, slot.sublist(0, 8), day), isNull);
    });

    test('six lines fit, the newest first; one contact has one line', () async {
      var n = Note.empty();
      Uint8List line(int i) => Uint8List(Note.lineSize)..fillRange(0, Note.lineSize, i);
      for (var i = 1; i <= 7; i++) {
        n = n.withLine(line(i));
      }
      expect([for (final s in n.used) s[0]], [7, 6, 5, 4, 3, 2]);
      expect(n.has(line(5)), isTrue);
      n = n.withLine(line(4)..[20] = 99);
      expect([for (final s in n.used) s[0]], [4, 7, 6, 5, 3, 2]);
      expect(n.has(line(4)), isFalse); // the older one of theirs is gone

      // Someone new brings their keys: a line twice as long.
      final token = randomBytes(9);
      final fresh = await NewLine(token, ben.me.ed, ben.me.x, Line(Line.meet, 5, const Whereabouts())).seal(anna.me.x);
      expect(fresh, hasLength(NewLine.size));
      n = n.withLine(fresh);
      expect(n.used, hasLength(6));
      final got = (await NewLine.open(n.longSlot(0)!, anna.me.xSeed, anna.me.x))!;
      expect([got.token, got.ed, got.x], [token, ben.me.ed, ben.me.x]);
      expect(await NewLine.open(n.longSlot(2)!, anna.me.xSeed, anna.me.x), isNull);
      // Ringing again replaces it.
      final again = await NewLine(token, ben.me.ed, ben.me.x, Line(Line.meet, 6, const Whereabouts())).seal(anna.me.x);
      expect(n.withLine(again, instead: fresh).has(fresh), isFalse);
    });
  });

  group('knocks', () {
    late TestHost anna, ben, carl;
    late Door da, db, dc;
    late Paths pa, pb, pc;
    setUp(() async {
      anna = await TestHost.create('Anna');
      ben = await TestHost.create('Ben');
      carl = await TestHost.create('Carl');
      anna.meet(ben);
      ben.meet(anna);
      carl.meet(ben); // Carl knows Ben, Ben does not know Carl
      Future<(Door, Paths)> make(TestHost h) async {
        final d = Door(preferredPort: 0);
        await d.open();
        final pairs = Pairs(h);
        await pairs.prepare();
        return (d, Paths(d, pairs, const LinkTimes(0.1))..start());
      }

      (da, pa) = await make(anna);
      (db, pb) = await make(ben);
      (dc, pc) = await make(carl);
      addTearDown(() {
        for (final p in [pa, pb, pc]) {
          p.stop();
        }
        for (final d in [da, db, dc]) {
          d.close();
        }
      });
    });

    test('a knock opens the way in both directions; a stranger hears nothing', () async {
      final seen = <String>[];
      pa.onSeenAs = (by, me, port) => seen.add(fmtAddr(me, port));
      pa.knock(ben.id, InternetAddress.loopbackIPv4, db.port);
      await until(() => pa.best(ben.id) != null && pb.best(anna.id) != null);
      expect(pa.best(ben.id)!.port, db.port);
      expect(pb.best(anna.id)!.kind, PathKind.sameWifi);
      expect(seen, contains('127.0.0.1:${da.port}'));

      final got = <String>[];
      pb.onCarried = (id, b) => got.add('$id ${utf8.decode(b)}');
      expect(pa.carry(ben.id, utf8b('hello')), isTrue);
      await until(() => got.isNotEmpty);
      expect(got, ['${anna.id} hello']);

      pc.knock(ben.id, InternetAddress.loopbackIPv4, db.port);
      await ms(200);
      expect(pc.best(ben.id), isNull);
      ben.people[anna.id]!.blocked = true;
      pa.forget(ben.id);
      pa.knock(ben.id, InternetAddress.loopbackIPv4, db.port);
      await ms(200);
      expect(pa.best(ben.id), isNull);
    });

    test('a path that stops answering is given up, and kept ones stay open', () async {
      pa.knock(ben.id, InternetAddress.loopbackIPv4, db.port);
      await until(() => pa.best(ben.id) != null);
      pa.keep(ben.id, true);
      await ms(4500); // three quarters of a minute, at this speed
      expect(pa.best(ben.id), isNotNull);
      final lost = <String>[];
      pa.onLost = lost.add;
      db.close();
      await until(() => lost.isNotEmpty, ms: 6000);
      expect(pa.best(ben.id), isNull);
    });

    test('a group of ports is never more than 128 knocks', () async {
      var sent = 0;
      final ports = <int>{};
      da.debugSend = (ip, port, data) {
        sent++;
        ports.add(port);
        expect(data, hasLength(23));
      };
      pa.knockGroups(ben.id, ip('198.51.100.7'), [100, 200, 300]);
      expect(sent, 128);
      expect(ports, {for (var p = 6400; p < 6464; p++) p, for (var p = 12800; p < 12864; p++) p});
      sent = 0;
      pa.knockGroups(ben.id, ip('192.168.1.7'), [100]); // not on the internet
      pa.knock(ben.id, ip('198.51.100.7'), 53); // not a phone's port
      expect(sent, 0);
    });
  });

  group('the entrance', () {
    late Entrance a, b;
    setUp(() async {
      // Two phones; what one carries arrives at the other.
      a = Entrance(carry: (id, p) => _pass(b, 'a', p), smaller: (_) => true);
      b = Entrance(carry: (id, p) => _pass(a, 'b', p), smaller: (_) => false);
      await a.open();
      await b.open();
      addTearDown(a.close);
      addTearDown(b.close);
    });

    test('carries packets between two phones as TURN, for WebRTC only', () async {
      final ca = await _TurnClient.open(a.servers('b').first), cb = await _TurnClient.open(b.servers('a').first);
      addTearDown(ca.close);
      addTearDown(cb.close);
      final ra = await ca.allocate(), rb = await cb.allocate();
      expect(ra.$1, ip('198.18.0.1'));
      expect(rb.$1, ip('198.18.0.2'));
      await ca.request(0x0008, [(0x12, ca.xor(rb.$1, rb.$2))]);
      await cb.request(0x0008, [(0x12, cb.xor(ra.$1, ra.$2))]);
      // First with full addresses, then with a short number.
      ca.indicate(rb, utf8b('one'));
      expect(await cb.next(), 'data one');
      await cb.request(0x0009, [
        (0x0C, [0x40, 0x01, 0, 0]),
        (0x12, cb.xor(ra.$1, ra.$2)),
      ]);
      cb.channel(0x4001, utf8b('two'));
      expect(await ca.next(), 'data two');
      ca.indicate(rb, utf8b('three'));
      expect(await cb.next(), 'channel three');
      // A real address of the contact is accepted and leads nowhere.
      ca.indicate((ip('192.168.1.7'), 5000), utf8b('lost'));
      ca.indicate(rb, utf8b('four'));
      expect(await cb.next(), 'channel four');
    });

    test('another app on the phone gets nowhere without the password', () async {
      final s = a.servers('b').first;
      final c = await _TurnClient.open({...s, 'credential': 'guess'});
      addTearDown(c.close);
      expect(await c.request(0x0003, [(0x19, [17, 0, 0, 0])]), 0x0113);
      expect(await c.request(0x0003, [(0x19, [17, 0, 0, 0])]), 0x0113);
      c.indicate((ip('198.18.0.2'), 40000), utf8b('x')); // no place, so nothing happens
    });
  });
}

bool _pass(Entrance to, String from, Uint8List packet) {
  to.fromPath(from, packet);
  return true;
}

/// The few TURN messages WebRTC uses.
class _TurnClient {
  final RawDatagramSocket s;
  final InternetAddress ip;
  final int port;
  final String user, pass;
  String realm = '', nonce = '';
  final _got = <Uint8List>[];
  _TurnClient(this.s, this.ip, this.port, this.user, this.pass) {
    s.listen((e) {
      for (var d = s.receive(); d != null; d = s.receive()) {
        _got.add(d.data);
      }
    });
  }

  static Future<_TurnClient> open(Map<String, dynamic> server) async {
    final m = RegExp(r'^turn:(.+):(\d+)\?').firstMatch(server['urls'] as String)!;
    return _TurnClient(await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0), InternetAddress(m[1]!),
        int.parse(m[2]!), server['username'] as String, server['credential'] as String);
  }

  void close() => s.close();

  static const cookie = [0x21, 0x12, 0xA4, 0x42];
  static List<int> u16(int v) => [v >> 8 & 255, v & 255];
  List<int> xor(InternetAddress a, int p) =>
      [0, 1, ...u16(p ^ 0x2112), for (var i = 0; i < 4; i++) a.rawAddress[i] ^ cookie[i]];

  Uint8List message(int type, List<int> tx, List<(int, List<int>)> attrs, {bool sign = false}) {
    final body = <int>[];
    for (final (t, v) in attrs) {
      body.addAll([...u16(t), ...u16(v.length), ...v, for (var i = v.length; i % 4 != 0; i++) 0]);
    }
    final m = [...u16(type), ...u16(body.length + (sign ? 24 : 0)), ...cookie, ...tx, ...body];
    if (sign) {
      final key = hc.md5.convert(utf8.encode('$user:$realm:$pass')).bytes;
      m.addAll([...u16(8), ...u16(20), ...hc.Hmac(hc.sha1, key).convert(m).bytes]);
    }
    return Uint8List.fromList(m);
  }

  Future<Uint8List> _next() async {
    await until(() => _got.isNotEmpty, ms: 2000, what: 'an answer');
    return _got.removeAt(0);
  }

  Map<int, Uint8List> attrs(Uint8List b) {
    final at = <int, Uint8List>{};
    for (var i = 20; i + 4 <= b.length;) {
      final n = b[i + 2] << 8 | b[i + 3];
      at[b[i] << 8 | b[i + 1]] = b.sublist(i + 4, i + 4 + n);
      i += 4 + n + (4 - n % 4) % 4;
    }
    return at;
  }

  late Map<int, Uint8List> answer;
  Future<int> request(int type, List<(int, List<int>)> what) async {
    s.send(
        message(type, randomBytes(12), [
          ...what,
          if (realm.isNotEmpty) ...[(6, utf8.encode(user)), (0x14, utf8.encode(realm)), (0x15, utf8.encode(nonce))],
        ], sign: realm.isNotEmpty),
        ip, port);
    final b = await _next();
    answer = attrs(b);
    if (answer[0x14] != null) realm = utf8.decode(answer[0x14]!);
    if (answer[0x15] != null) nonce = utf8.decode(answer[0x15]!);
    return b[0] << 8 | b[1];
  }

  Future<(InternetAddress, int)> allocate() async {
    expect(await request(0x0003, [(0x19, [17, 0, 0, 0])]), 0x0113);
    expect(await request(0x0003, [(0x19, [17, 0, 0, 0])]), 0x0103);
    final x = answer[0x16]!;
    return (
      InternetAddress.fromRawAddress(Uint8List.fromList([for (var i = 0; i < 4; i++) x[4 + i] ^ cookie[i]])),
      (x[2] << 8 | x[3]) ^ 0x2112,
    );
  }

  void indicate((InternetAddress, int) to, List<int> data) =>
      s.send(message(0x0016, randomBytes(12), [(0x12, xor(to.$1, to.$2)), (0x13, data)]), ip, port);
  void channel(int n, List<int> data) => s.send([...u16(n), ...u16(data.length), ...data], ip, port);

  Future<String> next() async {
    final b = await _next();
    if (b[0] & 0xC0 == 0x40) return 'channel ${utf8.decode(b.sublist(4))}';
    expect(b[0] << 8 | b[1], 0x0017);
    return 'data ${utf8.decode(attrs(b)[0x13]!)}';
  }
}
