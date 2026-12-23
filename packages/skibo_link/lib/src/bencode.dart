import 'dart:convert';
import 'dart:typed_data';

/// Bencode, the format of the public phone book (BEP 3). Strings are bytes;
/// dictionary keys are read as Latin-1.
Uint8List bencode(Object x) {
  final out = BytesBuilder(copy: false);
  _enc(x, out);
  return out.toBytes();
}

void _enc(Object x, BytesBuilder out) {
  switch (x) {
    case int():
      out.add(ascii.encode('i${x}e'));
    case String():
      _enc(utf8.encode(x), out);
    case List<int>():
      out
        ..add(ascii.encode('${x.length}:'))
        ..add(x);
    case List():
      out.addByte(0x6C);
      for (final e in x) {
        _enc(e as Object, out);
      }
      out.addByte(0x65);
    case Map<String, Object>():
      out.addByte(0x64);
      for (final k in x.keys.toList()..sort()) {
        _enc(k, out);
        _enc(x[k]!, out);
      }
      out.addByte(0x65);
    default:
      throw ArgumentError('cannot bencode ${x.runtimeType}');
  }
}

/// Throws [FormatException] on anything malformed: this comes from strangers.
Object bdecode(Uint8List b) {
  final d = _Decoder(b);
  return d.value(0);
}

class _Decoder {
  final Uint8List b;
  int i = 0;
  _Decoder(this.b);

  Never _bad() => throw const FormatException('bad bencode');
  int _at(int j) => j < b.length ? b[j] : _bad();

  int _number(int end) {
    var v = 0, digits = 0;
    final minus = _at(i) == 0x2D;
    if (minus) i++;
    while (_at(i) != end) {
      final c = b[i++] - 0x30;
      if (c < 0 || c > 9 || ++digits > 18) _bad();
      v = v * 10 + c;
    }
    if (digits == 0) _bad();
    i++;
    return minus ? -v : v;
  }

  Object value(int depth) {
    if (depth > 8) _bad();
    switch (_at(i)) {
      case 0x69: // i
        i++;
        return _number(0x65);
      case 0x6C: // l
        i++;
        final out = <Object>[];
        while (_at(i) != 0x65) {
          out.add(value(depth + 1));
        }
        i++;
        return out;
      case 0x64: // d
        i++;
        final out = <String, Object>{};
        while (_at(i) != 0x65) {
          final k = latin1.decode(_string());
          out[k] = value(depth + 1);
        }
        i++;
        return out;
      default:
        return _string();
    }
  }

  Uint8List _string() {
    final n = _number(0x3A);
    if (n < 0 || i + n > b.length) _bad();
    i += n;
    return Uint8List.sublistView(b, i - n, i);
  }
}
