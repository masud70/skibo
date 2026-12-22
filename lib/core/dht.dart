import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'bytes.dart';
import 'stun.dart';

/// Skibo's distributed hash table: a small Kademlia run by users' own devices.
///
/// Beyond classic Kademlia it adds:
///  * listen/notify: a device can ask the nodes that hold a key to tell it
///    when a value arrives (this is how doorbells ring without servers);
///  * address checks: every response says what address it saw the sender
///    from, and the same UDP port answers STUN, so no STUN servers are needed;
///  * LAN discovery over multicast, so phones on one Wi-Fi find each other
///    with no internet at all.
const kK = 8;
const kAlpha = 3;
const kLanGroup = '239.255.77.77';
const kLanPort = 47777;

/// Carried by every DHT packet. Only Skibo answers Skibo, so another app (or
/// an older build) that speaks the same format is never counted as a device.
const kNet = 'skibo/1';

typedef ValueHandler = void Function(String vid, Uint8List data);

class Peer {
  final Uint8List id;
  InternetAddress ip;
  int port;
  DateTime seen = DateTime.now();
  int fails = 0;
  Peer(this.id, this.ip, this.port);
  String get addr => fmtAddr(ip, port);
}

String fmtAddr(InternetAddress ip, int port) =>
    ip.type == InternetAddressType.IPv6 ? '[${ip.address}]:$port' : '${ip.address}:$port';

(InternetAddress, int)? parseAddr(String s) {
  try {
    if (s.startsWith('[')) {
      final i = s.indexOf(']:');
      return (InternetAddress(s.substring(1, i)), int.parse(s.substring(i + 2)));
    }
    final i = s.lastIndexOf(':');
    return (InternetAddress(s.substring(0, i)), int.parse(s.substring(i + 1)));
  } catch (_) {
    return null;
  }
}

int distanceCmp(List<int> target, List<int> a, List<int> b) {
  for (var i = 0; i < target.length; i++) {
    final da = a[i] ^ target[i], db = b[i] ^ target[i];
    if (da != db) return da - db;
  }
  return 0;
}

int _bucketOf(List<int> self, List<int> other) {
  for (var i = 0; i < self.length; i++) {
    final x = self[i] ^ other[i];
    if (x != 0) return i * 8 + (8 - x.bitLength);
  }
  return self.length * 8;
}

class _Val {
  final Uint8List data;
  final DateTime exp;
  _Val(this.data, this.exp);
  bool get live => exp.isAfter(DateTime.now());
}

class _Listen {
  final Uint8List key;
  final ValueHandler handler;
  final seen = <String>{};
  List<Peer> nodes = [];
  DateTime looked = DateTime.fromMillisecondsSinceEpoch(0);
  _Listen(this.key, this.handler);
}

class Dht {
  final Uint8List id;
  final int preferredPort;
  final bool lan;
  RawDatagramSocket? _sock;
  RawDatagramSocket? _lanSock;
  bool _v6 = false;
  int port = 0;
  final _buckets = List.generate(161, (_) => <Peer>[]);
  final _pending = <String, Completer<Map<String, dynamic>?>>{};
  final _store = <String, Map<String, _Val>>{};
  final _remoteListeners = <String, Map<String, DateTime>>{};
  final _listens = <String, _Listen>{};

  /// peer address -> the address that peer saw us coming from.
  final observed = <String, String>{};
  // A home device is a mutually known rendezvous, even if Kademlia puts it
  // outside the closest eight nodes, or a dual-stack peer changes address.
  final homes = <String>{};
  Timer? _tick;
  bool _stopped = true; // until start()
  Timer? _reopenTimer;
  DateTime? _openedAt;
  int _churn = 0;

  /// The first send that returned zero; if the socket dies right after, it
  /// is why (see [_lost]). After a refused send Dart closes the socket in a
  /// microtask, so the rest of the same burst still goes out and proves
  /// nothing, and once it is closing every send returns zero. Only a send
  /// that works on a later turn clears it: that zero was a full buffer.
  (InternetAddress, DateTime)? _firstRefused;
  bool _refusedThisTurn = false;
  int? _lastErrno;

