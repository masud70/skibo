import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'bytes.dart';
import 'crypto.dart';
import 'door.dart';
import 'host.dart';
import 'note.dart';
import 'pairs.dart';
import 'paths.dart';
import 'rings.dart';
import 'times.dart';

/// A question to a helper that is under way.
class _Ask {
  final String helper, about;
  final answer = Completer<Map<String, dynamic>?>();
  _Ask(this.helper, this.about);
}

/// The helper's side: two of my contacts being introduced.
class _Meeting {
  final String asker, askersNumber, other;
  final DateTime at = DateTime.now();
  bool agreed = false;
  _Meeting(this.asker, this.askersNumber, this.other);
}

/// The helper's side: one end of a lane between two contacts.
class _End {
  final String id;
  final Uint8List ticket;
  late final _Lane lane;
  late final _End other;

  /// Where their last packet came from.
  (InternetAddress, int)? at;
  _End(this.id, this.ticket);
}

class _Lane {
  final _End a, b;
  DateTime used = DateTime.now();
  bool call = false;
  double room = 0; // bytes that may pass now
  DateTime filled = DateTime.now();
  _Lane(this.a, this.b) {
    a
      ..lane = this
      ..other = b;
    b
      ..lane = this
      ..other = a;
  }
}

class _Page {
  final Uint8List data;
  final DateTime at;
  _Page(this.data, this.at);
}

/// When there is no direct way between two phones, a contact they both have
/// can help: first by introducing them (each hears where the other is), then
/// by passing their sealed packets on, and by keeping sealed messages for
/// the one who is away.
///
/// Only for my own contacts who know each other; never for strangers. A
/// phone helps on Wi-Fi only, with enough battery, one call at a time, and
/// only while its owner allows it ([willing]). It cannot read anything it
/// passes on or keeps.
///
/// How a helper knows who knows whom: for each contact, a phone can compute
/// a tag that only the two of them and this helper's name make. Both send
/// their tags to the helper. A tag it gets from two contacts means that they
/// know each other; all other tags are noise to it.
class Helpers {
  static const maxLanes = 4, maxPage = 32 * 1024, maxPerContact = 256 * 1024, maxHeld = 2 * 1024 * 1024;
  static const _plain = 40 * 1024.0, _calling = 500 * 1024.0; // bytes per second

  final LinkHost host;
  final Pairs pairs;
  final Paths paths;
  final Rings rings;
  final LinkTimes t;

  /// Whether this phone helps right now.
  bool Function() willing = () => false;
  bool Function(String id) linked = (_) => false;
  bool Function(String id, Map<String, dynamic> m) send = (_, _) => false;
  Whereabouts Function() here = () => const Whereabouts();

  /// A contact is looking for me, or was found: where they are, and when (in
  /// seconds, by their clock) they said so.
  void Function(String id, Whereabouts at, int time)? onMet;

  /// A lane through a contact's phone is open at this made-up address.
  void Function(String id, InternetAddress ticket)? onLane;

  /// Mail that a contact kept for me. True if it could be read.
  Future<bool> Function(Uint8List page)? onMail;

  /// Which contacts can be reached with help has changed.
  void Function()? onChange;
  void Function(String msg)? log;

  // What others do for me.
  final _offers = <String>{}; // linked contacts that help
  final _common = <String, Set<String>>{}; // helper -> contacts we both have
  final _asks = <String, _Ask>{};
  final _mine = <String, (String helper, String id, DateTime)>{}; // ticket -> …

  // What I do for others.
  final _tags = <String, Set<String>>{}; // contact -> their tags
  final _who = <String, Set<String>>{}; // tag -> contacts who sent it
  final _meetings = <String, _Meeting>{};
  final _ends = <String, _End>{};
  final _held = <String, Map<String, _Page>>{}; // for -> from -> page
  final _asked = <String, List<DateTime>>{};
  bool _said = false, _dirty = false;
  Timer? _tick, _saving;

  Helpers({required this.host, required this.pairs, required this.paths, required this.rings, required this.t}) {
    paths.onPassed = _passed;
    paths.door.onTicket = _throughTicket;
  }

