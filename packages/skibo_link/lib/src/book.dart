import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hc;

import 'bencode.dart';
import 'bytes.dart';
import 'crypto.dart';
import 'door.dart';
import 'times.dart';

/// One computer in the public phone book.
class Member {
  final Uint8List id; // 20 bytes
  final InternetAddress ip;
  final int port;
  DateTime? good;
  int fails = 0;
  Member(this.id, this.ip, this.port);

  String get key => '${ip.address}:$port';

  // The same computer, however often it was heard of.
  @override
  bool operator ==(Object other) => other is Member && other.port == port && other.ip == ip;
  @override
  int get hashCode => Object.hash(ip, port);

  Uint8List pack() => concat([id, packAddr(ip, port)]); // 26 bytes

  static Member? unpack(List<int> b) {
    if (b.length != 26) return null;
    final a = unpackAddr(b.sublist(20));
    return a == null || !usable(a.$1, a.$2) ? null : Member(Uint8List.fromList(b.sublist(0, 20)), a.$1, a.$2);
  }

  /// A public IPv4 address with an ordinary port.
  static bool usable(InternetAddress ip, int port) =>
      ip.type == InternetAddressType.IPv4 && port > 1023 && port <= 65535 && Door.sendable(ip) && !isPrivateAddress(ip);

  static String packAll(Iterable<Member> all) => b64(concat([for (final m in all) m.pack()]));

  static List<Member> unpackAll(String s) {
    try {
      final b = unb64(s);
      return [for (var i = 0; i + 26 <= b.length; i += 26) ?unpack(b.sublist(i, i + 26))];
    } catch (_) {
      return const [];
    }
  }
}

/// What a member answered about one place in the book.
class BookReply {
  final Member member;

  /// Its permit to write there, good for a few minutes.
  final Uint8List? token;

  /// The note's number and content, if it holds one (the content only if it
  /// is newer than asked).
  final int? seq;
  final Uint8List? value;
  BookReply(this.member, this.token, this.seq, this.value);
}

/// The public phone book: BitTorrent's distributed table of millions of
/// computers, which also keeps small signed notes (BEP 5, 42, 43 and 44).
/// This phone only asks and leaves notes; it never does work for others, so
/// it says so (`ro`) and nobody sends it anything unasked.
///
/// Every answer also tells this phone the public address it is seen at.
class Book {
  final Door door;
  final LinkTimes t;
  final Uint8List id = randomBytes(20);
  final _rng = Random();
  final _members = <String, Member>{};
  final _pending = <String, (String, Completer<Map<String, Object>?>, DateTime)>{};
  bool _stopped = false;

  /// A member saw this phone at this address.
  void Function(InternetAddress by, InternetAddress ip, int port)? onSeenAs;

  /// Use the phone's own cache and invites first. Port zero is also used
  /// for isolated tests, which must never contact the public directory.
  final Future<List<InternetAddress>> Function(String)? resolve;
  Book(this.door, this.t, {Iterable<Member> members = const [], this.resolve}) {
    door.onBook = _on;
    learn(members);
  }

  /// Nothing goes out once this is set.
  void stop() {
    _stopped = true;
    for (final (_, c, _) in _pending.values) {
      if (!c.isCompleted) c.complete(null);
    }
    _pending.clear();
  }

  // ------------------------------------------------------------------ members

  static const _keep = 200;

  Iterable<Member> get members => _members.values;

  void learn(Iterable<Member> all) {
    for (final m in all) {
      if (Member.usable(m.ip, m.port)) _members.putIfAbsent(m.key, () => m);
    }
    _trim();
  }

  void _trim() {
    if (_members.length <= _keep) return;
    // Keep those that answered most recently.
    final by = _members.values.toList()..sort((a, b) => (b.good ?? DateTime(0)).compareTo(a.good ?? DateTime(0)));
    _members
      ..clear()
      ..addEntries([for (final m in by.take(_keep * 3 ~/ 4)) MapEntry(m.key, m)]);
  }

