import 'dart:math';
import 'dart:typed_data';

import 'book.dart';
import 'times.dart';

/// A place in the phone book, and the members that keep what is there.
///
/// Finding them takes a search through the book. They stay the same for
/// hours, so afterwards they are asked directly.
class Spot {
  final NotePlace place;
  List<Member> members = [];

  /// Those that took the last note written, or showed they have one.
  List<Member> keepers = [];

  /// The number each member has, null for none.
  final held = <Member, int?>{};

  /// Permits to write there. Members take them for about ten minutes.
  final permits = <Member, (Uint8List, DateTime)>{};

  /// The number of the note I know; -1: none.
  int seq = -1;

  /// The highest number seen there.
  int _top = -1;
  static final _rng = Random();

  /// A number for the next note that nobody else picks at the same moment: if
  /// two writers used the same, members would keep one note and say yes to
  /// both.
  int get next {
    final from = seq > _top ? seq : _top;
    return (from < 0 ? DateTime.now().millisecondsSinceEpoch ~/ 1000 * 1024 : from) + 1 + _rng.nextInt(1023);
  }

  Spot(this.place);

  /// Asks the members; if too few answer they are gone, and a search finds
  /// those that are there now. With [newer], a note comes back only if its
  /// number is higher.
  Future<List<BookReply>> ask(Book book, {int? newer, int need = 5, void Function(BookReply r)? early}) async {
    var got = const <BookReply>[];
    if (members.length >= 4) got = await book.ask(members, place.target, seq: newer, need: need, early: early);
    if (got.length < 3) {
      got = await book.lookup(place.target, early: early);
      if (got.isNotEmpty) members = [for (final r in got) r.member];
    }
    heard(got);
    return got;
  }

  /// Asks two of the members in turn whether there is a newer note: those
  /// that have the one I know. If others do not, one of each: whoever writes
  /// here may have reached only them.
  Future<List<BookReply>> peek(Book book, int turn) async {
    final who = keepers.length >= 2 ? keepers : members, n = who.length;
    if (n < 2) return ask(book, newer: seq < 0 ? null : seq);
    final rest = [for (final m in members) if (!who.contains(m)) m];
    final two = {who[turn % n], rest.isEmpty ? who[(turn + n ~/ 2) % n] : rest[turn % rest.length]};
    final got = await book.ask(two.toList(), place.target, seq: seq < 0 ? null : seq, need: 2, wait: 1);
    heard(got);
    return got;
  }

  void heard(List<BookReply> got) {
    for (final r in got) {
      held[r.member] = r.seq;
      if (r.token != null) permits[r.member] = (r.token!, DateTime.now());
      if (r.seq != null && r.seq! > _top) _top = r.seq!;
      if (r.seq != null && !keepers.contains(r.member) && members.contains(r.member)) keepers.add(r.member);
    }
  }

  List<BookReply> writable(LinkTimes t) => [
    for (final m in members)
      if (permits[m] case (final token, final at) when t.within(at, 240)) BookReply(m, token, held[m], null),
  ];

  /// The last time I wrote, a member refused: it has something newer.
  bool refused = false;

  /// Writes over what each member is known to have, and only over that.
  /// Returns how many took it. [alone]: nobody else writes here.
  Future<int> write(Book book, int number, Uint8List value, {bool alone = false}) async {
    final (took, no) = await book.put(place, number, value, writable(book.t), guarded: !alone);
    refused = no;
    if (number > _top) _top = number;
    if (took.isEmpty) return 0;
    for (final m in took) {
      held[m] = number;
    }
    seq = number;
    keepers = took;
    return took.length;
  }
}
