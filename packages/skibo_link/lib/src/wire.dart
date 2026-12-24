import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'bytes.dart';
import 'door.dart';
import 'times.dart';

/// Carried by every packet of the wire. Another app that speaks the same
/// format is never taken for Skibo, and neither is Skibo 1.0 ('skibo/1').
const kNet = 'skibo/2';

class _Listen {
  final void Function(Uint8List data) take;
  final had = <String>{};
  _Listen(this.take);
}

/// How rings get from one Skibo device to another: questions and answers in
/// JSON, through the door. A phone hands a ring straight to the other phone,
/// which only says that it has it if the ring is its own: to everyone else
/// it is as if no phone were there.
///
/// A home device ([keeps]) is a computer of the user's own that is always on
/// (`tool/skibo_home.dart`). It keeps rings for two minutes, for phones that
/// ask it: one more way where the public phone book does not work.
///
/// Every answer also says from which address the question came.
class Wire {
  final Door door;
  final LinkTimes t;
  final bool keeps;

  /// The user's home devices, as "1.2.3.4:47801".
  final homes = <String>{};

  /// Someone (at the first address) saw this device at the second.
  void Function(InternetAddress by, InternetAddress ip, int port)? onSeenAs;
  void Function(String msg)? log;

  /// Logs every question, for running a home device.
  bool verbose = false;

  final _asked = <String, (InternetAddress, int, Completer<Map<String, dynamic>?>)>{};
  final _mine = <String, _Listen>{};
  Timer? _tick;
  bool _stopped = true;

  // What a home device keeps: rings by key and ID, and who asks for a key.
  static const _maxKeys = 4000, _maxRings = 24, _maxPhones = 4;
  final _kept = <String, Map<String, (Uint8List, DateTime)>>{};
  final _waiting = <String, Map<String, DateTime>>{};

  Wire(this.door, {this.t = const LinkTimes(), this.keeps = false}) {
    door
      ..onJson = _on
      ..onReopen.add(() => unawaited(_askHomes()));
  }

  void start() {
    _stopped = false;
    _tick = Timer.periodic(t.s(60), (_) {
      _tidy();
      unawaited(_askHomes());
    });
  }

  void stop() {
    _stopped = true;
    _tick?.cancel();
    _forget();
  }

  /// An answer still on its way would tell the address on the old network.
  void networkChanged() {
    _forget();
    unawaited(_askHomes());
  }

  void _forget() {
    for (final (_, _, c) in _asked.values) {
      c.complete(null);
    }
    _asked.clear();
  }

  // ----------------------------------------------------------------- packets

  void _send(InternetAddress ip, int port, Map<String, Object> m) =>
      door.send(ip, port, utf8.encode(jsonEncode({'n': kNet, ...m})));

  /// Null: no answer.
  Future<Map<String, dynamic>?> _ask(String addr, String what, [Map<String, Object> a = const {}]) {
    final to = parseAddr(addr);
    if (_stopped || to == null) return Future.value();
    final id = newId(8), c = Completer<Map<String, dynamic>?>();
    _asked[id] = (to.$1, to.$2, c);
    _send(to.$1, to.$2, {'y': 'q', 't': id, 'q': what, 'a': a});
    return c.future.timeout(
      t.s(2),
      onTimeout: () {
        _asked.remove(id);
        return null;
      },
    );
  }

  void _on(Uint8List data, InternetAddress from, int port) {
    if (_stopped) return;
    final Object? m;
    try {
      m = jsonDecode(utf8.decode(data));
    } catch (_) {
      return;
    }
    if (m is! Map<String, dynamic> || m['n'] != kNet || m['t'] is! String) return;
    door.heardFrom(from);
    if (m['y'] == 'q') return _question(m, from, port);
    final r = m['r'];
    if (r is! Map<String, dynamic>) return;
    final waiting = _asked[m['t']];
    if (m['y'] != 'r' || waiting == null || waiting.$1 != from || waiting.$2 != port) return;
    _asked.remove(m['t']);
    final me = r['you'] is String ? parseAddr(r['you'] as String) : null;
    if (me != null && me.$2 > 0 && me.$2 < 65536 && !Door.isTicket(from) && !Door.isTicket(me.$1)) {
      onSeenAs?.call(from, me.$1, me.$2);
    }
    waiting.$3.complete(r);
  }

