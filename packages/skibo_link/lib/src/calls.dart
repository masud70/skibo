import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'bytes.dart';
import 'links.dart';
import 'paths.dart';
import 'rooms.dart';
import 'times.dart';

/// How a call ended, from this phone's side.
abstract final class CallResult {
  static const ok =
          'ok', // talked
      missed =
          'missed', // rang here, nobody answered
      declined =
          'declined', // turned down (here, or by them for my call)
      cancelled =
          'cancelled', // I hung up before they answered
      noAnswer =
          'noanswer', // I rang until it gave up
      busy =
          'busy', // they were on another call
      failed =
          'failed', // no path, or no microphone
      silenced = 'silenced'; // held back by my settings
}

/// Why a call could not start.
enum CallProblem {
  inCall,

  /// No link to them came up.
  unreachable,

  /// The contact whose phone passes our packets on is helping with another
  /// call, or cannot right now.
  helperBusy,
  noMicrophone,
}

/// A call on this phone: with a contact, or of a group. There is one at most.
abstract class AnyCall extends ChangeNotifier {
  /// The contact, or the group.
  final String cid;
  final String id;
  final bool outgoing;
  String phase; // calling | ringing | connecting | active | ended
  MediaStream? local;
  bool muted = false, speaker = false;
  DateTime? started;
  Timer? ringTimer;

  /// This side said no to the incoming call (it is not a missed call).
  bool declined = false;
  AnyCall(this.cid, this.id, this.outgoing, this.phase);

  bool get video;

  /// My call rings at the other end. Until then the other phone is still being
  /// reached, or its app is too old to say so.
  bool get rings;

  /// This phone's camera is open.
  bool get films;

  /// There is something to look at, so the screen should stay on.
  bool get watched;

  void set(String p) {
    phase = p;
    notifyListeners();
  }

  void changed() => notifyListeners();
}

/// Gives the microphone and the camera back.
Future<void> releaseMedia(MediaStream local) async {
  for (final track in local.getTracks()) {
    try {
      await track.stop();
    } catch (_) {}
  }
  try {
    await local.dispose();
  } catch (_) {}
}

/// A call with one contact.
class CallSession extends AnyCall {
  @override
  final bool video;
  RTCPeerConnection? pc;
  MediaStream? remote;

  /// While a video call rings here: the camera and microphone, opened for
  /// the one called to see themselves. Nothing of it is sent; on Accept with
  /// video it becomes [local], so the picture carries on.
  MediaStream? preview;
  Future<void>? _previewing;

  /// The front camera is in use: my picture shows as in a mirror.
  bool front = true;
  final localR = RTCVideoRenderer();
  final remoteR = RTCVideoRenderer();
  bool camOff = false, remoteSet = false;
  @override
  bool rings = false;
  @override
  bool get films => local?.getVideoTracks().isNotEmpty ?? false;
  @override
  bool get watched => video && phase != 'ringing' && phase != 'ended';

  /// The other phone turned its camera off: show who it is, not black video.
  bool peerCamOff = false;

  /// The way the call runs, once it does.
  final way = Way();
  PathKind? kind;

  /// The path broke; WebRTC is looking for another one.
  bool reconnecting = false;
  String? offerSdp;
  final pendingIce = <RTCIceCandidate>[];

  CallSession(String cid, String id, this.video, bool outgoing, String phase) : super(cid, id, outgoing, phase);
}

/// Calls: sound and picture on a WebRTC connection of their own, agreed over
/// the link. Only possible while there is a link.
class Calls {
  final Links links;
  final LinkTimes t;

  /// The one call there can be: also one of a group (see [Rooms]).
  final current = ValueNotifier<AnyCall?>(null);
  CallSession? get _call => current.value is CallSession ? current.value as CallSession : null;

  /// Whether this contact's calls may ring here. One that may not is reported
  /// as silenced and left unanswered: to the caller it rings out.
  bool Function(String id) allowed = (_) => true;

  /// A call over a contact's phone needs that phone's yes, and says when it
  /// is over.
  Future<bool> Function(String id, bool on)? lane;

  /// Every call ends here, whether it took place or not.
  void Function(String id, {required bool out, required bool video, required String result, required int secs})? onEnd;

  Calls(this.links, this.t);