  Future<void> start() async {
    _tick = Timer.periodic(t.s(5), (_) => tick());
    final saved = await host.loadDoc('helping');
    if (saved is! Map) return;
    (saved['tags'] as Map? ?? const {}).forEach((id, v) => v is String ? _keepTags('$id', _cut(v)) : null);
    for (final p in (saved['held'] as List? ?? const [])) {
      if (p is! List || p.length != 4) continue;
      final at = DateTime.fromMillisecondsSinceEpoch(p[2] as int);
      if (DateTime.now().difference(at) < const Duration(hours: 24)) {
        (_held[p[0] as String] ??= {})[p[1] as String] = _Page(unb64(p[3] as String), at);
      }
    }
  }

  void stop() {
    _tick?.cancel();
    if (_saving?.isActive ?? false) {
      _saving!.cancel();
      unawaited(_save());
    }
    for (final a in _asks.values.toList()) {
      if (!a.answer.isCompleted) a.answer.complete(null);
    }
  }

  void _changed() {
    _dirty = true;
    _saving ??= Timer(t.s(20), () {
      _saving = null;
      unawaited(_save());
    });
  }

  Future<void> _save() async {
    if (!_dirty) return;
    _dirty = false;
    await host.saveDoc('helping', {
      'tags': {for (final e in _tags.entries) e.key: e.value.join()},
      'held': [
        for (final MapEntry(key: to, value: from) in _held.entries)
          for (final MapEntry(:key, value: page) in from.entries)
            [to, key, page.at.millisecondsSinceEpoch, b64(page.data)],
      ],
    });
  }

  // -------------------------------------------------------------------- tags

  // Eight bytes are eleven letters.
  static Iterable<String> _cut(String s) => [for (var i = 0; i + 11 <= s.length; i += 11) s.substring(i, i + 11)];

  /// The tag for a contact of mine, as [helper] knows it.
  Future<String?> _tag(String helper, String id) async {
    final h = host.peer(helper), pair = await pairs.of(id);
    return h == null || pair == null ? null : b64(pair.mark(Pairs.help, 0, h.ed));
  }

  bool _fits(LinkPeer p) => p.helped && !p.blocked && p.token == null;

  bool _trusted(String id) {
    final p = host.peer(id);
    return p != null && _fits(p);
  }

  /// A link came up: say whether I help.
  void up(String id) {
    final ok = willing() && _trusted(id);
    send(id, {'k': 'caps', 'help': ok});
    if (ok) unawaited(_handOver(id));
  }

  void down(String id) {
    if (_offers.remove(id)) onChange?.call();
  }

  /// My contacts changed: helpers need my tags again.
  Future<void> refresh() async {
    for (final p in host.peers.toList()) {
      if (linked(p.id)) send(p.id, {'k': 'caps', 'help': willing() && _fits(p)});
    }
    for (final h in _offers.toList()) {
      await _sendTags(h);
    }
  }

  Future<void> _sendTags(String helper) async {
    if (!_trusted(helper)) return;
    final all = [
      for (final p in host.peers)
        if (_fits(p) && p.id != helper) p,
    ]..sort((a, b) => b.lastActive - a.lastActive);
    final tags = [for (final p in all.take(500)) ?await _tag(helper, p.id)];
    send(helper, {'k': 'mutual', 't': tags.join()});
  }

  void _keepTags(String id, Iterable<String> tags) {
    for (final tag in _tags.remove(id) ?? const <String>{}) {
      final who = _who[tag];
      who?.remove(id);
      if (who != null && who.isEmpty) _who.remove(tag);
    }
    final all = _tags[id] = tags.take(500).toSet();
    for (final tag in all) {
      (_who[tag] ??= {}).add(id);
    }
  }

  /// The other contact who sent this tag.
  String? _otherOf(String id, Object? tag) {
    final who = _who[tag];
    if (who == null || who.length != 2 || !who.contains(id)) return null;
    final other = who.firstWhere((x) => x != id), a = host.peer(id), b = host.peer(other);
    return a != null && b != null && _fits(a) && _fits(b) ? other : null;
  }

