import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'bytes.dart';
import 'calls.dart';
import 'links.dart';
import 'paths.dart';
import 'times.dart';

/// How someone and a group call stand.
enum Seat {
  /// Their phone is being looked for.
  away,
  ringing,
  declined,

  /// On another call.
  busy,

  /// It rang, and nobody answered.
  silent,

  /// Their phone could not be found.
  unreached,

  /// In the call, and the sound between us is on its way.
  joining,

  /// In the call, but there is no way between our two phones. It is tried again.
  apart,
  talking,

  /// We heard each other, and the path broke.
  lost,
  left;

  bool get inside => this == joining || this == apart || this == talking || this == lost;

  /// They may still come.
  bool get awaited => this == away || this == ringing;
}

/// A place for one picture on this phone's screen, mine or someone's. It takes
/// some of the phone's graphics memory, so it is there only while needed.
class _Frame {
  RTCVideoRenderer? renderer;
  MediaStream? _want, _shown;
  bool _busy = false;

  /// Shows this from now on, or nothing. [changed]: there is a picture now, or
  /// none. [leave]: how long the screen gets to take the old one down.
  Future<void> show(MediaStream? stream, void Function() changed, Duration leave) async {
    _want = stream;
    if (_busy) return;
    _busy = true;
    try {
      while (!identical(_want, _shown)) {
        if (_want == null) {
          final old = renderer!;
          renderer = _shown = null;
          changed();
          await Future<void>.delayed(leave);
          await _free(old);
          continue;
        }
        final r = renderer ?? RTCVideoRenderer();
        if (renderer == null) await r.initialize();
        if (_want == null) {
          if (renderer == null) await _free(r);
          continue;
        }
        r.srcObject = _shown = _want;
        renderer = r;
        changed();
      }
    } catch (_) {
      // No picture, then. The sound goes on.
    } finally {
      _busy = false;
    }
  }

  static Future<void> _free(RTCVideoRenderer r) async {
    try {
      r.srcObject = null;
    } catch (_) {}
    try {
      await r.dispose();
    } catch (_) {}
  }
}

/// The part of a connection that carries my picture to one other phone. It is
/// there from the start, so a camera can come and go without a new connection.
class _Line {
  final RTCRtpSender sender;
  MediaStreamTrack? sent;
  Quality? quality;
  bool busy = false;
  _Line(this.sender);
}

/// How large a picture goes to one phone: the camera's sides divided by
/// [down], pictures a second, bits a second.
typedef Quality = ({double down, int fps, int bits});

/// Someone else in a group call, or asked to come.
class Talker {
  final String id;
  Seat seat;
  bool muted = false;

  /// They are speaking right now ([Rooms.listen]).
  bool speaking = false;

  /// Their camera is on.
  bool camera = false;

  /// Their picture, while there is one to show.
  RTCVideoRenderer? get picture => _frame.renderer;
  final _frame = _Frame();
  MediaStream? _stream;
  _Line? _line;

  /// The way the sound runs.
  PathKind? kind;
  final Way _way = Way();
  RTCPeerConnection? _pc;
  String? _sid; // of the connection between us, or the last attempt at one
  bool _ready = false; // it has their description
  final _ice = <RTCIceCandidate>[];
  DateTime? _began, _next, _told, _rung;
  int _tries = 0;

  /// When they last said themselves that they are in it, and when anyone did.
  DateTime? _heard;
  DateTime _known = DateTime.now();
  DateTime _since = DateTime.now(); // in this seat
  bool _sought = false;
  Talker(this.id, this.seat);

  void _sit(Seat s) {
    if (s == seat) return;
    seat = s;
    _since = DateTime.now();
    if (s != Seat.talking) speaking = false;
    if (!s.inside) camera = false;
  }
}

/// A call of a group ("room"), as it stands on this phone. [cid] is the room.
class RoomCall extends AnyCall {
  /// Who rang here. Null: I started it, or came in by myself.
  final String? by;

  /// Everyone else in it, and those who were asked to come.
  final people = <String, Talker>{};
  bool _in = false; // I sit in it: the others can connect to me
  bool _speaking = false;
  final _met = <String>{};
  RoomCall(super.cid, super.id, super.outgoing, super.phase, {this.by, this.video = false});

  /// It was started as a video call, or someone's camera has been on.
  @override
  bool video;

  /// I want to be seen.
  bool camera = false;

  /// The front camera is in use: my picture shows as in a mirror.
  bool front = true;

  /// Android gave no camera: not allowed, or in use.
  bool noCamera = false;

  /// What my camera sees, on this screen.
  RTCVideoRenderer? get picture => _frame.renderer;
  final _frame = _Frame();
  MediaStream? _film;
  bool _turning = false, _preview = false;

  /// Too many people for cameras ([Rooms.cameras]).
  bool get crowded => inside.length + 1 > Rooms.cameras;

