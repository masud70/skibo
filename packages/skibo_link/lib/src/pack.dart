import 'dart:convert';
import 'dart:typed_data';

import 'bytes.dart';

/// JSON values in few bytes, for places where each one counts (a note in the
/// phone book holds under a thousand). Text that is base64 of bytes, as keys,
/// IDs and sealed messages are, is stored as those bytes.
///
/// One byte says the kind (upper three bits) and a small length (0 to 30;
/// 31: the length follows).
const _int = 0, _neg = 1, _text = 2, _bytes = 3, _list = 4, _map = 5, _word = 6;

Uint8List pack(Object? v) {
  final out = BytesBuilder(copy: false);
  _put(v, out);
  return out.toBytes();
}

void _head(int kind, int n, BytesBuilder out) {
  if (n < 31) return out.addByte(kind << 5 | n);
  out.addByte(kind << 5 | 31);
  while (n > 127) {
    out.addByte(n & 127 | 128);
    n >>= 7;
  }
  out.addByte(n);
}

final _b64 = RegExp(r'^[A-Za-z0-9_-]{8,}$');

/// The bytes [v] is the base64 of; null if it is some other text. A word can
/// look like base64 and not be any: "Aleksander" has bits to spare at its end.
Uint8List? _raw(String v) {
  if (v.length % 4 == 1 || !_b64.hasMatch(v)) return null;
  try {
    final raw = unb64(v);
    return b64(raw) == v ? raw : null;
  } on FormatException {
    return null;
  }
}

void _put(Object? v, BytesBuilder out) {
  switch (v) {
    case null:
      _head(_word, 0, out);
    case bool():
      _head(_word, v ? 1 : 2, out);
    case int():
      _head(v < 0 ? _neg : _int, v < 0 ? -v - 1 : v, out);
    case double():
      _head(_word, 3, out);
      out.add((ByteData(8)..setFloat64(0, v)).buffer.asUint8List());
    case String():
      final raw = _raw(v);
      if (raw != null) {
        _head(_bytes, raw.length, out);
        out.add(raw);
        return;
      }
      final t = utf8.encode(v);
      _head(_text, t.length, out);
      out.add(t);
    case List():
      _head(_list, v.length, out);
      for (final e in v) {
        _put(e, out);
      }
    case Map():
      _head(_map, v.length, out);
      v.forEach((k, e) {
        _put('$k', out);
        _put(e, out);
      });
    default:
      throw ArgumentError('cannot pack ${v.runtimeType}');
  }
}

/// Throws [FormatException] for anything malformed.
Object? unpack(Uint8List b) => _Reader(b).value(0);

class _Reader {
  final Uint8List b;
  int i = 0;
  _Reader(this.b);

  int _byte() => i < b.length ? b[i++] : throw const FormatException('too short');

  Uint8List _take(int n) {
    if (n < 0 || i + n > b.length) throw const FormatException('too short');
    i += n;
    return Uint8List.fromList(Uint8List.sublistView(b, i - n, i));
  }

  Object? value(int depth) {
    if (depth > 12) throw const FormatException('too deep');
    final h = _byte();
    var n = h & 31;
    if (n == 31) {
      n = 0;
      for (var shift = 0; ; shift += 7) {
        if (shift > 56) throw const FormatException('too long');
        final x = _byte();
        n |= (x & 127) << shift;
        if (x < 128) break;
      }
    }
    switch (h >> 5) {
      case _int:
        return n;
      case _neg:
        return -n - 1;
      case _text:
        return utf8.decode(_take(n));
      case _bytes:
        return b64(_take(n));
      case _list:
        if (n > b.length) throw const FormatException('too long');
        return [for (var k = 0; k < n; k++) value(depth + 1)];
      case _map:
        if (n > b.length) throw const FormatException('too long');
        final m = <String, dynamic>{};
        for (var k = 0; k < n; k++) {
          final key = value(depth + 1);
          if (key is! String) throw const FormatException('bad key');
          m[key] = value(depth + 1);
        }
        return m;
      case _word when n == 0:
        return null;
      case _word when n < 3:
        return n == 1;
      case _word when n == 3:
        return ByteData.sublistView(_take(8)).getFloat64(0);
      default:
        throw const FormatException('unknown kind');
    }
  }
}
