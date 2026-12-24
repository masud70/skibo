import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'book.dart';
import 'bytes.dart';
import 'crypto.dart';
import 'host.dart';
import 'pack.dart';
import 'pairs.dart';
import 'spot.dart';
import 'times.dart';

/// Something on its way to a contact. It stays here until their phone says
/// it has it, whatever way it took.
class MailItem {
  final String id;

  /// 'm': a message of the app's. Anything else: a ring of that type.
  final String kind;
  final Map<String, dynamic> body;

  /// Goes along when there is a way, but starts nothing by itself.
  final bool quiet;
  bool sent = false;
  MailItem(this.id, this.body, {this.kind = 'm', this.quiet = false});
}

class _Box {
  Pair pair;
  final out = <String, MailItem>{};

  /// What arrived here by mail: they need to hear that it did.
  final acks = <String, DateTime>{};

  /// Without a link, mail goes and comes another way.
  bool open = false;
  int counter = 0;
  final seen = <String, int>{}; // the newest page of theirs, by way
  int day = -1, theirDay = -1;
  final my = <int, Spot>{}, their = <int, Spot>{};
  Uint8List? lastText;
  int lastItems = 0;
  DateTime? left, rang, looked, talked, since;
  Timer? soon;
  bool busy = false, again = false;
  final rungFor = <String>{};
  int turn = 0;

  /// Their last page came out of their Drive: nothing else may get through.
  bool drive = false;

  /// They took something of mine, so they know that my keys belong together.
  bool trusted = false;
  _Box(this.pair);

  /// Their second key turned out to be another one: everything lies elsewhere.
  void renew(Pair p) {
    pair = p;
    day = theirDay = -1;
    my.clear();
    their.clear();
    seen.clear();
  }

  bool get waiting => out.values.any((i) => !i.quiet);

  /// Something lies nowhere else yet: it is new, or was too long.
  bool get fresh => out.values.any((i) => !i.sent);
}

/// Messages, whatever way they go.
///
/// Over a link they go at once. Without one, all that waits for a contact
/// is written on one sealed page, together with word of what arrived from
/// them. The same page can lie on another contact's phone, in the phone book
/// (in up to eight notes at a place only the two know), or in the sender's
/// Google Drive. IDs keep anything from arriving twice.
class Mail {
  final Pairs pairs;
  final Book book;
  final LinkTimes t;
  final _boxes = <String, _Box>{};
  bool _stopped = false;

  Mail({required this.pairs, required this.book, required this.t});

  LinkHost get host => pairs.host;

  // What the layers around it do.
  bool Function(String to) linked = (_) => false;
  bool Function(String to, Map<String, dynamic> m) overLink = (_, _) => false;

  /// Gives a page to another contact's phone. Null: none took it; true: it
  /// went on to them at once.
  Future<bool?> Function(String to, Uint8List page)? hold;

  /// Puts a page in my Google Drive. False if that is off, or they do not
  /// know my file there yet.
  Future<bool> Function(String to, Uint8List page, Set<String> ids)? toDrive;
  void Function(String to)? driveChanged;

  bool pending(String to, String id) => _boxes[to]?.out.containsKey(id) ?? false;

  /// Rebuild a page after partial delivery. A receipt-only page has a
  /// separate lifetime so a peer that cannot connect can still see its ACK.
  Future<(Uint8List, Set<String>)> drivePage(String to, {Set<String>? only}) async {
    final b = _boxes[to];
    if (b == null || b.out.isEmpty) return (Uint8List(0), <String>{});
    final me = host.identity.ed, proof = b.trusted ? null : b64(await pairs.proof);
    final (text, items) = _page(b, maxBlob, proof, only: only);
    if (items.isEmpty) return (Uint8List(0), <String>{});
    final blob = concat([
      b.pair.mark(Pairs.page, Pairs.day(), me),
      await Crypto.seal(b.pair.pageKey, text, ad: _ad('page', me)),
    ]);
    return (blob, {for (final item in items) item.id});
  }

  /// Adds a line to their note: mail for you.
  Future<bool> Function(String to)? ring;

  /// Something is waiting and there is no link.
  void Function(String to)? onWaiting;

  /// Something arrived. True: it is safe here, tell them so.
  Future<bool> Function(String from, MailItem item)? onItem;
  void Function(String to, MailItem item)? onSent, onDelivered;
  void Function(String msg)? log;

  /// Skibo is on screen: look for mail more often.
  bool foreground = true;
  bool wifi = true;

  void stop() {
    _stopped = true;
    for (final b in _boxes.values) {
      b.soon?.cancel();
    }
  }

