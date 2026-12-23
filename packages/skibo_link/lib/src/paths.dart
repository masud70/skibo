import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'bytes.dart';
import 'crypto.dart';
import 'door.dart';
import 'pairs.dart';
import 'times.dart';

/// What kind of way leads to a contact's phone.
enum PathKind { sameWifi, ipv6, ipv4, contact }

/// A way to a contact that has been tried: a knock went there and the right
/// answer came back.
class LinkPath {
  final InternetAddress ip;
  final int port;
  final PathKind kind;
  final DateTime since = DateTime.now();
  DateTime heard = DateTime.now();
  Duration rtt;
  int missed = 0;

  /// Its address was given to the app to remember.
  bool saved = false;
  LinkPath(this.ip, this.port, this.kind, this.rtt);
  String get addr => fmtAddr(ip, port);
}

class _Asked {
  final String id;
  final String? addr; // null: a whole group of ports
  final DateTime at = DateTime.now();
  _Asked(this.id, this.addr);
}

/// Knocks: tiny packets that find out where a contact can be reached, and
/// open this side's router for what comes back.
///
///   knock   'SK' 'q' mark 12, number 8
///   answer  'SK' 'r' number 8, proof 12, the address the knock came from
///   carried 'SK' 'p' and a packet of WebRTC's (see [Entrance])
///   passed  'SK' 't' ticket 8 and any of these, by a contact's phone (see [Helpers])
///
/// The mark can only be made, and recognised, by the two of them, and
/// changes every ten minutes. The proof covers the number, so an answer
/// cannot be made up or used twice. Strangers get no answer at all.
class Paths {
  static const _s = 0x53, _k = 0x4B, _q = 0x71, _r = 0x72, _p = 0x70, _t = 0x74;
  final Door door;
  final Pairs pairs;
  final LinkTimes t;
  final _rng = Random();
  final _paths = <String, Map<String, LinkPath>>{}; // contact -> address -> path
  final _owner = <String, String>{}; // address -> contact
  final _asked = <String, _Asked>{};
  final _kept = <String>{};
  final _up = <String>{}; // contacts with a way to them
  final _backAt = <String, DateTime>{};
  Timer? _tick;

  /// Addresses of this phone, to tell what is on the same network.
  List<InternetAddress> mine = const [];

  /// A knock was answered. [fresh]: there was no way to them before.
  void Function(String id, LinkPath path, bool fresh)? onPath;

  /// They knocked: they are there, at this address.
  void Function(String id, InternetAddress ip, int port)? onKnock;

  /// No way leads to them any more.
  void Function(String id)? onLost;

  void Function(InternetAddress by, InternetAddress ip, int port)? onSeenAs;
  void Function(String id, Uint8List packet)? onCarried;
  void Function(Uint8List ticket, Uint8List inside, InternetAddress ip, int port)? onPassed;

  Paths(this.door, this.pairs, this.t) {
    door.onShort = _on;
  }

  void start() => _tick = Timer.periodic(t.s(5), (_) => _keepOpen());

  void stop() {
    _tick?.cancel();
    _paths.clear();
    _owner.clear();
    _asked.clear();
    _kept.clear();
  }

  // ------------------------------------------------------------------ knocks

  void _remember(String nonce, _Asked a) {
    if (_asked.length > 1000) _asked.removeWhere((_, x) => !t.within(x.at, 5));
    if (_asked.length > 4000) _asked.clear();
    _asked[nonce] = a;
  }

  Uint8List _knock(Pair pair, String? addr) {
    final nonce = randomBytes(8);
    _remember(String.fromCharCodes(nonce), _Asked(pair.id, addr));
    return concat([
      const [_s, _k, _q],
      pair.mark(Pairs.knock, Pairs.epoch, pairs.host.identity.ed),
      nonce,
    ]);
  }

  /// Whether an address someone told us is worth a knock.
  bool worth(InternetAddress ip, int port) {
    if (Door.isTicket(ip)) return true;
    if (!Door.sendable(ip) || port < 1024 || port > 65535) return false;
    if (ip.isLoopback) return door.preferredPort == 0; // only in tests
    return !mine.contains(ip) || port != door.port;
  }

  void knock(String id, InternetAddress ip, int port) {
    final pair = pairs.ready(id);
    if (pair == null) {
      unawaited(pairs.of(id).then((p) => p == null ? null : knock(id, ip, port)));
      return;
    }
    if (!worth(ip, port)) return;
    door.send(ip, port, _knock(pair, fmtAddr(ip, port)));
  }

  static const maxPorts = 128;

