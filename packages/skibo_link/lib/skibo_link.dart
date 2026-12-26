/// Skibo's connection protocol, as a module any app can use.
///
/// It tries nearby Wi-Fi, IPv6 and IPv4 first, then a willing mutual
/// contact. Sealed messages can wait for pickup when calls cannot connect.
/// An app gives it a [LinkHost] (who I am and who my contacts are)
/// and uses [SkiboLink]:
///
/// ```dart
/// final link = SkiboLink(host);
/// link.onMessage = (from, id, body) async { ...; return true; };
/// await link.start();
/// await link.startLinks();
/// await link.connect(contact);              // a connection
/// link.sendMessage(contact, id, {...});     // a message, now or later
/// link.sendData(contact, {'k': 'typing'});  // data, only while connected
/// await link.call(contact, video: false);   // a call
/// await link.rooms.start(group);            // one of a whole group, also with video: true
/// ```
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'src/bell.dart';
import 'src/book.dart';
import 'src/bytes.dart';
import 'src/calls.dart';
import 'src/door.dart';
import 'src/doorbell.dart';
import 'src/drive.dart';
import 'src/entrance.dart';
import 'src/finder.dart';
import 'src/helpers.dart';
import 'src/host.dart';
import 'src/links.dart';
import 'src/mail.dart';
import 'src/nearby.dart';
import 'src/note.dart';
import 'src/pairs.dart';
import 'src/paths.dart';
import 'src/rings.dart';
import 'src/rooms.dart';
import 'src/seen.dart';
import 'src/times.dart';
import 'src/wire.dart';

export 'core.dart';
export 'src/book.dart' show Member;
export 'src/calls.dart' show AnyCall, CallProblem, CallResult, CallSession;
export 'src/drive.dart' show LinkDrive;
export 'src/host.dart';
export 'src/links.dart' show PeerMaker;
export 'src/paths.dart' show PathKind;
export 'src/rooms.dart' show RoomCall, RoomEnd, Rooms, Seat, Talker;

enum LinkPhase {
  /// Nothing is under way. [LinkStatus.nextTry] says when something will be.
  offline,

  /// Looking for a way to them.
  connecting,

  /// A possible route for deferred mail. Delivery requires a receipt.
  messagesOnly,

  /// A number sent over the link came back: calls are possible.
  active,

  /// Not tried by itself, because there are many contacts. Opening the chat,
  /// a message or a call requests a connection.
  resting,
}

/// How things stand with one contact.
class LinkStatus {
  final LinkPhase phase;

  /// While [LinkPhase.active]: which way the link runs, and for
  /// [PathKind.contact] through whose phone.
  final PathKind? kind;
  final String? via;
  final DateTime? nextTry;
  const LinkStatus(this.phase, {this.kind, this.via, this.nextTry});

  bool get canCall => phase == LinkPhase.active;
}

/// What the phone's system says about the network it uses now.
class LinkNetwork {
  final bool wifi;

  /// The network interface in use ('wlan0'). Only its addresses are told to
  /// contacts: on Wi-Fi, nothing should arrive over mobile data.
  final String? interface;

  /// The IPv6 addresses on it that stay the same for days.
  final List<String> stable;
  final bool ipv6Route;
  const LinkNetwork({this.wifi = true, this.interface, this.stable = const [], this.ipv6Route = true});
}

/// See the library's description.
class SkiboLink extends ChangeNotifier {
  final LinkHost host;
  final LinkTimes t;
  final Door door;
  final Wire wire;
  final Book book;
  final bool _lan;
  late final Nearby nearby = Nearby(host, door, t);
  late final Pairs pairs = Pairs(host);
  late final Paths paths = Paths(door, pairs, t);
  late final Entrance entrance = Entrance(carry: paths.carry, smaller: (id) => links.polite(id));
  late final Rings rings = Rings(host, wire, t);
  late final SeenAs seen = SeenAs(t);
  late final Bell bell = Bell(host: host, pairs: pairs, book: book, t: t, here: here);
  late final Mail mail = Mail(pairs: pairs, book: book, t: t);
  late final DriveBox _drive = DriveBox(host: host, mail: mail, t: t);
  late final Links links = Links(host: host, rings: rings, paths: paths, entrance: entrance, t: t, createPeer: _peer);
  late final Helpers helpers = Helpers(host: host, pairs: pairs, paths: paths, rings: rings, t: t);
  late final Finder finder = Finder(
    host: host,
    door: door,
    pairs: pairs,
    paths: paths,
    links: links,
    book: book,
    bell: bell,
    mail: mail,
    helpers: helpers,
    seen: seen,
    t: t,
    here: here,
  );
  late final Calls calls = Calls(links, t);
  late final Rooms rooms = Rooms(links, t, calls.current);
  final PeerMaker? _peer;