  /// The best members to remember for next time, or to put in an invite.
  List<Member> best(int n) {
    final good = [
      for (final m in _members.values)
        if (m.good != null) m,
    ]..sort((a, b) => b.good!.compareTo(a.good!));
    return good.take(n).toList();
  }

  // Public bootstrap services documented at
  // https://www.libtorrent.org/reference-Settings.html#dht-bootstrap-nodes
  // Ask for neighbours of our random ID. No contact target is sent here.
  static const _routers = {'dht.libtorrent.org': 25401, 'router.bittorrent.com': 6881, 'dht.transmissionbt.com': 6881};
  Future<void>? _starting;
  DateTime? _started;
  int _network = 0;
  bool _bootstrapFailed = false;
  // Do not let a full, stale cache evict fresh referrals before the first
  // real lookup has a chance to confirm them.
  final _referrals = <Member>{};

  Future<void> _ensureSome({bool stale = false}) async {
    if (_stopped || (door.preferredPort == 0 && resolve == null)) return;
    if (_starting != null) return _starting;
    if ((!stale && _members.length >= 8) || t.within(_started, 30)) return;
    _started = DateTime.now();
    final network = _network;
    _referrals.clear();
    final seeds = <Member>{};
    Future<bool> askRouter(String name, int port) async {
      try {
        final resolved = resolve?.call(name) ?? InternetAddress.lookup(name, type: InternetAddressType.IPv4);
        final ips = await resolved.timeout(t.s(2));
        if (_stopped || network != _network) return false;
        final ip = ips.where((a) => Member.usable(a, port)).firstOrNull;
        if (ip == null) return false;
        final router = Member(randomBytes(20), ip, port);
        if (!seeds.add(router)) return false;
        final result = await _ask(router, 'find_node', {
          'target': id,
          'want': const ['n4'],
        }, 2);
        if (result == null || _stopped || network != _network) return false;
        final others = _others(result);
        _referrals.addAll(others);
        learn(others);
        return others.isNotEmpty;
      } on SocketException {
        // No DNS on this network. LAN and saved contacts can still work.
      } on TimeoutException {
        // A slow resolver must not block the other bootstrap services.
      }
      return false;
    }

    _starting = _most([for (final r in _routers.entries) askRouter(r.key, r.value)], 2);
    try {
      await _starting;
      // A cold start has at most three routers, too few for the usual
      // ten-timeout test. Allow the mail fallback as soon as all fail.
      if (network == _network && _members.isEmpty) _bootstrapFailed = true;
    } finally {
      if (network == _network) _starting = null;
    }
  }

  DateTime? _lastAnswer, _askedSince;
  int _unanswered = 0;

  /// Whether the phone book answers on this network: null until known.
  bool? get works {
    if (_bootstrapFailed && _members.isEmpty) return false;
    if (t.within(_lastAnswer, 90)) return true;
    if (_unanswered >= 10 && _askedSince != null && !t.within(_askedSince, 3)) return false;
    return _lastAnswer == null ? null : true;
  }

  /// A new network: what worked before says nothing.
  void networkChanged() {
    _network++;
    _referrals.clear();
    _bootstrapFailed = false;
    _starting = null;
    _started = null;
    _lastAnswer = _askedSince = null;
    _unanswered = 0;
    _took.clear();
    for (final (_, c, _) in _pending.values) {
      if (!c.isCompleted) c.complete(null);
    }
    _pending.clear();
  }

  /// Seconds that the latest answers took.
  final _took = <double>[];

  /// After how many seconds a member counts as silent: twice what most
  /// answers take here. On weak mobile data that can be two or three. Someone
  /// who does not wait that long misses the members close to a place, and
  /// writes or looks where nobody else does.
  double get _patience {
    if (_took.isEmpty) return 0.6;
    final by = [..._took]..sort();
    return (by[by.length * 3 ~/ 4] * 2).clamp(0.6, 4);
  }