  void _tellCommon(String id) {
    if (!linked(id)) return;
    send(id, {
      'k': 'common',
      't': [
        for (final tag in _tags[id] ?? const <String>{})
          if (_otherOf(id, tag) != null) tag,
      ].join(),
    });
  }

  // ------------------------------------------------------- what others do for me

  /// Linked contacts who help and know this contact too, and to whom I have
  /// a direct way: nothing is passed on twice.
  List<String> forContact(String id) => [
    for (final h in _offers)
      if (_trusted(id) && _trusted(h) && (_common[h]?.contains(id) ?? false) && linked(h) && paths.direct(h) != null) h,
  ];

  /// The helper a path runs through.
  String? helperAt(InternetAddress ticket) => _mine[b64(ticket.rawAddress.sublist(8))]?.$1;

  Future<Map<String, dynamic>?> _ask(String helper, String about, Map<String, dynamic> m, {num wait = 5}) async {
    final number = newId(6), ask = _asks[number] = _Ask(helper, about);
    if (!send(helper, {...m, 'id': number})) {
      _asks.remove(number);
      return null;
    }
    final r = await ask.answer.future.timeout(t.s(wait), onTimeout: () => null);
    _asks.remove(number);
    return r;
  }

  final _meeting = <String>{};

  /// Asks a contact we both have to introduce us; if there is still no way
  /// after three seconds, for a lane through that phone.
  Future<void> meet(String id) async {
    if (!_meeting.add(id)) return;
    try {
      for (final h in forContact(id).take(3)) {
        final peer = host.peer(id), tag = await _tag(h, id);
        if (peer == null || tag == null) return;
        final ring = await rings.build(peer, 'meet', {'w': here().toJson()});
        final r = await _ask(h, id, {
          'k': 'meet',
          'to': tag,
          'r': [for (final (_, c) in ring) b64(c)],
        });
        if (r == null || r['k'] != 'meet-ok') continue;
        final back = await _openRing(r['r']);
        if (back == null || back.$1 != id) continue;
        log?.call('${host.peer(h)?.name} introduced me to ${peer.name}');
        onMet?.call(id, back.$2, back.$3);
        await Future<void>.delayed(t.s(3));
        if (paths.best(id) != null) return;
        final got = await _ask(h, id, {'k': 'ticket', 'of': r['id']});
        if (got?['t'] is! String) continue;
        _useTicket(h, id, got!['t'] as String);
        return;
      }
    } finally {
      _meeting.remove(id);
    }
  }

  Future<(String, Whereabouts, int)?> _openRing(Object? chunks) async {
    if (chunks is! List || chunks.length > 8) return null;
    try {
      final r = await rings.open([for (final c in chunks) unb64(c as String)]);
      if (r == null || (r.type != 'meet' && r.type != 'met')) return null;
      final from = b64(r.from), peer = host.peer(from);
      if (peer == null || peer.blocked) return null;
      return (from, Whereabouts.fromJson(r.msg['w']), (r.msg['ts'] as int) ~/ 1000);
    } catch (_) {
      return null;
    }
  }

  void _useTicket(String helper, String id, String ticket) {
    final Uint8List raw;
    try {
      raw = unb64(ticket);
    } catch (_) {
      return;
    }
    if (raw.length != 8) return;
    _mine[ticket] = (helper, id, DateTime.now());
    log?.call('a lane to ${host.peer(id)?.name} through ${host.peer(helper)?.name}');
    onLane?.call(id, Door.ticketAddress(raw));
  }

  /// A packet of mine for a lane: to the helper, by the direct way to it.
  void _throughTicket(InternetAddress ip, List<int> data) {
    final raw = ip.rawAddress.sublist(8), mine = _mine[b64(raw)];
    final p = mine == null ? null : paths.direct(mine.$1);
    if (p != null) paths.pass(p.ip, p.port, raw, data);
  }

