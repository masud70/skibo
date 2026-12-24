// A pretend internet for tests. All of the protocol's real code runs on top;
// only the packets' journey is simulated: home routers, mobile networks,
// networks that block Skibo's packets, and the members of the public phone
// book, each doing what the real ones were seen to do.
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hc;
import 'package:skibo_link/core.dart';
import 'package:skibo_link/src/bencode.dart';
import 'package:skibo_link/src/book.dart';

const kPort = 47801;

enum V6 { none, open, replies } // no IPv6 / lets anything in / lets in replies only

/// How IPv4 leaves the network. [nat]: a home router, one public port for a
/// phone whatever it talks to. [strict]: another public port for every
/// destination, out of a block of 64 that belongs to the phone for a while.
enum V4 { none, public, nat, strict }

class Net {
  final String name;
  final String? v6Prefix, v4Prefix, v4Public;
  final V6 v6;
  final V4 v4;

  /// False: a guest network that lets no such packets out at all.
  bool udp;

  /// Whether its phones can talk to each other (guest Wi-Fi often forbids it).
  final bool inside;

  /// Weak mobile data: so many seconds more for every packet, in and out.
  double slow = 0;

  Net(
    this.name, {
    this.v6Prefix,
    this.v6 = V6.none,
    this.v4 = V4.none,
    this.v4Prefix,
    this.v4Public,
    this.udp = true,
    this.inside = true,
  });

  static int _n = 0;

  factory Net.home({bool ipv6 = true, V4 v4 = V4.nat, bool inside = true}) {
    final n = ++_n;
    return Net(
      'home $n',
      v6Prefix: ipv6 ? '2001:db8:$n::' : null,
      v6: ipv6 ? V6.replies : V6.none,
      v4: v4,
      v4Prefix: '10.${n % 250}.0.',
      v4Public: '81.2.${n ~/ 250}.${n % 250}',
      inside: inside,
    );
  }

  factory Net.mobile({V6 ipv6 = V6.none}) {
    final n = ++_n;
    return Net(
      'mobile $n',
      v6Prefix: ipv6 == V6.none ? null : '2001:db8:$n::',
      v6: ipv6,
      v4: V4.strict,
      v4Prefix: '100.64.${n % 250}.',
      v4Public: '82.3.${n ~/ 250}.${n % 250}',
      inside: false,
    );
  }

  factory Net.blocked() => Net.home()..udp = false;

  // --- the router
  final _flows = <String, DateTime>{};
  final _maps = <String, (int, DateTime)>{};
  final _rev = <int, String>{};
  final _filter = <String, DateTime>{};
  final _blocks = <String, List<int>>{};
  final _rng = Random(7);
  var _next = 40000;
}

class Host {
  final String name;
  final int n; // the last part of every address it gets
  Net net;
  Door? door;
  Host(this.name, this.n, this.net);

  String? get v6 => net.v6Prefix == null ? null : InternetAddress('${net.v6Prefix}$n').address;
  String? get v4 => net.v4Prefix == null ? null : '${net.v4Prefix}$n';

  Map<String, List<String>> get interfaces => {
    'wlan0': [if (v6 != null) '[$v6]:$kPort', if (v4 != null) '$v4:$kPort'],
  };
}

class Sim {
  final LinkTimes t;
  final hosts = <Host>[];
  final nets = <Net>{};
  final book = <String, SimMember>{};
  final _rng = Random(3);

  /// Share of packets that get lost on the way.
  double loss = 0;
  int delivered = 0, dropped = 0;

  /// The most ports of one address that one phone ever tried.
  int portsTried = 0;
  final _tried = <String, Set<int>>{};

  Sim(this.t);

  /// Puts [count] members into the phone book, some of them gone.
  void members(int count, {double gone = 0.1}) {
    for (var i = 0; i < count; i++) {
      final m = SimMember(this, InternetAddress('51.15.${i ~/ 200}.${1 + i % 200}'), 6881)
        ..alive = _rng.nextDouble() >= gone
        ..cas = _rng.nextDouble() < 0.85;
      book['${m.ip.address}:${m.port}'] = m;
    }
    for (final m in book.values) {
      m.others = book.values.toList();
    }
  }

