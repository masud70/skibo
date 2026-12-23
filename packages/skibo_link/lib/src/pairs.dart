import 'dart:typed_data';

import 'bytes.dart';
import 'crypto.dart';
import 'doorbell.dart';
import 'host.dart';

/// What only one contact and I can compute, from my secret key and theirs.
/// From it come the marks by which we recognise each other's packets, and
/// the keys for lines and mail between us.
class Pair {
  final String id;
  final Uint8List ed, x;
  final Uint8List key;

  /// They showed that [x] is theirs (see [Pairs.proof]).
  bool proven = false;
  Pair(this.id, this.ed, this.x, this.key);

  late final Uint8List lineKey = Crypto.hkdf(key, const [], 'skibo/line/v2');

  /// Where [from]'s page number [i] for the other lies on [day].
  Uint8List pageSeed(Uint8List from, int day, int i) =>
      Crypto.hkdf(key, concat([from, u64be(day), u64be(i)]), 'skibo/page/v2');
  late final Uint8List pageKey = Crypto.hkdf(key, const [], 'skibo/pagekey/v2');

  /// Pages move to a new place once a day, each pair at a time of its own.
  int pageDay(DateTime now) => _shifted(now) ~/ 86400;
  int intoPageDay(DateTime now) => _shifted(now) % 86400;
  int _shifted(DateTime now) => now.millisecondsSinceEpoch ~/ 1000 + (pageKey[0] << 8 | pageKey[1]);

  /// A mark of [kind] for [period], sent by [from].
  Uint8List mark(String kind, int period, Uint8List from) =>
      Crypto.sha256(concat([utf8b(kind), key, u64be(period), from])).sublist(0, kind == Pairs.knock ? 12 : 8);
}

/// The secrets shared with each contact, and who a mark belongs to.
///
/// A mark is looked up in a table, not tried against every contact: the same
/// small effort with five contacts or five thousand.
class Pairs {
  static const knock = 'knock', line = 'line', page = 'page', help = 'help';
  final LinkHost host;
  final _pairs = <String, Pair>{};
  final _tables = <String, Map<String, String>>{};
  Pairs(this.host);

  static bool _same(Uint8List a, Uint8List b) => identical(a, b) || bytesEqual(a, b);

  /// The secret with a contact, computed the first time.
  Future<Pair?> of(String id) async {
    final p = host.peer(id);
    return p == null ? _pairs[id] : with_(p.ed, p.x);
  }

  Pair? ready(String id) {
    final had = _pairs[id], p = had == null ? null : host.peer(id);
    return p == null || _same(p.x, had!.x) ? had : null;
  }

  /// With someone who may not be a contact yet (their invite, or mine).
  Future<Pair> with_(Uint8List ed, Uint8List x) async {
    final id = b64(ed);
    final had = _pairs[id];
    if (had != null && _same(had.x, x)) return had;
    final dh = await Crypto.dh(host.identity.xSeed, x);
    final now = _pairs[id];
    if (now != null && _same(now.x, x)) return now;
    if (now != null) forget(id);
    final made = _pairs[id] = Pair(id, ed, x, Crypto.sha256(concat([utf8b('skibo/pair/v2'), dh])));
    _add(made);
    return made;
  }

  static List<int> _claim(Uint8List x) => concat([utf8b('skibo/keys/v2'), x]);

  /// My two keys belong together: for someone who does not know me yet. The
  /// secret between us only shows that I have the second one.
  late final Future<Uint8List> proof = Crypto.sign(host.identity.edSeed, _claim(host.identity.x));

  Future<bool> check(Pair p, Object? proof) async {
    if (p.proven || (host.peer(p.id)?.proven ?? false)) return true;
    if (proof is! String || proof.length != 86) return false;
    return p.proven = await Crypto.verify(p.ed, _claim(p.x), unb64(proof));
  }

  /// All contacts, so that a first knock is recognised.
  Future<void> prepare() async {
    for (final (i, p) in host.peers.toList().indexed) {
      if (!p.blocked) await of(p.id);
      // With hundreds of contacts, the screen should not wait for this.
      if (i % 4 == 3) await Future<void>.delayed(Duration.zero);
    }
  }

  void forget(String id) {
    if (_pairs.remove(id) != null) _tables.clear();
  }

  static String _k(List<int> mark) => String.fromCharCodes(mark);

  void _add(Pair p) {
    _tables.forEach((name, table) {
      final cut = name.indexOf('/');
      table[_k(p.mark(name.substring(0, cut), int.parse(name.substring(cut + 1)), p.ed))] = p.id;
    });
  }

  Map<String, String> _table(String kind, int period) {
    final name = '$kind/$period';
    final had = _tables[name];
    if (had != null) return had;
    if (_tables.length > 24) _tables.remove(_tables.keys.first);
    return _tables[name] = {for (final p in _pairs.values) _k(p.mark(kind, period, p.ed)): p.id};
  }

  /// The contact whose mark this is, or null for a stranger or someone
  /// blocked: they get no answer, as if this phone were not there. Clocks
  /// may differ by one period.
  Pair? who(String kind, List<int> mark, int period) {
    final k = _k(mark);
    for (final p in [period, period - 1, period + 1]) {
      final id = _table(kind, p)[k];
      if (id == null) continue;
      if (host.peer(id)?.blocked ?? false) return null;
      return _pairs[id];
    }
    return null;
  }

  static int get epoch => doorbellEpoch();
  static int day([DateTime? now]) => (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 86400000;
}
