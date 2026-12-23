import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

final _rng = Random.secure();

Uint8List randomBytes(int n) =>
    Uint8List.fromList(List<int>.generate(n, (_) => _rng.nextInt(256)));

String b64(List<int> b) => base64Url.encode(b).replaceAll('=', '');

Uint8List unb64(String s) => base64Url.decode(base64Url.normalize(s));

String hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

Uint8List concat(List<List<int>> parts) {
  final out = BytesBuilder(copy: false);
  for (final p in parts) {
    out.add(p);
  }
  return out.toBytes();
}

bool bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}

int compareBytes(List<int> a, List<int> b) {
  for (var i = 0; i < min(a.length, b.length); i++) {
    if (a[i] != b[i]) return a[i] - b[i];
  }
  return a.length - b.length;
}

Uint8List u64be(int v) {
  final b = ByteData(8)..setUint64(0, v);
  return b.buffer.asUint8List();
}

Uint8List utf8b(String s) => Uint8List.fromList(utf8.encode(s));

Uint8List deflate(List<int> data) =>
    Uint8List.fromList(ZLibEncoder(raw: true, level: 9).convert(data));

Uint8List inflate(List<int> data) =>
    Uint8List.fromList(ZLibDecoder(raw: true).convert(data));

String newId([int n = 12]) => b64(randomBytes(n));