  List<Member> get starters => [for (final m in book.values.take(24)) Member(m.id, m.ip, m.port)];

  void add(Host h, Door d) {
    hosts.add(h);
    nets.add(h.net);
    h.door = d;
    d.debugInterfaces = h.interfaces;
    d.debugSend = (ip, port, data) => _route(h, ip, port, Uint8List.fromList(data));
  }

  /// The phone leaves for another network.
  void move(Host h, Net to) {
    nets.add(to);
    h.net = to;
    h.door?.debugInterfaces = h.interfaces;
  }

  Duration _way(double slow) => t.s(0.02 + _rng.nextDouble() * 0.03 + slow * (0.7 + _rng.nextDouble() * 0.6));
  void _drop() => dropped++;

  void _deliver(Net from, Host to, String ip, int port, Uint8List data) {
    if (_rng.nextDouble() < loss) return _drop();
    delivered++;
    final net = to.net;
    Timer(_way(from.slow + net.slow), () {
      if (to.net == net) to.door?.debugReceive(InternetAddress(ip), port, data);
    });
  }

  static const idle = 60;

  void _route(Host h, InternetAddress dst, int dport, Uint8List data) {
    final from = h.net, d = dst.address;
    final tried = _tried['${h.name}>$d'] ??= {};
    tried.add(dport);
    portsTried = max(portsTried, tried.length);
    // On the same network.
    for (final x in hosts) {
      if (x.net == from && x != h && (x.v6 == d || x.v4 == d) && dport == kPort) {
        if (!from.inside) return _drop();
        return _deliver(from, x, dst.type == InternetAddressType.IPv6 ? h.v6! : h.v4!, kPort, data);
      }
    }
    if (!from.udp) return _drop();
    if (dst.type == InternetAddressType.IPv6) {
      final s = h.v6;
      if (s == null) return _drop();
      if (from.v6 == V6.replies) from._flows['$s:$kPort|$d:$dport'] = DateTime.now();
      for (final x in hosts) {
        final to = x.net;
        if (x.v6 != d || dport != kPort) continue;
        if (!to.udp || (to.v6 == V6.replies && !t.within(to._flows['$d:$dport|$s:$kPort'], idle))) return _drop();
        return _deliver(from, x, s, kPort, data);
      }
      return _drop();
    }
    final priv = h.v4;
    if (priv == null || from.v4 == V4.none) return _drop();
    final remote = '$d:$dport';
    final (sip, sport) = from.v4 == V4.public ? (priv, kPort) : (from.v4Public!, _out4(from, priv, remote));
    final member = book[remote];
    if (member != null) {
      if (!member.alive || _rng.nextDouble() < loss) return _drop();
      final net = h.net;
      Timer(_way(net.slow), () {
        final answer = member.answer(data, InternetAddress(sip), sport);
        if (answer == null) return;
        Timer(_way(net.slow), () {
          if (h.net == net) h.door?.debugReceive(member.ip, member.port, answer);
        });
      });
      return;
    }
    for (final to in nets) {
      if (to.v4 == V4.public) {
        for (final x in hosts) {
          if (x.net == to && x.v4 == d && dport == kPort) return _deliver(from, x, sip, sport, data);
        }
      } else if (to.v4Public == d && to.udp) {
        final inside = t.within(to._filter['$dport|$sip:$sport'], idle) ? to._rev[dport] : null;
        for (final x in hosts) {
          if (x.net == to && x.v4 == inside) return _deliver(from, x, sip, sport, data);
        }
        return _drop();
      }
    }
    _drop();
  }

  int _out4(Net net, String inside, String remote) {
    final now = DateTime.now(), key = net.v4 == V4.strict ? '$inside|$remote' : inside;
    final had = net._maps[key];
    int port;
    if (had != null && (net.v4 != V4.strict || t.within(had.$2, idle))) {
      port = had.$1;
    } else if (net.v4 == V4.strict) {
      final block = net._blocks[inside] ??= [];
      if (block.isEmpty) {
        final g = 200 + net._rng.nextInt(700);
        block.addAll([for (var i = 0; i < 64; i++) g * 64 + i]..shuffle(net._rng));
      }
      port = block.removeLast();
    } else {
      port = net._rev.containsKey(kPort) ? net._next++ : kPort;
    }
    net._maps[key] = (port, now);
    net._rev[port] = inside;
    net._filter['$port|$remote'] = now;
    return port;
  }
}