  @override
  bool get rings => people.values.any((p) => p.seat == Seat.ringing);
  @override
  bool get films => _film != null;
  @override
  bool get watched => _in && (films || inside.any((p) => p.camera));

  /// I am speaking right now.
  bool get speaking => _speaking && !muted;
  Iterable<Talker> get inside => people.values.where((p) => p.seat.inside);

  /// Everyone I was in the call with, at one time or another.
  int get met => _met.length;
}

/// How a room's call ended, from this phone's side.
class RoomEnd {
  final bool out, video;
  final String? by;
  final String id, result;
  final int secs, met;

  /// Those whose phone could not be found: they do not know of it.
  final List<String> unreached;
  const RoomEnd({
    required this.id,
    required this.out,
    required this.by,
    required this.result,
    this.video = false,
    this.secs = 0,
    this.met = 0,
    this.unreached = const [],
  });
}

/// Calls of a whole group: sound, and pictures while there are few enough
/// people, each phone directly with each other one. There is nothing in the
/// middle that could mix or pass on, so a phone sends its voice and its picture
/// once for everyone.
///
/// A room has one call at most. It is there as long as someone is in it: who
/// started it can leave, and others can come later. Everyone in it says so to
/// the whole group every few seconds, over the links:
///
///   room-ring    come: it rings there
///   room-rings   it rings here
///   room-no      I am not coming ('declined', or 'busy' on another call)
///   room-in      I am in it, muted or not, with my camera on or off, and I hear
///                from these others that they are in it too
///   room-out     I left
///   room-offer, room-answer, room-ice   the connection between two of us
///
/// Of two phones, the one with the larger key makes the connection, and makes
/// it again when it breaks.
class Rooms {
  final Links links;
  final LinkTimes t;

  /// The one call there can be, of a room or with a contact.
  final ValueNotifier<AnyCall?> current;

  /// The others in a room. Empty: there is no such room, or I am not in it.
  Iterable<String> Function(String room) members = (_) => const [];

  /// Whether a call of this room may ring here, when this one rings.
  bool Function(String room, String by) allowed = (_, _) => true;

  /// Find this phone, and keep the link to it, as for a call; or no longer.
  void Function(String id, bool on)? want;

  /// Who is in the call of this room has changed ([inside]).
  void Function(String room)? onGoing;

  /// Every call ends here, whether it took place or not.
  void Function(String room, RoomEnd end)? onEnd;
  void Function(String msg)? log;

  Rooms(this.links, this.t, this.current);

  /// Up to this many people in a call, cameras can be on.
  static const cameras = 8;

  RoomCall? get _call => current.value is RoomCall ? current.value as RoomCall : null;

  // ---------------------------------------------------- who is in which call

  /// Room -> who is in its call, and when that was last heard.
  final _going = <String, Map<String, DateTime>>{};
  final _outs = <(String, String), DateTime>{};
  final _films = <String>{};
  Timer? _sweep;

  /// Who else is in this room's call now, as far as this phone knows.
  List<String> inside(String room) => [...?_going[room]?.keys];

  /// Whether that call is one with cameras.
  bool isVideo(String room) => _going.containsKey(room) && _films.contains(room);

  /// [id] is in it. [said]: by their own word, or else by someone's who is.
  void _isIn(String room, String id, {required bool said}) {
    if (said) {
      _outs.remove((room, id));
    } else if (t.within(_outs[(room, id)], 12)) {
      return; // they left a moment ago, and the other one has not heard it yet
    }
    if (!_going.containsKey(room)) _films.remove(room);
    final all = _going[room] ??= {}, fresh = !all.containsKey(id);
    all[id] = DateTime.now();
    _sweep ??= Timer.periodic(t.s(4), (_) => _forgetOld());
    if (fresh) onGoing?.call(room);
  }

  void _isOut(String room, String id) {
    _outs[(room, id)] = DateTime.now();
    final all = _going[room];
    if (all == null || all.remove(id) == null) return;
    if (all.isEmpty) _going.remove(room);
    onGoing?.call(room);
    _stillRinging();
  }

  void _forgetOld() {
    for (final room in _going.keys.toList()) {
      final all = _going[room]!, n = all.length, may = members(room).toSet();
      all.removeWhere((id, at) => !t.within(at, 20) || !may.contains(id));
      if (all.isEmpty) _going.remove(room);
      if (all.length != n) onGoing?.call(room);
    }
    _outs.removeWhere((_, at) => !t.within(at, 12));
    _stillRinging();
    if (_going.isEmpty && _outs.isEmpty) {
      _sweep?.cancel();
      _sweep = null;
    }
  }

  /// It rings here, and all who were in it are gone: a missed call.
  void _stillRinging() {
    final s = _call;
    if (s != null && s.phase == 'ringing' && inside(s.cid).isEmpty) unawaited(_end(s, CallResult.missed));
  }