  /// Starts a call to a linked contact. Returns what stood in the way, or null.
  Future<CallProblem?> start(String id, {required bool video}) async {
    if (current.value != null) return CallProblem.inCall;
    if (!links.isOnline(id)) return CallProblem.unreachable;
    final s = CallSession(id, newId(8), video, true, 'calling');
    current.value = s;
    if (links.kindOf(id) == PathKind.contact && !(await lane?.call(id, true) ?? false)) {
      await _end(s, CallResult.failed);
      return CallProblem.helperBusy;
    }
    if (s.phase == 'ended') return null;
    try {
      if (!await _capture(s, video)) return null;
    } catch (_) {
      if (s.phase == 'ended') return null;
      await _end(s, CallResult.failed);
      return CallProblem.noMicrophone;
    }
    try {
      final pc = await _peer(s);
      if (pc == null) return null;
      final offer = await pc.createOffer();
      await pc.setLocalDescription(offer);
      if (s.phase == 'ended') return null;
      if (!links.send(id, {'k': 'call-offer', 'id': s.id, 'sdp': offer.sdp, 'video': video})) {
        await _end(s, CallResult.failed);
        return CallProblem.unreachable;
      }
      s.speaker = video;
      unawaited(Helper.setSpeakerphoneOn(video).catchError((_) {}));
      s.ringTimer = Timer(t.s(40), () {
        if (s.phase == 'calling') hangup(timedOut: true);
      });
      s.changed();
      return null;
    } catch (_) {
      if (s.phase == 'ended') return null;
      await _end(s, CallResult.failed);
      return CallProblem.unreachable;
    }
  }

  Future<bool> _capture(CallSession s, bool video) async {
    // A hangup may arrive during any platform call, especially while
    // Android is waiting for the microphone or camera permission.
    for (final renderer in [s.localR, s.remoteR]) {
      await renderer.initialize();
      if (s.phase == 'ended') {
        await renderer.dispose();
        return false;
      }
    }
    // Never two cameras at once: a preview on its way is waited for.
    await s._previewing;
    final preview = s.preview;
    s.preview = null;
    final MediaStream local;
    if (preview != null && video) {
      local = preview;
    } else {
      if (preview != null) await releaseMedia(preview);
      local = await navigator.mediaDevices.getUserMedia({
        'audio': true,
        'video': video ? {'facingMode': 'user'} : false,
      });
    }
    if (s.phase == 'ended') {
      await releaseMedia(local);
      return false;
    }
    s.local = local;
    // The same stream as the preview: setting it again would blink.
    if (s.localR.srcObject != local) s.localR.srcObject = local;
    return true;
  }

  /// A video call rings here: shows this phone's own camera behind it. The
  /// app asks only while it is on screen and may use the camera already, so
  /// no permission question comes up over a ringing call.
  Future<void> preview() {
    final s = _call;
    if (s == null || s.outgoing || !s.video || s.phase != 'ringing' || s.preview != null) return Future.value();
    return s._previewing ??= _preview(s).whenComplete(() => s._previewing = null);
  }

  Future<void> _preview(CallSession s) async {
    try {
      await s.localR.initialize();
      if (s.phase == 'ended') {
        // Ended while the picture was being made: _stop found none to give back.
        await s.localR.dispose();
        return;
      }
      final stream = await navigator.mediaDevices.getUserMedia({
        'audio': true,
        'video': {'facingMode': 'user'},
      });
      if (s.phase == 'ended' || current.value != s) {
        await releaseMedia(stream);
        return;
      }
      // Kept even if the call was accepted meanwhile: _capture waits for it.
      s.preview = stream;
      s.localR.srcObject = stream;
      s.changed();
    } catch (_) {
      // No camera now: it rings without the picture.
    }
  }

  /// Skibo left the screen while it rang: Android takes the camera from apps
  /// out of sight, so give it back. It comes again with [preview].
  Future<void> stopPreview() async {
    final s = _call;
    if (s == null) return;
    await s._previewing;
    final p = s.preview;
    if (p == null || s.phase != 'ringing') return;
    s.preview = null;
    try {
      s.localR.srcObject = null;
    } catch (_) {}
    await releaseMedia(p);
    s.changed();
  }

  Future<RTCPeerConnection?> _peer(CallSession s) async {
    final pc = await links.create(s.cid);
    if (s.phase == 'ended') {
      await Links.release(pc);
      return null;
    }
    s.pc = pc;
    _wire(s);
    for (final track in s.local!.getTracks()) {
      await pc.addTrack(track, s.local!);
      if (s.phase == 'ended') return null;
    }
    return pc;
  }

  void _connecting(CallSession s) {
    s.ringTimer?.cancel();
    s.ringTimer = Timer(t.s(40), () {
      if (s.phase == 'connecting') unawaited(_failed(s));
    });
    s.set('connecting');
  }

  Future<void> _failed(CallSession s) async {
    if (s.phase == 'ended') return;
    links.send(s.cid, {'k': 'call-end', 'id': s.id, 'r': 'declined'});
    await _end(s, CallResult.failed);
  }

