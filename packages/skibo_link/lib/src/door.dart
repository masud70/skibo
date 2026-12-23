import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'bytes.dart';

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

/// A private or local address: on this network, not the internet. Carriers'
/// shared addresses (100.64/10) count: nobody outside can use them.
bool isPrivateAddress(InternetAddress a) {
  final r = a.rawAddress;
  if (a.type == InternetAddressType.IPv6) return (r[0] & 0xE0) != 0x20;
  return r[0] == 10 ||
      r[0] == 127 ||
      (r[0] == 172 && r[1] >= 16 && r[1] < 32) ||
      (r[0] == 192 && r[1] == 168) ||
      (r[0] == 100 && r[1] >= 64 && r[1] < 128);
}

/// Same IPv6 /64 or IPv4 /24.
bool sameNetwork(InternetAddress x, InternetAddress y) {
  if (x.type != y.type) return false;
  final a = x.rawAddress, b = y.rawAddress, n = x.type == InternetAddressType.IPv6 ? 8 : 3;
  for (var i = 0; i < n; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

typedef PacketHandler = void Function(Uint8List data, InternetAddress from, int port);

/// The one UDP port a phone uses for everything: knocks, rings, the phone
/// book and WebRTC's packets. Because it is always the same port, whatever
/// opens a router for one of them opens it for all. The first byte says what
/// a packet is.
class Door {
  final int preferredPort;
  RawDatagramSocket? _sock;
  bool _v6 = false;
  int port = 0;
  bool _stopped = true; // until open()
  Timer? _reopenTimer;
  DateTime? _openedAt;
  int _churn = 0;

  /// '{': rings (see Wire). 'd': the public phone book. 'SK': knocks and
  /// carried packets (see Paths). Anything else gets no answer.
  PacketHandler? onJson, onBook, onShort;

  /// The socket is new: on another port ([onNewPort]), or back after the
  /// system closed it ([onReopen]).
  final onNewPort = <void Function()>[];
  final onReopen = <void Function()>[];

  /// A packet for a path through a contact's phone (see [ticketAddress]).
  void Function(InternetAddress ticket, List<int> data)? onTicket;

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

  void Function(String msg)? log;

  /// Packets and bytes since the start (with 28 bytes of headers each).
  int packetsOut = 0, bytesOut = 0, packetsIn = 0, bytesIn = 0;

  /// Tests only: the errno the system should refuse a send to this address with.
  int? Function(InternetAddress ip)? debugRefuse;

  /// Tests only: a simulated internet. Packets go to [debugSend] instead of
  /// the socket and come back through [debugReceive]; [debugInterfaces]
  /// stands in for the phone's own addresses.
  void Function(InternetAddress ip, int port, List<int> data)? debugSend;
  Map<String, List<String>>? debugInterfaces;
  void debugReceive(InternetAddress from, int port, List<int> data) =>
      dispatch(Uint8List.fromList(data), from, port);

  Door({this.preferredPort = 47801});

  bool get running => _sock != null;

  /// Only while IPv6 is suspended after a refused send on this network.
  bool get noIpv6Route => DateTime.now().isBefore(_noRoute[InternetAddressType.IPv6] ?? DateTime(0));

  List<int> get _ports => preferredPort == 0 ? [0] : [for (var p = preferredPort; p < preferredPort + 40; p++) p];

  Future<void> open() async {
    _stopped = false;
    await _open(_ports);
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
    // A simultaneous resume and system socket close can both request a bind.
    if (_stopped || _sock != null) {
      s.close();
      return;
    }
    _sock = s;
    _v6 = v6;
    if (v6 && (Platform.isAndroid || Platform.isLinux)) {
      // Send from the phone's stable IPv6 address, not a temporary (privacy)
      // one. Two phones behind different routers only get through if each
      // sends from the very address the other is knocking on: then each
      // router takes the other's knock for a reply.
      // IPV6_ADDR_PREFERENCES (72) = IPV6_PREFER_SRC_PUBLIC (2), RFC 5014.
      try {
        s.setRawOption(RawSocketOption.fromInt(RawSocketOption.levelIPv6, 72, 2));
      } catch (e) {
        log?.call('stable source address unavailable: $e');
      }
    }
    final moved = port != 0 && port != s.port;
    port = s.port;
    if (moved) {
      for (final f in onNewPort) {
        f();
      }
    }
    _openedAt = DateTime.now();
    var errors = 0;
    s.listen(
      (ev) {
        if (ev == RawSocketEvent.closed) return _lost(s);
        if (ev != RawSocketEvent.read) return;
        for (var d = s.receive(); d != null; d = s.receive()) {
          _churn = 0;
          dispatch(d.data, _plain(d.address), d.port);
        }
      },
      onError: (Object e) {
        _lastErrno = e is SocketException ? e.osError?.errorCode : null;
        if (errors++ == 0) log?.call('socket error: $e');
      },
      onDone: () => _lost(s),
    );
  }

  /// An IPv4 address as a socket for both families shows it becomes a plain one.
  static InternetAddress _plain(InternetAddress a) {
    final r = a.rawAddress;
    final mapped = r.length == 16 && r[10] == 0xff && r[11] == 0xff && r.take(10).every((b) => b == 0);
    return mapped ? InternetAddress.fromRawAddress(r.sublist(12)) : a;
  }

  /// Dart closes a UDP socket for good after any failed send (one address the
  /// system refuses is enough), and the phone would then hear nothing until
  /// restarted. Open it again on the same port.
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
      if (_unroutable.length > 500) _unroutable.clear();
      _unroutable[ip.address] = now.add(const Duration(minutes: 2));
      if (_enetunreach.contains(errno)) {
        _noRoute[ip.type] = now.add(const Duration(minutes: 1));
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
    if (networkChanged) _firstRefused = null;
  }

  Future<void> _reopen({bool refresh = true}) async {
    _reopenTimer?.cancel();
    if (_stopped || _sock != null) return;
    try {
      final was = port;
      await _open([port, ..._ports.where((p) => p != port)]);
      if (_churn < 3 && refresh) log?.call('socket reopened on $port');
      if (!refresh && port == was) return; // the others still know this port
      for (final f in onReopen) {
        f();
      }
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

  void close() {
    _stopped = true;
    _reopenTimer?.cancel();
    _sock?.close();
    _sock = null;
  }

  // ------------------------------------------------------------------ packets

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

  /// A path through a contact's phone, written as an address so that
  /// everything that sends to an address can use it: 100:: (a block the
  /// internet set aside for nothing) and the ticket's 8 bytes. Its port is 1.
  static InternetAddress ticketAddress(List<int> ticket) =>
      InternetAddress.fromRawAddress(Uint8List.fromList([1, 0, 0, 0, 0, 0, 0, 0, ...ticket]));

  static bool isTicket(InternetAddress ip) {
    if (ip.type != InternetAddressType.IPv6) return false;
    final r = ip.rawAddress;
    return r[0] == 1 && r[1] == 0 && r[2] == 0 && r[3] == 0 && r[4] == 0 && r[5] == 0 && r[6] == 0 && r[7] == 0;
  }

  void send(InternetAddress ip, int port, List<int> data) {
    if (isTicket(ip)) return onTicket?.call(ip, data);
    if (!sendable(ip) || port <= 0 || port > 65535) return;
    final now = DateTime.now();
    if (_unroutable.isNotEmpty) {
      final bad = _unroutable[ip.address];
      if (bad != null) {
        if (now.isBefore(bad)) return;
        _unroutable.remove(ip.address);
      }
    }
    if (_noRoute.isNotEmpty && now.isBefore(_noRoute[ip.type] ?? DateTime(0))) return;
    packetsOut++;
    bytesOut += data.length + 28;
    final sim = debugSend;
    if (sim != null) return sim(ip, port, data);
    var dst = ip;
    if (_v6 && ip.type == InternetAddressType.IPv4) {
      dst = InternetAddress.fromRawAddress(
        Uint8List(16)
          ..[10] = 0xff
          ..[11] = 0xff
          ..setRange(12, 16, ip.rawAddress),
      );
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

  /// Hands a packet to whoever it is for. Packets that came through a
  /// contact's phone enter here too, from their [ticketAddress].
  void dispatch(Uint8List data, InternetAddress from, int port) {
    if (_stopped || data.isEmpty) return;
    packetsIn++;
    bytesIn += data.length + 28;
    switch (data[0]) {
      case 0x7B:
        onJson?.call(data, from, port);
      case 0x64:
        onBook?.call(data, from, port);
      case 0x53:
        if (data.length > 2 && data[1] == 0x4B) onShort?.call(data, from, port);
    }
  }

  /// A valid packet arrived from this address. Arriving just after a route
  /// change, it is a reason to try the way back at once, even if that
  /// family was unavailable a moment ago.
  void heardFrom(InternetAddress from) {
    if (_unroutable.isNotEmpty) _unroutable.remove(from.address);
    if (_noRoute.isNotEmpty) _noRoute.remove(from.type);
  }

  // ------------------------------------------------------------ own addresses

  /// This phone's own addresses: local IPv4 and global IPv6, grouped by
  /// network interface (Wi-Fi, mobile data, ...) in the system's order.
  Future<Map<String, List<String>>> interfaces() async {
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

  Future<List<String>> localAddrs() async => [for (final l in (await interfaces()).values) ...l];
}

/// A compact address: 4 or 16 bytes and a port (2 bytes).
Uint8List packAddr(InternetAddress ip, int port) => concat([
  ip.rawAddress,
  [port >> 8 & 255, port & 255],
]);

(InternetAddress, int)? unpackAddr(List<int> b) {
  if (b.length != 6 && b.length != 18) return null;
  final n = b.length - 2;
  return (InternetAddress.fromRawAddress(Uint8List.fromList(b.sublist(0, n))), b[n] << 8 | b[n + 1]);
}