  Future<_Box?> _box(String id) async {
    final pair = await pairs.of(id);
    if (pair == null) return null;
    final b = _boxes[id] ??= _Box(pair);
    if (!identical(b.pair, pair)) b.renew(pair);
    return b;
  }

  // ----------------------------------------------------------------- sending

  Future<void> add(String to, MailItem item) async {
    final b = await _box(to);
    if (b == null || _stopped) return;
    b.out[item.id] = item;
    if (linked(to)) return _overLink(to, b);
    if (!item.quiet) onWaiting?.call(to);
    if (b.open) _later(to, b, item.quiet ? 2 : 0.3);
  }

  void remove(String to, String id) {
    _boxes[to]?.out.remove(id);
    driveChanged?.call(to);
  }

  void forget(String id) => _boxes.remove(id)?.soon?.cancel();

  /// Messages wait for this contact (not only quiet things).
  bool waiting(String to) => _boxes[to]?.waiting ?? false;
  Iterable<String> get waitingFor => [
    for (final e in _boxes.entries)
      if (e.value.waiting) e.key,
  ];

  /// Mail went another way lately and more may come.
  bool talking(String id) => t.within(_boxes[id]?.talked, 300);

  /// Something just came or is just being left: a moment more, please.
  bool get busy => _boxes.values.any((b) => b.busy || t.within(b.talked, 5));

  void _overLink(String to, _Box b) {
    for (final i in b.out.values.toList()) {
      final ok = i.kind == 'm'
          ? overLink(to, {'k': 'msg', 'env': i.body})
          : overLink(to, {'k': 'ring', 'id': i.id, 't': i.kind, 'b': i.body});
      if (!ok) return;
      _sent(to, i);
    }
  }

  void _sent(String to, MailItem i) {
    if (i.sent) return;
    i.sent = true;
    onSent?.call(to, i);
  }

  void _delivered(String to, String id) {
    final b = _boxes[to], i = b?.out.remove(id);
    if (i == null) return;
    b!.trusted = true;
    if (!b.waiting) b.since = null;
    onDelivered?.call(to, i);
    driveChanged?.call(to);
  }

  /// A link is up: everything goes over it. What was left elsewhere may
  /// arrive a second time, and is known by its ID.
  Future<void> linkUp(String id) async {
    final b = await _box(id);
    if (b == null) return;
    b
      ..open = false
      ..soon?.cancel()
      ..acks.clear()
      ..left = null
      ..since = null
      ..drive = false
      ..trusted = true
      ..talked = null;
    _overLink(id, b);
  }

  /// 'msg', 'ring' and 'ack' from a link. True if it was one of them.
  Future<bool> onLink(String from, Map<String, dynamic> m) async {
    switch (m['k']) {
      case 'msg':
        final env = m['env'];
        if (env is! Map || env['id'] is! String) return true;
        final i = MailItem(env['id'] as String, Map<String, dynamic>.from(env));
        if (await onItem?.call(from, i) ?? false) overLink(from, {'k': 'ack', 'id': i.id});
        return true;
      case 'ring':
        if (m['id'] is! String || m['t'] is! String || m['b'] is! Map) return true;
        final i = MailItem(m['id'] as String, Map<String, dynamic>.from(m['b'] as Map), kind: m['t'] as String);
        if (await onItem?.call(from, i) ?? false) overLink(from, {'k': 'ack', 'id': i.id});
        return true;
      case 'ack':
        if (m['id'] is String) _delivered(from, m['id'] as String);
        return true;
    }
    return false;
  }

  // ------------------------------------------------------------ another way

  /// No link for now: let what waits go another way, and see what lies there
  /// for me.
  Future<void> leave(String to) async {
    final b = await _box(to);
    if (b == null || _stopped || linked(to)) return;
    b.open = true;
    // Things that can wait are left there too, and again before they are
    // forgotten, but only when someone tries to reach them anyway.
    if (b.out.isNotEmpty && (b.fresh || !t.within(b.left, b.waiting ? 600 : 3000))) _later(to, b, 0);
    if (!t.within(b.looked, 600)) unawaited(check(to));
  }

  void _later(String to, _Box b, num seconds) {
    b.soon?.cancel();
    b.soon = Timer(t.s(seconds), () => unawaited(_flush(to, b)));
  }

  static const maxBlob = 30000;
  static const _small = 688 - 8, _large = 955 - 8, _maxNotes = 8;

