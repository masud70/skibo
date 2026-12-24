import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'book.dart';
import 'bytes.dart';
import 'crypto.dart';
import 'host.dart';
import 'note.dart';
import 'pairs.dart';
import 'spot.dart';
import 'times.dart';

/// The place of someone's note, and what it says.
class _Spot extends Spot {
  final NoteBox box;
  Note? note;

  /// Notes of other members with lines that this one lacks: two wrote at the
  /// same moment, and each reached a part of the members.
  List<Note> others = [];
  int silent = 0;
  DateTime? checked;

  /// My own place: what I last wrote as my part.
  Uint8List? written;

  // The owner's part, once verified.
  Uint8List? ownBytes;
  OwnPart? own;
  _Spot(this.box) : super(box.place);
}

/// The doorbell: this phone's own note, and the contacts' notes.
///
/// Every few seconds the phone looks at its own note, which costs about one
/// kilobyte. A contact who has moved, or has a message, adds a line there.
class Bell {
  final LinkHost host;
  final Pairs pairs;
  final Book book;
  final LinkTimes t;
  final _rng = Random();

  /// Where this phone is now, asked just before it is written down.
  final Whereabouts Function() here;

  /// A contact rang.
  void Function(Pair pair, Line line)? onLine;

  /// Someone with an invite of mine rang.
  void Function(NewLine line)? onNewLine;
  void Function(String msg)? log;

  final _spots = <String, _Spot>{};
  final _members = <String, String>{}; // place -> packed members, from last time
  final _done = <String>{}, _firstSeen = <String, DateTime>{};
  final _lastLine = <String, int>{};
  int _counter = 0, _turn = 0;
  bool _stopped = false;
  DateTime? published;

  /// Members of the book known to keep my note, on the last try.
  int copies = 0;
  String? publishedStamp;

  Bell({required this.host, required this.pairs, required this.book, required this.t, required this.here});

  void stop() => _stopped = true;

  int get _now => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  // ------------------------------------------------------------------ places

  /// The members of each place, to find them again without a search.
  Map<String, String> toJson() => {
    ..._members,
    for (final e in _spots.entries)
      if (e.value.members.isNotEmpty) e.key: Member.packAll(e.value.members),
  };

  void fromJson(Object? j) {
    if (j is Map) j.forEach((k, v) => v is String ? _members['$k'] = v : null);
  }

  Future<_Spot> _spot(Uint8List bell, int day) async {
    final name = '${b64(Crypto.sha256(bell).sublist(0, 9))}/$day';
    final had = _spots.remove(name);
    if (_spots.length > 60) _spots.remove(_spots.keys.first);
    if (had != null) return _spots[name] = had;
    final s = _Spot(await NoteBox.of(bell, day));
    final known = _members.remove(name);
    if (known != null) s.members = Member.unpackAll(known);
    while (_members.length > 60) {
      _members.remove(_members.keys.first);
    }
    return _spots[name] ??= s;
  }

  Future<_Spot> _spotOf(LinkPeer c) => _spot(c.bell, NoteBox.dayOf(c.bell, DateTime.now()));

  /// Asks what is there. True if anyone answered.
  Future<bool> _ask(_Spot s, {bool all = false, void Function(BookReply r)? early}) async {
    final got = await s.ask(book, newer: !all && s.seq >= 0 && s.note != null ? s.seq : null, early: early);
    await _take(s, got);
    return got.isNotEmpty;
  }

  /// Keeps the newest note in these answers, and what else there is.
  Future<void> _take(_Spot s, List<BookReply> got) async {
    // Members that are behind may have a line that nobody else has.
    final behind = [
      for (final r in got)
        if (r.value == null && r.seq != null && r.seq! < s.seq) r.member,
    ];
    if (behind.isNotEmpty) {
      got = [...got, ...await book.ask(behind, s.place.target, need: behind.length)];
    }
    final notes = <int, Note>{};
    for (final r in got) {
      if (r.value == null || r.seq == null || notes.containsKey(r.seq)) continue;
      final n = await s.box.open(r.value, r.seq);
      if (n != null) notes[r.seq!] = n; // else rubbish: not from anyone with the secret
    }
    if (notes.isEmpty) return;
    final top = notes.keys.reduce(max);
    if (top > s.seq || s.note == null) {
      s
        ..seq = top
        ..note = notes[top];
    }
    s.others = [
      for (final e in notes.entries)
        if (e.key != s.seq && e.value.used.any((line) => !s.note!.has(line))) e.value,
    ];
  }

  /// The lines of all of them.
  Note _merged(_Spot s) {
    var n = s.note ?? Note.empty();
    for (final o in s.others) {
      for (final line in o.used.reversed) {
        if (!n.has(line)) n = n.withLine(Uint8List.fromList(line), beside: true);
      }
    }
    return n;
  }

  Future<int> _write(_Spot s, Note n) async {
    final number = s.next, took = await s.write(book, number, await s.box.seal(n, number));
    if (took == 0) return 0;
    s
      ..note = n
      ..others = [];
    return took;
  }