  // ------------------------------------------------------- what the app hears

  /// A message arrived. Return true once it is safely stored: only then is
  /// its sender told that it was delivered. It can come twice.
  Future<bool> Function(String from, String id, Map<String, dynamic> body)? onMessage;

  /// My message left this phone for theirs, or for a place where they find it.
  void Function(String to, String id)? onSent;

  /// Their phone has it: a message, or a ring that was sent with [sendRing].
  void Function(String to, String id)? onDelivered;

  /// Data from a linked contact (see [sendData]).
  FutureOr<void> Function(String from, Map<String, dynamic> data)? onData;

  /// A link to this contact just came up.
  void Function(String id)? onConnected;

  /// A ring: a short sealed message outside of any conversation, such as
  /// "hello, I have your invite". The sender may not be a contact yet, but
  /// the signature was checked. Return true if it was in order.
  Future<bool> Function(String from, String type, Map<String, dynamic> body)? onRing;

  /// Someone who holds my invite rang, before their "hello" is here. Return
  /// whether [token] is the invite's secret.
  bool Function(String token)? onInvite;

  /// See [Calls.onEnd].
  void Function(String id, {required bool out, required bool video, required String result, required int secs})?
  onCallEnd;
  void Function(String msg)? log;

  /// [members]: phone-book members to start from (tests; or from an invite,
  /// see [learnMembers]). [scale]: tests run faster.
  SkiboLink(
    LinkHost host, {
    int port = 47801,
    bool lan = true,
    PeerMaker? createPeer,
    double scale = 1,
    Iterable<Member> members = const [],
  }) : this._(host, Door(preferredPort: port), LinkTimes(scale), lan, createPeer, members);

  SkiboLink._(this.host, this.door, this.t, this._lan, this._peer, Iterable<Member> members)
    : wire = Wire(door, t: t),
      book = Book(door, t, members: members) {
    _connectParts();
  }

  void _connectParts() {
    void say(String m) => log?.call(m);
    door.log = wire.log = nearby.log = rings.log = bell.log = say;
    mail.log = links.log = helpers.log = _drive.log = finder.log = rooms.log = say;
    wire.onSeenAs = book.onSeenAs = paths.onSeenAs = seen.add;
    paths.onCarried = entrance.fromPath;
    nearby.onContact = (id, ip, port) {
      if (!links.isOnline(id)) paths.knock(id, ip, port);
    };
    door
      ..onNewPort.add(() => unawaited(_refreshOwn()))
      ..onReopen.add(() => unawaited(_refreshOwn()));
    rings.onRing = _take;
    bell.onNewLine = _onNewLine;
    mail
      ..hold = helpers.hold
      ..onItem = _onItem
      ..onSent = ((to, i) => i.kind == 'm' ? onSent?.call(to, i.id) : null)
      ..onDelivered = (to, i) => onDelivered?.call(to, i.id);
    helpers
      ..linked = links.isOnline
      ..send = links.send
      ..here = here
      ..onMail = mail.onBlob
      ..willing = _willing
      ..onChange = _later;
    _drive
      ..linked = links.isOnline
      ..send = links.send;
    links.onData = _onData;
    finder
      ..onChange = ((id) {
        calls.refresh(id);
        _later();
      })
      ..callOut = _callOut
      ..drive = _drive.ready;
    final up = links.onUp!;
    links
      ..onUp = ((id) {
        up(id);
        _drive.up(id);
        rooms.up(id);
        onConnected?.call(id);
        _later();
      })
      ..onChange = (_) => _later();
    calls
      ..lane = helpers.lane
      ..onEnd = (id, {required out, required video, required result, required secs}) {
        finder.callOver(id);
        onCallEnd?.call(id, out: out, video: video, result: result, secs: secs);
      };
    rooms.want = finder.calling;
  }

  // -------------------------------------------------------------- life cycle

  Timer? _slow, _roll, _files;
  bool _running = false, _linking = false, _disposed = false;

  bool get running => _running;

