import 'dart:io';
import 'dart:typed_data';

import 'book.dart';
import 'bytes.dart';
import 'crypto.dart';
import 'door.dart';
import 'pairs.dart';

/// Every phone keeps one sealed note in the public phone book: where it is
/// now, and up to six lines by contacts who want to reach it. Always 728
/// bytes, so its size says nothing.
///
///   24 random | 688 sealed: own part 136, six lines of 84, 48 to spare | 16 check
///
/// The place, the key and the right to write there come from the owner's
/// doorbell secret and the day: contacts can find it, read it and add a
/// line; for anyone else it is noise at a random place.
class NoteBox {
  final int day;
  final NotePlace place;
  final Uint8List key;
  NoteBox._(this.day, this.place, this.key);

  static Future<NoteBox> of(Uint8List bell, int day) async => NoteBox._(
    day,
    await NotePlace.of(Crypto.hkdf(bell, u64be(day), 'skibo/note/v2')),
    Crypto.hkdf(bell, u64be(day), 'skibo/notekey/v2'),
  );

  /// The place changes once a day, for each phone at its own time, so that
  /// not everyone moves house at midnight.
  static int dayOf(Uint8List bell, DateTime now) => (now.millisecondsSinceEpoch ~/ 1000 + _shift(bell)) ~/ 86400;

  /// Seconds since the place last changed.
  static int intoDay(Uint8List bell, DateTime now) => (now.millisecondsSinceEpoch ~/ 1000 + _shift(bell)) % 86400;

  static int _shift(Uint8List bell) {
    final h = Crypto.sha256(concat([utf8b('skibo/noteday/v2'), bell]));
    return (h[0] << 16 | h[1] << 8 | h[2]) % 86400;
  }

  /// The number is sealed in, so a member cannot show an old note as new.
  Future<Uint8List> seal(Note n, int seq) => Crypto.seal(key, n.bytes, ad: u64be(seq));

  /// Null for anything not written by someone with the secret.
  Future<Note?> open(Uint8List? data, int? seq) async {
    if (data == null || seq == null || data.length != Note.sealedSize) return null;
    try {
      return Note(await Crypto.open(key, data, ad: u64be(seq)));
    } catch (_) {
      return null;
    }
  }
}

class Note {
  static const ownSize = 136, lineSize = 84, lines = 6, size = 688, sealedSize = 728;
  final Uint8List bytes;
  Note(this.bytes);
  Note.empty() : bytes = Uint8List(size);

  Uint8List get own => Uint8List.sublistView(bytes, 0, ownSize);
  Uint8List slot(int i) => Uint8List.sublistView(bytes, ownSize + i * lineSize, ownSize + (i + 1) * lineSize);

  /// Two slots at once: a new contact's line.
  Uint8List? longSlot(int i) => i + 1 >= lines
      ? null
      : Uint8List.sublistView(bytes, ownSize + i * lineSize, ownSize + (i + 2) * lineSize);

  static bool isEmpty(Uint8List slot) => slot.every((b) => b == 0);

  /// The lines in use, newest first, whole.
  List<Uint8List> get used => [for (var i = 0; i < lines; i++) if (!isEmpty(slot(i))) slot(i)];

  /// The same note with [line] on top (one or two slots), in place of an
  /// earlier line with the same mark, or of [instead]. The oldest falls off
  /// the end. [beside]: next to one with the same mark. Which of the two is
  /// newer, only the owner can read.
  Note withLine(Uint8List line, {Uint8List? instead, bool beside = false}) {
    final n = Note(Uint8List.fromList(bytes));
    bool old(Uint8List s) {
      if (!beside && bytesEqual(s.sublist(0, 8), line.sublist(0, 8))) return true;
      for (var i = 0; instead != null && i < instead.length; i += lineSize) {
        if (bytesEqual(s, instead.sublist(i, i + lineSize))) return true;
      }
      return false;
    }

    final rest = [
      for (final s in used)
        if (!old(s)) Uint8List.fromList(s),
    ];
    final all = concat([line, ...rest]);
    n.bytes
      ..fillRange(ownSize, ownSize + lines * lineSize, 0)
      ..setRange(ownSize, ownSize + (all.length > lines * lineSize ? lines * lineSize : all.length), all);
    return n;
  }

  bool has(Uint8List line) {
    for (var i = 0; i + line.length ~/ lineSize <= lines; i++) {
      final at = ownSize + i * lineSize;
      if (bytesEqual(Uint8List.sublistView(bytes, at, at + line.length), line)) return true;
    }
    return false;
  }

  Note withOwn(Uint8List own) => Note(Uint8List.fromList(bytes)..setRange(0, ownSize, own));
}

/// Where a phone is, as it writes in a note or a line.
class Whereabouts {
  /// Its IPv6 addresses (at most two).
  final List<(InternetAddress, int)> v6;

  /// Its public IPv4 address, and the port it is seen at: one, or on a
  /// strict network the ones it got lately.
  final InternetAddress? v4;
  final List<int> ports;

  /// Its address on the local network.
  final (InternetAddress, int)? lan;