  /// Writes what [change] makes of the note. If a member refuses, or many
  /// are silent, someone else may have written a moment before: then once
  /// more, with their lines in it.
  Future<int> _change(_Spot s, Note Function(Note n) change, {bool owner = false}) async {
    // Only the owner can tell which older lines have already been consumed.
    Note base() => owner ? _merged(s) : s.note ?? Note.empty();
    final n = s.writable(t).length, took = await _write(s, change(base()));
    if ((took >= min(5, n) && !s.refused) || _stopped) return took;
    await _ask(s, all: true);
    return max(took, await _write(s, change(base())));
  }

  // ---------------------------------------------------------------- my note

  /// The places that are mine now: today's, for an hour around the change
  /// also the neighbouring day's, and those of earlier secrets.
  List<(Uint8List, int, bool)> _mine({bool writing = false}) {
    final me = host.identity, now = DateTime.now();
    final day = NoteBox.dayOf(me.bell, now), into = NoteBox.intoDay(me.bell, now);
    return [
      (me.bell, day, true),
      if (into < 3600 && !writing) (me.bell, day - 1, true),
      if (into > 86400 - 3600 && writing) (me.bell, day + 1, true),
      for (final old in me.oldBells) (old, NoteBox.dayOf(old, now), false),
    ];
  }

  Future<bool>? _publishing;
  bool _again = false;

  /// Writes down where this phone is now. True if members took it.
  Future<bool> publish() {
    final running = _publishing;
    if (running != null) {
      _again = true;
      return running;
    }
    return _publishing = () async {
      var ok = false;
      try {
        do {
          _again = false;
          ok = await _publish();
        } while (_again && !_stopped);
      } finally {
        _publishing = null;
      }
      return ok;
    }();
  }

  Future<bool> _publish() async {
    final me = host.identity;
    var ok = false;
    for (final (bell, day, current) in _mine(writing: true)) {
      if (_stopped) return false;
      final s = await _spot(bell, day);
      if (!await _ask(s)) continue;
      await _absorb(s);
      // Only now is it known how the network sees this phone.
      _counter = max(_counter + 1, _now);
      final at = current ? here() : const Whereabouts();
      final own = await OwnPart(_counter, _now, at).seal(me.edSeed, day);
      final took = await _change(s, (n) => _swept(n.withOwn(own)), owner: true);
      if (took > 0) s.written = own;
      await _absorb(s);
      if (current && day == NoteBox.dayOf(bell, DateTime.now())) {
        copies = took;
        if (took > 0) {
          publishedStamp = at.stamp;
          published = DateTime.now();
          ok = true;
        }
      }
    }
    return ok;
  }

  /// Without lines that were read a minute ago. The one who wrote a line
  /// looks after a second whether it is still there, so not at once. One that
  /// came this very moment and is not read yet stays.
  Note _swept(Note n) {
    final keep = [
      for (final s in n.used)
        if (_firstSeen[b64(s)] == null || t.within(_firstSeen[b64(s)], 60)) Uint8List.fromList(s),
    ];
    var out = Note.empty().withOwn(Uint8List.fromList(n.own));
    if (keep.isNotEmpty) out = out.withLine(concat(keep));
    return out;
  }

  /// Is there a new line? Asks two of the members in turn; they answer
  /// "nothing new" in a few bytes. Earlier places are looked at less often.
  Future<void> look() async {
    final turn = _turn++;
    for (final (bell, day, current) in _mine()) {
      if (_stopped) return;
      if (!current && turn % 4 != 0) continue;
      final s = await _spot(bell, day), before = s.seq;
      if (s.members.length < 4) {
        if (!await _ask(s)) continue;
      } else {
        final got = await s.peek(book, turn);
        await _take(s, got);
        if (got.isEmpty) {
          // Both silent, twice: the members may have changed.
          if (++s.silent >= 2) {
            s.silent = 0;
            await _ask(s, all: true);
          }
        } else {
          s.silent = 0;
          // Those that had it forgot it: write it again.
          if (current &&
              s.written != null &&
              before >= 0 &&
              _publishing == null &&
              got.any((r) => r.seq == null && s.keepers.contains(r.member)) &&
              !t.within(s.checked, 60)) {
            // A conditional GET can omit even the sequence number for an
            // unchanged item. Count authenticated full replies before repair.
            s.checked = DateTime.now();
            final all = await book.ask(s.members, s.place.target, need: s.members.length);
            s.heard(all);
            await _take(s, all);
            final stored = all.where((r) => r.value != null).map((r) => r.member).toSet();
            if (all.isNotEmpty && stored.length < 4 && !_stopped && _publishing == null) {
              unawaited(publish());
            }
          }
        }
      }
      await _absorb(s);
      // A contact wrote at the same moment as I did and put back what I had
      // there before.
      final mine = s.written, there = s.note?.own;
      if (current && _publishing == null && mine != null && there != null && !bytesEqual(mine, there)) {
        unawaited(publish());
      }
    }
  }