  /// As much as fits, the oldest first.
  (Uint8List, List<MailItem>) _page(_Box b, int limit, String? proof, {Set<String>? only}) {
    final now = DateTime.now();
    b.acks.removeWhere((_, at) => now.difference(at) > const Duration(hours: 24));
    final acks = b.acks.keys.toList().reversed.take(40).toList();
    final items = <MailItem>[], packed = <List<Object>>[];
    var size = 20 + acks.length * 14 + (proof == null ? 0 : 70);
    for (final i in b.out.values) {
      if (only != null && !only.contains(i.id)) continue;
      final one = [i.id, i.kind, i.body];
      final n = pack(one).length;
      if (size + n > limit) {
        if (items.isEmpty && n > limit) continue; // too long for this way: it waits
        break;
      }
      size += n;
      items.add(i);
      packed.add(one);
    }
    b.counter = max(b.counter + 1, now.millisecondsSinceEpoch ~/ 1000);
    return (pack({'n': b.counter, 'a': acks, 'm': packed, 's': ?proof}), items);
  }

  static List<int> _ad(String way, Uint8List from) => concat([utf8b(way), from]);

  Future<void> _flush(String to, _Box b) async {
    if (_stopped || linked(to)) return;
    if (b.busy) {
      b.again = true;
      return;
    }
    b.busy = true;
    try {
      do {
        b.again = false;
        await _send(to, b);
      } while (b.again && !_stopped && !linked(to));
    } catch (e) {
      log?.call('mail to ${host.peer(to)?.name} failed: $e');
    } finally {
      b.busy = false;
    }
  }

  Future<void> _send(String to, _Box b) async {
    if (b.out.isEmpty && b.acks.isEmpty) return;
    final peer = host.peer(to);
    if (peer == null || peer.blocked || !peer.proven) return;
    if (b.waiting) b.since ??= DateTime.now();
    final me = host.identity.ed, proof = b.trusted ? null : b64(await pairs.proof);
    final (text, items) = _page(b, maxBlob, proof);
    final blob = concat([
      b.pair.mark(Pairs.page, Pairs.day(), me),
      await Crypto.seal(b.pair.pageKey, text, ad: _ad('page', me)),
    ]);
    // 1. A contact's phone.
    final held = await hold?.call(to, blob);
    if (held != null) {
      for (final i in items) {
        _sent(to, i);
      }
      b.left = DateTime.now();
      if (held) {
        // It went on to them at once. Their word comes back the same way;
        // only if it does not, go on.
        await Future<void>.delayed(t.s(4));
        if (_stopped || linked(to) || !b.waiting) return;
      }
    }
    // 2. The phone book.
    if (book.works != false && !linked(to)) {
      final (small, some) = _page(b, _large * _maxNotes, proof);
      final copies = await _write(b, small);
      if (copies >= 3) {
        for (final i in some) {
          _sent(to, i);
        }
        b.left = DateTime.now();
        final fresh = [
          for (final i in some)
            if (!i.quiet && b.rungFor.add(i.id)) i,
        ];
        // Members forget a line as they forget a page: renew both.
        if (fresh.isNotEmpty || (some.any((i) => !i.quiet) && !t.within(b.rang, 3000))) {
          b.rang = DateTime.now();
          unawaited(ring?.call(to) ?? Future.value());
        }
      }
    }
    // 3. Google Drive: at once where nothing else gets through, or when it
    // has been waiting for a while.
    final late = b.waiting && !t.within(b.since, 120);
    if (toDrive != null && !linked(to) && (book.works == false || late || b.drive)) {
      if (await toDrive!(to, blob, {for (final i in items) i.id})) {
        for (final i in items) {
          _sent(to, i);
        }
        b.left = DateTime.now();
      }
    }
    if (b.waiting && b.left != null) _again(to, b);
  }

  /// Some ways take longer to become available, and members of the phone
  /// book forget after two hours: go round again while something waits.
  void _again(String to, _Box b) {
    final first = b.since ?? DateTime.now();
    b.soon?.cancel();
    b.soon = Timer(t.within(first, 121) ? t.s(125) : t.s(3600), () => unawaited(_flush(to, b)));
  }

  // ---------------------------------------------------------- the phone book

  Future<Spot> _spot(_Box b, Uint8List from, int day, int i, Map<int, Spot> into) async =>
      into[i] ??= Spot(await NotePlace.of(b.pair.pageSeed(from, day, i)));

