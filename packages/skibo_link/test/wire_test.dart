// Rings on their way: sealed, from phone to phone or by a home device, the
// call on the same Wi-Fi, and what a real phone's system does to the door.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:skibo_link/core.dart';
import 'package:skibo_link/src/host.dart';
import 'package:skibo_link/src/nearby.dart';

import 'support.dart';

Future<T> within<T>(Future<T> f, [int s = 5]) => f.timeout(Duration(seconds: s));

/// A phone's wire, or a home device's.
Future<Wire> _wire({bool keeps = false, int port = 0, LinkTimes t = const LinkTimes()}) async {
  final w = Wire(
    Door(preferredPort: port),
    t: t,
    keeps: keeps,
  );
  await w.door.open();
  w.start();
  addTearDown(() {
    w.stop();
    w.door.close();
  });
  return w;
}

String _at(Wire w) => '127.0.0.1:${w.door.port}';

/// Whatever arrives at a socket of someone else's, and what they send.
class _Stranger {
  final RawDatagramSocket s;
  final heard = <Map>[];
  _Stranger(this.s) {
    s.listen((_) {
      final d = s.receive();
      if (d != null) heard.add(jsonDecode(utf8.decode(d.data)) as Map);
    });
    addTearDown(s.close);
  }
  static Future<_Stranger> create() async => _Stranger(await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0));

  void ask(Wire w, String what, {String? net = kNet, Map a = const {}}) => s.send(
    utf8.encode(jsonEncode({'n': ?net, 'y': 'q', 't': 'aa', 'q': what, 'a': a})),
    InternetAddress.loopbackIPv4,
    w.door.port,
  );
}