  /// Knocks at whole groups of 64 neighbouring ports: a strict network gives
  /// its next port out of the group it uses now. Never more than
  /// [maxPorts] at once; the caller counts the rounds.
  void knockGroups(String id, InternetAddress ip, List<int> groups) {
    final pair = pairs.ready(id);
    if (pair == null || !worth(ip, 65535) || isPrivateAddress(ip)) return;
    final packet = _knock(pair, null);
    var left = maxPorts;
    for (final g in groups) {
      for (var p = g * 64; p < g * 64 + 64 && left > 0; p++) {
        if (p < 1024) continue;
        left--;
        door.send(ip, p, packet);
      }
    }
  }

  void _on(Uint8List b, InternetAddress from, int port) {
    switch (b[2]) {
      case _p:
        final id = _owner[fmtAddr(from, port)];
        if (id == null) return;
        final path = _paths[id]?[fmtAddr(from, port)];
        path?.heard = DateTime.now();
        onCarried?.call(id, Uint8List.sublistView(b, 3));
      case _t when b.length > 11:
        onPassed?.call(b.sublist(3, 11), Uint8List.sublistView(b, 11), from, port);
      case _q when b.length == 23:
        final pair = pairs.who(Pairs.knock, Uint8List.sublistView(b, 3, 15), Pairs.epoch);
        if (pair == null) return;
        door.heardFrom(from);
        final nonce = b.sublist(15, 23), addr = packAddr(from, port);
        door.send(
          from,
          port,
          concat([
            const [_s, _k, _r],
            nonce,
            _proof(pair, nonce, addr, pairs.host.identity.ed),
            addr,
          ]),
        );
        _knockBack(pair, from, port);
        onKnock?.call(pair.id, from, port);
      case _r when b.length == 29 || b.length == 41:
        _answered(b, from, port);
    }
  }

  static Uint8List _proof(Pair pair, List<int> nonce, List<int> addr, List<int> by) =>
      Crypto.sha256(concat([utf8b('skibo/answer/v2'), pair.key, nonce, addr, by])).sublist(0, 12);

  /// They got through to me; now see whether I get through to them there.
  void _knockBack(Pair pair, InternetAddress ip, int port) {
    final addr = fmtAddr(ip, port), had = _paths[pair.id]?[addr];
    if (had != null && t.within(had.heard, 5)) return;
    if (t.within(_backAt[addr], 1)) return;
    if (_backAt.length > 500) _backAt.clear();
    _backAt[addr] = DateTime.now();
    door.send(ip, port, _knock(pair, addr));
  }

  void _answered(Uint8List b, InternetAddress from, int port) {
    final nonce = b.sublist(3, 11);
    final asked = _asked[String.fromCharCodes(nonce)];
    if (asked == null || !t.within(asked.at, 5)) return;
    final pair = pairs.ready(asked.id);
    if (pair == null || !bytesEqual(b.sublist(11, 23), _proof(pair, nonce, b.sublist(23), pair.ed))) return;
    if (pairs.host.peer(asked.id)?.blocked ?? false) return;
    door.heardFrom(from);
    if (asked.addr != null) _asked.remove(String.fromCharCodes(nonce));
    final me = unpackAddr(b.sublist(23));
    if (me != null && !Door.isTicket(from) && !Door.isTicket(me.$1)) onSeenAs?.call(from, me.$1, me.$2);
    _confirm(asked.id, from, port, DateTime.now().difference(asked.at));
  }

  void _confirm(String id, InternetAddress ip, int port, Duration rtt) {
    final addr = fmtAddr(ip, port), fresh = _up.add(id);
    final all = _paths[id] ??= {};
    final had = all[addr];
    if (had != null) {
      had
        ..heard = DateTime.now()
        ..missed = 0
        ..rtt = rtt;
    } else {
      if (all.length >= 6) {
        final worst = all.values.reduce((a, b) => _order(a, b) > 0 ? a : b);
        all.remove(worst.addr);
        _owner.remove(worst.addr);
      }
      all[addr] = LinkPath(ip, port, kindOf(ip), rtt);
      _owner[addr] = id;
    }
    onPath?.call(id, all[addr]!, fresh);
  }

  PathKind kindOf(InternetAddress ip) {
    if (Door.isTicket(ip)) return PathKind.contact;
    if (ip.isLoopback || mine.any((a) => sameNetwork(a, ip))) return PathKind.sameWifi;
    if (ip.type == InternetAddressType.IPv6) return PathKind.ipv6;
    final r = ip.rawAddress;
    return isPrivateAddress(ip) && r[0] != 100 ? PathKind.sameWifi : PathKind.ipv4;
  }

  // ------------------------------------------------------------------- paths