  /// Writes a page as one to eight notes. Returns in how many copies the
  /// worst of them lies there.
  Future<int> _write(_Box b, Uint8List text) async {
    final me = host.identity.ed, day = b.pair.pageDay(DateTime.now());
    if (b.day != day) {
      b
        ..day = day
        ..my.clear();
    }
    final n = text.length <= _small ? 1 : (text.length + _large - 1) ~/ _large;
    if (n > _maxNotes) return 0;
    final room = n == 1 && text.length <= _small ? _small : _large;
    b
      ..lastText = text
      ..lastItems = n;
    Future<int> one(int i) async {
      final part = text.sublist(i * room, min(text.length, (i + 1) * room));
      // counter 4, which of how many, length 2, then the part.
      final plain = Uint8List(8 + room)
        ..setAll(0, u64be(b.counter).sublist(4))
        ..[4] = i
        ..[5] = n
        ..[6] = part.length >> 8
        ..[7] = part.length & 255
        ..setAll(8, part);
      final s = await _spot(b, me, day, i, b.my);
      for (var round = 0; round < 2; round++) {
        if (s.writable(t).length < 4) await s.ask(book, newer: s.seq < 0 ? null : s.seq);
        final number = s.next;
        final value = await Crypto.seal(b.pair.pageKey, plain, ad: concat([_ad('note', me), u64be(number)]));
        final took = await s.write(book, number, value, alone: true);
        if (took >= 3 || _stopped) return took;
        s.permits.clear();
      }
      return 0;
    }

    // The first note says how many there are, so it comes last.
    final rest = await Future.wait([for (var i = 1; i < n; i++) one(i)]);
    return [...rest, await one(0)].reduce(min);
  }