  void _wire(CallSession s) {
    final pc = s.pc!;
    void kind() {
      final k = links.kindOfWay(s.cid, s.way);
      if (k == s.kind) return;
      s
        ..kind = k
        ..changed();
    }

    links.watch(pc, s.way, kind);
    pc.onIceCandidate = (c) {
      if (s.phase == 'ended' || c.candidate == null) return;
      links.send(s.cid, {'k': 'call-ice', 'id': s.id, 'c': c.candidate, 'm': c.sdpMid, 'i': c.sdpMLineIndex});
    };
    pc.onTrack = (e) {
      if (s.phase == 'ended' || e.streams.isEmpty) return;
      s.remote = e.streams.first;
      s.remoteR.srcObject = s.remote;
      s.changed();
    };
    pc.onConnectionState = (st) {
      if (s.phase == 'ended') return;
      final again = st == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected && s.started != null;
      if (s.reconnecting != again) {
        s
          ..reconnecting = again
          ..changed();
      }
      if (st == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        kind();
        if (s.phase == 'active') return;
        s.ringTimer?.cancel();
        s.started ??= DateTime.now();
        s.set('active');
      } else if (st == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        _end(s, s.started == null ? CallResult.failed : null);
      }
    };
  }

  /// The paths to a contact changed: the call may run another way now.
  void refresh(String id) {
    final s = _call;
    if (s == null || s.cid != id || s.phase != 'active') return;
    final k = links.kindOfWay(id, s.way);
    if (k == s.kind) return;
    s
      ..kind = k
      ..changed();
  }

  /// A 'call-' message over the link. True if it was one.
  Future<bool> onLink(String id, Map<String, dynamic> m) async {
    switch (m['k']) {
      case 'call-offer':
        await _onOffer(id, m);
      case 'call-rings':
        final s = _mine(id, m);
        if (s != null && s.phase == 'calling' && !s.rings) {
          s.rings = true;
          s.changed();
        }
      case 'call-answer':
        await _onAnswer(id, m);
      case 'call-ice':
        await _onIce(id, m);
      case 'call-end':
        await _onEnd(id, m);
      case 'call-cam':
        final s = _mine(id, m);
        if (s != null) {
          s.peerCamOff = m['off'] == true;
          s.changed();
        }
      default:
        return false;
    }
    return true;
  }

  /// The call this message is about, if it comes from the one I talk to.
  CallSession? _mine(String id, Map<String, dynamic> m) {
    final s = _call;
    return s != null && s.id == m['id'] && s.cid == id ? s : null;
  }

  Future<void> _onOffer(String id, Map<String, dynamic> m) async {
    if (m['id'] is! String || m['sdp'] is! String) return;
    if (current.value != null) {
      links.send(id, {'k': 'call-end', 'id': m['id'], 'r': 'busy'});
      return;
    }
    // Also when it stays silent here: that is nobody's business.
    links.send(id, {'k': 'call-rings', 'id': m['id']});
    if (!allowed(id)) {
      onEnd?.call(id, out: false, video: m['video'] == true, result: CallResult.silenced, secs: 0);
      return;
    }
    final s = CallSession(id, m['id'] as String, m['video'] == true, false, 'ringing')..offerSdp = m['sdp'] as String;
    current.value = s;
    // The app itself rings. The caller gives up after 40 s and says so; stop
    // a little later in case that word never arrives.
    s.ringTimer = Timer(t.s(45), () {
      if (s.phase == 'ringing') _end(s, CallResult.missed);
    });
  }

  Future<void> accept({required bool withVideo}) async {
    final s = _call;
    if (s == null || s.phase != 'ringing') return;
    _connecting(s);
    try {
      if (!await _capture(s, s.video && withVideo)) return;
      s.camOff = s.video && !withVideo;
      s.changed();
      final pc = await _peer(s);
      if (pc == null) return;
      await pc.setRemoteDescription(RTCSessionDescription(s.offerSdp, 'offer'));
      s.remoteSet = true;
      final ans = await pc.createAnswer();
      await pc.setLocalDescription(ans);
      if (s.phase == 'ended') return;
      if (!links.send(s.cid, {'k': 'call-answer', 'id': s.id, 'sdp': ans.sdp})) return await _failed(s);
      if (s.camOff) links.send(s.cid, {'k': 'call-cam', 'id': s.id, 'off': true});
      for (final c in s.pendingIce) {
        await pc.addCandidate(c);
      }
      s.pendingIce.clear();
      if (s.phase == 'ended') return;
      s.speaker = s.video;
      unawaited(Helper.setSpeakerphoneOn(s.video).catchError((_) {}));
    } catch (_) {
      await _failed(s);
    }
  }

  Future<void> decline() async {
    final s = _call;
    if (s == null) return;
    s.declined = true;
    links.send(s.cid, {'k': 'call-end', 'id': s.id, 'r': 'declined'});
    await _end(s, CallResult.declined);
  }

