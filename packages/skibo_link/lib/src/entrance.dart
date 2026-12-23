import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hc;

import 'bytes.dart';

class _Alloc {
  final RawDatagramSocket sock;
  final InternetAddress ip;
  final int port, relay;
  final String id;
  final toPeer = <int, int>{}, toChannel = <int, int>{};
  DateTime seen = DateTime.now();
  _Alloc(this.sock, this.ip, this.port, this.relay, this.id);
}

/// How WebRTC's packets get to the phone's one door.
///
/// WebRTC opens its own ports, but the way to a contact may only be open for
/// Skibo's port, or lead through another contact's phone. So Skibo offers
/// WebRTC a "relay" that is not one: a small entrance inside this phone,
/// reachable only from this phone. It speaks TURN (RFC 8656), the format
/// WebRTC knows, and hands every packet to [Paths], which sends it from the
/// door over the best path there is.
///
/// The two phones appear in it under made-up addresses: 198.18.0.1 for the
/// one with the smaller key, 198.18.0.2 for the other. They name "you" and
/// "me" and exist nowhere.
class Entrance {
  static const _cookie = 0x2112A442, _realm = 'skibo';
  static final one = InternetAddress('198.18.0.1'), two = InternetAddress('198.18.0.2');
  static bool isMadeUp(String ip) => ip == '198.18.0.1' || ip == '198.18.0.2';

  /// Carries a packet to a contact; false if no path is open.
  final bool Function(String id, Uint8List packet) carry;

  /// Whether my key is the smaller one of the two.
  final bool Function(String id) smaller;

  final _socks = <RawDatagramSocket>[];
  final _users = <String, String>{}; // user name -> contact
  final _names = <String, String>{}; // contact -> user name
  final _byClient = <String, _Alloc>{};
  final _byRelay = <int, _Alloc>{};
  final String _pass = b64(randomBytes(12)), _nonce = hex(randomBytes(8));
  int _next = 40000 + Random.secure().nextInt(20000);
  Timer? _clean;

  Entrance({required this.carry, required this.smaller});

  /// Listens on this phone's own loopback, IPv4 and (for networks without
  /// IPv4) IPv6.
  Future<void> open() async {
    for (final ip in [InternetAddress.loopbackIPv4, InternetAddress.loopbackIPv6]) {
      try {
        final s = await RawDatagramSocket.bind(ip, 0);
        s.listen((e) {
          if (e != RawSocketEvent.read) return;
          for (var d = s.receive(); d != null; d = s.receive()) {
            try {
              fromClient(s, d.data, d.address, d.port);
            } catch (_) {
              // Malformed: not from WebRTC.
            }
          }
        }, onError: (_) {});
        _socks.add(s);
      } catch (_) {}
    }
    _clean = Timer.periodic(const Duration(minutes: 1), (_) {
      final now = DateTime.now();
      for (final a in _byRelay.values.toList()) {
        if (now.difference(a.seen) > const Duration(minutes: 11)) _drop(a);
      }
    });
  }

  void close() {
    _clean?.cancel();
    for (final s in _socks) {
      s.close();
    }
    _socks.clear();
    _byClient.clear();
    _byRelay.clear();
  }

  void _drop(_Alloc a) {
    _byRelay.remove(a.relay);
    _byClient.remove('${a.ip.address}:${a.port}');
  }

  /// What WebRTC needs to use the entrance for a link to this contact.
  List<Map<String, dynamic>> servers(String id) {
    final user = _names[id] ??= 'c${_names.length}';
    _users[user] = id;
    return [
      for (final s in _socks)
        {
          'urls': 'turn:${s.address.type == InternetAddressType.IPv6 ? '[${s.address.address}]' : s.address.address}'
              ':${s.port}?transport=udp',
          'username': user,
          'credential': _pass,
        },
    ];
  }

  // ------------------------------------------------------------------- TURN

  static void _w16(BytesBuilder b, int v) => b
    ..addByte(v >> 8 & 255)
    ..addByte(v & 255);
  static List<int> _u32(int v) => [v >> 24 & 255, v >> 16 & 255, v >> 8 & 255, v & 255];

  static List<int> _xor(InternetAddress ip, int port, List<int> tx) {
    final a = ip.rawAddress, c = [..._u32(_cookie), ...tx], p = port ^ (_cookie >> 16);
    return [0, a.length == 4 ? 1 : 2, p >> 8, p & 255, for (var i = 0; i < a.length; i++) a[i] ^ c[i]];
  }

  static Uint8List _message(int type, List<int> tx, List<(int, List<int>)> attrs, [List<int>? key]) {
    final body = BytesBuilder();
    for (final (t, v) in attrs) {
      _w16(body, t);
      _w16(body, v.length);
      body.add(v);
      while (body.length % 4 != 0) {
        body.addByte(0);
      }
    }
    final out = BytesBuilder();
    _w16(out, type);
    _w16(out, body.length + (key == null ? 0 : 24));
    out
      ..add(_u32(_cookie))
      ..add(tx)
      ..add(body.toBytes());
    if (key != null) {
      final mac = hc.Hmac(hc.sha1, key).convert(out.toBytes()).bytes;
      _w16(out, 8);
      _w16(out, 20);
      out.add(mac);
    }
    return out.toBytes();
  }

  List<int> _key(String user) => hc.md5.convert(utf8.encode('$user:$_realm:$_pass')).bytes;