  void _endTicket(String ticket) {
    final m = _mine.remove(ticket);
    if (m != null) paths.close(Door.ticketAddress(unb64(ticket)), 1);
  }

  /// A call over a lane needs more room, and there is room for one.
  Future<bool> lane(String id, bool on) async {
    final p = paths.best(id);
    if (p == null) return false;
    if (p.kind != PathKind.contact) return true;
    final ticket = b64(p.ip.rawAddress.sublist(8)), helper = _mine[ticket]?.$1;
    if (helper == null) return false;
    return (await _ask(helper, id, {'k': 'lane', 't': ticket, 'on': on}))?['ok'] == true;
  }

  /// Leaves a page for a contact on the phones of up to two helpers. Null:
  /// nobody took it. True: it reached them at once.
  Future<bool?> hold(String to, Uint8List page) async {
    if (page.length > maxPage) return null;
    final who = forContact(to).take(2).toList();
    if (who.isEmpty) return null;
    final all = await Future.wait([
      for (final h in who)
        () async {
          final tag = await _tag(h, to);
          final r = tag == null ? null : await _ask(h, to, {'k': 'hold', 'to': tag, 'p': b64(page)}, wait: 8);
          return r?['k'] == 'held' ? r!['on'] == true : null;
        }(),
    ]);
    if (all.contains(true)) return true;
    return all.contains(false) ? false : null;
  }

  // ------------------------------------------------------- what I do for others

  bool _often(String id) {
    final all = (_asked[id] ??= [])..removeWhere((at) => !t.within(at, 60));
    if (all.length >= 20) return true;
    all.add(DateTime.now());
    return false;
  }

  /// A message about helping, from a linked contact. True if it was one.
  Future<bool> onLink(String from, Map<String, dynamic> m) async {
    switch (m['k']) {
      case 'caps':
        if (m['help'] == true && _trusted(from)) {
          _offers.add(from);
          await _sendTags(from);
        } else if (_offers.remove(from)) {
          onChange?.call();
        }
      case 'mutual':
        if (!willing() || m['t'] is! String || !_trusted(from)) return true;
        final before = {for (final tag in _tags[from] ?? const <String>{}) ?_otherOf(from, tag)};
        _keepTags(from, _cut(m['t'] as String));
        _changed();
        _tellCommon(from);
        final now = {for (final tag in _tags[from]!) ?_otherOf(from, tag)};
        for (final id in {...before, ...now}) {
          if (before.contains(id) != now.contains(id)) _tellCommon(id);
        }
      case 'common':
        if (m['t'] is! String) return true;
        final tags = _cut(m['t'] as String).toSet();
        _common[from] = {
          for (final p in host.peers)
            if (tags.contains(await _tag(from, p.id))) p.id,
        };
        onChange?.call();
      case 'meet':
        m.containsKey('to') ? _introduce(from, m) : await _introduced(from, m);
      case 'meet-ok' || 'meet-no':
        final meeting = _meetings[m['id']];
        if (meeting != null && meeting.other == from) {
          meeting.agreed = m['k'] == 'meet-ok';
          if (!meeting.agreed) _meetings.remove(m['id']);
          // Whether they are away or do not know the asker makes no difference
          // to the asker.
          send(meeting.asker, {'k': m['k'], 'id': meeting.askersNumber, 'r': ?m['r']});
        } else {
          _answer(from, m);
        }
      case 'ticket':
        if (m.containsKey('of')) {
          _giveTickets(from, m);
        } else if (_asks.containsKey(m['id'])) {
          _answer(from, m);
        } else if (_waiting[m['id']] case (final helper, final id) when helper == from && m['t'] is String) {
          _useTicket(from, id, m['t'] as String);
        }
      case 'ticket-end':
        if (m['t'] is String && _mine[m['t']]?.$1 == from) _endTicket(m['t'] as String);
      case 'lane':
        final end = _ends[m['t']];
        var ok = end != null && end.id == from && willing();
        if (ok) {
          final on = m['on'] == true;
          if (on && _ends.values.any((e) => e.lane.call && e.lane != end.lane)) ok = false;
          if (ok) end.lane.call = on;
        }
        send(from, {'k': 'lane-ok', 'id': m['id'], 'ok': ok});
      case 'hold':
        _hold(from, m);
      case 'lane-ok' || 'held' || 'no':
        _answer(from, m);
      case 'mail':
        if (m['p'] is! String) return true;
        final page = unb64(m['p'] as String);
        await onMail?.call(page);
        // Read or not (someone I blocked), it need not be kept any longer.
        send(from, {'k': 'got', 'h': _name(page)});
      case 'got':
        final mine = _held[from];
        if (mine == null) return true;
        mine.removeWhere((_, p) => _name(p.data) == m['h']);
        if (mine.isEmpty) _held.remove(from);
        _changed();
      default:
        return false;
    }
    return true;
  }

