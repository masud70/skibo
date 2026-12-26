import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'bell.dart';
import 'book.dart';
import 'door.dart';
import 'helpers.dart';
import 'host.dart';
import 'links.dart';
import 'mail.dart';
import 'note.dart';
import 'pairs.dart';
import 'paths.dart';
import 'seen.dart';
import 'times.dart';

/// What is known about reaching one contact.
class _Seek {
  final String id;

  /// The attempt under way, and how many before it led nowhere.
  DateTime? began, next;
  int failed = 0;

  /// Look in the phone book at once, not after two seconds.
  bool urgent = false;

  /// Where they say they are: from their note, a line or an introduction.
  Whereabouts? at;
  int time = 0; // seconds, by their clock
  DateTime? heard;
  final extra = <String, (InternetAddress, int)>{}; // earlier addresses, lanes

  DateTime? knocked, read, rang, opened, called, up;
  String? told; // my address, as they were told
  bool reading = false, ringing = false, rung = false, asked = false, left = false, calledOut = false, card = false;
  int rounds = 0, tries = 0, rings = 0;

  /// The link was put to rest (too many open): no attempts without a reason.
  bool resting = false;

  /// It was they who put it to rest, and when either of us did.
  bool byThem = false;
  DateTime? rested;
  bool call = false;
  _Seek(this.id);

  bool get trying => began != null;

  void rest({required bool byThem}) {
    resting = true;
    this.byThem = byThem;
    rested = DateTime.now();
    rang = null; // nobody is expected to answer any more
  }
}

/// Finds a way to each contact that is wanted, and keeps trying.
///
/// One attempt takes at most 30 seconds:
///   0 s  knock at the addresses known: the same Wi-Fi, and where they were
///   2 s  look up their note in the phone book, ring there, knock where it says
///  10 s  ask a contact we both have
///  15 s  leave messages another way
///  30 s  stop; the next attempt is after 1, 2, 4, 8, then every 10 minutes
/// It ends the moment there is a link.
class Finder {
  static const maxAttempts = 4;
  final LinkHost host;
  final Door door;
  final Pairs pairs;
  final Paths paths;
  final Links links;
  final Book book;
  final Bell bell;
  final Mail mail;
  final Helpers helpers;
  final SeenAs seen;
  final LinkTimes t;
  final Whereabouts Function() here;

  /// Rings where they were last and at home devices, if that can help.
  void Function(String id)? callOut;

  /// Something shown about this contact changed.
  void Function(String id)? onChange;
  void Function(String msg)? log;

  final _all = <String, _Seek>{};
  Timer? _timer;
  bool _stopped = true, foreground = true, wifi = true; // until start()

  /// How many links may be open while Skibo is on screen, and behind it.
  int maxOpen = 12, maxBehind = 4;
  DateTime? _behindSince;

  /// The chat on screen, and who is being called.
  String? openChat;

  Finder({
    required this.host,
    required this.door,
    required this.pairs,
    required this.paths,
    required this.links,
    required this.book,
    required this.bell,
    required this.mail,
    required this.helpers,
    required this.seen,
    required this.t,
    required this.here,
  }) {
    paths
      ..onPath = _onPath
      ..onKnock = _onKnock
      ..onLost = _onPathLost;
    bell.onLine = rang;
    helpers
      ..onMet = _onMet
      ..onLane = (id, ticket) {
        final s = _of(id);
        s.extra[fmtAddr(ticket, 1)] = (ticket, 1);
        paths.knock(id, ticket, 1);
        if (!s.trying && !links.isOnline(id)) begin(id);
      };
    mail
      ..linked = links.isOnline
      ..overLink = links.send
      ..onWaiting = want
      ..ring = _ringForMail;
    links
      ..onUp = _onUp
      ..onDown = ((id) {
        if (_of(id).resting) return onChange?.call(id);
        paths.doubt(id);
        begin(id, urgent: true);
      })
      ..onQuiet = ((id) {
        // If they are somewhere else now, a line of theirs is in my note.
        paths.doubt(id);
        unawaited(look());
      })
      ..onFail = ((id) {
        final s = _all[id];
        if (s != null && s.trying) _step(s);
      });
  }

  _Seek _of(String id) => _all[id] ??= _Seek(id);

  void start() {
    _stopped = false;
    _timer = Timer.periodic(t.s(0.5), (_) => _tick());
    _tick();
    Timer(t.s(20), () => unawaited(_checkMail()));
  }