  /// Destinations the system just refused ("no route", "host unreachable"),
  /// skipped for a while: one more refused send would cost the whole socket.
  final _unroutable = <String, DateTime>{};

  /// Per address family: no route at all until then. A phone on Wi-Fi may
  /// have IPv6 addresses but no IPv6 way out (Android drops the IPv6 route
  /// when it thinks IPv6 on that network is broken).
  final _noRoute = <InternetAddressType, DateTime>{};

  /// True once IPv6 had no way out on the current network: the phone has
  /// IPv6 addresses, but nothing beyond its own network is reachable by them.
  bool get noIpv6Route => _noIpv6;
  bool _noIpv6 = false;
  void Function(List<String> peerAddrs)? onPeers;
  void Function(String msg)? log;

  /// Recognises a contact's knock (see [knock]) and returns the tag to send
  /// back, or null for a stranger. Runs inside the reply, so it must be quick.
  String? Function(String tag, InternetAddress ip, int port)? onKnock;

  /// Logs every query (type and sender only), for running a home device.
  bool verbose = false;

  /// Tests only: the errno the system should refuse a send to this address with.
  int? Function(InternetAddress ip)? debugRefuse;

  /// Tests only: a simulated internet. Packets go to [debugSend] instead of
  /// the socket and come back through [debugReceive]; [debugInterfaces]
  /// stands in for the phone's own addresses.
  void Function(InternetAddress ip, int port, List<int> data)? debugSend;
  Map<String, List<String>>? debugInterfaces;
  void debugReceive(InternetAddress from, int port, List<int> data) =>
      _onDatagram(Datagram(Uint8List.fromList(data), from, port));

  Dht({Uint8List? id, this.preferredPort = 47801, this.lan = true}) : id = id ?? randomBytes(20);

  List<Peer> get peers => [for (final b in _buckets) ...b];
  bool get running => _sock != null;

  List<int> get _ports => preferredPort == 0 ? [0] : [for (var p = preferredPort; p < preferredPort + 40; p++) p];

  Future<void> start() async {
    _stopped = false;
    await _open(_ports);
    if (lan) await _startLan();
    _tick = Timer.periodic(const Duration(seconds: 20), (_) => _maintain());
  }