  /// A packet from WebRTC on this phone.
  void fromClient(RawDatagramSocket s, Uint8List b, InternetAddress ip, int port) {
    if (b.length < 4) return;
    var a = _byClient['${ip.address}:$port'];
    if (b[0] & 0xC0 == 0x40) {
      // A short number instead of the full address: most packets.
      final n = b[2] << 8 | b[3], peer = a?.toPeer[b[0] << 8 | b[1]];
      if (a != null && peer != null && b.length >= 4 + n) _out(a, peer, b, 4, n);
      return;
    }
    if (b.length < 20) return;
    final type = b[0] << 8 | b[1], tx = b.sublist(8, 20);
    final at = <int, Uint8List>{};
    var signedTo = -1;
    for (var i = 20; i + 4 <= b.length;) {
      final t = b[i] << 8 | b[i + 1], n = b[i + 2] << 8 | b[i + 3];
      if (i + 4 + n > b.length) break;
      if (t == 8) signedTo = i;
      at.putIfAbsent(t, () => Uint8List.sublistView(b, i + 4, i + 4 + n));
      i += 4 + n + (4 - n % 4) % 4;
    }
    void reply(Uint8List m) => s.send(m, ip, port);
    // The peer's port, if it is the made-up address of the other phone.
    // WebRTC also asks for the contact's real addresses; nothing goes there.
    int? peerPort(String id) {
      final x = at[0x12];
      if (x == null || x.length < 8 || x[1] != 1) return null;
      final c = _u32(_cookie), theirs = (smaller(id) ? two : one).rawAddress;
      for (var i = 0; i < 4; i++) {
        if (x[4 + i] ^ c[i] != theirs[i]) return null;
      }
      return (x[2] << 8 | x[3]) ^ (_cookie >> 16);
    }

    if (type == 0x0016) {
      // Data to the peer (an indication: no answer, no signature).
      final data = at[0x13];
      if (a == null || data == null) return;
      final p = peerPort(a.id);
      if (p != null) _out(a, p, data, 0, data.length);
      return;
    }
    if (type == 0x0001) return reply(_message(0x0101, tx, [(0x20, _xor(ip, port, tx))]));
    if (type != 0x0003 && type != 0x0004 && type != 0x0008 && type != 0x0009) return;

    // Only WebRTC in this app knows the password. Another app on the phone
    // that finds the entrance gets no further than here.
    final user = at[6] == null ? '' : utf8.decode(at[6]!, allowMalformed: true), id = _users[user];
    if (id == null || signedTo < 0 || !_signed(b, signedTo, at[8]!, _key(user))) {
      return reply(
        _message(type | 0x0110, tx, [
          (9, [0, 0, 4, 1, ...utf8.encode('Unauthorized')]),
          (0x14, utf8.encode(_realm)),
          (0x15, utf8.encode(_nonce)),
        ]),
      );
    }
    final key = _key(user);
    a?.seen = DateTime.now();
    switch (type) {
      case 0x0003: // a place for WebRTC to be reached at
        if (a == null) {
          while (_byRelay.containsKey(_next)) {
            _next++;
          }
          a = _Alloc(s, ip, port, _next, id);
          _next = _next >= 64000 ? 40000 : _next + 1;
          _byClient['${ip.address}:$port'] = _byRelay[a.relay] = a;
        }
        reply(
          _message(0x0103, tx, [
            (0x16, _xor(smaller(id) ? one : two, a.relay, tx)),
            (0x20, _xor(ip, port, tx)),
            (0x0D, _u32(600)),
          ], key),
        );
      case 0x0004: // still there, or (0 seconds) done
        final life = at[0x0D];
        final zero = life != null && life.length == 4 && life.every((x) => x == 0);
        if (zero && a != null) _drop(a);
        reply(_message(0x0104, tx, [(0x0D, _u32(zero ? 0 : 600))], key));
      case 0x0008: // may the peer send to me
        reply(_message(0x0108, tx, const [], key));
      case 0x0009: // a short number for the peer
        final ch = at[0x0C];
        final p = peerPort(id);
        if (a != null && p != null && ch != null && ch.length >= 2) {
          final n = ch[0] << 8 | ch[1];
          a.toPeer[n] = p;
          a.toChannel[p] = n;
        }
        reply(_message(0x0109, tx, const [], key));
    }
  }

  static bool _signed(Uint8List b, int at, Uint8List mac, List<int> key) {
    if (mac.length != 20) return false;
    // Signed as if nothing followed the signature.
    final m = Uint8List.fromList(b.sublist(0, at)), n = at - 20 + 24;
    m[2] = n >> 8 & 255;
    m[3] = n & 255;
    return bytesEqual(hc.Hmac(hc.sha1, key).convert(m).bytes, mac);
  }

  /// to 2, from 2, then the packet.
  void _out(_Alloc a, int peer, Uint8List b, int from, int n) {
    carry(
      a.id,
      Uint8List(n + 4)
        ..[0] = peer >> 8 & 255
        ..[1] = peer & 255
        ..[2] = a.relay >> 8 & 255
        ..[3] = a.relay & 255
        ..setRange(4, n + 4, b, from),
    );
  }

  /// A packet a contact's phone sent for WebRTC here.
  void fromPath(String id, Uint8List b) {
    if (b.length < 4) return;
    final a = _byRelay[b[0] << 8 | b[1]], peer = b[2] << 8 | b[3];
    if (a == null || a.id != id) return;
    final n = b.length - 4, ch = a.toChannel[peer];
    final Uint8List m;
    if (ch != null) {
      m = Uint8List(n + 4)
        ..[0] = ch >> 8 & 255
        ..[1] = ch & 255
        ..[2] = n >> 8 & 255
        ..[3] = n & 255
        ..setRange(4, n + 4, b, 4);
    } else {
      final tx = randomBytes(12);
      m = _message(0x0017, tx, [
        (0x12, _xor(smaller(id) ? two : one, peer, tx)),
        (0x13, Uint8List.sublistView(b, 4)),
      ]);
    }
    a.sock.send(m, a.ip, a.port);
  }
}