  /// After a long time away: if more than six contacts left something, not
  /// all their lines are there any more. Looks for pages of the ones I write
  /// with most, one after another.
  Future<void> _checkMail() async {
    for (final id in _want().take(20)) {
      if (_stopped) return;
      if (links.isOnline(id)) continue;
      await mail.check(id);
      await Future<void>.delayed(t.s(0.5));
    }
  }

  void stop() {
    _stopped = true;
    _timer?.cancel();
  }

  /// Someone was blocked or deleted. The way to them stays for a moment, for
  /// WebRTC's goodbye.
  void forget(String id) {
    _all.remove(id);
    links.disconnect(id);
    mail.forget(id);
    Timer(t.s(0.5), () {
      if (!(host.peer(id)?.blocked ?? true)) return;
      paths.forget(id);
      pairs.forget(id);
    });
  }

  // ----------------------------------------------------------- who is wanted

  int get _limit => foreground || t.within(_behindSince, 120) ? maxOpen : maxBehind;

  /// Lower comes first: a call, the chat on screen, waiting messages, new
  /// contacts, who has a message for me or wants to talk, then whom I wrote
  /// to last.
  int _rank(LinkPeer p) {
    final s = _all[p.id];
    if (s?.call ?? false) return 0;
    if (p.id == openChat && foreground) return 1;
    if (mail.waiting(p.id)) return 2;
    if (p.token != null) return 3;
    if (t.within(s?.called, 60)) return 4;
    return 5;
  }

  static const _byItself = 4; // from this rank on, there is no reason of my own

  int _order(LinkPeer a, LinkPeer b) {
    final d = _rank(a) - _rank(b);
    return d != 0 ? d : b.lastActive - a.lastActive;
  }

  Set<String> _wanted = const {};
  DateTime? _wantedAt;

  /// The contacts this phone tries to reach by itself. With many contacts it
  /// does not try all of them: the others are reached the moment their chat
  /// is opened, a message is written, or they ring.
  Set<String> _want() {
    if (t.within(_wantedAt, 5)) return _wanted;
    _wantedAt = DateTime.now();
    final all = [
      for (final p in host.peers)
        if (!p.blocked) p,
    ]..sort(_order);
    return _wanted = {
      for (final (i, p) in all.indexed)
        if (i < _limit || _rank(p) <= _byItself) p.id,
    };
  }

  bool _reason(String id) {
    final p = host.peer(id);
    return p != null && _rank(p) < _byItself;
  }

  /// There is a reason to reach this contact now: a message, a call, the
  /// open chat. Tries at once, if the last attempt did not just end.
  void want(String id, {bool call = false}) {
    if (links.isOnline(id)) return;
    final s = _of(id)..resting = false;
    if (call) s.call = true;
    _wantedAt = null;
    if (s.trying) {
      s.urgent = true;
      return _step(s);
    }
    // The last attempt just failed: messages go another way at once.
    if (!call && s.failed > 0 && t.within(s.opened, 60)) {
      unawaited(mail.leave(id));
      return;
    }
    begin(id, urgent: true);
  }

  void callOver(String id) => _all[id]?.call = false;

  /// The same, also for someone linked now: the link must not be put to rest.
  void calling(String id, bool on) {
    if (!on) return callOver(id);
    _of(id)
      ..resting = false
      ..call = true;
    want(id, call: true);
  }

  // ---------------------------------------------------------------- attempts

  int get _running => _all.values.where((s) => s.trying).length;

  /// Something is under way that should not be cut short by sleep: my note,
  /// or the way to someone who rang or whom I have a message for.
  bool get busy =>
      _looking ||
      _writing > 0 ||
      _all.values.any((s) => s.trying && !s.left && (_reason(s.id) || t.within(s.called, 60)));

  /// Starts an attempt.
  void begin(String id, {bool urgent = false}) {
    final p = host.peer(id);
    if (_stopped || p == null || p.blocked || links.isOnline(id)) return;
    final s = _of(id);
    if (s.trying) {
      s.urgent |= urgent;
      return;
    }
    // Everyone comes back at once (the network was down), or a message goes to
    // a whole group: one after another. A call and the chat on screen don't
    // wait for the others.
    if (_running >= maxAttempts * 2 && (!_reason(id) || (_running >= maxAttempts * 3 && _rank(p) > 1))) {
      s.next = DateTime.now();
      return;
    }
    s
      ..began = DateTime.now()
      ..opened = DateTime.now()
      ..next = null
      ..urgent = urgent
      ..rung = false
      ..asked = false
      ..left = false
      ..card = false
      ..calledOut = false
      ..read = null
      ..knocked = null
      ..rounds = 0
      ..rings = 0
      ..tries = 0;
    onChange?.call(id);
    _step(s);
  }

