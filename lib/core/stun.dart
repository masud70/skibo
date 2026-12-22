import 'dart:io';
import 'dart:typed_data';

import 'bytes.dart';

/// A minimal STUN (RFC 5389) Binding responder, so every Skibo device can tell
/// others their public address. This is the job public STUN servers usually do.
const _cookie = [0x21, 0x12, 0xA4, 0x42];

bool isStun(Uint8List d) =>
    d.length >= 20 &&
    (d[0] & 0xC0) == 0 &&
    d[4] == 0x21 &&
    d[5] == 0x12 &&
    d[6] == 0xA4 &&
    d[7] == 0x42;

/// IPv4-mapped IPv6 addresses (from a dual-stack socket) become plain IPv4.
InternetAddress plainAddress(InternetAddress a) {
  final r = a.rawAddress;
  if (a.type == InternetAddressType.IPv6 && r.length == 16) {
    var mapped = r[10] == 0xff && r[11] == 0xff;
    for (var i = 0; i < 10; i++) {
      if (r[i] != 0) mapped = false;
    }
    if (mapped) return InternetAddress.fromRawAddress(r.sublist(12));
  }
  return a;
}

Uint8List? stunBindingResponse(Uint8List req, InternetAddress from, int port) {
  if (req[0] != 0x00 || req[1] != 0x01) return null;
  final txid = req.sublist(8, 20);
  final ip = plainAddress(from).rawAddress;
  final v4 = ip.length == 4;
  final mask = v4 ? _cookie : [..._cookie, ...txid];
  final xaddr = [for (var i = 0; i < ip.length; i++) ip[i] ^ mask[i]];
  final xport = port ^ 0x2112;
  final attrLen = 4 + ip.length;
  final attr = [
    0x00, 0x20, attrLen >> 8, attrLen & 0xff, //
    0x00, v4 ? 0x01 : 0x02, xport >> 8, xport & 0xff, ...xaddr,
  ];
  return Uint8List.fromList([
    0x01, 0x01, attr.length >> 8, attr.length & 0xff, ..._cookie, ...txid, ...attr,
  ]);
}

Uint8List stunBindingRequest() => concat([
      [0x00, 0x01, 0x00, 0x00],
      _cookie,
      randomBytes(12),
    ]);

/// Parses XOR-MAPPED-ADDRESS from a Binding success response, as "ip:port".
String? parseStunResponse(Uint8List d) {
  if (!isStun(d) || d[0] != 0x01 || d[1] != 0x01) return null;
  final txid = d.sublist(8, 20);
  var i = 20;
  while (i + 4 <= d.length) {
    final type = (d[i] << 8) | d[i + 1];
    final len = (d[i + 2] << 8) | d[i + 3];
    if (type == 0x0020) {
      final fam = d[i + 5];
      final port = ((d[i + 6] << 8) | d[i + 7]) ^ 0x2112;
      final n = fam == 1 ? 4 : 16;
      final mask = fam == 1 ? _cookie : [..._cookie, ...txid];
      final raw = Uint8List.fromList(
          [for (var k = 0; k < n; k++) d[i + 8 + k] ^ mask[k]]);
      final a = InternetAddress.fromRawAddress(raw);
      return fam == 1 ? '${a.address}:$port' : '[${a.address}]:$port';
    }
    i += 4 + ((len + 3) & ~3);
  }
  return null;
}