  /// Opens this phone's door and looks for the phone book. Contacts can ring.
  Future<void> start() async {
    if (_running) return;
    _running = true;
    final saved = await host.loadDoc('link');
    if (saved is Map) {
      if (saved['members'] is String) book.learn(Member.unpackAll(saved['members'] as String));
      bell.fromJson(saved['places']);
    }
    await door.open();
    await entrance.open();
    paths.start();
    wire.start();
    if (_lan) await nearby.start();
    await _refreshOwn();
    unawaited(pairs.prepare());
    rings.roll();
    _roll = Timer.periodic(t.s(30), (_) => rings.roll());
    _slow = Timer.periodic(t.s(60), (_) => unawaited(_keep()));
  }

  /// Starts making links and looking for contacts. Needs WebRTC, which a
  /// program without a screen does not have.
  Future<void> startLinks() async {
    if (_linking) return;
    _linking = true;
    await helpers.start();
    await _drive.start();
    _files = Timer.periodic(t.s(5), (_) => unawaited(_drive.tick(foreground: finder.foreground, wifi: _net.wifi)));
    if (_peer == null) unawaited(links.warmUp());
    finder.start();
  }

  Future<void> stop() async {
    if (!_running) return;
    _running = false;
    _roll?.cancel();
    _slow?.cancel();
    _files?.cancel();
    _drive.stop();
    finder.stop();
    final ending = Future.wait([calls.hangup(), rooms.leave()]);
    rooms.stop();
    links.stop();
    helpers.stop();
    mail.stop();
    bell.stop();
    book.stop();
    paths.stop();
    entrance.close();
    nearby.stop();
    wire.stop();
    door.close();
    await ending;
    await rings.settle();
  }

  @override
  void dispose() {
    _disposed = true;
    _notify?.cancel();
    unawaited(stop());
    super.dispose();
  }

  String? _saved;

  /// What is worth remembering for the next start, once a minute if it changed.
  Future<void> _keep() async {
    await _refreshOwn();
    final now = {'members': Member.packAll(book.best(40)), 'places': bell.toJson()};
    if ('$now' == _saved) return;
    _saved = '$now';
    await host.saveDoc('link', now);
  }

  // Many things can change at the same moment: tell the screen once.
  Timer? _notify;
  void _later() {
    if (_disposed || (_notify?.isActive ?? false)) return;
    _notify = Timer(t.s(0.05), () {
      if (!_disposed) notifyListeners();
    });
  }

  // --------------------------------------------------------- where this phone is

  LinkNetwork _net = const LinkNetwork();
  List<InternetAddress> _stable = const [];
  Map<String, List<String>> _own = const {};

  /// Off: links stay direct and messages keep to the phone book.
  bool _helpContacts = false, _changingNetwork = false;
  bool get helpContacts => _helpContacts;
  set helpContacts(bool value) {
    if (value == _helpContacts) return;
    _helpContacts = value;
    if (_linking) helpers.tick();
  }

  /// Stop forwarding during the debounce interval on a network handover.
  void suspendHelping() {
    _changingNetwork = true;
    if (_linking) helpers.tick();
  }

  bool _power = true;

  /// Whether this phone passes packets on for its contacts right now.
  bool get helping => _willing();
  bool _willing() => helpContacts && !_changingNetwork && _net.wifi && _power;

  /// The phone's battery: helping others stops when it gets low.
  void setPower({required int percent, required bool charging}) {
    final ok = charging || percent >= 30;
    if (ok == _power) return;
    _power = ok;
    if (_linking) helpers.tick();
  }

  Future<void> _refreshOwn() async {
    _own = await door.interfaces();
    paths.mine = [
      for (final l in _own.values)
        for (final a in l) ?parseAddr(a)?.$1,
    ];
  }

  /// Where this phone can be reached now, as contacts may know it.
  Whereabouts here() {
    // On Wi-Fi, only the Wi-Fi's addresses.
    final by = _net.interface != null && _own.containsKey(_net.interface)
        ? [_own[_net.interface]!]
        : _net.wifi && _own.keys.any((n) => n.startsWith('wlan'))
        ? [
            for (final e in _own.entries)
              if (e.key.startsWith('wlan')) e.value,
          ]
        : _own.values.toList();
    final all = [
      for (final l in by)
        for (final a in l) ?parseAddr(a),
    ];
    final six = [
      for (final a in all)
        if (a.$1.type == InternetAddressType.IPv6) a,
    ];
    bool lasting((InternetAddress, int) a) => _stable.contains(a.$1);
    final v6 = !_net.ipv6Route || door.noIpv6Route
        ? const <(InternetAddress, int)>[]
        : [...six.where(lasting), ...six.where((a) => !lasting(a))];
    final (ip, strict, ports) = seen.mapping;
    return Whereabouts(
      v6: v6.take(2).toList(),
      v4: ip,
      ports: ports,
      strict: strict,
      lan: _net.wifi
          ? all.where((a) => a.$1.type == InternetAddressType.IPv4 && isPrivateAddress(a.$1)).firstOrNull
          : null,
    );
  }