  int _retryDelay(_Seek s) => foreground ? const [60, 120, 240, 480, 600][min(s.failed, 4)] : 900;

  void _end(_Seek s, {required bool failed}) {
    s
      ..began = null
      ..urgent = false;
    if (failed) {
      final wait = _retryDelay(s);
      s
        ..failed += 1
        ..next = DateTime.now().add(t.s(wait));
    } else {
      s
        ..failed = 0
        ..next = null
        ..extra.clear();
    }
    onChange?.call(s.id);
  }

  void _step(_Seek s) {
    final id = s.id, p = host.peer(id), began = s.began;
    if (_stopped || began == null) return;
    if (p == null || p.blocked || links.isOnline(id)) return _end(s, failed: false);
    bool after(num seconds) => !t.within(began, seconds);
    final path = paths.best(id);
    if (path != null && !links.isConnecting(id) && s.tries < 4) {
      // The one with the larger key begins; the other steps in after a while.
      if (!links.polite(id) || !t.within(path.since, 1.5)) {
        s.tries++;
        unawaited(links.connect(id));
      }
    }
    if (path == null) {
      if (!t.within(s.knocked, 3)) _knock(s, p);
      if (s.urgent || after(2) || p.addrs.isEmpty) unawaited(_look(s, p));
      // Someone who does not know me yet gives no answer to a knock. They may
      // be right here: a ring brings my card.
      if (!s.calledOut && (p.token != null || after(2))) {
        s.calledOut = true;
        callOut?.call(id);
      }
      if (!s.asked && (after(10) || book.works == false) && helpers.forContact(id).isNotEmpty) {
        s.asked = true;
        unawaited(helpers.meet(id));
      }
    }
    // Someone who does not know me yet hears who I am from what lies there for
    // them. That need not wait for a link.
    if (!s.card && p.token != null && mail.waiting(id)) {
      s.card = true;
      unawaited(mail.leave(id));
    }
    // Where the phone book does not work, nothing else is worth waiting for.
    if (!s.left && after(book.works == false ? 5 : 15)) {
      s.left = true;
      unawaited(mail.leave(id));
      onChange?.call(id);
    }
    if (after(30) && !(path != null && links.isConnecting(id))) _end(s, failed: true);
  }

  /// Knocks wherever they may be.
  void _knock(_Seek s, LinkPeer p) {
    s.knocked = DateTime.now();
    final at = s.at, to = <String, (InternetAddress, int)>{...s.extra};
    for (final a in at?.direct ?? const <(InternetAddress, int)>[]) {
      to[fmtAddr(a.$1, a.$2)] = a;
    }
    for (final a in p.addrs.take(12)) {
      if (parseAddr(a) case final parsed?) to[a] = parsed;
    }
    for (final (ip, port) in to.values) {
      if (at != null && at.strict && ip == at.v4) continue; // see below
      paths.knock(p.id, ip, port);
    }
    // On a strict network their port is one of a group of 64, and only open
    // for me if they knocked here first: then I was told a moment ago.
    if (s.trying && at != null && at.groups.isNotEmpty && !seen.strict && s.rounds < 3 && t.within(s.heard, 60)) {
      s.rounds++;
      paths.knockGroups(p.id, at.v4!, at.groups);
    }
  }

  /// They are, or just were, at [at]; they said so at [time].
  void _found(_Seek s, Whereabouts at, int time) {
    // An older word that took longer (unless their clock was set back).
    if (time < s.time && s.time - time < 3600) return;
    final same = s.at?.stamp == at.stamp && time == s.time;
    s
      ..at = at
      ..time = time;
    // Fresh address reports must not reset the per-attempt packet budget.
    if (!same) s.heard = DateTime.now();
    unawaited(host.learned(s.id, [for (final (ip, port) in at.direct) fmtAddr(ip, port)]));
    final p = host.peer(s.id);
    if (p != null && !same) _knock(s, p);
  }

