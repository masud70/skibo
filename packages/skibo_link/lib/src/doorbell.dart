import 'dart:convert';
import 'dart:typed_data';

import 'bytes.dart';
import 'crypto.dart';

/// Unlinkable rotating doorbells.
///
/// Each user has a secret doorbell seed that only their contacts know. Every
/// 10 minutes it derives a new 20-byte key. A home device that keeps a ring
/// sees a random key, a sealed blob from an anonymous ephemeral key, and
/// nothing else: it can't tell whose doorbell it is, or who is ringing.
const doorbellEpochSeconds = 600;
const ringMaxAge = Duration(minutes: 10);
const _chunk = 700;

int doorbellEpoch([DateTime? now]) =>
    (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000 ~/ doorbellEpochSeconds;

Uint8List doorbellKey(Uint8List seed, int epoch) => Crypto.sha256(
        concat([utf8b('skibo/doorbell/v1'), seed, u64be(epoch)]))
    .sublist(0, 20);

/// The three keys to listen on, covering clock skew of up to one epoch.
List<Uint8List> listenKeys(Uint8List seed, [DateTime? now]) {
  final e = doorbellEpoch(now);
  return [for (final x in [e - 1, e, e + 1]) doorbellKey(seed, x)];
}

/// A ring after opening: who sent it and what it says.
class Ring {
  final Uint8List from;
  final Map<String, dynamic> msg;
  Ring(this.from, this.msg);
  String get type => msg['t'] as String? ?? '';
}

/// Seals [msg] to the recipient and splits it into chunks that fit into one
/// packet each: (ID, bytes).
Future<List<(String, Uint8List)>> buildRing({
  required Uint8List myEdSeed,
  required Uint8List myEd,
  required Uint8List toEd,
  required Uint8List toX,
  required Map<String, dynamic> msg,
}) async {
  final body = deflate(utf8.encode(jsonEncode({...msg, 'ts': DateTime.now().millisecondsSinceEpoch})));
  final sig = await Crypto.sign(myEdSeed, concat([toEd, body]));
  final sealed = await Crypto.sealTo(toX, concat([myEd, sig, body]), 'ring');
  final mid = randomBytes(8);
  final n = (sealed.length + _chunk - 1) ~/ _chunk;
  return [
    for (var i = 0; i < n; i++)
      (
        '${hex(mid)}$i',
        concat([
          mid,
          [i, n],
          sealed.sublist(i * _chunk, ((i + 1) * _chunk).clamp(0, sealed.length)),
        ])
      )
  ];
}

/// Collects chunks from any doorbell key and opens complete rings.
class RingAssembler {
  final Uint8List myXSeed, myX, myEd;
  final _parts = <String, Map<int, Uint8List>>{};
  final _done = <String>{};
  RingAssembler(this.myXSeed, this.myX, this.myEd);

  /// Returns a verified ring once all its chunks are in, else null.
  Future<Ring?> add(Uint8List chunk) async {
    if (chunk.length < 11 || chunk.length > _chunk + 10) return null;
    final mid = hex(chunk.sublist(0, 8));
    final i = chunk[8], n = chunk[9];
    if (n == 0 || i >= n || n > 16 || _done.contains(mid)) return null;
    if (_parts.length >= 128 && !_parts.containsKey(mid)) _parts.remove(_parts.keys.first);
    final parts = _parts[mid] ??= {};
    parts[i] = chunk.sublist(10);
    if (parts.length < n) return null;
    _parts.remove(mid);
    _done.add(mid);
    if (_done.length > 2000) _done.remove(_done.first);
    try {
      final sealed = concat([for (var k = 0; k < n; k++) parts[k]!]);
      final inner = await Crypto.openSealed(myXSeed, myX, sealed, 'ring');
      final from = inner.sublist(0, 32);
      final sig = inner.sublist(32, 96);
      final body = inner.sublist(96);
      if (!await Crypto.verify(from, concat([myEd, body]), sig)) return null;
      final msg = jsonDecode(utf8.decode(inflate(body))) as Map<String, dynamic>;
      if (msg['t'] is! String) return null;
      final ts = DateTime.fromMillisecondsSinceEpoch(msg['ts'] as int);
      if (DateTime.now().difference(ts).abs() > ringMaxAge) return null;
      return Ring(from, msg);
    } catch (_) {
      return null;
    }
  }
}