  Future<Map<String, Object>?> _ask(Member m, String q, Map<String, Object> args, num wait) {
    if (_stopped) return Future.value(null);
    final tid = randomBytes(4), key = latin1.decode(tid);
    final c = Completer<Map<String, Object>?>();
    // An answer that comes too late still tells how long they take here.
    while (_pending.isNotEmpty && !t.within(_pending.values.first.$3, 8)) {
      _pending.remove(_pending.keys.first);
    }
    _pending[key] = (m.key, c, DateTime.now());
    _askedSince ??= DateTime.now();
    _unanswered++;
    door.send(
      m.ip,
      m.port,
      bencode({
        't': tid,
        'y': 'q',
        'q': q,
        'ro': 1,
        'a': <String, Object>{'id': id, ...args},
      }),
    );
    return c.future.timeout(
      t.s(max(wait, _patience * 2)),
      onTimeout: () {
        // If nobody answers, it is this network, not the member.
        if (t.within(_lastAnswer, 10) && ++m.fails >= 2) _members.remove(m.key);
        return null;
      },
    );
  }

  void _on(Uint8List data, InternetAddress from, int port) {
    final Object m;
    try {
      m = bdecode(data);
    } catch (_) {
      return;
    }
    if (m is! Map<String, Object>) return;
    final tid = m['t'];
    if (tid is! Uint8List || tid.length != 4) return;
    final key = latin1.decode(tid), waiting = _pending[key];
    // Only the member that was asked may answer.
    if (waiting == null || waiting.$1 != '${from.address}:$port') return;
    _pending.remove(key);
    door.heardFrom(from);
    _bootstrapFailed = false;
    _lastAnswer = DateTime.now();
    final took = _lastAnswer!.difference(waiting.$3).inMicroseconds / 1000000 / t.scale;
    if (took < 5) _took.add(took);
    if (_took.length > 24) _took.removeAt(0);
    _askedSince = null;
    _unanswered = 0;
    final me = m['ip'];
    if (me is Uint8List) {
      final a = unpackAddr(me);
      if (a != null && Door.sendable(a.$1) && a.$2 > 0) onSeenAs?.call(from, a.$1, a.$2);
    }
    final r = m['r'];
    if (r is Map<String, Object> && (r['id'] is! Uint8List || (r['id'] as Uint8List).length != 20)) {
      waiting.$2.complete(null);
      return;
    }
    if (!waiting.$2.isCompleted) waiting.$2.complete(r is Map<String, Object> ? r : const {});
  }

  /// Notes a good answer. Returns the member under the ID it gave: of one out
  /// of an invite, only the address was known.
  Member _heard(Member m, Map<String, Object> r) {
    final id = r['id'] as Uint8List;
    if (id.length == 20 && !bytesEqual(id, m.id)) m = Member(Uint8List.fromList(id), m.ip, m.port);
    m
      ..good = DateTime.now()
      ..fails = 0;
    _members[m.key] = m;
    _trim();
    return m;
  }

  /// Who else it names.
  static List<Member> _others(Map<String, Object> r) {
    final nodes = r['nodes'];
    if (nodes is! Uint8List) return const [];
    return [for (var i = 0; i + 26 <= nodes.length && i < 26 * 20; i += 26) ?Member.unpack(nodes.sublist(i, i + 26))];
  }

  // BEP 44 requires the requesting node to verify both the target and
  // signature. A member's unsigned sequence hint must not advance a writer.
  final _verified = <String, Future<bool>>{};
  static Uint8List _signed(int seq, Uint8List value) => concat([ascii.encode('3:seqi${seq}e1:v'), bencode(value)]);

  Future<BookReply> _reply(Member m, Map<String, Object> r, Uint8List target, {int? newer}) async {
    final token = r['token'], seq = r['seq'], v = r['v'], k = r['k'], sig = r['sig'];
    final permit = token is Uint8List && token.length <= 64 ? token : null;
    final empty = BookReply(m, permit, null, null);
    if (seq is! int || seq < 0) return empty;
    if (v == null && newer != null && seq <= newer) return BookReply(m, permit, seq, null);
    if (v is! Uint8List ||
        v.length > 996 ||
        k is! Uint8List ||
        k.length != 32 ||
        sig is! Uint8List ||
        sig.length != 64 ||
        !bytesEqual(hc.sha1.convert(k).bytes, target)) {
      return empty;
    }
    final signed = _signed(seq, v);
    // Replicas normally return the same signed bytes. Check them only once.
    final key = b64(Crypto.sha256(concat([k, sig, signed])));
    if (_verified.length >= 64) _verified.remove(_verified.keys.first);
    try {
      if (await (_verified[key] ??= Crypto.verify(k, signed, sig))) return BookReply(m, permit, seq, v);
    } catch (_) {
      // A malformed signed item is just a missing replica.
    }
    return empty;
  }