  /// Looks at their note, again and again while they may be answering.
  Future<void> _look(_Seek s, LinkPeer p) async {
    if (s.reading || book.works == false) return;
    final answering = t.within(s.rang, 10) || t.within(s.began, 12);
    if (t.within(s.read, answering ? 0.7 : 5)) return;
    final first = s.read == null;
    s
      ..reading = true
      ..read = DateTime.now();
    void take(OwnPart? own) {
      if (own != null && !own.at.isEmpty && !_stopped && !links.isOnline(p.id)) _found(s, own.at, own.time);
    }

    try {
      take(await bell.read(p, quick: !first, early: take));
      if (_stopped || links.isOnline(p.id)) return;
      if (s.trying && (!s.rung || (seen.strict && s.told != _tell(s) && s.rings < 3))) await _ring(s, p);
    } finally {
      s.reading = false;
    }
  }

  static int get _now => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  /// What a ring tells them. On a strict network the ports in it only help
  /// if I knocked at their door before: so it is news again once I know
  /// where that is.
  String _tell(_Seek s) {
    final mine = here().stamp;
    return seen.strict && s.at != null && !s.at!.strict ? '$mine > ${s.at!.stamp}' : mine;
  }

  /// Rings at their note, if there is something to say: I am somewhere else
  /// now, a message is waiting, I want to talk, or it is long ago.
  ///
  /// A phone that is off gets no ring without a reason. There is room for six
  /// lines only, and someone with hundreds of contacts would find six times
  /// "I am here" in the morning instead of the messages. When they are back,
  /// they look for me themselves.
  Future<void> _ring(_Seek s, LinkPeer p) async {
    if (s.ringing || book.works == false) return;
    final news = s.told != _tell(s), waiting = mail.waiting(p.id);
    if (!waiting && !_reason(p.id)) {
      if (!news && t.within(s.rang, 1800)) return;
      if (_now - s.time > 2 * 3600 + 600) return; // they renew their note hourly
    }
    s
      ..ringing = true
      ..rung = true
      ..rings += 1;
    try {
      if (seen.strict) await _freshPorts(s, p);
      final told = _tell(s);
      final talk = s.call || (p.id == openChat && foreground);
      final why = Line.meet | (news ? Line.moved : 0) | (waiting ? Line.mail : 0) | (talk ? Line.call : 0);
      if (await bell.ring(p, Line(why, _now, here()), token: p.token)) {
        s
          ..rang = DateTime.now()
          ..told = told;
      } else {
        s.rung = false;
      }
    } finally {
      s.ringing = false;
    }
  }

  /// On a strict network: knock at them, so that a port opens for them, and
  /// ask a few members which ports this phone gets just now. Theirs is a
  /// neighbour of those.
  Future<void> _freshPorts(_Seek s, LinkPeer p) async {
    _knock(s, p);
    await book.ping(4);
  }

  Future<bool> _ringForMail(String id) async {
    final p = host.peer(id);
    if (p == null) return false;
    final s = _of(id), told = _tell(s);
    // Someone new looks for what lies there as soon as they hear of me.
    if (p.token != null && (s.ringing || t.within(s.rang, 8))) return true;
    final ok = await bell.ring(p, Line(Line.mail | (s.trying ? Line.meet : 0), _now, here()), token: p.token);
    if (ok) {
      s
        ..rang = DateTime.now()
        ..told = told;
    }
    return ok;
  }

  // ------------------------------------------------------------- what happens

  void _onUp(String id) {
    final s = _of(id)
      ..resting = false
      ..up = DateTime.now();
    if (s.trying) {
      log?.call('linked to ${host.peer(id)?.name} after ${DateTime.now().difference(s.began!).inMilliseconds} ms');
    }
    _end(s, failed: false);
    unawaited(mail.linkUp(id));
    helpers.up(id);
    Timer(t.s(5), _trim);
  }

  void _onPath(String id, LinkPath path, bool fresh) {
    if (links.isOnline(id)) {
      // The link was in doubt, and there is a way again: it should come back
      // over it in a moment, or a new one is quicker.
      if (fresh && links.inDoubt(id)) links.checkNow(id, wait: 2.5);
      return fresh ? onChange?.call(id) : null;
    }
    if (path.kind != PathKind.contact && !path.saved) {
      path.saved = true;
      unawaited(host.learned(id, [path.addr]));
    }
    final s = _of(id);
    if (s.trying) return _step(s);
    // They answered between two attempts, or came knocking themselves.
    if (!s.resting || _reason(id)) begin(id);
  }