  void stop() {
    _sweep?.cancel();
    _sweep = null;
  }

  // ------------------------------------------------------------- what I do

  /// Calls everyone in the room, or comes into its call if there is one.
  /// [video]: with my camera on.
  Future<CallProblem?> start(String room, {bool video = false}) async {
    if (current.value != null) return CallProblem.inCall;
    final others = members(room).toList(), there = inside(room);
    if (others.isEmpty) return CallProblem.unreachable;
    final s =
        RoomCall(room, newId(8), there.isEmpty, there.isEmpty ? 'calling' : 'connecting', video: video || isVideo(room))
          ..camera = video && there.length < cameras
          ..speaker = video;
    current.value = s;
    if (!await _microphone(s)) {
      if (s.phase == 'ended') return null;
      await _end(s, CallResult.failed);
      return CallProblem.noMicrophone;
    }
    // Android may ask about the camera: before it rings elsewhere.
    await _turn(s);
    if (s.phase == 'ended') return null;
    if (s.outgoing) {
      for (final id in others) {
        s.people[id] = Talker(id, Seat.away);
      }
    }
    _sit(s);
    return null;
  }

  /// Asks someone once more, or someone who joined the group meanwhile.
  void ring(String id) {
    final s = _call, had = s?.people[id];
    if (s == null || !s._in || !members(s.cid).contains(id) || (had != null && (had.seat.inside || had.seat.awaited))) {
      return;
    }
    s.people[id] = Talker(id, Seat.away);
    s.changed();
    _tick(s);
  }

  /// [camera]: and be seen.
  Future<void> accept({bool camera = false}) async {
    final s = _call;
    if (s == null || s.phase != 'ringing') return;
    s.ringTimer?.cancel();
    s
      ..camera = camera && inside(s.cid).length < cameras
      ..speaker = s.camera
      ..set('connecting');
    if (!s.camera) unawaited(_turn(s)); // the preview goes
    if (await _microphone(s)) return _sit(s);
    if (s.phase == 'ended') return;
    _tellAll(s.cid, {'k': 'room-no', 'r': s.cid, 'w': 'declined'});
    await _end(s, CallResult.failed);
  }

  Future<void> decline() async {
    final s = _call;
    if (s == null || s.phase != 'ringing') return;
    s.declined = true;
    _tellAll(s.cid, {'k': 'room-no', 'r': s.cid, 'w': 'declined'});
    await _end(s, CallResult.declined);
  }

  /// Leaves the call. It goes on for the others.
  Future<void> leave() async {
    final s = _call;
    if (s != null) await _end(s, CallResult.cancelled);
  }

  void toggleMute() {
    final s = _call;
    if (s == null) return;
    s.muted = !s.muted;
    for (final track in s.local?.getAudioTracks() ?? const <MediaStreamTrack>[]) {
      track.enabled = !s.muted;
    }
    s.changed();
    _beat(s);
  }

  Future<void> toggleSpeaker() async {
    final s = _call;
    if (s == null) return;
    s.speaker = !s.speaker;
    s.changed();
    await Helper.setSpeakerphoneOn(s.speaker);
  }

  /// It rings with a video call: shows what my camera sees, only here. The app
  /// asks only while it is on screen and may use the camera already.
  Future<void> preview() async {
    final s = _call;
    if (s == null || s.phase != 'ringing' || !s.video) return;
    s._preview = true;
    await _turn(s);
  }

  /// Skibo left the screen: Android takes the camera from apps out of sight.
  Future<void> stopPreview() async {
    final s = _call;
    if (s == null) return;
    s._preview = false;
    if (s.phase == 'ringing') await _turn(s);
  }

  void toggleCamera() {
    final s = _call;
    if (s == null || !s._in || (!s.camera && s.crowded)) return;
    s
      ..camera = !s.camera
      ..noCamera = false
      ..changed();
    if (s.camera && !s.speaker) unawaited(toggleSpeaker()); // nobody holds it to the ear now
    _pictures(s);
  }

  Future<void> switchCamera() async {
    final s = _call, track = s?._film?.getVideoTracks().firstOrNull;
    if (s == null || track == null) return;
    final front = await Helper.switchCamera(track);
    if (front == s.front) return;
    s
      ..front = front
      ..changed();
  }

  /// Someone came into a room or left it. Whoever is out of it hears nothing
  /// more, and if that is me, the call is over here.
  void membersChanged(String room) {
    if (_going.containsKey(room)) _forgetOld();
    final s = _call;
    if (s == null || s.cid != room) return;
    final may = members(room).toSet();
    if (may.isEmpty) return unawaited(_end(s, null));
    for (final p in s.people.values.toList()) {
      if (may.contains(p.id)) continue;
      s.people.remove(p.id);
      _drop(p);
      want?.call(p.id, false);
    }
    s.changed();
    _anyoneLeft(s);
  }

  // ------------------------------------------------------------- in the call