  static String _name(Uint8List page) => b64(Crypto.sha256(page).sublist(0, 9));

  void _answer(String from, Map<String, dynamic> m) {
    final ask = _asks[m['id']];
    if (ask != null && ask.helper == from && !ask.answer.isCompleted) ask.answer.complete(m);
  }

  void _introduce(String from, Map<String, dynamic> m) {
    final other = _otherOf(from, m['to']);
    if (!willing() || other == null || !linked(other) || _often(from) || _meetings.length > 40) {
      send(from, {'k': 'no', 'id': m['id']});
      return;
    }
    final number = newId(6);
    _meetings[number] = _Meeting(from, '${m['id']}', other);
    send(other, {'k': 'meet', 'id': number, 'r': m['r']});
  }

  /// Meetings I agreed to: a lane may follow. Number -> helper, contact.
  final _waiting = <String, (String, String)>{};

  Future<void> _introduced(String helper, Map<String, dynamic> m) async {
    final who = await _openRing(m['r']), number = m['id'];
    final peer = who == null ? null : host.peer(who.$1);
    if (who == null || peer == null || number is! String) {
      send(helper, {'k': 'meet-no', 'id': number});
      return;
    }
    if (_waiting.length > 20) _waiting.remove(_waiting.keys.first);
    _waiting[number] = (helper, who.$1);
    onMet?.call(who.$1, who.$2, who.$3);
    final ring = await rings.build(peer, 'met', {'w': here().toJson()});
    send(helper, {
      'k': 'meet-ok',
      'id': number,
      'r': [for (final (_, c) in ring) b64(c)],
    });
  }

  void _giveTickets(String from, Map<String, dynamic> m) {
    final e = _meetings.entries.where((e) => e.value.asker == from && e.value.askersNumber == m['of']).firstOrNull;
    final meeting = e?.value;
    if (!willing() || meeting == null || !meeting.agreed || !linked(meeting.other)) {
      send(from, {'k': 'no', 'id': m['id']});
      return;
    }
    // One lane for each two.
    for (final end in _ends.values.toList()) {
      if (end.id == from && end.other.id == meeting.other) _close(end.lane);
    }
    if (_ends.length >= maxLanes * 2) {
      final idle = [
        for (final x in _ends.values)
          if (!x.lane.call && !t.within(x.lane.used, 15)) x.lane,
      ];
      if (idle.isEmpty) {
        send(from, {'k': 'no', 'id': m['id']});
        return;
      }
      _close(idle.first);
    }
    final a = _End(from, randomBytes(8)), b = _End(meeting.other, randomBytes(8));
    _Lane(a, b);
    _ends[b64(a.ticket)] = a;
    _ends[b64(b.ticket)] = b;
    send(meeting.other, {'k': 'ticket', 'id': e!.key, 't': b64(b.ticket)});
    send(from, {'k': 'ticket', 'id': m['id'], 't': b64(a.ticket)});
    log?.call('passing packets between ${host.peer(from)?.name} and ${host.peer(meeting.other)?.name}');
  }

  void _close(_Lane lane) {
    for (final end in [lane.a, lane.b]) {
      _ends.remove(b64(end.ticket));
      send(end.id, {'k': 'ticket-end', 't': b64(end.ticket)});
    }
  }