  void _question(Map<String, dynamic> m, InternetAddress from, int port) {
    final a = m['a'], addr = fmtAddr(from, port);
    if (a is! Map) return;
    final k = a['k'], id = a['i'], d = a['d'];
    if (verbose) log?.call('${m['q']}${k is String && k.length > 6 ? ' ${k.substring(0, 6)}' : ''} from $addr');
    Map<String, Object>? r;
    switch (m['q']) {
      case 'ping' when keeps:
        r = const {};
      case 'put' when k is String && id is String && d is String:
        final Uint8List ring;
        try {
          ring = unb64(d);
        } catch (_) {
          return;
        }
        if (keeps ? _keep(k, id, ring) : _deliver(k, id, ring)) r = const {};
      case 'listen' when keeps && k is String && k.length <= 64:
        if (_waiting.length >= _maxKeys && !_waiting.containsKey(k)) return;
        final all = _waiting[k] ??= {};
        all
          ..remove(addr)
          ..[addr] = DateTime.now().add(t.s(90));
        if (all.length > _maxPhones) all.remove(all.keys.first);
        r = {
          'ids': [...?_kept[k]?.keys],
        };
      case 'get' when keeps && k is String:
        final ring = _kept[k]?[id];
        if (ring != null) r = {'d': b64(ring.$1)};
    }
    if (r != null) {
      _send(from, port, {
        'y': 'r',
        't': m['t'] as String,
        'r': {...r, 'you': addr},
      });
    }
  }

  /// A ring arrived. False if it is not for me.
  bool _deliver(String k, String id, Uint8List ring) {
    final l = _mine[k];
    if (l == null) return false;
    if (l.had.add(id)) {
      if (l.had.length > 1000) l.had.remove(l.had.first);
      l.take(ring);
    }
    return true;
  }

  // ------------------------------------------------------------ home devices

  bool _keep(String k, String id, Uint8List ring) {
    if (ring.length > 1200 || id.length > 40 || k.length > 64) return false;
    final all = _kept[k] ??= {}, fresh = !all.containsKey(id);
    all[id] = (ring, DateTime.now().add(t.s(120)));
    if (all.length > _maxRings) all.remove(all.keys.first);
    if (_kept.length > _maxKeys) _kept.remove(_kept.keys.first);
    if (!fresh) return true;
    final now = DateTime.now();
    for (final MapEntry(key: addr, value: until) in (_waiting[k] ?? const <String, DateTime>{}).entries) {
      if (until.isAfter(now)) unawaited(_ask(addr, 'put', {'k': k, 'i': id, 'd': b64(ring)}));
    }
    return true;
  }

  void _tidy() {
    final now = DateTime.now();
    for (final all in _kept.values) {
      all.removeWhere((_, r) => r.$2.isBefore(now));
    }
    for (final all in _waiting.values) {
      all.removeWhere((_, until) => until.isBefore(now));
    }
    _kept.removeWhere((_, all) => all.isEmpty);
    _waiting.removeWhere((_, all) => all.isEmpty);
  }

  /// How many phones ask this home device for their rings.
  int get phones => {for (final all in _waiting.values) ...all.keys}.length;

  /// Whether a home device answers at this address.
  Future<bool> ping(String addr) async => await _ask(addr, 'ping') != null;

  void addHome(String addr) {
    if (homes.add(addr)) unawaited(_askHomes());
  }

  void removeHome(String addr) => homes.remove(addr);

  Future<void> _askHomes() => Future.wait([for (final k in _mine.keys.toList()) _askHomesFor(k)]);

  Future<void> _askHomesFor(String k) => Future.wait([
    for (final h in homes.toList())
      () async {
        final ids = (await _ask(h, 'listen', {'k': k}))?['ids'];
        if (ids is! List) return;
        for (final id in ids.whereType<String>().take(_maxRings)) {
          if (_mine[k]?.had.contains(id) ?? true) continue;
          final d = (await _ask(h, 'get', {'k': k, 'i': id}))?['d'];
          if (d is String) _deliver(k, id, unb64(d));
        }
      }(),
  ]);

  // ------------------------------------------------------------------- rings

  /// Calls [take] with every ring for [key], once.
  void listen(Uint8List key, void Function(Uint8List data) take) {
    final k = b64(key);
    if (_mine.containsKey(k)) return;
    _mine[k] = _Listen(take);
    unawaited(_askHomesFor(k));
  }

  void unlisten(Uint8List key) => _mine.remove(b64(key));

  /// Hands a ring to the phone, or the home device, at this address. True if
  /// it took it.
  Future<bool> put(String addr, Uint8List key, String id, Uint8List ring) async =>
      await _ask(addr, 'put', {'k': b64(key), 'i': id, 'd': b64(ring)}) != null;

  /// Leaves a ring at my home devices. True if one took it.
  Future<bool> leave(Uint8List key, String id, Uint8List ring) async =>
      (await Future.wait([for (final h in homes.toList()) put(h, key, id, ring)])).contains(true);
}