  /// Ends the call. [timedOut]: nobody answered in time, as opposed to the
  /// caller giving up.
  Future<void> hangup({bool timedOut = false}) async {
    final s = _call;
    if (s == null) return;
    final unanswered = s.phase == 'calling';
    links.send(s.cid, {'k': 'call-end', 'id': s.id, 'r': unanswered ? 'missed' : 'hangup'});
    await _end(s, unanswered ? (timedOut ? CallResult.noAnswer : CallResult.cancelled) : null);
  }

  Future<void> _onAnswer(String id, Map<String, dynamic> m) async {
    final s = _mine(id, m);
    if (s == null || !s.outgoing || s.remoteSet || s.pc == null || m['sdp'] is! String) return;
    if (s.phase != 'calling') return;
    _connecting(s);
    try {
      await s.pc!.setRemoteDescription(RTCSessionDescription(m['sdp'] as String, 'answer'));
      s.remoteSet = true;
      for (final c in s.pendingIce) {
        await s.pc!.addCandidate(c);
      }
      s.pendingIce.clear();
    } catch (_) {
      await _failed(s);
    }
  }

  Future<void> _onIce(String id, Map<String, dynamic> m) async {
    final s = _mine(id, m);
    if (s == null) return;
    if (m['c'] is! String || (m['m'] != null && m['m'] is! String) || (m['i'] != null && m['i'] is! int)) return;
    final c = RTCIceCandidate(m['c'] as String, m['m'] as String?, m['i'] as int?);
    if (s.pc != null && s.remoteSet) {
      try {
        await s.pc!.addCandidate(c);
      } catch (_) {
        // A stale candidate need not end an otherwise healthy call.
      }
    } else if (s.pendingIce.length < 128) {
      s.pendingIce.add(c);
    }
  }

  Future<void> _onEnd(String id, Map<String, dynamic> m) async {
    final s = _mine(id, m);
    if (s == null) return;
    await _end(s, switch (m['r']) {
      'busy' => CallResult.busy,
      'declined' => s.outgoing ? CallResult.declined : CallResult.missed,
      'missed' => CallResult.missed,
      _ => null,
    });
  }

  /// Ends the call and reports it. [result] null: it ended normally, so with
  /// the time talked, or if it never connected, as cancelled or missed.
  Future<void> _end(CallSession s, String? result) async {
    if (s.phase == 'ended') return;
    s.ringTimer?.cancel();
    final start = s.started;
    if (s.outgoing && (s.kind == PathKind.contact || links.kindOf(s.cid) == PathKind.contact)) {
      unawaited(lane?.call(s.cid, false) ?? Future.value());
    }
    s.set('ended');
    if (current.value == s) current.value = null;
    await _stop(s);
    final secs = start == null ? 0 : DateTime.now().difference(start).inSeconds;
    final r = result ?? (start != null ? CallResult.ok : (s.outgoing ? CallResult.cancelled : CallResult.missed));
    onEnd?.call(s.cid, out: s.outgoing, video: s.video, result: r, secs: r == CallResult.ok ? secs : 0);
  }

  Future<void> _stop(CallSession s) async {
    final local = s.local, pc = s.pc, preview = s.preview;
    s.preview = null;
    if (preview != null) await releaseMedia(preview);
    if (local != null) await releaseMedia(local);
    if (pc != null) await Links.release(pc);
    for (final renderer in [s.localR, s.remoteR]) {
      if (renderer.textureId == null) continue;
      try {
        renderer.srcObject = null;
      } catch (_) {}
      try {
        await renderer.dispose();
      } catch (_) {}
    }
  }

  void toggleMute() {
    final s = _call;
    if (s == null) return;
    s.muted = !s.muted;
    for (final track in s.local?.getAudioTracks() ?? const <MediaStreamTrack>[]) {
      track.enabled = !s.muted;
    }
    s.changed();
  }

  void toggleCamera() {
    final s = _call;
    if (s == null) return;
    s.camOff = !s.camOff;
    for (final track in s.local?.getVideoTracks() ?? const <MediaStreamTrack>[]) {
      track.enabled = !s.camOff;
    }
    links.send(s.cid, {'k': 'call-cam', 'id': s.id, 'off': s.camOff});
    s.changed();
  }

  Future<void> switchCamera() async {
    final s = _call, tracks = s?.local?.getVideoTracks();
    if (s == null || tracks == null || tracks.isEmpty) return;
    // Android says which camera it is now: the back one is not mirrored.
    final front = await Helper.switchCamera(tracks.first);
    if (front == s.front) return;
    s
      ..front = front
      ..changed();
  }

  Future<void> toggleSpeaker() async {
    final s = _call;
    if (s == null) return;
    s.speaker = !s.speaker;
    await Helper.setSpeakerphoneOn(s.speaker);
    s.changed();
  }
}