  /// A strict network: every contact would see another port ([ports] only
  /// show the neighbourhood).
  final bool strict;

  const Whereabouts({this.v6 = const [], this.v4, this.ports = const [], this.lan, this.strict = false});

  bool get isEmpty => v6.isEmpty && v4 == null && lan == null;

  /// For sealed rings, where a few bytes more do not matter.
  Map<String, dynamic> toJson() => {
    if (v6.isNotEmpty) '6': [for (final (ip, port) in v6) fmtAddr(ip, port)],
    if (v4 != null) ...{'4': v4!.address, 'p': ports},
    if (lan != null) 'l': fmtAddr(lan!.$1, lan!.$2),
    if (strict) 's': true,
  };

  static Whereabouts fromJson(Object? j) {
    if (j is! Map) return const Whereabouts();
    (InternetAddress, int)? at(Object? s, InternetAddressType type) {
      final a = s is String ? parseAddr(s) : null;
      return a != null && a.$1.type == type && Door.sendable(a.$1) && !Door.isTicket(a.$1) && a.$2 > 0 && a.$2 < 65536
          ? a
          : null;
    }

    final six = j['6'], v4 = j['4'] is String ? InternetAddress.tryParse(j['4'] as String) : null;
    final ports = [
      if (j['p'] is List)
        for (final p in (j['p'] as List).take(8))
          if (p is int && p > 0 && p < 65536) p,
    ];
    final ok = v4 != null && v4.type == InternetAddressType.IPv4 && Door.sendable(v4) && ports.isNotEmpty;
    return Whereabouts(
      v6: [if (six is List) for (final s in six.take(2)) ?at(s, InternetAddressType.IPv6)],
      v4: ok ? v4 : null,
      ports: ok ? ports : const [],
      lan: at(j['l'], InternetAddressType.IPv4),
      strict: j['s'] == true,
    );
  }

  /// Changes when this phone must be looked for somewhere else. On a strict
  /// network the ports change all the time and do not count.
  String get stamp => [
    for (final (ip, port) in v6) fmtAddr(ip, port),
    if (v4 != null) strict ? v4!.address : '${v4!.address}:${ports.firstOrNull}',
    if (lan != null) fmtAddr(lan!.$1, lan!.$2),
  ].join(' ');

  /// The addresses to knock at one by one.
  List<(InternetAddress, int)> get direct => [
    ?lan,
    ...v6,
    if (v4 != null && !strict && ports.isNotEmpty) (v4!, ports.first),
  ];

  /// On a strict network: the groups of 64 ports it is getting its ports
  /// from. Empty if they are spread too widely to knock at (never more than
  /// two groups).
  List<int> get groups {
    if (v4 == null || !strict || ports.isEmpty) return const [];
    final g = {for (final p in ports) p ~/ 64};
    return g.length > 2 ? const [] : g.toList();
  }
}

void _put16(Uint8List b, int i, int v) {
  b[i] = v >> 8 & 255;
  b[i + 1] = v & 255;
}

void _put32(Uint8List b, int i, int v) {
  _put16(b, i, v >> 16);
  _put16(b, i + 2, v);
}

int _get16(Uint8List b, int i) => b[i] << 8 | b[i + 1];
int _get32(Uint8List b, int i) => _get16(b, i) << 16 | _get16(b, i + 2);

(InternetAddress, int)? _addr(Uint8List b, int i, int n) {
  final port = _get16(b, i + n);
  if (port == 0) return null;
  final ip = InternetAddress.fromRawAddress(Uint8List.fromList(b.sublist(i, i + n)));
  return Door.sendable(ip) && !Door.isTicket(ip) ? (ip, port) : null;
}

/// The owner's part: signed, so no contact can write it for them.
class OwnPart {
  final int counter, time;
  final Whereabouts at;
  OwnPart(this.counter, this.time, this.at);

  static Uint8List _signed(int day, Uint8List b) => concat([utf8b('skibo/note/v2'), u64be(day), b.sublist(0, 72)]);

  /// version 1, flags 1, counter 4, time 4, two IPv6 (16+2), IPv4 4,
  /// eight ports, local address 4+2, signature 64.
  Future<Uint8List> seal(Uint8List edSeed, int day) async {
    final b = Uint8List(Note.ownSize);
    b[0] = 2;
    b[1] = at.strict ? 1 : 0;
    _put32(b, 2, counter);
    _put32(b, 6, time);
    for (final (i, (ip, port)) in at.v6.take(2).indexed) {
      b.setAll(10 + i * 18, ip.rawAddress);
      _put16(b, 26 + i * 18, port);
    }
    if (at.v4 != null) b.setAll(46, at.v4!.rawAddress);
    for (final (i, p) in at.ports.take(8).indexed) {
      _put16(b, 50 + i * 2, p);
    }
    if (at.lan case (final ip, final port)) {
      b.setAll(66, ip.rawAddress);
      _put16(b, 70, port);
    }
    b.setAll(72, await Crypto.sign(edSeed, _signed(day, b)));
    return b;
  }