void main() {
  test('only the address asked can confirm a ring and report a mapping', () async {
    final w = await _wire(), to = await _Stranger.create(), other = await _Stranger.create();
    final reports = <int>[];
    w.onSeenAs = (_, _, port) => reports.add(port);
    final result = w.put('127.0.0.1:${to.s.port}', randomBytes(20), 'test', randomBytes(12));
    await until(() => to.heard.isNotEmpty);
    void answer(_Stranger sender, int port) {
      sender.s.send(
        utf8.encode(
          jsonEncode({
            'n': kNet,
            'y': 'r',
            't': to.heard.single['t'],
            'r': {'you': '127.0.0.1:$port'},
          }),
        ),
        InternetAddress.loopbackIPv4,
        w.door.port,
      );
    }

    answer(other, 3000);
    await ms(30);
    answer(to, 4000);
    expect(await result, isTrue);
    expect(reports, [4000]);
  });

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

  test('rings are sealed, chunked and verified', () async {
    final a = (await TestHost.create('A')).me, b = (await TestHost.create('B')).me;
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
    expect(b64(r!.from), b64(a.ed));
    expect(r.msg['sdp'], sdp);
    // Someone else cannot open it.
    final c = (await TestHost.create('C')).me;
    final other = RingAssembler(c.xSeed, c.x, c.ed);
    Ring? r2;
    for (final (_, data) in chunks) {
      r2 = await other.add(data) ?? r2;
    }
    expect(r2, isNull);
    expect(doorbellKey(a.bell, 1), isNot(doorbellKey(a.bell, 2)));
  });

  test('a phone takes only its own rings, and is silent to everyone else', () async {
    final phone = await _wire(), other = await _wire(), x = await _Stranger.create();
    final key = randomBytes(20), got = <String>[];
    phone.listen(key, (d) => got.add(utf8.decode(d)));
    for (final net in [null, 'other/1', 'skibo/1']) {
      x.ask(phone, 'put', net: net, a: {'k': b64(key), 'i': '1', 'd': b64(utf8b('no'))});
    }
    x
      ..ask(phone, 'ping')
      ..ask(phone, 'listen', a: {'k': b64(key)})
      ..ask(phone, 'put', a: {'k': b64(randomBytes(20)), 'i': '1', 'd': b64(utf8b('no'))})
      ..ask(phone, 'put', a: {'k': b64(key), 'i': '1', 'd': '%%'});
    await ms(300);
    expect([x.heard, got], [isEmpty, isEmpty]);

    (InternetAddress, int)? seen;
    other.onSeenAs = (_, ip, port) => seen = (ip, port);
    expect(await other.put(_at(phone), key, 'v1', utf8b('ding')), isTrue);
    expect(await other.put(_at(phone), key, 'v1', utf8b('ding')), isTrue, reason: 'it says again that it has it');
    expect(got, ['ding']);
    expect(seen, (InternetAddress.loopbackIPv4, other.door.port));
    phone.unlisten(key);
    expect(await other.put(_at(phone), key, 'v2', utf8b('ding')), isFalse);
  });

  test('a home device keeps rings: for a phone that asks already, and for one that comes later', () async {
    const fast = LinkTimes(0.02);
    final home = await _wire(keeps: true, t: fast), a = await _wire(), b = await _wire();
    expect(await a.ping(_at(home)), isTrue);
    expect(await a.ping(_at(b)), isFalse, reason: 'a phone is no home device');
    a.addHome(_at(home));
    b.addHome(_at(home));
    final key = randomBytes(20), heard = Completer<String>(), late = Completer<String>();
    a.listen(key, (d) => heard.complete(utf8.decode(d)));
    await ms(200);
    expect(home.phones, 1);
    expect(await b.leave(key, 'one', utf8b('hello')), isTrue);
    expect(await within(heard.future), 'hello');
    final c = await _wire();
    c
      ..addHome(_at(home))
      ..listen(key, (d) => late.complete(utf8.decode(d)));
    expect(await within(late.future), 'hello');
    // After two minutes it is gone, and so is whoever stopped asking.
    await ms(3700);
    final none = <String>[], d = await _wire();
    d
      ..addHome(_at(home))
      ..listen(key, (d) => none.add(utf8.decode(d)));
    await ms(300);
    expect([none, home.phones], [isEmpty, 1]);
    d.removeHome(_at(home));
    expect(await d.leave(key, 'two', utf8b('hello')), isFalse);
  });

  test('an answer that comes after a move does not tell the old address', () async {
    final w = await _wire(), key = randomBytes(20), seen = <String>[];
    w.onSeenAs = (_, ip, port) => seen.add(fmtAddr(ip, port));
    late void Function(String you) reply;
    w.door.debugSend = (ip, port, data) {
      final q = jsonDecode(utf8.decode(data)) as Map;
      reply = (you) => w.door.debugReceive(
        ip,
        port,
        utf8.encode(
          jsonEncode({
            'n': kNet,
            'y': 'r',
            't': q['t'],
            'r': {'you': you},
          }),
        ),
      );
    };
    final first = w.put('192.0.2.1:47801', key, '1', key);
    reply('203.0.113.5:4001');
    expect(
      [await first, seen],
      [
        true,
        ['203.0.113.5:4001'],
      ],
    );
    final second = w.put('192.0.2.1:47801', key, '2', key);
    w.networkChanged();
    reply('203.0.113.5:4002');
    expect(
      [await second, seen],
      [
        false,
        ['203.0.113.5:4001'],
      ],
    );
  });

  test('on the same Wi-Fi, only contacts know who calls', () async {
    final anna = await TestHost.create('Anna'),
        ben = await TestHost.create('Ben'),
        carl = await TestHost.create('Carl');
    anna.meet(ben);
    final known = ben.meet(anna);
    final heard = <String>[], at = InternetAddress('192.168.1.7');
    Nearby of(TestHost h) =>
        Nearby(h, Door(preferredPort: 0)..port = 47801, const LinkTimes())
          ..onContact = (id, ip, port) => heard.add('${h.name}: ${h.people[id]!.name} ${fmtAddr(ip, port)}');
    final a = of(anna), b = of(ben), c = of(carl);
    b.hear(a.packet, at);
    c.hear(a.packet, at);
    a.hear(a.packet, at);
    b
      ..hear(utf8b('{"skibo":1,"port":47801,"id":"x"}'), at) // Skibo 1.0
      ..hear(utf8b('hello'), at);
    expect(heard, ['Ben: Anna 192.168.1.7:47801']);
    // A new secret of hers, once Ben has it; and nothing while she is blocked.
    anna.me = LinkIdentity(
      edSeed: anna.me.edSeed,
      ed: anna.me.ed,
      xSeed: anna.me.xSeed,
      x: anna.me.x,
      bell: randomBytes(32),
    );
    b.hear(a.packet, at);
    expect(heard, hasLength(1));
    known.bell = anna.me.bell;
    b.hear(a.packet, at);
    expect(heard, hasLength(2));
    known.blocked = true;
    b.hear(a.packet, at);
    expect(heard, hasLength(2));
  });

  test('a second app never shares a busy port', () async {
    // Guards Linux/Android, where Dart's default reuseAddress let a second
    // socket bind the same UDP port and take its packets. macOS refuses anyway.
    final a = await _wire(keeps: true, port: 47901), b = await _wire(keeps: true, port: 47901);
    expect(b.door.port, isNot(a.door.port));
    expect((await b.ping(_at(a)), await a.ping(_at(b))), (true, true));
  });

  test('a door whose socket the system closed opens again and goes on', () async {
    // Dart closes a UDP socket after any failed send. Seen on a real phone:
    // it went deaf until the app restarted.
    final a = await _wire(), b = await _wire();
    final key = randomBytes(20), heard = Completer<String>();
    a.listen(key, (d) => heard.complete(utf8.decode(d)));
    final port = a.door.port;
    a.door.debugKillSocket();
    await ms(800);
    expect(a.door.running, isTrue);
    expect(a.door.port, port); // same port, so contacts' saved addresses still work
    expect(await b.put('127.0.0.1:$port', key, 'after', utf8b('ding')), isTrue);
    expect(await within(heard.future), 'ding');

    // Addresses no other device can use are never sent to.
    for (final (ip, ok) in [
      ('fe80::1', false), ('192.0.0.4', false), ('255.255.255.255', false), ('::', false), //
      ('2001:db8::1', true), ('10.0.0.5', true),
    ]) {
      expect(Door.sendable(InternetAddress(ip)), ok, reason: ip);
    }
  });

  test('a refused send costs one address, not the socket', () async {
    // Seen on a phone whose Wi-Fi had no IPv6 way out: every knock towards a
    // contact's mobile IPv6 address closed the socket again.
    final a = await _wire(), b = await _wire();
    final lines = <String>[];
    a.door.log = lines.add;
    final key = randomBytes(20), heard = Completer<String>();
    a.listen(key, (d) => heard.complete(utf8.decode(d)));
    a.door.debugRefuse = (ip) => ip.address == '10.9.9.9'
        ? 113 // host unreachable: a contact's old Wi-Fi address
        : ip.address.startsWith('2001:db8:')
        ? 101
        : null; // no IPv6 route
    int refused() => lines.where((l) => l.startsWith('send refused')).length;
    Future<void> tryAddr(String addr) async {
      unawaited(a.ping(addr));
      await ms(150);
    }

    final port = a.door.port;
    await tryAddr('10.9.9.9:47801');
    expect(refused(), 1);
    expect(a.door.running, isTrue);
    expect(a.door.port, port);
    await tryAddr('10.9.9.9:47801'); // skipped now, so no second close
    expect(refused(), 1);
    expect(a.door.noIpv6Route, isFalse);
    await tryAddr('[2001:db8::1]:47801');
    expect(refused(), 2);
    expect(a.door.noIpv6Route, isTrue);
    await tryAddr('[2001:db8::2]:47801'); // no IPv6 route: all of IPv6 waits
    expect(refused(), 2);

    // Still hears everything, on the same port.
    expect(await b.put('127.0.0.1:$port', key, 'still', utf8b('ding')), isTrue);
    expect(await within(heard.future), 'ding');
    expect(lines.where((l) => l.startsWith('socket closed')), isEmpty);

    a.door.resetRoutes(); // the phone changed network: try those again
    expect(a.door.noIpv6Route, isFalse);
    await tryAddr('10.9.9.9:47801');
    expect(refused(), 3);
  });

  test('a lost IPv6 route during a burst does not suppress working IPv4', () async {
    final a = await _wire(), b = await _wire(keeps: true);
    final reopened = Completer<void>();
    a.door.log = (s) {
      if (s.startsWith('send refused') && !reopened.isCompleted) reopened.complete();
    };
    // The second send to a good LAN destination also fails on the dying
    // socket, before Dart dispatches the closed event for the first send.
    a.door.debugRefuse = (_) => 101;
    unawaited(a.ping('[2001:db8::1]:47801'));
    unawaited(a.ping(_at(b)));
    await within(reopened.future);
    a.door.debugRefuse = null;
    await until(() => a.door.running);
    expect(a.door.noIpv6Route, isTrue);
    expect(await a.ping(_at(b)), isTrue);
    // IPv6 starts working before the wait is over, without the system saying
    // so. A ring that comes that way is answered at once.
    final key = randomBytes(20);
    a.listen(key, (_) {});
    String? to;
    a.door.debugSend = (ip, port, _) => to = fmtAddr(ip, port);
    final ring = {
      'n': kNet,
      'y': 'q',
      't': 'aa',
      'q': 'put',
      'a': {'k': b64(key), 'i': '1', 'd': b64(key)},
    };
    a.door.debugReceive(InternetAddress('2001:db8::1'), 47801, utf8.encode(jsonEncode(ring)));
    expect(to, '[2001:db8::1]:47801');
    expect(a.door.noIpv6Route, isFalse);
  });

  test('a refused IPv6 send is still blamed when IPv4 works in the same burst', () async {
    // A phone with no IPv6 route: the IPv6 send is refused, the IPv4 send
    // right after it still goes out, then Dart closes the socket. Contacts
    // list IPv6 first, so this is the usual order.
    final a = await _wire(), b = await _wire(keeps: true);
    final logs = <String>[];
    a.door
      ..log = logs.add
      ..debugRefuse = (ip) => ip.type == InternetAddressType.IPv6 ? 101 : null;
    for (var i = 0; i < 2; i++) {
      unawaited(a.ping('[2001:db8::1]:47801'));
      await a.ping(_at(b));
    }
    expect(logs.where((l) => l.startsWith('socket closed by the system')), isEmpty);
    expect(logs.where((l) => l.startsWith('send refused')), hasLength(1));
    expect(a.door.noIpv6Route, isTrue);
    unawaited(a.ping('[2001:db8::1]:47801'));
    expect(await a.ping(_at(b)), isTrue);
  });
}