  void _onKnock(String id, InternetAddress ip, int port) {
    links.nudge(id);
    final s = _of(id);
    // Knocking is wanting to talk, unless it is an echo of the link that was
    // just put to rest.
    if (!links.isOnline(id) && !s.trying && !t.within(s.rested, 10)) s.resting = false;
  }

  void _onPathLost(String id) => onChange?.call(id);

  /// A contact rang at my note.
  void rang(Pair pair, Line line) {
    final id = pair.id, p = host.peer(id);
    if (p == null || p.blocked) return;
    log?.call('${p.name} rang (${line.why})');
    if (line.hasMail) unawaited(mail.check(id));
    final s = _of(id), rested = s.rested, reason = line.hasMail || line.wantsCall;
    // My note is only looked at now and then. They wrote this before our link
    // was put to rest: it is no wish for another one.
    if (s.resting && !reason && rested != null) {
      if (t.within(rested, 20) || line.time * 1000 < rested.millisecondsSinceEpoch) return;
    }
    s.resting = false;
    if (reason) s.called = DateTime.now();
    _wantedAt = null;
    // They would not ring if our link worked for them, and they may be
    // somewhere else now. Unless they did so before the link was there.
    if (!links.isOnline(id)) {
      paths.doubt(id);
    } else if (!t.within(s.up, 15)) {
      links.checkNow(id);
      paths.doubt(id);
    }
    if (!line.at.isEmpty) _found(s, line.at, line.time);
    begin(id, urgent: true);
    if (seen.strict) unawaited(_showPorts(s, p));
  }

  /// They need to know which ports I get now, and look for it in my note.
  Future<void> _showPorts(_Seek s, LinkPeer p) async {
    await _freshPorts(s, p);
    await _publish();
  }

  void _onMet(String id, Whereabouts at, int time) {
    final s = _of(id)..resting = false;
    if (!at.isEmpty) _found(s, at, time);
    begin(id, urgent: true);
  }

  /// This phone is somewhere else now. [before]: where each contact was.
  void moved(Map<String, List<(InternetAddress, int)>> before) {
    links
      ..dropAttempts()
      ..checkAll();
    _wantedAt = null;
    for (final s in _all.values) {
      s
        ..failed = 0
        ..next = null
        ..knocked = null
        ..rang = null;
      if (s.trying) {
        s
          ..began = null
          ..extra.clear();
      }
      for (final (ip, port) in before[s.id] ?? const <(InternetAddress, int)>[]) {
        s.extra[fmtAddr(ip, port)] = (ip, port);
      }
    }
    // Whoever I was linked to is knocked at from here at once: if they are
    // still where they were, the link moves over.
    for (final id in links.online) {
      final p = host.peer(id);
      if (p != null) _knock(_of(id), p);
    }
    unawaited(_publish());
    _looked = DateTime.now();
    for (final id in _want().take(maxAttempts)) {
      links.isOnline(id) ? unawaited(_tellMoved(id)) : begin(id, urgent: true);
    }
  }

  /// Their router does not let me in from here until they knock at my new
  /// address. So the most important ones hear of it at once; the others only
  /// if their link does not come along.
  Future<void> _tellMoved(String id) async {
    final p = host.peer(id), s = _of(id);
    if (p == null) return;
    final own = await bell.read(p, quick: true);
    if (own != null && !own.at.isEmpty) _found(s, own.at, own.time);
    await _ring(s, p);
  }

  /// Skibo came to the front, or went behind.
  void setForeground(bool on) {
    if (on == foreground) return;
    foreground = mail.foreground = on;
    _behindSince = on ? null : DateTime.now();
    _wantedAt = null;
    if (!on) return;
    for (final s in _all.values) {
      s.next = null;
      if (s.failed > 1) s.failed = 1;
    }
    unawaited(look());
  }

  void setWifi(bool on) => wifi = mail.wifi = on;

  void setOpenChat(String? id) {
    openChat = id;
    _wantedAt = null;
    if (id != null) want(id);
  }

  // ------------------------------------------------------------------ rhythm

  DateTime? _looked, _published, _kept, _invited;
  String? _stamp;
  bool _looking = false;

  /// An invite of mine was just shown or sent: someone may ring any moment.
  void expectSomeone() => _invited = DateTime.now();

  /// Seconds between two looks at my own note. A look is about 1 KB: on
  /// mobile data, and with nobody watching, once a minute is enough.
  num get _rhythm {
    final soon =
        mail.busyTalk ||
        (foreground && t.within(_invited, 180)) ||
        _all.values.any((s) => s.trying && s.failed < 2 && _reason(s.id));
    return soon ? 5 : (wifi || foreground ? 15 : 60);
  }