  Future<(int, int, int, Uint8List)?> _open(_Box b, Uint8List from, BookReply r) async {
    if (r.value == null || r.seq == null) return null;
    try {
      final p = await Crypto.open(b.pair.pageKey, r.value!, ad: concat([_ad('note', from), u64be(r.seq!)]));
      final n = p[6] << 8 | p[7];
      if (n > p.length - 8) return null;
      return (p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3], p[4], p[5], p.sublist(8, 8 + n));
    } catch (_) {
      return null;
    }
  }

  Future<(int, int, int, Uint8List)?> _newest(_Box b, Uint8List from, Spot s, List<BookReply> got) async {
    final by = [
      for (final r in got)
        if (r.value != null && r.seq != null) r,
    ]..sort((a, b) => b.seq! - a.seq!);
    for (final r in by) {
      final p = await _open(b, from, r);
      if (p == null) continue;
      if (r.seq! > s.seq) s.seq = r.seq!;
      return p;
    }
    return null;
  }

  /// Looks whether a page of theirs lies in the phone book. True if there
  /// was something new.
  Future<bool> check(String from, {bool quick = false}) async {
    final b = await _box(from);
    if (b == null || _stopped || book.works == false) return false;
    b.looked = DateTime.now();
    final now = DateTime.now(), day = b.pair.pageDay(now);
    if (b.theirDay != day) {
      b
        ..theirDay = day
        ..their.clear();
    }
    if (await _read(from, b, day, b.their, quick)) return true;
    // It may have been written just before the place changed.
    if (!quick && b.pair.intoPageDay(now) < 7200) return _read(from, b, day - 1, {}, false);
    return false;
  }

  Future<bool> _read(String from, _Box b, int day, Map<int, Spot> spots, bool quick) async {
    final first = await _spot(b, b.pair.ed, day, 0, spots);
    if (quick) return _whole(from, b, day, spots, await first.peek(book, b.turn++));
    // What the first member hands over is read at once. The others may have
    // something newer.
    final had = <int?>{};
    var any = false, reading = Future<void>.value();
    final got = await first.ask(
      book,
      newer: first.seq < 0 ? null : first.seq,
      early: (r) {
        if (!had.add(r.seq)) return;
        reading = reading.then((_) async {
          if (await _whole(from, b, day, spots, [r])) any = true;
        });
      },
    );
    await reading;
    return await _whole(from, b, day, spots, got) || any;
  }

  /// Reads the newest page in these answers, with the notes it goes on in.
  Future<bool> _whole(String from, _Box b, int day, Map<int, Spot> spots, List<BookReply> got) async {
    final ed = b.pair.ed, first = await _spot(b, ed, day, 0, spots), head = await _newest(b, ed, first, got);
    if (head == null) return false;
    final (counter, i, n, part) = head;
    if (i != 0 || n < 1 || n > _maxNotes || counter <= (b.seen['book'] ?? 0)) return false;
    final rest = await Future.wait([
      for (var k = 1; k < n; k++) _part(b, await _spot(b, ed, day, k, spots), counter, k),
    ]);
    if (rest.contains(null)) {
      first.seq = -1; // not complete: look again soon
      return false;
    }
    return _process(from, b, concat([part, ...rest.nonNulls]), 'book');
  }

  /// Note [k] of the page with this [counter], as soon as one member sent it.
  Future<Uint8List?> _part(_Box b, Spot s, int counter, int k) {
    final c = Completer<Uint8List?>(), opening = <Future<void>>[];
    Future<void> see(BookReply r) async {
      if (c.isCompleted) return;
      final p = await _open(b, b.pair.ed, r);
      if (p != null && p.$1 == counter && p.$2 == k && !c.isCompleted) c.complete(p.$4);
    }

    unawaited(() async {
      await s.ask(book, early: (r) => opening.add(see(r)));
      await Future.wait(opening);
      if (!c.isCompleted) c.complete(null);
    }());
    return c.future;
  }

  /// A page that came by a contact's phone or from Drive.
  Future<bool> onBlob(Uint8List blob, {String? from}) async {
    if (blob.length < 8 + 40 || blob.length > maxBlob + 200 || _stopped) return false;
    final pair = from == null
        ? pairs.who(Pairs.page, Uint8List.sublistView(blob, 0, 8), Pairs.day())
        : pairs.ready(from);
    if (pair == null) return false;
    final b = await _box(pair.id);
    if (b == null) return false;
    try {
      final text = await Crypto.open(pair.pageKey, blob.sublist(8), ad: _ad('page', pair.ed));
      b.drive = from != null;
      return await _process(pair.id, b, text, from == null ? 'held' : 'drive');
    } catch (_) {
      return false;
    }
  }

  Future<bool> _process(String from, _Box b, Uint8List text, String way) async {
    final Object? page;
    try {
      page = unpack(text);
    } catch (_) {
      return false;
    }
    if (page is! Map || page['n'] is! int || page['a'] is! List || page['m'] is! List) return false;
    if (!await pairs.check(b.pair, page['s'])) {
      log?.call('mail from someone who may not be ${host.peer(from)?.name ?? 'who they say'}');
      return false;
    }
    final counter = page['n'] as int;
    if (counter <= (b.seen[way] ?? 0)) return false;
    b.seen[way] = counter;
    for (final id in page['a'] as List) {
      if (id is! String || !b.out.containsKey(id)) continue;
      _delivered(from, id);
      // They are there and got it. An answer may follow.
      b.talked = DateTime.now();
    }
    var any = false;
    for (final e in page['m'] as List) {
      if (e is! List || e.length != 3 || e[0] is! String || e[1] is! String || e[2] is! Map) continue;
      final item = MailItem(e[0] as String, Map<String, dynamic>.from(e[2] as Map), kind: e[1] as String);
      try {
        if (!(await onItem?.call(from, item) ?? false)) continue;
      } catch (err) {
        log?.call('could not take mail: $err');
        continue;
      }
      any = true;
      b.acks.remove(item.id);
      b.acks[item.id] = DateTime.now();
    }
    if (!any) return true;
    b.talked = DateTime.now();
    // Say that it arrived.
    if (linked(from)) {
      for (final id in b.acks.keys) {
        overLink(from, {'k': 'ack', 'id': id});
      }
      b.acks.clear();
    } else {
      b.open = true;
      _later(from, b, 1);
    }
    return true;
  }

  /// Looks for word from the ones I expect it from: something of mine lies
  /// there for them, or we are writing to each other that way.
  Future<void> tick() async {
    if (_stopped || book.works == false) return;
    // With Skibo on screen, someone is waiting for the ticks.
    final slow = foreground ? 1 : (wifi ? 4 : 12);
    final due = <(String, _Box)>[];
    for (final e in _boxes.entries) {
      final b = e.value;
      if (linked(e.key) || !b.open) continue;
      final num every;
      if (talking(e.key) || (b.left != null && b.waiting && t.within(b.left, 180))) {
        every = 12;
      } else if (b.left != null && b.waiting) {
        every = t.within(b.since, 3600) ? 60 : 600;
      } else {
        continue;
      }
      if (!t.within(b.looked, every * slow)) due.add((e.key, b));
    }
    due.sort((a, b) => (a.$2.looked ?? DateTime(0)).compareTo(b.$2.looked ?? DateTime(0)));
    await Future.wait([for (final (id, _) in due.take(6)) check(id, quick: true)]);
  }

  /// How soon the next look at my own note should come while mail is the
  /// only way: a talk by mail should not take a minute a turn.
  bool get busyTalk => foreground && _boxes.entries.any((e) => e.value.open && talking(e.key) && !linked(e.key));
}