  Future<bool> _microphone(RoomCall s) async {
    try {
      final local = await navigator.mediaDevices.getUserMedia({'audio': true, 'video': false});
      if (s.phase == 'ended') {
        await releaseMedia(local); // hung up while Android asked
        return false;
      }
      s.local = local;
      // Muted while Android asked.
      for (final track in local.getAudioTracks()) {
        track.enabled = !s.muted;
      }
      return true;
    } catch (_) {
      return false; // not allowed, or in use
    }
  }

  Timer? _clock;

  void _sit(RoomCall s) {
    if (s.phase == 'ended') return;
    s._in = true;
    for (final id in inside(s.cid)) {
      s.people[id] = Talker(id, Seat.joining);
    }
    unawaited(Helper.setSpeakerphoneOn(s.speaker).catchError((_) {}));
    _clock?.cancel();
    _clock = Timer.periodic(t.s(1), (_) => _tick(s));
    s.changed();
    _beat(s);
    _tick(s);
  }

  void _tellAll(String room, Map<String, dynamic> m) {
    for (final id in members(room)) {
      links.send(id, m);
    }
  }

  DateTime? _beaten;

  /// I am in it: to everyone in the room, so they can come too.
  void _beat(RoomCall s) {
    if (!s._in || s.phase == 'ended') return;
    _beaten = DateTime.now();
    for (final id in members(s.cid)) {
      _say(s, id);
    }
  }

  void _say(RoomCall s, String id) {
    final p = s.people[id];
    if (links.send(id, {
      'k': 'room-in',
      'r': s.cid,
      // Only whom I hear myself: a word that goes round would never grow old.
      'in': [
        for (final p in s.inside)
          if (p.seat == Seat.talking || t.within(p._heard, 15)) p.id,
      ],
      if (s.muted) 'm': true,
      if (s.films) 'cam': true,
      if (s.video) 'v': true,
      if (p?._pc != null) 'c': p!._sid,
    })) {
      p?._told = DateTime.now();
    }
  }

  void _tick(RoomCall s) {
    if (_call != s || !s._in) return;
    if (!t.within(_beaten, 5)) _beat(s);
    // Everyone at once would be a flood of knocking.
    var room = 8, changed = false;
    void move(Talker p, Seat to) {
      p._sit(to);
      changed = true;
    }

    for (final p in s.people.values.toList()) {
      final linked = links.isOnline(p.id);
      if (!p._sought && (p.seat.inside || p.seat == Seat.away) && (linked || room-- > 0)) {
        p._sought = true;
        want?.call(p.id, true);
      }
      switch (p.seat) {
        case Seat.away when linked:
          if (!t.within(p._rung, 5)) {
            p._rung = DateTime.now();
            links.send(p.id, {'k': 'room-ring', 'r': s.cid, 'n': s.id, if (s.video) 'v': true});
          }
          // An app that does not know of such calls stays silent.
          if (!t.within(p._since, 60)) move(p, Seat.silent);
        case Seat.away when !t.within(p._since, 60):
          move(p, Seat.unreached);
        case Seat.ringing when !t.within(p._since, 48):
          move(p, Seat.silent);
        case Seat.joining || Seat.apart || Seat.lost || Seat.talking:
          // Their phone went off, or they are out of reach for me.
          if (p.seat != Seat.talking && !t.within(p._known, 22)) {
            _drop(p);
            _isOut(s.cid, p.id);
            move(p, Seat.left);
          } else {
            if (p.seat == Seat.joining && !t.within(p._since, 25)) move(p, Seat.apart);
            _late(s, p);
            _connect(s, p);
          }
        case _:
      }
      if (!p.seat.inside && !p.seat.awaited && p._sought) {
        p._sought = false;
        want?.call(p.id, false);
      }
    }
    if (changed) s.changed();
    _pictures(s);
    _anyoneLeft(s);
  }

  /// Nobody is in it besides me, and nobody will come.
  void _anyoneLeft(RoomCall s) {
    if (!s._in || s.phase == 'ended' || s.people.values.any((p) => p.seat.inside || p.seat.awaited)) return;
    final all = s.people.values;
    unawaited(
      _end(
        s,
        s.started != null
            ? null
            : !s.outgoing
            ? CallResult.failed
            : all.isNotEmpty && all.every((p) => p.seat == Seat.declined)
            ? CallResult.declined
            : all.isNotEmpty && all.every((p) => p.seat == Seat.busy)
            ? CallResult.busy
            : all.every((p) => p.seat == Seat.unreached)
            ? CallResult.failed
            : CallResult.noAnswer,
      ),
    );
  }

  /// [id] is in this call, by their own word ([said]) or someone else's: so we
  /// connect.
  Talker _join(RoomCall s, String id, {bool said = true}) {
    final p = s.people[id] ??= Talker(id, Seat.joining), now = DateTime.now();
    p._known = now;
    if (said) p._heard = now;
    if (!p.seat.inside) {
      p
        .._sit(Seat.joining)
        .._tries = 0
        .._next = null;
      s.changed();
    }
    return p;
  }