  /// Looks at my own note for lines of others.
  Future<void> look() async {
    if (_looking || _stopped) return;
    _looking = true;
    _looked = DateTime.now();
    try {
      await bell.look();
      // The answers also say where this phone is seen. A router may have
      // been given another address without the phone noticing.
      final now = here().stamp;
      if (_stamp != null && _stamp != now && seen.ip != null) {
        await _publish();
      }
    } finally {
      _looking = false;
    }
  }

  /// Something about my note changed besides my address.
  Future<void> publish() async {
    if (!_stopped) await _publish();
  }

  int _writing = 0;

  Future<void> _publish() async {
    _published = DateTime.now();
    _writing++;
    try {
      if (await bell.publish()) _stamp = bell.publishedStamp;
    } finally {
      _writing--;
    }
    // Someone may have written at the same moment.
    Timer(t.s(1.2), () => unawaited(look()));
  }

  void _tick() {
    if (_stopped) return;
    for (final s in _all.values.toList()) {
      if (s.trying) {
        _step(s);
      } else if (!s.resting && t.within(s.rang, 130) && !links.isOnline(s.id) && !t.within(s.knocked, 15)) {
        // They were rung and may look at their note only now: stay reachable
        // for them, and see whether they wrote something.
        final p = host.peer(s.id);
        if (p != null) {
          _knock(s, p);
          unawaited(_look(s, p));
        }
      }
    }
    // The next attempts that are due, the most wanted first.
    var room = maxAttempts - _running;
    for (final id in _want()) {
      if (room <= 0) break;
      final s = _of(id);
      if (s.trying || links.isOnline(id)) continue;
      // At rest: until there is room again. If they had no room, they decide.
      if (s.resting && !_reason(id) && (s.byThem || links.online.length >= _limit)) continue;
      if (s.next != null && DateTime.now().isBefore(s.next!)) continue;
      begin(id);
      room--;
    }
    if (!t.within(_looked, _rhythm)) unawaited(look());
    if (!t.within(_published, bell.published == null ? 20 : 3600)) unawaited(_publish());
    if (!t.within(_kept, 3)) {
      _kept = DateTime.now();
      unawaited(mail.tick());
      _trim();
    }
  }

  /// Not more links than a phone can keep up without being slowed down. The
  /// other side is told, so that it does not take it for a lost link.
  void _trim() {
    final open = [for (final id in links.online) ?host.peer(id)];
    if (open.length <= _limit) return;
    open.sort(_order);
    for (final p in open.skip(_limit)) {
      if (_rank(p) < _byItself || _of(p.id).resting) continue;
      log?.call('link to ${p.name} put to rest');
      links.send(p.id, const {'k': 'rest'});
      _of(p.id).rest(byThem: false);
      Timer(t.s(2), () {
        if (_of(p.id).resting) links.disconnect(p.id);
      });
    }
  }

  /// 'rest': they have too many links open. They are there, though. 'stay':
  /// not now, I am in our chat. True if it was one of the two.
  bool onLink(String id, Map<String, dynamic> m) {
    switch (m['k']) {
      case 'rest' when _reason(id):
        links.send(id, const {'k': 'stay'});
      case 'rest':
        _of(id).rest(byThem: true);
        links.disconnect(id);
      case 'stay':
        _of(id)
          ..resting = false
          ..called = DateTime.now();
      default:
        return false;
    }
    return true;
  }

  // ------------------------------------------------------------ for the screen

  /// Whether messages can go without a link.
  bool mailWay(String id) =>
      (book.works != false && bell.published != null) ||
      helpers.forContact(id).isNotEmpty ||
      (drive?.call(id) ?? false);

  /// Whether their mail and mine can go by Google Drive.
  bool Function(String id)? drive;

  /// An attempt is under way and has not come to leaving messages yet.
  bool connecting(String id) {
    final s = _all[id];
    return s != null && s.trying && !s.left;
  }

  bool resting(String id) => _all[id]?.resting ?? false;

  /// Whether this phone tries to reach them by itself.
  bool wanted(String id) => _want().contains(id);

  /// When this contact is tried again; null: not planned, or trying now.
  DateTime? nextTry(String id) {
    final s = _all[id];
    if (s == null || !_want().contains(id)) return null;
    return s.trying ? s.began!.add(t.s(30 + _retryDelay(s))) : s.next;
  }
}