  /// Null if it is empty or not signed by [ed].
  static Future<OwnPart?> open(Uint8List b, Uint8List ed, int day) async {
    if (b.length != Note.ownSize || b[0] != 2) return null;
    if (!await Crypto.verify(ed, _signed(day, b), b.sublist(72))) return null;
    final v4 = InternetAddress.fromRawAddress(Uint8List.fromList(b.sublist(46, 50)));
    final ports = [for (var i = 0; i < 8; i++) _get16(b, 50 + i * 2)].where((p) => p > 0).toList();
    final ok = Door.sendable(v4) && ports.isNotEmpty;
    return OwnPart(
      _get32(b, 2),
      _get32(b, 6),
      Whereabouts(
        v6: [?_addr(b, 10, 16), ?_addr(b, 28, 16)],
        v4: ok ? v4 : null,
        ports: ok ? ports : const [],
        lan: _addr(b, 66, 4),
        strict: b[1] & 1 != 0,
      ),
    );
  }
}

/// A line in someone's note: who rings (only they can tell), why, and where
/// that contact is now.
class Line {
  /// Reasons, as bits.
  static const moved = 1, mail = 2, call = 4, meet = 8, _strict = 128;
  final int why, time;
  final Whereabouts at;
  Line(this.why, this.time, this.at);

  bool get hasMail => why & mail != 0;
  bool get wantsCall => why & call != 0;
  bool get wantsLink => why & (meet | call) != 0;

  /// why 1, time 4, IPv6 16+2, IPv4 4, count 1, four ports.
  Uint8List _pack() {
    final b = Uint8List(36);
    b[0] = why | (at.strict ? _strict : 0);
    _put32(b, 1, time);
    if (at.v6.firstOrNull case (final ip, final port)) {
      b.setAll(5, ip.rawAddress);
      _put16(b, 21, port);
    }
    if (at.v4 != null) b.setAll(23, at.v4!.rawAddress);
    final ports = at.ports.take(4).toList();
    b[27] = ports.length;
    for (final (i, p) in ports.indexed) {
      _put16(b, 28 + i * 2, p);
    }
    return b;
  }

  static Line _unpack(Uint8List b) {
    final v4 = InternetAddress.fromRawAddress(Uint8List.fromList(b.sublist(23, 27)));
    final n = b[27] > 4 ? 4 : b[27];
    final ports = [for (var i = 0; i < n; i++) _get16(b, 28 + i * 2)].where((p) => p > 0).toList();
    final ok = Door.sendable(v4) && ports.isNotEmpty;
    return Line(
      b[0] & ~_strict,
      _get32(b, 1),
      Whereabouts(
        v6: [?_addr(b, 5, 16)],
        v4: ok ? v4 : null,
        ports: ok ? ports : const [],
        strict: b[0] & _strict != 0,
      ),
    );
  }

  /// mark 8 | random 24 | sealed 36 | check 16.
  Future<Uint8List> seal(Pair pair, Uint8List myEd, Uint8List ownerEd, int day) async => concat([
    pair.mark(Pairs.line, day, myEd),
    await Crypto.seal(pair.lineKey, _pack(), ad: concat([ownerEd, u64be(day)])),
  ]);

  static Future<Line?> open(Pair pair, Uint8List slot, Uint8List myEd, int day) async {
    try {
      return _unpack(
        await Crypto.open(pair.lineKey, Uint8List.fromList(slot.sublist(8)), ad: concat([myEd, u64be(day)])),
      );
    } catch (_) {
      return null;
    }
  }
}

/// The line of someone who has my invite and is not a contact yet: longer,
/// because it brings their keys. one-time key 32 | sealed 120 | check 16.
class NewLine {
  static const size = 2 * Note.lineSize;
  final Uint8List token; // 9 bytes: proves they hold my invite
  final Uint8List ed, x;
  final Line line;
  NewLine(this.token, this.ed, this.x, this.line);

  static Uint8List _key(Uint8List dh, List<int> once, Uint8List toX) =>
      Crypto.hkdf(dh, concat([once, toX]), 'skibo/newline/v2');

  Future<Uint8List> seal(Uint8List toX) async {
    final (seed, once) = await Crypto.newX();
    final plain = Uint8List(120)
      ..setAll(0, token)
      ..setAll(9, ed)
      ..setAll(41, x)
      ..setAll(73, line._pack());
    return concat([once, await Crypto.sealOnce(_key(await Crypto.dh(seed, toX), once, toX), plain, ad: once)]);
  }

  static Future<NewLine?> open(Uint8List slots, Uint8List xSeed, Uint8List myX) async {
    try {
      final once = Uint8List.fromList(slots.sublist(0, 32));
      final p = await Crypto.openOnce(_key(await Crypto.dh(xSeed, once), once, myX), slots.sublist(32), ad: once);
      return NewLine(p.sublist(0, 9), p.sublist(9, 41), p.sublist(41, 73), Line._unpack(p.sublist(73, 109)));
    } catch (_) {
      return null;
    }
  }
}