  // ------------------------------------------------------- the connections

  bool _mine(RoomCall s, Talker p, String sid) =>
      _call == s && s._in && identical(s.people[p.id], p) && p._sid == sid && p.seat.inside;

  /// Makes the connection to someone in the call, if that is up to me.
  void _connect(RoomCall s, Talker p) {
    if (p._began != null || links.polite(p.id) || !links.isOnline(p.id)) return;
    if (p._next != null && DateTime.now().isBefore(p._next!)) return;
    unawaited(_negotiate(s, p, newId(8)));
  }

  Future<void> _negotiate(RoomCall s, Talker p, String sid, {String? offer}) async {
    p
      .._sid = sid
      .._began = DateTime.now()
      .._ready = false
      .._ice.clear();
    RTCPeerConnection? pc;
    try {
      pc = await links.create(p.id);
      if (!_mine(s, p, sid)) return await Links.release(pc);
      p._pc = pc;
      _wire(s, p, pc, sid);
      for (final track in s.local!.getAudioTracks()) {
        await pc.addTrack(track, s.local!);
      }
      if (!_mine(s, p, sid)) return;
      if (offer != null) {
        await pc.setRemoteDescription(RTCSessionDescription(offer, 'offer'));
        await _describedBy(p, pc, sid);
      }
      final line = await _lineOf(pc, s.local!, asked: offer != null);
      if (!_mine(s, p, sid)) return;
      p._line = line;
      final mine = offer == null ? await pc.createOffer() : await pc.createAnswer();
      await pc.setLocalDescription(mine);
      if (!_mine(s, p, sid)) return;
      final kind = offer == null ? 'room-offer' : 'room-answer';
      if (!links.send(p.id, {'k': kind, 'r': s.cid, 'sid': sid, 'sdp': lean(mine.sdp ?? '')})) _again(s, p);
    } catch (e) {
      log?.call('no sound to a member yet: $e');
      if (_mine(s, p, sid)) _again(s, p);
    }
  }

  /// Room for a picture each way, whether a camera is on or not.
  Future<_Line?> _lineOf(RTCPeerConnection pc, MediaStream stream, {required bool asked}) async {
    try {
      if (!asked) {
        final way = await pc.addTransceiver(
          kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
          init: RTCRtpTransceiverInit(direction: TransceiverDirection.SendRecv, streams: [stream]),
        );
        return _Line(way.sender);
      }
      for (final way in await pc.getTransceivers()) {
        if (way.receiver.track?.kind != 'video') continue;
        await way.sender.setStreams([stream]);
        await way.setDirection(TransceiverDirection.SendRecv);
        return _Line(way.sender);
      }
    } catch (e) {
      log?.call('sound only with a member: $e');
    }
    return null;
  }

  Future<void> _describedBy(Talker p, RTCPeerConnection pc, String sid) async {
    if (p._sid != sid) return;
    p._ready = true;
    final waiting = p._ice.toList();
    p._ice.clear();
    for (final c in waiting) {
      try {
        await pc.addCandidate(c);
      } catch (_) {}
    }
  }

  void _wire(RoomCall s, Talker p, RTCPeerConnection pc, String sid) {
    void kind() {
      final k = links.kindOfWay(p.id, p._way);
      if (k == p.kind) return;
      p.kind = k;
      s.changed();
    }

    p._way
      ..kind = null
      ..carried = false
      ..was = null;
    links.watch(pc, p._way, kind);
    pc.onIceCandidate = (c) {
      if (c.candidate == null || !_mine(s, p, sid)) return;
      links.send(p.id, {
        'k': 'room-ice', 'r': s.cid, 'sid': sid, 'c': c.candidate, 'm': c.sdpMid, 'i': c.sdpMLineIndex, //
      });
    };
    pc.onTrack = (e) {
      if (!_mine(s, p, sid) || e.track.kind != 'video' || e.streams.isEmpty) return;
      p._stream = e.streams.first;
      _look(s, p);
    };
    pc.onConnectionState = (st) {
      if (!_mine(s, p, sid) || p._pc != pc) return;
      switch (st) {
        case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
          kind();
          p._tries = 0;
          p._sit(Seat.talking);
          s._met.add(p.id);
          s.started ??= DateTime.now();
          s.phase == 'active' ? s.changed() : s.set('active');
          _pictures(s);
        case RTCPeerConnectionState.RTCPeerConnectionStateDisconnected when p.seat == Seat.talking:
          p._sit(Seat.lost);
          s.changed();
        case RTCPeerConnectionState.RTCPeerConnectionStateFailed:
          _again(s, p);
        case _:
      }
    };
  }