  /// Reads the lines in my note that are new to me.
  Future<void> _absorb(_Spot s) async {
    final me = host.identity;
    for (final n in [?s.note, ...s.others]) {
      for (var i = 0; i < Note.lines; i++) {
        final slot = n.slot(i);
        if (Note.isEmpty(slot)) continue;
        final name = b64(slot);
        _firstSeen.putIfAbsent(name, DateTime.now);
        if (_firstSeen.length > 200) _firstSeen.remove(_firstSeen.keys.first);
        if (!_done.add(name)) continue;
        if (_done.length > 400) _done.remove(_done.first);
        final pair = pairs.who(Pairs.line, Uint8List.sublistView(slot, 0, 8), s.box.day);
        if (pair != null) {
          final line = await Line.open(pair, slot, me.ed, s.box.day);
          // An old line put back again says nothing new. Two can be from
          // the same second.
          if (line == null || line.time < (_lastLine[pair.id] ?? 0)) continue;
          _lastLine[pair.id] = line.time;
          onLine?.call(pair, line);
          continue;
        }
        // Also at an earlier place: an invite handed out before still counts.
        final long = n.longSlot(i);
        if (long == null) continue;
        final fresh = await NewLine.open(long, me.xSeed, me.x);
        if (fresh == null) continue;
        final second = b64(n.slot(i + 1));
        _done.add(second);
        _firstSeen.putIfAbsent(second, DateTime.now);
        onNewLine?.call(fresh);
      }
    }
  }

  // --------------------------------------------------------- contacts' notes

  /// Where a contact says they are, or null if there is no note of theirs.
  /// [quick]: only asks two members whether there is anything new. Otherwise
  /// [early] already gets what the first member with a note says.
  Future<OwnPart?> read(LinkPeer c, {bool quick = false, void Function(OwnPart own)? early}) async {
    final s = await _spotOf(c);
    if (quick && s.members.length >= 4 && s.note != null) {
      await _take(s, await s.peek(book, _turn++));
    } else {
      final had = <int?>{};
      await _ask(
        s,
        early: (r) async {
          if (early == null || !had.add(r.seq)) return;
          final n = await s.box.open(r.value, r.seq);
          final own = n == null ? null : await OwnPart.open(Uint8List.fromList(n.own), c.ed, s.box.day);
          if (own != null) early(own);
        },
      );
    }
    return _own(s, c);
  }

  Future<OwnPart?> _own(_Spot s, LinkPeer c) async {
    final n = s.note;
    if (n == null) return null;
    if (s.ownBytes == null || !bytesEqual(s.ownBytes!, n.own)) {
      s
        ..ownBytes = Uint8List.fromList(n.own)
        ..own = await OwnPart.open(s.ownBytes!, c.ed, s.box.day);
    }
    return s.own;
  }

  final _longLine = <String, Uint8List>{};

  /// My latest line at each contact's.
  final _latest = <String, Uint8List>{};

  /// Adds a line to a contact's note. True once members took it; whether a
  /// line of someone else covered it is checked a second later.
  ///
  /// [token]: they do not know me yet, so the line brings my keys and proves
  /// that I hold their invite.
  Future<bool> ring(LinkPeer c, Line line, {String? token}) async {
    final s = await _spotOf(c), me = host.identity, pair = await pairs.of(c.id);
    if (pair == null) return false;
    if (s.writable(t).length < 4 && !await _ask(s)) return false;
    final Uint8List slot;
    if (token == null) {
      slot = await line.seal(pair, me.ed, c.ed, s.box.day);
    } else {
      final Uint8List proof;
      try {
        proof = unb64(token);
      } catch (_) {
        return false;
      }
      if (proof.length != 9) return false;
      slot = await NewLine(proof, me.ed, me.x, line).seal(c.x);
    }
    final instead = _longLine[c.id];
    _latest[c.id] = slot;
    final took = await _change(s, (n) => n.withLine(slot, instead: instead));
    if (token != null) _longLine[c.id] = slot;
    log?.call('rang ${c.name}: $took members have it');
    if (took > 0) unawaited(_stillThere(c.id, s, slot));
    return took > 0;
  }

  Future<void> _stillThere(String id, _Spot s, Uint8List slot) async {
    // If I rang again meanwhile, that line took the place of this one.
    bool over() => _stopped || !identical(_latest[id], slot);
    for (var round = 0; round < 3; round++) {
      await Future<void>.delayed(t.s(0.8 + _rng.nextDouble() * 0.6));
      if (over()) return;
      // Whoever did not take my line may hold another one; the others only
      // say so if there is something newer.
      final mine = s.keepers.toSet(),
          rest = [
            for (final m in s.members)
              if (!mine.contains(m)) m,
          ];
      final got = await Future.wait([
        book.ask(mine.toList(), s.place.target, seq: s.seq),
        if (rest.isNotEmpty) book.ask(rest, s.place.target, need: rest.length),
      ]);
      for (final g in got) {
        s.heard(g);
        await _take(s, g);
      }
      final n = s.note;
      if (over() || n == null || n.has(slot)) return;
      // A concurrent writer displaced our line. Restore this line alone,
      // preserving the latest owner section and its other lines.
      await _write(s, n.withLine(slot, instead: _longLine[id]));
    }
  }
}