  Future<void> _open(List<int> ports) async {
    RawDatagramSocket? sock;
    var v6 = false;
    // reuseAddress must be off: Dart turns it on by default for UDP, and then
    // a second app can bind the same port and silently take our packets.
    for (final p in ports) {
      try {
        sock = await RawDatagramSocket.bind(InternetAddress.anyIPv6, p, reuseAddress: false);
        v6 = true;
      } catch (_) {
        try {
          sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, p, reuseAddress: false);
          v6 = false;
        } catch (_) {
          continue;
        }
      }
      break;
    }
    if (sock == null) throw StateError('No free UDP port');
    final s = sock;
    _sock = s;
    _v6 = v6;
    if (v6 && (Platform.isAndroid || Platform.isLinux)) {
      // Send from the phone's stable IPv6 address, not a temporary (privacy)
      // one. Two phones behind different routers only get through if each
      // sends from the very address the other is knocking on: then each
      // router takes the other's knock for a reply (see SkiboNode.knock).
      // IPV6_ADDR_PREFERENCES (72) = IPV6_PREFER_SRC_PUBLIC (2), RFC 5014.
      try {
        s.setRawOption(RawSocketOption.fromInt(RawSocketOption.levelIPv6, 72, 2));
      } catch (e) {
        log?.call('stable source address unavailable: $e');
      }
    }
    port = s.port;
    _openedAt = DateTime.now();
    var errors = 0;
    s.listen(
      (ev) {
        if (ev == RawSocketEvent.closed) return _lost(s);
        if (ev != RawSocketEvent.read) return;
        for (var d = s.receive(); d != null; d = s.receive()) {
          _churn = 0;
          _onDatagram(d);
        }
      },
      onError: (Object e) {
        _lastErrno = e is SocketException ? e.osError?.errorCode : null;
        if (errors++ == 0) log?.call('socket error: $e');
      },
      onDone: () => _lost(s),
    );
  }

  /// Dart closes a UDP socket for good after any failed send (one address the
  /// system refuses is enough), and the phone would then hear nothing until
  /// restarted. Open it again on the same port and renew our listens.
  ///
  /// Android also refuses every send ("operation not permitted") while it
  /// holds a background app off the network, e.g. with the screen off. Then
  /// the socket keeps dying, so wait longer each time (up to 30 s) until a
  /// packet arrives again or the app asks for the network ([ensureOpen]).
  ///
  /// A send to one bad address ("network is unreachable": no IPv6 way out,
  /// or "host unreachable": a contact's old Wi-Fi address) is different: the
  /// network is fine. Reopen at once and stop sending to that address.
  void _lost(RawDatagramSocket s) {
    if (_stopped || _sock != s) return;
    _sock = null;
    final now = DateTime.now();
    final errno = _lastErrno;
    _lastErrno = null;
    final first = _firstRefused;
    _firstRefused = null;
    if (first != null &&
        now.difference(first.$2) < const Duration(seconds: 2) &&
        errno != null &&
        !_cutOff.contains(errno)) {
      final ip = first.$1;
      _unroutable[ip.address] = now.add(const Duration(minutes: 2));
      if (_enetunreach.contains(errno)) {
        _noRoute[ip.type] = now.add(const Duration(minutes: 1));
        if (ip.type == InternetAddressType.IPv6) _noIpv6 = true;
      }
      if (_churn < 3) {
        log?.call('send refused (errno $errno) on ${ip.type.name}; skipping that address, reopening now');
      }
      unawaited(_reopen(refresh: false));
      return;
    }
    final quick = now.difference(_openedAt ?? DateTime(0)) < const Duration(seconds: 30);
    _churn = quick ? _churn + 1 : 0;
    final wait = Duration(milliseconds: min(30000, 200 << min(_churn, 8)));
    if (_churn < 3) log?.call('socket closed by the system; reopening in ${wait.inMilliseconds} ms');
    _reopenTimer?.cancel();
    _reopenTimer = Timer(wait, _reopen);
  }

  static const _enetunreach = {101, 51}; // Linux and Android, macOS
  static const _cutOff = {1, 13}; // EPERM, EACCES: the app is held off the network

  /// The phone's networks changed: routes that were missing may exist now.
  void resetRoutes({bool networkChanged = false}) {
    _unroutable.clear();
    _noRoute.clear();
    _noIpv6 = false;
    if (networkChanged) observed.clear();
  }

  Future<void> _reopen({bool refresh = true}) async {
    _reopenTimer?.cancel();
    if (_stopped || _sock != null) return;
    try {
      final was = port;
      await _open([port, ..._ports.where((p) => p != port)]);
      if (_churn < 3 && refresh) log?.call('socket reopened on $port');
      if (!refresh && port == was) return; // remote listens still point here
      await Future.wait([for (final l in _listens.values) _refreshListen(l, true)]);
    } catch (e) {
      log?.call('could not reopen: $e');
      _reopenTimer = Timer(const Duration(seconds: 3), _reopen);
    }
  }

  /// Reopens the socket now if the system closed it (the app is back in front,
  /// or the network changed), instead of waiting out the back-off.
  Future<void> ensureOpen() async {
    if (_stopped || _sock != null) return;
    _churn = 0;
    await _reopen();
  }

  /// Simulates the system closing the socket (tests only).
  void debugKillSocket() => _sock?.close();

  Future<void> stop() async {
    _stopped = true;
    _reopenTimer?.cancel();
    _tick?.cancel();
    _sock?.close();
    _lanSock?.close();
    _sock = null;
    _lanSock = null;
    for (final c in _pending.values) {
      if (!c.isCompleted) c.complete(null);
    }
    _pending.clear();
  }

  // ---------------------------------------------------------------- transport

  /// Whether sending to [ip] makes sense. Besides being useless, these
  /// addresses can make the system refuse the send, which closes the socket.
  static bool sendable(InternetAddress ip) {
    if (ip.isLinkLocal || ip.isMulticast) return false;
    final r = ip.rawAddress;
    if (ip.type == InternetAddressType.IPv4) {
      if (r[0] == 0 || r[0] >= 224) return false; // "this network", multicast, broadcast
      if (r[0] == 192 && r[1] == 0 && r[2] == 0 && r[3] < 8) return false; // 464XLAT, DS-Lite
      return true;
    }
    return r.any((b) => b != 0);
  }

  void _send(InternetAddress ip, int port, List<int> data) {
    if (!sendable(ip) || port <= 0 || port > 65535) return;
    final now = DateTime.now();
    final bad = _unroutable[ip.address];
    if (bad != null) {
      if (now.isBefore(bad)) return;
      _unroutable.remove(ip.address);
    }
    if (now.isBefore(_noRoute[ip.type] ?? DateTime(0))) return;
    final sim = debugSend;
    if (sim != null) return sim(ip, port, data);
    var dst = ip;
    if (_v6 && ip.type == InternetAddressType.IPv4) {
      dst = InternetAddress.fromRawAddress(Uint8List.fromList([...List.filled(10, 0), 0xff, 0xff, ...ip.rawAddress]));
    } else if (!_v6 && ip.type == InternetAddressType.IPv6) {
      return;
    }
    final s = _sock;
    if (s == null) return;
    final refuse = debugRefuse?.call(ip);
    if (refuse != null) {
      // What Dart does when the system refuses a send.
      _refused(ip, now);
      scheduleMicrotask(() {
        _lastErrno = refuse;
        s.close();
      });
      return;
    }
    try {
      // 0 means nothing went out: the socket was busy, or the system refused
      // this address, and then Dart closes the socket in a moment.
      if (s.send(data, dst, port) == 0) {
        _refused(ip, now);
      } else if (!_refusedThisTurn) {
        _firstRefused = null; // The socket was only busy.
      }
    } catch (_) {}
  }

  void _refused(InternetAddress ip, DateTime now) {
    if (_firstRefused != null) return;
    _firstRefused = (ip, now);
    _refusedThisTurn = true;
    Timer.run(() => _refusedThisTurn = false);
  }

  void _sendJson(InternetAddress ip, int port, Map<String, dynamic> m) {
    final data = utf8.encode(jsonEncode({'n': kNet, ...m}));
    if (data.length > 1400) log?.call('large DHT packet: ${data.length} bytes');
    _send(ip, port, data);
  }

  Future<Map<String, dynamic>?> _query(
    InternetAddress ip,
    int port,
    String q,
    Map<String, dynamic> a, {
    Duration timeout = const Duration(seconds: 2),
  }) {
    if (_stopped) return Future.value(null);
    final t = newId(6);
    final c = Completer<Map<String, dynamic>?>();
    _pending[t] = c;
    _sendJson(ip, port, {'y': 'q', 't': t, 'q': q, 'id': b64(id), 'a': a});
    return c.future.timeout(
      timeout,
      onTimeout: () {
        _pending.remove(t);
        _fail(ip, port, q);
        return null;
      },
    );
  }

  void _onDatagram(Datagram d) {
    if (_stopped) return;
    final from = plainAddress(d.address);
    final data = d.data;
    if (isStun(data)) {
      final r = stunBindingResponse(data, from, d.port);
      if (r != null) _send(from, d.port, r);
      return;
    }
    if (data.isEmpty || data[0] != 0x7B) return;
    Map<String, dynamic> m;
    try {
      m = jsonDecode(utf8.decode(data)) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    if (m['n'] != kNet) return;
    final Uint8List pid;
    try {
      pid = unb64(m['id'] as String);
    } catch (_) {
      return;
    }
    if (pid.length != 20 || bytesEqual(pid, id)) return;
    _unroutable.remove(from.address);
    _touch(pid, from, d.port);
    if (m['y'] == 'q') {
      _onQuery(m, from, d.port);
    } else if (m['y'] == 'r') {
      final c = _pending.remove(m['t']);
      if (c == null || c.isCompleted) return;
      final r = Map<String, dynamic>.from(m['r'] as Map? ?? const {});
      if (r['you'] is String) observed[fmtAddr(from, d.port)] = r['you'] as String;
      c.complete(r);
    }
  }

  void _onQuery(Map<String, dynamic> m, InternetAddress from, int port) {
    final a = Map<String, dynamic>.from(m['a'] as Map? ?? const {});
    if (verbose) {
      final k = a['k'] is String ? ' ${(a['k'] as String).substring(0, 6)}' : '';
      log?.call('${m['q']}$k from ${fmtAddr(from, port)}');
    }
    final r = <String, dynamic>{'you': fmtAddr(from, port)};
    try {
      switch (m['q']) {
        case 'ping':
          final kn = a['kn'];
          if (kn is String && kn.length < 40) {
            final back = onKnock?.call(kn, from, port);
            if (back != null) r['kn'] = back;
          }
        case 'find':
          r['nodes'] = _nodesJson(unb64(a['target'] as String));
        case 'get':
          final k = a['k'] as String;
          r['vids'] = _vids(k);
          r['nodes'] = _nodesJson(unb64(k));
        case 'getv':
          final v = _store[a['k']]?[a['i']];
          if (v != null && v.live) r['v'] = {'i': a['i'], 'd': b64(v.data)};
        case 'put':
          _storeValue(a['k'] as String, a['i'] as String, unb64(a['d'] as String), (a['e'] as int?) ?? 120);
        case 'listen':
          final k = a['k'] as String;
          (_remoteListeners[k] ??= {})[fmtAddr(from, port)] = DateTime.now().add(const Duration(seconds: 90));
          r['vids'] = _vids(k);
        case 'notify':
          _deliver(a['k'] as String, a['i'] as String, unb64(a['d'] as String));
        default:
          return;
      }
    } catch (_) {
      return;
    }
    _sendJson(from, port, {'y': 'r', 't': m['t'], 'id': b64(id), 'r': r});
  }

  // ------------------------------------------------------------ routing table

  void _touch(Uint8List pid, InternetAddress ip, int port) {
    final b = _buckets[_bucketOf(id, pid)];
    for (final p in b) {
      if (bytesEqual(p.id, pid)) {
        p
          ..ip = ip
          ..port = port
          ..seen = DateTime.now()
          ..fails = 0;
        return;
      }
    }
    if (b.length < kK) {
      b.add(Peer(pid, ip, port));
      log?.call('peer + ${fmtAddr(ip, port)} (${peers.length})');
      return;
    }
    b.sort((x, y) => y.fails != x.fails ? y.fails - x.fails : x.seen.compareTo(y.seen));
    final worst = b.first;
    if (worst.fails > 0 || DateTime.now().difference(worst.seen) > const Duration(minutes: 10)) {
      b[0] = Peer(pid, ip, port);
    }
  }

  /// A peer is dropped after three unanswered queries in a row, but only if
  /// it has also been silent for a while: a busy phone (or one that just went
  /// to the background) answers late, not never.
  void _fail(InternetAddress ip, int port, [String q = '']) {
    for (final b in _buckets) {
      for (final p in b) {
        if (p.port == port && p.ip.address == ip.address) {
          p.fails++;
          final silent = DateTime.now().difference(p.seen) > const Duration(seconds: 30);
          if (p.fails >= 3 && silent) {
            b.remove(p);
            log?.call('peer - ${p.addr} after ${p.fails} timeouts (${peers.length})');
          } else {
            log?.call('timeout $q to ${p.addr} (${p.fails})');
          }
          return;
        }
      }
    }
  }

  Peer? _known(Uint8List pid) {
    for (final p in _buckets[_bucketOf(id, pid)]) {
      if (bytesEqual(p.id, pid)) return p;
    }
    return null;
  }

  List<Peer> closest(Uint8List target, [int n = kK]) =>
      (peers..sort((a, b) => distanceCmp(target, a.id, b.id))).take(n).toList();

  List<List<String>> _nodesJson(Uint8List target) => [
    for (final p in closest(target)) [b64(p.id), p.addr],
  ];

  // ------------------------------------------------------------------ lookups

  /// Iterative Kademlia lookup: the up-to-K live nodes closest to [target].
  Future<List<Peer>> lookup(Uint8List target) async {
    final short = {for (final p in closest(target)) p.addr: p};
    final asked = <String>{};
    final good = <String, Peer>{};
    int cmp(Peer a, Peer b) => distanceCmp(target, a.id, b.id);
    for (var round = 0; round < 8; round++) {
      final sorted = short.values.toList()..sort(cmp);
      final next = sorted.where((p) => !asked.contains(p.addr)).take(kAlpha).toList();
      if (next.isEmpty) break;
      await Future.wait(
        next.map((p) async {
          asked.add(p.addr);
          final r = await _query(p.ip, p.port, 'find', {'target': b64(target)});
          if (r == null) return;
          good[p.addr] = p;
          for (final n in (r['nodes'] as List? ?? const [])) {
            try {
              final nid = unb64(n[0] as String);
              if (nid.length != 20 || bytesEqual(nid, id)) continue;
              final pa = parseAddr(n[1] as String);
              if (pa == null) continue;
              final peer = _known(nid) ?? Peer(nid, pa.$1, pa.$2);
              short.putIfAbsent(peer.addr, () => peer);
            } catch (_) {}
          }
        }),
      );
      final top = (short.values.toList()..sort(cmp)).take(kK);
      if (top.every((p) => asked.contains(p.addr))) break;
    }
    return (good.values.toList()..sort(cmp)).take(kK).toList();
  }

  /// Pings each address, then looks up our own ID to fill the routing table.
  Future<int> bootstrap(Iterable<String> addrs) async {
    await ensureOpen();
    // An old peer may time out for several seconds after a handover. Restore
    // our subscriptions on the pinned devices independently of those lookups.
    for (final l in _listens.values) {
      unawaited(_listenHomes(l));
    }
    var ok = 0;
    await Future.wait(
      addrs.toSet().map((s) async {
        final pa = parseAddr(s);
        if (pa == null || (pa.$2 == port && _isSelf(pa.$1))) return;
        if (await _query(pa.$1, pa.$2, 'ping', const {}) != null) ok++;
      }),
    );
    if (peers.isNotEmpty) {
      await lookup(id);
      // Listens made before we had peers went nowhere; place them now, so a
      // phone that just joined can be rung right away.
      await Future.wait([for (final l in _listens.values) _refreshListen(l, true, includeHomes: false)]);
    }
    return ok;
  }

  bool _isSelf(InternetAddress ip) => ip.isLoopback;

  // ----------------------------------------------------------- values/listen

  List<String> _vids(String k) => [
    for (final e in (_store[k] ?? const <String, _Val>{}).entries)
      if (e.value.live) e.key,
  ];

  void _storeValue(String k, String vid, Uint8List data, int ttl) {
    if (data.length > 1200 || vid.length > 40) return;
    final m = _store[k] ??= {};
    final isNew = !(m[vid]?.live ?? false);
    m[vid] = _Val(data, DateTime.now().add(Duration(seconds: ttl.clamp(1, 300))));
    if (m.length > 64) m.remove(m.keys.first);
    if (_store.length > 4000) _store.remove(_store.keys.first);
    if (!isNew) return;
    _deliver(k, vid, data);
    final ls = _remoteListeners[k];
    if (ls == null) return;
    final now = DateTime.now();
    ls.removeWhere((_, exp) => exp.isBefore(now));
    for (final addr in ls.keys) {
      final pa = parseAddr(addr);
      if (verbose) log?.call('notify ${k.substring(0, 6)} to $addr');
      if (pa != null) {
        _query(pa.$1, pa.$2, 'notify', {'k': k, 'i': vid, 'd': b64(data)});
      }
    }
  }

  void _deliver(String k, String vid, Uint8List data) {
    if (_stopped) return;
    final l = _listens[k];
    if (l == null || !l.seen.add(vid)) return;
    if (l.seen.length > 1000) l.seen.remove(l.seen.first);
    try {
      l.handler(vid, data);
    } catch (e) {
      log?.call('listener error: $e');
    }
  }

  /// Stores a value on the nodes closest to [key] (and on this device).
  /// Returns how many remote nodes accepted it.
  Future<int> put(Uint8List key, Uint8List data, {required String vid, int ttl = 120}) async {
    final k = b64(key);
    _storeValue(k, vid, data, ttl);
    final pinned = homes.toSet();
    final direct = Future.wait([for (final addr in pinned) putDirect(addr, key, data, vid: vid, ttl: ttl)]);
    final nodes = await lookup(key);
    var ok = 0;
    await Future.wait(
      nodes.where((p) => !pinned.contains(p.addr)).map((p) async {
        final r = await _query(p.ip, p.port, 'put', {'k': k, 'i': vid, 'd': b64(data), 'e': ttl});
        if (r != null) ok++;
      }),
    );
    return ok + (await direct).where((accepted) => accepted).length;
  }

  /// Stores a value straight on one known device, e.g. a contact's own phone.
  Future<bool> putDirect(String addr, Uint8List key, Uint8List data, {required String vid, int ttl = 120}) async {
    final pa = parseAddr(addr);
    if (pa == null) return false;
    final r = await _query(pa.$1, pa.$2, 'put', {'k': b64(key), 'i': vid, 'd': b64(data), 'e': ttl});
    return r != null;
  }

  /// A ping that carries a tag only one contact can recognise. Sent from
  /// behind a home router, it also opens that router for the contact's
  /// reply and for their rings that follow from the same address.
  Future<Map<String, dynamic>?> knock(String addr, String tag) async {
    final pa = parseAddr(addr);
    if (pa == null || (pa.$2 == port && _isSelf(pa.$1))) return null;
    return _query(pa.$1, pa.$2, 'ping', {'kn': tag}, timeout: const Duration(seconds: 3));
  }

  /// Calls [handler] for every value stored under [key], now and as they
  /// arrive, until [unlisten]. Keeps the listen alive on the closest nodes.
  void listen(Uint8List key, ValueHandler handler) {
    final k = b64(key);
    if (_listens.containsKey(k)) return;
    final l = _listens[k] = _Listen(key, handler);
    for (final vid in _vids(k)) {
      _deliver(k, vid, _store[k]![vid]!.data);
    }
    _refreshListen(l, true);
  }

  void unlisten(Uint8List key) => _listens.remove(b64(key));

  bool isListening(Uint8List key) => _listens.containsKey(b64(key));

  Future<void> _refreshListen(_Listen l, bool relook, {bool includeHomes = true}) async {
    final pinned = includeHomes ? _listenHomes(l) : null;
    if (relook || l.nodes.isEmpty) {
      l.nodes = await lookup(l.key);
      l.looked = DateTime.now();
    }
    await Future.wait([
      ?pinned,
      for (final p in l.nodes)
        if (!homes.contains(p.addr)) _subscribe(l, p.ip, p.port),
    ]);
  }

  void pinHome(String addr) {
    final pa = parseAddr(addr);
    if (pa == null || !homes.add(addr)) return;
    for (final l in _listens.values) {
      unawaited(_subscribe(l, pa.$1, pa.$2));
    }
  }

  Future<void> _listenHomes(_Listen l) async {
    await Future.wait([
      for (final addr in homes)
        if (parseAddr(addr) case final pa?) _subscribe(l, pa.$1, pa.$2),
    ]);
  }

  Future<void> _subscribe(_Listen l, InternetAddress ip, int port) async {
    final k = b64(l.key);
    if (_listens[k] != l) return;
    final r = await _query(ip, port, 'listen', {'k': k});
    for (final vid in (r?['vids'] as List? ?? const [])) {
      if (l.seen.contains(vid)) continue;
      final v = await _query(ip, port, 'getv', {'k': k, 'i': vid});
      final val = v?['v'];
      if (val is Map) _deliver(k, vid as String, unb64(val['d'] as String));
    }
  }

  /// Listens for values on [key] stored at one known device.
  Future<void> listenAt(String addr, Uint8List key) async {
    final l = _listens[b64(key)];
    final pa = parseAddr(addr);
    if (l == null || pa == null) return;
    if (l.nodes.any((p) => p.addr == fmtAddr(pa.$1, pa.$2))) return;
    final r = await _query(pa.$1, pa.$2, 'ping', const {});
    if (r == null) return;
    final p = peers.where((p) => p.port == pa.$2 && p.ip.address == pa.$1.address);
    if (p.isNotEmpty) l.nodes.add(p.first);
  }

  // -------------------------------------------------------------- maintenance

  void _maintain() {
    final now = DateTime.now();
    for (final m in _store.values) {
      m.removeWhere((_, v) => !v.live);
    }
    _store.removeWhere((_, m) => m.isEmpty);
    for (final m in _remoteListeners.values) {
      m.removeWhere((_, exp) => exp.isBefore(now));
    }
    for (final l in _listens.values) {
      _refreshListen(l, now.difference(l.looked) > const Duration(minutes: 2));
    }
    for (final p in peers.where((p) => now.difference(p.seen) > const Duration(minutes: 2)).take(6)) {
      _query(p.ip, p.port, 'ping', const {});
    }
    if (peers.length < kK && peers.isNotEmpty) lookup(id);
    _beacon();
    onPeers?.call([for (final p in peers.take(40)) p.addr]);
  }

  // ------------------------------------------------------------ LAN discovery

  Future<void> _startLan() async {
    try {
      final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, kLanPort, reuseAddress: true, reusePort: true);
      s.multicastLoopback = true;
      s.joinMulticast(InternetAddress(kLanGroup));
      s.listen((ev) {
        if (ev != RawSocketEvent.read) return;
        for (var d = s.receive(); d != null; d = s.receive()) {
          try {
            final m = jsonDecode(utf8.decode(d.data)) as Map;
            if (m['skibo'] != 1 || m['id'] == b64(id)) continue;
            _query(d.address, m['port'] as int, 'ping', const {});
          } catch (_) {}
        }
      });
      _lanSock = s;
      _beacon();
    } catch (e) {
      log?.call('LAN discovery unavailable: $e');
    }
  }

  void _beacon() {
    try {
      _lanSock?.send(
        utf8.encode(jsonEncode({'skibo': 1, 'id': b64(id), 'port': port})),
        InternetAddress(kLanGroup),
        kLanPort,
      );
    } catch (_) {}
  }

  // -------------------------------------------------------------- addresses

  /// This device's own addresses: LAN IPv4 and global IPv6, grouped by
  /// network interface (Wi-Fi, mobile data, ...) in the system's order.
  Future<Map<String, List<String>>> _ownByInterface() async {
    final sim = debugInterfaces;
    if (sim != null) return sim;
    final out = <String, List<String>>{};
    try {
      for (final ni in await NetworkInterface.list(includeLoopback: false)) {
        for (final a in ni.addresses) {
          if (a.isLinkLocal || a.isLoopback || !sendable(a)) continue;
          if (a.type == InternetAddressType.IPv6) {
            if (!_v6 || (a.rawAddress[0] & 0xE0) != 0x20) continue;
          }
          (out[ni.name] ??= []).add(fmtAddr(a, port));
        }
      }
    } catch (_) {}
    return out;
  }

  Future<List<String>> localAddrs() async => [for (final l in (await _ownByInterface()).values) ...l];

  /// Addresses worth telling contacts: own addresses plus public addresses
  /// other devices saw us at. Takes an IPv6 address from every network, not
  /// just the first: a phone on Wi-Fi usually keeps mobile data up too, and
  /// that address is how a contact at home can still reach it once it
  /// leaves the Wi-Fi (mobile networks often let IPv6 in; home routers don't).
  Future<List<String>> advertised() async {
    final by = await _ownByInterface();
    final own = [for (final l in by.values) ...l];
    // Up to two per network: the stable address (which Skibo sends from) and
    // a temporary one; Dart can't tell which is which.
    final v6 = [for (final l in by.values) ...l.where((a) => a.startsWith('[')).take(2)].take(6);
    final v4 = own.where((a) => !a.startsWith('[')).take(2);
    // What peers saw us as, minus loopback (only meaningful on this machine).
    final seen = observed.values
        .where((a) => !own.contains(a) && !a.startsWith('127.') && !a.startsWith('[::1]'))
        .toSet()
        .take(2);
    return {...v6, ...v4, ...seen}.toList();
  }
}