  /// An attempt that leads nowhere must not go on for ever.
  void _late(RoomCall s, Talker p) {
    if (p._began == null || p.seat == Seat.talking) return;
    // WebRTC looks for another way by itself first.
    if (p.seat == Seat.lost ? !t.within(p._since, 12) : !t.within(p._began, 14)) _again(s, p);
  }

  /// Gives this connection up. The one with the larger key makes a new one.
  void _again(RoomCall s, Talker p) {
    _drop(p);
    if (p.seat == Seat.talking || p.seat == Seat.lost) {
      p
        .._sit(Seat.joining)
        .._next = null;
    } else {
      p._next = DateTime.now().add(t.s(2 << min(p._tries++, 2)));
    }
    s.changed();
    // So that they know, if it is up to them.
    if (_call == s && s._in) _say(s, p.id);
  }

  void _drop(Talker p) {
    final pc = p._pc;
    p
      .._pc = null
      .._sid = null
      .._began = null
      .._ready = false
      ..kind = null
      .._line = null
      .._stream = null
      .._ice.clear();
    unawaited(p._frame.show(null, () => _call?.changed(), t.s(0.3)));
    if (pc != null) unawaited(Links.release(pc));
  }

  // ---------------------------------------------------------- the pictures

  /// Brings cameras and pictures in line with who is in the call.
  void _pictures(RoomCall s) {
    if (s.camera && s.crowded) {
      // It does not come back by itself: nobody is seen without wanting to be.
      s
        ..camera = false
        ..changed();
    }
    unawaited(_turn(s));
    for (final p in s.people.values) {
      unawaited(_send(s, p));
      _look(s, p);
    }
  }

  static bool _wanted(RoomCall s) => switch (s.phase) {
    'ended' => false,
    'ringing' => s._preview,
    _ => s.camera,
  };

  /// Opens my camera, or gives it back.
  Future<void> _turn(RoomCall s) async {
    if (s._turning) return;
    s._turning = true;
    try {
      while (_wanted(s) != s.films) {
        final film = s._film;
        if (film != null) {
          s
            .._film = null
            ..changed();
          _beat(s);
          await Future.wait([for (final p in s.people.values.toList()) _send(s, p)]);
          await s._frame.show(null, s.changed, t.s(0.3));
          await releaseMedia(film);
          continue;
        }
        s
          .._film = await navigator.mediaDevices.getUserMedia({
            'audio': false,
            'video': {'facingMode': 'user', 'width': 640, 'height': 360, 'frameRate': 20},
          })
          ..front = true;
        if (!_wanted(s)) continue;
        s
          ..video = true
          ..changed();
        await s._frame.show(s._film, s.changed, t.s(0.3));
        _beat(s);
        await Future.wait([for (final p in s.people.values.toList()) _send(s, p)]);
      }
    } catch (_) {
      s
        ..noCamera = s.camera
        ..camera = false
        .._preview = false
        ..changed();
    } finally {
      s._turning = false;
    }
  }

  /// Everyone gets my picture from this phone, so the more there are, the
  /// smaller it gets: together it stays at about 1 Mbit/s. A contact's phone
  /// that passes it on has little room for it ([Helpers]).
  static Quality quality(int others, {bool helped = false}) => helped
      ? (down: 3, fps: 10, bits: 100000)
      : switch (others) {
          <= 1 => (down: 1, fps: 20, bits: 800000),
          2 => (down: 1, fps: 20, bits: 500000),
          3 => (down: 1.25, fps: 20, bits: 350000),
          <= 5 => (down: 5 / 3, fps: 15, bits: 220000),
          _ => (down: 2, fps: 15, bits: 150000),
        };

  /// Sends my picture to someone, as large as it may be now; or no longer.
  Future<void> _send(RoomCall s, Talker p) async {
    final line = p._line;
    if (line == null || line.busy) return;
    line.busy = true;
    try {
      while (identical(p._line, line)) {
        final track = s.phase == 'ended' ? null : s._film?.getVideoTracks().firstOrNull;
        final q = quality(s.inside.length, helped: p.kind == PathKind.contact);
        if (track != null && q != line.quality) {
          line.quality = q;
          await line.sender.setParameters(
            RTCRtpParameters(
              encodings: [RTCRtpEncoding(maxBitrate: q.bits, maxFramerate: q.fps, scaleResolutionDownBy: q.down)],
            ),
          );
        } else if (!identical(track, line.sent)) {
          await line.sender.replaceTrack(track);
          line.sent = track;
        } else {
          break;
        }
      }
    } catch (e) {
      log?.call('no picture to a member: $e');
    } finally {
      line.busy = false;
    }
  }

  void _look(RoomCall s, Talker p) =>
      unawaited(p._frame.show(p.camera && p.seat.inside ? p._stream : null, s.changed, t.s(0.3)));