  /// Finds the up-to-eight members closest to [target], asking each what it
  /// holds there. [early] gets what they hold right away: the search goes on
  /// for a second or two after the first of them has answered.
  Future<List<BookReply>> lookup(
    Uint8List target, {
    int k = 8,
    int width = 12,
    void Function(BookReply r)? early,
  }) async {
    final network = _network;
    await _ensureSome();
    if (_stopped || network != _network) return const [];
    final started = _started;
    final result = await _search(target, k, width, early);
    if (result.isNotEmpty ||
        _stopped ||
        network != _network ||
        (started == _started && t.within(started, 30)) ||
        (door.preferredPort == 0 && resolve == null)) {
      return result;
    }
    // A long absence can leave even a full address cache entirely stale.
    await _ensureSome(stale: true);
    if (_stopped || network != _network) return const [];
    final fresh = _referrals.toList();
    if (fresh.isEmpty) return result;
    return _search(target, k, width, early, start: fresh);
  }

  Future<List<BookReply>> _search(
    Uint8List target,
    int k,
    int width,
    void Function(BookReply r)? early, {
    List<Member>? start,
  }) async {
    final network = _network;
    int cmp(Member a, Member b) {
      for (var i = 0; i < 20; i++) {
        final d = (a.id[i] ^ target[i]) - (b.id[i] ^ target[i]);
        if (d != 0) return d;
      }
      return 0;
    }

    final near = (start ?? _members.values.toList())..sort(cmp);
    // Close ones first, and a few others in case those are gone.
    final cand = {for (final m in near.take(16)) m.key: m};
    for (var i = 0; i < 8 && near.length > 16; i++) {
      final m = near[16 + _rng.nextInt(near.length - 16)];
      cand[m.key] = m;
    }
    final asked = <String>{}, ok = <String, BookReply>{};
    // Tenths of a second, counted here and not by the clock: if the phone
    // freezes the app for a while, the answers wait, and nobody was slow.
    var now = 0;
    final flying = <String, int>{};
    final done = Completer<void>();

    void finish() {
      if (!done.isCompleted) done.complete();
    }

    void step() {
      if (done.isCompleted) return;
      if (_stopped || network != _network) return finish();
      final order = cand.values.toList()..sort(cmp), patience = _patience;
      final best = [
        for (final m in order)
          if (ok.containsKey(m.key)) m,
      ].take(k).toList();
      final full = best.length == k;
      // Once eight have answered, only closer ones matter.
      bool counts(Member m) => !full || cmp(m, best.last) < 0;
      List<int> open() => [
        for (final e in flying.entries)
          if (counts(cand[e.key]!)) e.value,
      ];
      for (final m in order) {
        if (asked.contains(m.key) || !counts(m)) continue;
        // Every third member or so is silent. They must not hold up the rest.
        if (open().where((at) => now - at < patience * 10).length >= width) break;
        asked.add(m.key);
        flying[m.key] = now;
        _ask(m, 'get', {
          'target': target,
          'want': const ['n4'],
        }, 4).then((r) async {
          if (_stopped || network != _network) return finish();
          if (r == null || r['id'] is! Uint8List) {
            cand.remove(m.key);
          } else {
            final real = cand[m.key] = _heard(m, r);
            for (final n in _others(r)) {
              if (cand.length < 400) cand.putIfAbsent(n.key, () => n);
            }
            final reply = ok[m.key] = await _reply(real, r, target);
            if (!_stopped && network == _network && reply.value != null) early?.call(reply);
          }
          flying.remove(m.key);
          step();
        });
      }
      // Eight have answered: do not wait for silent ones that might be closer.
      // With fewer, or none at all, a late answer is better than nothing.
      final wait = full ? patience : (ok.isEmpty ? 3.5 : max(1.5, patience * 2));
      if (!open().any((at) => now - at < wait * 10)) finish();
    }

    step();
    final again = Timer.periodic(t.s(0.1), (_) {
      now++;
      step();
    });
    await done.future;
    again.cancel();
    final best = [
      for (final m in cand.values)
        if (ok.containsKey(m.key)) m,
    ]..sort(cmp);
    return [for (final m in best.take(k)) ok[m.key]!];
  }