  /// The same as a list, for an invite: only the network in use, so that on
  /// Wi-Fi nobody is sent to this phone's mobile data.
  Future<List<String>> addresses() async {
    await _refreshOwn();
    return [for (final (ip, port) in here().direct) fmtAddr(ip, port)];
  }

  /// The system says which network it uses. [changed]: this is another one
  /// than before (or the same, connected anew).
  Future<void> setNetwork(LinkNetwork net, {bool changed = false}) async {
    _net = net;
    if (changed) _changingNetwork = false;
    if (_linking) helpers.tick();
    _stable = [for (final a in net.stable) ?InternetAddress.tryParse(a)];
    links.onWifi = net.wifi;
    finder.setWifi(net.wifi);
    if (!_running) return;
    if (!changed) return _refreshOwn();
    await door.ensureOpen();
    door.resetRoutes(networkChanged: true);
    seen.clear();
    book.networkChanged();
    await _refreshOwn();
    final before = paths.networkChanged();
    if (_linking) finder.moved(before);
    wire.networkChanged();
    if (_lan) unawaited(nearby.join());
    _later();
  }

  /// Skibo is on screen, or went behind other apps.
  Future<void> setForeground(bool on) async {
    if (on && _running) await door.ensureOpen();
    finder.setForeground(on);
  }

  /// Looks now whether someone rang, whatever the rhythm.
  Future<void> look() async {
    if (!_running) return;
    await door.ensureOpen();
    await finder.look();
    await _drive.tick(foreground: finder.foreground, wifi: _net.wifi);
  }

  /// The phone woke up for a moment: is there anything for me? Done once all
  /// that came of it is: a link to whoever rang, their messages, my answer.
  Future<void> wake() async {
    await look();
    final started = DateTime.now();
    while (_running && (finder.busy || mail.busy) && t.within(started, 25)) {
      await Future<void>.delayed(t.s(0.2));
    }
  }

  // ------------------------------------------------------------- connections

  LinkStatus status(String id) {
    final next = finder.nextTry(id);
    if (links.isOnline(id) && !links.inDoubt(id)) {
      final kind = links.kindOf(id), p = paths.best(id);
      return LinkStatus(
        LinkPhase.active,
        kind: kind,
        via: kind == PathKind.contact && p != null ? helpers.helperAt(p.ip) : null,
      );
    }
    if (finder.connecting(id) || links.isConnecting(id) || links.isOnline(id)) {
      return const LinkStatus(LinkPhase.connecting);
    }
    if (_linking && (finder.resting(id) || !finder.wanted(id))) return const LinkStatus(LinkPhase.resting);
    return LinkStatus(finder.mailWay(id) ? LinkPhase.messagesOnly : LinkPhase.offline, nextTry: next);
  }

  /// Connects to a contact. True once the link is up.
  Future<bool> connect(String id, {num wait = 30}) async {
    finder.want(id);
    return _online(id, wait);
  }

  /// Tries again now, whatever was planned.
  void retry(String id) => finder.begin(id, urgent: true);

  Future<bool> _online(String id, num wait) async {
    final end = DateTime.now().add(t.s(wait));
    while (!links.isOnline(id)) {
      if (!DateTime.now().isBefore(end) || _disposed) return false;
      await Future<void>.delayed(t.s(0.1));
    }
    return true;
  }

  /// Ends the link to a contact and stops looking for them (blocked, deleted).
  void forget(String id) {
    finder.forget(id);
    if (host.peer(id)?.blocked ?? true) _drive.forget(id);
    unawaited(helpers.refresh());
    _later();
  }

  /// This chat is on screen: its contact comes first.
  set openChat(String? id) => finder.setOpenChat(id);

  /// A contact was added, unblocked or confirmed.
  Future<void> contactsChanged([String? id]) async {
    if (id != null) {
      await pairs.of(id);
      if (_linking) finder.want(id);
    }
    if (_linking) await helpers.refresh();
  }