  static int _order(LinkPath a, LinkPath b) =>
      a.kind != b.kind ? a.kind.index - b.kind.index : a.rtt.compareTo(b.rtt);

  Iterable<LinkPath> _open(String id) =>
      (_paths[id]?.values ?? const <LinkPath>[]).where((p) => t.within(p.heard, 40) && p.missed < 3);

  /// The best way to a contact now, or null: the same Wi-Fi before IPv6
  /// before IPv4 before a contact's phone.
  LinkPath? best(String id) {
    LinkPath? b;
    for (final p in _open(id)) {
      if (b == null || _order(p, b) < 0) b = p;
    }
    return b;
  }

  /// The best way that does not lead through a contact's phone.
  LinkPath? direct(String id) {
    final all = _open(id).where((p) => p.kind != PathKind.contact).toList()..sort(_order);
    return all.firstOrNull;
  }

  /// A packet for the phone at [ip], to be passed on by it, or passed on to it.
  void pass(InternetAddress ip, int port, List<int> ticket, List<int> inside) => door.send(
    ip,
    port,
    Uint8List(inside.length + 11)
      ..[0] = _s
      ..[1] = _k
      ..[2] = _t
      ..setRange(3, 11, ticket)
      ..setRange(11, inside.length + 11, inside),
  );

  /// Contacts whose openings are kept alive with a knock now and then.
  /// Routers forget an opening after about a minute of silence.
  void keep(String id, bool on) {
    if (on) {
      _kept.add(id);
    } else {
      _kept.remove(id);
    }
  }

  void _checkLost(String id) {
    if (best(id) == null && _up.remove(id)) onLost?.call(id);
  }

  /// Something says that these ways may be gone (the link broke, or they rang
  /// from elsewhere): each counts again once a new knock is answered.
  void doubt(String id) {
    final all = [...?_paths[id]?.values];
    for (final p in all) {
      p.missed = 3;
    }
    _checkLost(id);
    for (final p in all) {
      knock(id, p.ip, p.port);
    }
  }

  final _knockedAt = <String, DateTime>{};

  void _keepOpen() {
    for (final id in _paths.keys.toList()) {
      final all = _paths[id]!;
      for (final p in all.values.toList()) {
        if (p.missed >= 3 || !t.within(p.heard, 60)) {
          all.remove(p.addr);
          _owner.remove(p.addr);
          _knockedAt.remove(p.addr);
        }
      }
      if (all.isEmpty) _paths.remove(id);
      _checkLost(id);
      if (!_kept.contains(id)) continue;
      for (final p in all.values.toList()..sort(_order)) {
        // Every 15 s; at once again when an answer is overdue.
        final last = _knockedAt[p.addr];
        if (last != null && t.within(last, 14) && p.missed == 0) continue;
        if (last != null && p.heard.isBefore(last)) p.missed++;
        _knockedAt[p.addr] = DateTime.now();
        knock(id, p.ip, p.port);
      }
    }
  }

  /// A new network: every opening was made from the old one.
  /// Returns where each contact was, to knock there again at once.
  Map<String, List<(InternetAddress, int)>> networkChanged() {
    final was = {
      for (final e in _paths.entries)
        e.key: [for (final p in e.value.values) if (p.kind != PathKind.contact) (p.ip, p.port)],
    };
    _paths.clear();
    _owner.clear();
    _asked.clear();
    _backAt.clear();
    _knockedAt.clear();
    _up.clear();
    return was;
  }

  /// A path through a contact's phone is over.
  void close(InternetAddress ip, int port) {
    final addr = fmtAddr(ip, port), id = _owner.remove(addr);
    if (id == null) return;
    _paths[id]?.remove(addr);
    _checkLost(id);
  }

  void forget(String id) {
    for (final p in _paths.remove(id)?.values ?? const <LinkPath>[]) {
      _owner.remove(p.addr);
    }
    _kept.remove(id);
    _up.remove(id);
  }

  /// The best way, or while all of them are in doubt, the one that was best.
  LinkPath? likely(String id) =>
      best(id) ?? _paths[id]?.values.fold<LinkPath?>(null, (b, p) => b == null || _order(p, b) < 0 ? p : b);

  /// Sends a packet of WebRTC's over the best path. It costs nothing if that
  /// is gone.
  bool carry(String id, Uint8List packet) {
    final p = likely(id);
    if (p == null) return false;
    door.send(
      p.ip,
      p.port,
      Uint8List(packet.length + 3)
        ..[0] = _s
        ..[1] = _k
        ..[2] = _p
        ..setRange(3, packet.length + 3, packet),
    );
    return true;
  }

  /// Between 0 and 1: so that many phones do not all act at the same moment.
  double get jitter => _rng.nextDouble();
}