  /// A packet with a ticket: mine to open, or one to pass on.
  void _passed(Uint8List ticket, Uint8List inside, InternetAddress ip, int port) {
    final name = b64(ticket), end = _ends[name];
    if (end == null) {
      if (_mine.containsKey(name)) paths.door.dispatch(inside, Door.ticketAddress(ticket), 1);
      return;
    }
    if (!willing() || !_trusted(end.id) || !_trusted(end.other.id)) {
      _close(end.lane);
      return;
    }
    final now = DateTime.now(), lane = end.lane, rate = lane.call ? _calling : _plain;
    end.at = (ip, port);
    lane
      ..used = now
      ..room = min(rate * 2, lane.room + rate * now.difference(lane.filled).inMicroseconds / 1e6 / t.scale)
      ..filled = now;
    if (lane.room < inside.length) return; // too much: as on any busy road, it is lost
    lane.room -= inside.length;
    final p = paths.direct(end.other.id), to = end.other.at ?? (p == null ? null : (p.ip, p.port));
    if (to != null) paths.pass(to.$1, to.$2, end.other.ticket, inside);
  }

  void _hold(String from, Map<String, dynamic> m) {
    final to = _otherOf(from, m['to']), p = m['p'];
    if (!willing() || to == null || p is! String || p.length > maxPage * 4 ~/ 3 + 4 || _often(from)) {
      send(from, {'k': 'no', 'id': m['id']});
      return;
    }
    final page = _Page(unb64(p), DateTime.now()), mine = _held[to] ??= {};
    mine[from] = page;
    int size(Map<String, _Page> all) => all.values.fold(0, (n, p) => n + p.data.length);
    // The oldest go first when it gets too much.
    while (mine.length > 1 && size(mine) > maxPerContact) {
      mine.remove(mine.keys.first);
    }
    while (_held.length > 1 && _held.values.fold(0, (n, all) => n + size(all)) > maxHeld) {
      _held.remove(_held.keys.firstWhere((id) => id != to));
    }
    _changed();
    final on = linked(to) && send(to, {'k': 'mail', 'p': p});
    send(from, {'k': 'held', 'id': m['id'], 'on': on});
  }

  /// They are linked again: give them what I kept.
  Future<void> _handOver(String id) async {
    for (final e in [...?_held[id]?.entries]) {
      if (!willing() || !linked(id) || !_trusted(id)) return;
      if (!_trusted(e.key)) continue;
      final p = e.value;
      send(id, {'k': 'mail', 'p': b64(p.data)});
      await Future<void>.delayed(t.s(0.1));
    }
  }

  void tick() {
    for (final e in _meetings.entries.toList()) {
      if (!t.within(e.value.at, 60)) _meetings.remove(e.key);
    }
    final ok = willing();
    for (final lane in {for (final e in _ends.values) e.lane}) {
      if (!ok || !_trusted(lane.a.id) || !_trusted(lane.b.id) || !t.within(lane.used, 60)) _close(lane);
    }
    for (final e in _mine.entries.toList()) {
      final (helper, id, at) = e.value;
      final open = paths.best(id)?.kind == PathKind.contact;
      if (!linked(helper) || (!open && !t.within(at, 40))) _endTicket(e.key);
    }
    if (ok != _said) {
      _said = ok;
      for (final p in host.peers) {
        if (linked(p.id) && _fits(p)) {
          send(p.id, {'k': 'caps', 'help': ok});
          if (ok) unawaited(_handOver(p.id));
        }
      }
    }
    final now = DateTime.now();
    var gone = false;
    _held.removeWhere((_, all) {
      all.removeWhere((_, p) {
        final old = now.difference(p.at) > const Duration(hours: 24);
        gone |= old;
        return old;
      });
      return all.isEmpty;
    });
    if (gone) _changed();
  }

  /// For the screen that shows what this phone does.
  int get lanes => _ends.length ~/ 2;
  int get pages => _held.values.fold(0, (n, all) => n + all.length);
}