  /// Asks known members about [target]. Goes on once [need] have answered,
  /// plus a moment: a member that is gone must not slow everyone down. With
  /// [seq], they send the note only if it is newer.
  Future<List<BookReply>> ask(
    List<Member> who,
    Uint8List target, {
    int? seq,
    int need = 5,
    num wait = 1.2,
    void Function(BookReply r)? early,
  }) async {
    final network = _network;
    final got = <BookReply>[];
    await _most([
      for (final m in who)
        _ask(m, 'get', {
          'target': target,
          'want': const ['n4'],
          'seq': ?seq,
        }, wait).then((r) async {
          if (r == null || r['id'] is! Uint8List) return false;
          _heard(m, r);
          final reply = await _reply(m, r, target, newer: seq);
          if (_stopped || network != _network) return false;
          got.add(reply);
          if (reply.value != null) early?.call(reply);
          return true;
        }),
    ], min(need, who.length));
    return List.of(got); // late answers still go into the other one
  }

  /// Writes a note where [at] gave permits. [guarded]: each only over the
  /// note it said it has, or if it has none; one that got another note
  /// meanwhile refuses. Returns the members that took it, and whether any
  /// refused.
  Future<(List<Member>, bool)> put(
    NotePlace place,
    int seq,
    Uint8List value,
    List<BookReply> at, {
    bool guarded = false,
  }) async {
    final sig = await Crypto.sign(place.seed, _signed(seq, value));
    final took = <Member>[];
    var refused = false;
    await _most([
      for (final r in at)
        if (r.token != null)
          _ask(r.member, 'put', {
            'k': place.pub,
            'seq': seq,
            'sig': sig,
            'v': value,
            'token': r.token!,
            // No note has number 0.
            if (guarded) 'cas': r.seq ?? 0,
          }, 1.5).then((a) {
            if (a == null) return false;
            if (a['id'] is! Uint8List) {
              refused = true;
              return false;
            }
            took.add(r.member);
            return true;
          }),
    ], 5);
    return (List.of(took), refused);
  }

  /// A few random members, only to see which port this phone gets now.
  Future<void> ping(int n) async {
    await _ensureSome();
    final some = _members.values.toList()..shuffle(_rng);
    await _most([
      for (final m in some.take(n))
        _ask(m, 'ping', const {}, 0.8).then((r) {
          if (r == null || r['id'] is! Uint8List) return false;
          _heard(m, r);
          return true;
        }),
    ], n ~/ 2);
  }

  /// Completes when all are done, or shortly after [need] of them succeeded.
  Future<void> _most(List<Future<bool>> jobs, int need) {
    final done = Completer<void>();
    var left = jobs.length, good = 0;
    if (left == 0) return Future.value();
    for (final j in jobs) {
      j.then((ok) {
        left--;
        if (ok) good++;
        if (done.isCompleted) return;
        if (left == 0) {
          done.complete();
        } else if (ok && good == need) {
          Timer(t.s(0.12), () {
            if (!done.isCompleted) done.complete();
          });
        }
      });
    }
    return done.future;
  }
}

/// A place in the phone book: the key pair that may write there, and where
/// that is.
class NotePlace {
  final Uint8List seed, pub, target;
  NotePlace._(this.seed, this.pub, this.target);

  static Future<NotePlace> of(Uint8List seed) async {
    final pub = await Crypto.edPub(seed);
    return NotePlace._(seed, pub, Uint8List.fromList(hc.sha1.convert(pub).bytes));
  }
}