  /// Sound for many: less of it to each. While someone says nothing, their
  /// phone sends nearly nothing, and two packets go as one.
  static String lean(String sdp) {
    sdp = _vp8(sdp);
    final opus = RegExp(r'^a=rtpmap:(\d+) opus/', multiLine: true, caseSensitive: false).firstMatch(sdp)?.group(1);
    if (opus == null) return sdp;
    return sdp.replaceFirstMapped(
      RegExp('^(a=fmtp:$opus [^\r\n]*)', multiLine: true),
      (m) => '${m[1]};usedtx=1;maxaveragebitrate=24000\r\na=ptime:40',
    );
  }

  /// Of all the ways to pack a picture, only the one every phone can do many
  /// times at once. It also makes the message a third as long.
  static String _vp8(String sdp) {
    final at = sdp.indexOf('m=video');
    if (at < 0) return sdp;
    final lines = sdp.substring(at).split('\r\n'), keep = <String>{};
    for (final l in lines) {
      if (RegExp(r'^a=rtpmap:(\d+) VP8/').firstMatch(l) case final m?) keep.add(m[1]!);
    }
    if (keep.isEmpty) return sdp;
    for (final l in lines) {
      // What was lost is sent again under a number of its own.
      if (RegExp(r'^a=fmtp:(\d+) apt=(\d+)').firstMatch(l) case final m? when keep.contains(m[2])) keep.add(m[1]!);
    }
    final first = lines.first.split(' ');
    return sdp.substring(0, at) +
        [
          [...first.take(3), ...first.skip(3).where(keep.contains)].join(' '),
          for (final l in lines.skip(1))
            if (RegExp(r'^a=(?:rtpmap|fmtp|rtcp-fb):(\d+)').firstMatch(l) case final m? when !keep.contains(m[1]))
              ...const <String>[]
            else
              l,
        ].join('\r\n');
  }

  // --------------------------------------------------------- who is speaking

  Timer? _ear;

  /// Watches who is speaking, while someone looks at it.
  void listen(bool on) {
    _ear?.cancel();
    _ear = on ? Timer.periodic(t.s(0.7), (_) => unawaited(_hear())) : null;
  }

  static const _loud = 0.015;
  bool _hearing = false;

  Future<void> _hear() async {
    final s = _call;
    if (s == null || !s._in || _hearing) return;
    _hearing = true;
    try {
      double? me;
      var changed = false;
      Future<void> one(Talker p) async {
        final pc = p._pc;
        if (pc == null || p.seat != Seat.talking) return;
        var level = 0.0;
        for (final r in await pc.getStats()) {
          final v = r.values['audioLevel'];
          if (v is! num) continue;
          if (r.type == 'inbound-rtp') level = v.toDouble();
          if (r.type == 'media-source') me ??= v.toDouble();
        }
        final speaks = level > _loud && !p.muted && p.seat == Seat.talking;
        if (speaks == p.speaking) return;
        p.speaking = speaks;
        changed = true;
      }

      await Future.wait([for (final p in s.inside.toList()) one(p).catchError((_) {})]);
      final mine = (me ?? 0) > _loud;
      if (mine != s._speaking) {
        s._speaking = mine;
        changed = true;
      }
      if (changed && s.phase != 'ended') s.changed();
    } finally {
      _hearing = false;
    }
  }

  // ------------------------------------------------------------ what arrives

  /// A link came up.
  void up(String id) {
    final s = _call;
    if (s == null || !s._in || !members(s.cid).contains(id)) return;
    _say(s, id);
    s.people[id]?._rung = null;
    _tick(s);
  }

  /// A 'room-' message over the link. True if it was one.
  Future<bool> onLink(String id, Map<String, dynamic> m) async {
    final kind = m['k'];
    if (kind is! String || !kind.startsWith('room-')) return false;
    final room = m['r'];
    if (room is! String || !members(room).contains(id)) return true;
    final s = _call?.cid == room ? _call : null, sid = m['sid'], sdp = m['sdp'];
    final p = s?.people[id];
    switch (kind) {
      case 'room-ring':
        _onRing(room, id, m['n'], m['v'] == true);
      case 'room-rings' when p != null && p.seat == Seat.away:
        p._sit(Seat.ringing);
        s!.changed();
      case 'room-no' when p != null && p.seat.awaited:
        p._sit(m['w'] == 'busy' ? Seat.busy : Seat.declined);
        s!.changed();
        _tick(s);
      case 'room-in':
        _onIn(room, id, m, s);
      case 'room-out':
        _isOut(room, id);
        if (s != null && s._in && p != null && p.seat.inside) {
          _drop(p);
          p._sit(Seat.left);
          s.changed();
          _tick(s);
        }
      case 'room-offer' when s != null && s._in && sid is String && sdp is String && links.polite(id):
        final p = _join(s, id);
        if (p._sid == sid) break;
        _drop(p);
        await _negotiate(s, p, sid, offer: sdp);
      case 'room-answer' when p != null && p._pc != null && !p._ready && p._sid == sid && sdp is String:
        final pc = p._pc!;
        try {
          await pc.setRemoteDescription(RTCSessionDescription(sdp, 'answer'));
          await _describedBy(p, pc, sid as String);
        } catch (_) {
          if (_mine(s!, p, sid as String)) _again(s, p);
        }
      case 'room-ice' when p != null && p._sid == sid && sid != null:
        await _onIce(p, m);
    }
    return true;
  }