/// A member of the public phone book: answers `ping`, `get` and `put` as BEP
/// 5 and 44 say.
class SimMember {
  final Sim sim;
  final Uint8List id = randomBytes(20);
  final InternetAddress ip;
  final int port;
  final Uint8List _secret = randomBytes(8);
  List<SimMember> others = const [];
  bool alive = true, cas = true, omitUnchanged = false;
  final notes = <String, (Uint8List k, int seq, Uint8List sig, Uint8List v)>{};
  int puts = 0, gets = 0;
  static final _checked = <String>{};
  SimMember(this.sim, this.ip, this.port);

  Uint8List _token(InternetAddress from) =>
      Uint8List.fromList(hc.sha1.convert([..._secret, ...from.rawAddress]).bytes.sublist(0, 8));

  Uint8List? answer(Uint8List data, InternetAddress from, int fromPort) {
    final m = bdecode(data) as Map<String, Object>;
    if (m['ro'] != 1) throw StateError('a phone must say that it only asks');
    final a = m['a'] as Map<String, Object>;
    Uint8List error(int code) => bencode({
      't': m['t']!,
      'y': 'e',
      'e': <Object>[code, 'no'],
      'ip': packAddr(from, fromPort),
    });
    final r = <String, Object>{'id': id};
    switch (ascii(m['q']!)) {
      case 'ping':
        break;
      case 'find_node':
      case 'get':
        gets++;
        final target = a['target'] as Uint8List, note = notes[hex(target)], known = a['seq'];
        final near = others.toList()..sort((x, y) => _cmp(target, x.id, y.id));
        r['nodes'] = concat([
          for (final o in near.take(8)) ...[o.id, packAddr(o.ip, o.port)],
        ]);
        r['token'] = _token(from);
        if (note != null) {
          if (!omitUnchanged || known != note.$2) r['seq'] = note.$2;
          if (known is! int || note.$2 > known) {
            r
              ..['k'] = note.$1
              ..['sig'] = note.$3
              ..['v'] = note.$4;
          }
        }
      case 'put':
        final k = a['k'] as Uint8List, v = a['v'] as Uint8List, sig = a['sig'] as Uint8List, seq = a['seq'] as int;
        final target = hex(hc.sha1.convert(k).bytes), had = notes[target];
        if (!bytesEqual(a['token'] as Uint8List, _token(from))) return error(203);
        if (bencode(v).length > 1000) return error(205);
        if (had != null) {
          if (cas && a['cas'] is int && a['cas'] != had.$2) return error(301);
          if (seq < had.$2) return error(302);
          // The same number with other words: it says yes, and keeps the old.
          if (seq == had.$2) break;
        }
        puts++;
        notes[target] = (k, seq, sig, v);
        unawaited(_check(target, k, seq, sig, v));
      default:
        return error(204);
    }
    return bencode({'t': m['t']!, 'y': 'r', 'r': r, 'ip': packAddr(from, fromPort)});
  }

  static String ascii(Object b) => String.fromCharCodes(b as Uint8List);

  // Verified once for all members, and after the answer: it only has to be
  // noticed that a phone signs badly.
  Future<void> _check(String target, Uint8List k, int seq, Uint8List sig, Uint8List v) async {
    if (!_checked.add(hex(sig))) return;
    if (!await Crypto.verify(k, concat([utf8b('3:seqi${seq}e1:v'), bencode(v)]), sig)) {
      throw StateError('badly signed note');
    }
  }

  static int _cmp(List<int> t, List<int> a, List<int> b) {
    for (var i = 0; i < 20; i++) {
      final d = (a[i] ^ t[i]) - (b[i] ^ t[i]);
      if (d != 0) return d;
    }
    return 0;
  }
}