  /// My doorbell secret changed ([LinkIdentity.bell]), because someone was
  /// blocked. Contacts must be told by the app. Until they all know it, those
  /// who do not can still ring at the old place, but it no longer says where
  /// this phone is.
  Future<void> bellChanged() async {
    if (!_running) return;
    rings.roll();
    await finder.publish();
  }

  // ---------------------------------------------------------------- messages

  /// Sends a message, by whatever way there is, now or as soon as there is
  /// one. [body] must be sealed by the app if it is secret from this module's
  /// storage; on the way it is always sealed. Offered again after a restart
  /// until [onDelivered]. [quiet]: goes along with others, but starts nothing.
  Future<void> sendMessage(String to, String id, Map<String, dynamic> body, {bool quiet = false}) =>
      mail.add(to, MailItem(id, body, quiet: quiet));

  void cancelMessage(String to, String id) => mail.remove(to, id);

  /// A ring that must arrive, even if they are away for hours. It goes the
  /// way messages go, but is no part of a conversation.
  Future<void> sendRing(String to, String type, Map<String, dynamic> body, {String? id, bool quiet = false}) =>
      mail.add(to, MailItem(id ?? newId(), body, kind: type, quiet: quiet));

  /// A few words, signed and sealed to one contact, that say where this phone
  /// is now. They can be sent by hand, with any other app, when nothing else
  /// helps. Good for ten minutes.
  Future<String?> introduction(String to) async {
    final p = host.peer(to);
    if (p == null) return null;
    final chunks = await rings.build(p, 'connect', {'w': here().toJson()});
    return chunks.map((c) => b64(c.$2)).join('.');
  }

  /// Reads one that was made for me. Null: it is not, it is too old, or it is
  /// broken. The app decides whether it knows the sender; then [introduced].
  Future<Ring?> readIntroduction(String code) async {
    try {
      final ring = await rings.open([for (final c in code.split('.')) unb64(c)]);
      return ring?.type == 'connect' ? ring : null;
    } catch (_) {
      return null;
    }
  }

  /// A contact's introduction was read: goes there at once.
  void introduced(Ring ring) => _met(b64(ring.from), ring.msg);

  void _met(String id, Map<String, dynamic> m) {
    final ts = m['ts'];
    if (_linking && ts is int) helpers.onMet?.call(id, Whereabouts.fromJson(m['w']), ts ~/ 1000);
  }

  // -------------------------------------------------------------------- data

  /// Sends data over the link. False if there is none. The key 'k' names the
  /// kind; names of the protocol's own (see [_ours]) are not allowed.
  bool sendData(String to, Map<String, dynamic> data) {
    assert(!_ours.contains(data['k']), 'the protocol uses "${data['k']}" itself');
    return links.send(to, data);
  }

  static const _ours = {
    'msg',
    'ack',
    'ring',
    'rest',
    'stay',
    'caps',
    'mutual',
    'common',
    'meet',
    'meet-ok',
    'meet-no',
    'ticket',
    'ticket-end', //
    'lane',
    'lane-ok',
    'hold',
    'held',
    'no',
    'mail',
    'got',
    'drive',
    'drive-ok',
    'path-ping',
    'path-pong',
    'link-ice', //
    'call-offer', 'call-rings', 'call-answer', 'call-ice', 'call-end', 'call-cam',
    'room-ring', 'room-rings', 'room-no', 'room-in', 'room-out', 'room-offer', 'room-answer', 'room-ice', //
  };

  // ------------------------------------------------------------------- Drive

  /// The user's own Google Drive as one more place for mail. [on]: mine may
  /// lie there too; if not, only contacts' files are read.
  /// `GoogleDrive` in `google_drive.dart` is one that is ready to use.
  void useDrive(LinkDrive? drive, {required bool on}) => _drive.use(drive, on: on);

  // ------------------------------------------------------------------- calls

  /// With a contact ([CallSession]) or of a group ([RoomCall]).
  ValueListenable<AnyCall?> get currentCall => calls.current;

  /// Calls a contact. If they are not linked, tries for up to 25 seconds: they
  /// look at their note every 15, and then a link takes a moment.
  Future<CallProblem?> call(String id, {required bool video}) async {
    if (calls.current.value != null) return CallProblem.inCall;
    if (!links.isOnline(id)) {
      finder.want(id, call: true);
      if (!await _online(id, 25)) {
        finder.callOver(id);
        return CallProblem.unreachable;
      }
    }
    return calls.start(id, video: video);
  }