  Future<void> _onIce(Talker p, Map<String, dynamic> m) async {
    if (m['c'] is! String || (m['m'] != null && m['m'] is! String) || (m['i'] != null && m['i'] is! int)) return;
    final c = RTCIceCandidate(m['c'] as String, m['m'] as String?, m['i'] as int?), pc = p._pc;
    if (pc != null && p._ready) {
      try {
        await pc.addCandidate(c);
      } catch (_) {
        // One that is too old does no harm.
      }
    } else if (p._ice.length < 128) {
      p._ice.add(c);
    }
  }

  void _onRing(String room, String id, Object? number, bool video) {
    if (number is! String || number.length > 32) return;
    _isIn(room, id, said: true);
    if (video) _films.add(room);
    final other = current.value, s = _call;
    if (s != null && s.cid == room) {
      // Already here, or both of us started one at the same moment: it is one.
      if (s.phase == 'ringing') {
        links.send(id, {'k': 'room-rings', 'r': room});
      } else if (s._in) {
        _join(s, id);
        _say(s, id);
        _tick(s);
      }
      return;
    }
    RoomEnd unanswered(String result) => RoomEnd(id: number, out: false, video: video, by: id, result: result);
    if (other != null) {
      links.send(id, {'k': 'room-no', 'r': room, 'w': 'busy'});
      onEnd?.call(room, unanswered(CallResult.missed));
      return;
    }
    links.send(id, {'k': 'room-rings', 'r': room});
    if (!allowed(room, id)) {
      onEnd?.call(room, unanswered(CallResult.silenced));
      return;
    }
    final call = RoomCall(room, number, false, 'ringing', by: id, video: video);
    current.value = call;
    call.ringTimer = Timer(t.s(45), () {
      if (call.phase == 'ringing') unawaited(_end(call, CallResult.missed));
    });
  }

  void _onIn(String room, String id, Map<String, dynamic> m, RoomCall? s) {
    _isIn(room, id, said: true);
    final camera = m['cam'] == true;
    if ((camera || m['v'] == true) && _films.add(room)) onGoing?.call(room);
    final all = m['in'], may = members(room).toSet();
    final others = [
      if (all is List)
        for (final o in all)
          if (o is String && o != id && may.contains(o)) o,
    ];
    for (final o in others) {
      _isIn(room, o, said: false);
    }
    if (s == null || !s._in) return;
    final p = _join(s, id), muted = m['m'] == true;
    if (camera || m['v'] == true) s.video = true;
    if (p.muted != muted || p.camera != camera) {
      p
        ..muted = muted
        ..camera = camera;
      s.changed();
    }
    // Someone I may not have heard of myself: find them.
    for (final o in others) {
      if (_going[room]?.containsKey(o) ?? false) _join(s, o, said: false);
    }
    // They do not know yet that I am in it.
    if (all is! List || !all.contains(me)) {
      if (!t.within(p._told, 1)) _say(s, id);
    }
    // They have no connection, or another one than I think.
    if (p._pc != null && !links.polite(id) && m['c'] != p._sid && !t.within(p._began, 6)) _again(s, p);
    _tick(s);
  }

  /// My own ID.
  String get me => b64(links.host.identity.ed);

  // ------------------------------------------------------------- the end

  /// [result] null: it took place, or else nothing came of it.
  Future<void> _end(RoomCall s, String? result) async {
    if (s.phase == 'ended') return;
    s.ringTimer?.cancel();
    if (s._in) {
      _clock?.cancel();
      _tellAll(s.cid, {'k': 'room-out', 'r': s.cid});
    }
    final secs = s.started == null ? 0 : DateTime.now().difference(s.started!).inSeconds;
    s
      .._in = false
      ..set('ended');
    if (current.value == s) current.value = null;
    unawaited(_turn(s));
    for (final p in s.people.values) {
      _drop(p);
      want?.call(p.id, false);
    }
    final local = s.local;
    if (local != null) await releaseMedia(local);
    final r = s.started != null ? CallResult.ok : result ?? (s.outgoing ? CallResult.noAnswer : CallResult.failed);
    onEnd?.call(
      s.cid,
      RoomEnd(
        id: s.id,
        out: s.outgoing,
        video: s.video,
        by: s.by,
        result: r,
        secs: secs,
        met: s.met,
        unreached: [
          for (final p in s.people.values)
            if (p.seat == Seat.unreached || p.seat == Seat.away) p.id,
        ],
      ),
    );
  }
}