  // ------------------------------------------------------------- what arrives

  Future<void> _onData(String from, Map<String, dynamic> m) async {
    if (finder.onLink(from, m)) return;
    if (await mail.onLink(from, m) || await calls.onLink(from, m) || await rooms.onLink(from, m)) return;
    if (await helpers.onLink(from, m) || await _drive.onLink(from, m)) return;
    await onData?.call(from, m);
  }

  Future<bool> _onItem(String from, MailItem i) async =>
      i.kind == 'm' ? await onMessage?.call(from, i.id, i.body) ?? false : await _take(from, i.kind, i.body);

  Future<bool> _take(String from, String type, Map<String, dynamic> m) async {
    if (host.peer(from)?.blocked ?? false) return false;
    if (!(await onRing?.call(from, type, m) ?? true)) return false;
    if (host.peer(from) == null) return false;
    final sid = m['sid'], sdp = m['sdp'];
    switch (type) {
      case 'offer' when _linking && sid is String && sdp is String:
        unawaited(links.onOffer(from, sid, sdp));
      case 'answer' when _linking && sid is String && sdp is String:
        unawaited(links.onAnswer(from, sid, sdp));
      case 'meet':
        _met(from, m);
    }
    return true;
  }

  /// Someone rang who does not know whether I know them yet: they hold my
  /// invite. Get ready for them, and fetch their hello.
  Future<void> _onNewLine(NewLine line) async {
    final id = b64(line.ed), known = host.peer(id);
    if (known == null ? !(onInvite?.call(b64(line.token)) ?? false) : known.blocked) return;
    // Such a line can be written by anyone who has my invite. That they are
    // who they say, their page there must show.
    for (var i = 0; i < 5 && host.peer(id) == null && _running; i++) {
      if (i > 0) await Future<void>.delayed(t.s(2));
      final before = _claims[id];
      final mine = _claims[id] = _hear(id, line, before, knock: i == 0);
      await mine;
      if (identical(_claims[id], mine)) unawaited(_claims.remove(id));
    }
    final p = host.peer(id);
    if (p == null || !bytesEqual(p.x, line.x) || !_linking) return;
    finder.rang(await pairs.with_(line.ed, line.x), line.line);
  }

  /// Several may say that they are the same person, and only one of them can
  /// show it: they are heard one after another, each with their own key.
  final _claims = <String, Future<void>>{};

  Future<void> _hear(String id, NewLine line, Future<void>? before, {required bool knock}) async {
    await before;
    if (host.peer(id) != null) return;
    await pairs.with_(line.ed, line.x);
    if (knock) {
      for (final (ip, port) in line.line.at.direct) {
        paths.knock(id, ip, port);
      }
    }
    await mail.check(id);
  }

  /// Rings where they were last, and at my home devices if I have some: that
  /// I am looking for them, and where I am. Without home devices, whoever
  /// knows me hears the knocks just as well.
  void _callOut(String id) {
    if (wire.homes.isEmpty && host.peer(id)?.token == null) return;
    unawaited(rings.send(id, 'meet', {'w': here().toJson()}));
  }

  // ----------------------------------------------------------------- invites

  /// Members of the public phone book to put in an invite, so that the one
  /// who gets it finds the way into the book: 6 bytes each. From now on this
  /// phone looks more often whether someone rang.
  String membersForInvite() {
    finder.expectSomeone();
    return b64(concat([for (final m in book.best(8)) packAddr(m.ip, m.port)]));
  }

  void learnMembers(String packed) {
    try {
      final b = unb64(packed);
      book.learn([
        for (var i = 0; i + 6 <= b.length && i < 48; i += 6)
          if (unpackAddr(b.sublist(i, i + 6)) case (final ip, final port)) Member(randomBytes(20), ip, port),
      ]);
    } catch (_) {}
  }

  // ---------------------------------------------------- for the network screen

  /// Whether the public phone book answers on this network; null: not known.
  bool? get bookWorks => book.works;

  /// Members that keep this phone's note.
  int get bookCopies => bell.copies;

  /// Another phone sees a different port each time: IPv4 is strict here.
  bool get strictNetwork => seen.strict;

  int get lanes => helpers.lanes;
  int get keptPages => helpers.pages;
}
