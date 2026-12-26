import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:skibo_link/skibo_link.dart';

import '../core/node.dart';
import 'media_transfer.dart';

export 'package:skibo_link/skibo_link.dart'
    show AnyCall, CallProblem, CallSession, LinkPhase, LinkStatus, PathKind, RoomCall, Rooms, Seat, Talker;

/// What Skibo does with its links besides messages: profiles, strands and
/// calls. Making and keeping the links is the work of packages/skibo_link.
class Rtc extends ChangeNotifier {
  final SkiboNode node;
  late final media = MediaTransfer(node);
  final _legacy = <String>{};
  bool supportsMedia(String cid) => !_legacy.contains(cid);

  /// Whether this contact's calls may ring here (the privacy settings).
  /// A call that may not is logged as silenced and left unanswered.
  bool Function(String cid) callAllowed = (_) => true;

  /// Photo strands arriving in parts, by contact and strand.
  final _parts = <String, List<String?>>{};

  /// Contacts who asked for a photo strand while our link ran through someone
  /// else's phone. It is not there to carry photos: they get it on a direct link.
  final _photosLater = <String>{};
  late final StreamSubscription<KEvent> _events;

  Rtc(this.node) {
    _events = node.events.listen(_onEvent);
    link
      ..addListener(_onChange)
      ..onData = _onData
      ..onCallEnd = ((cid, {required out, required video, required result, required secs}) =>
          unawaited(node.logCall(cid, out: out, video: video, result: result, secs: secs)));
    link.calls.allowed = (cid) => !(node.contacts[cid]?.groupOnly ?? true) && callAllowed(cid);
    link.rooms
      ..members = node.callable
      ..allowed = ((_, by) => callAllowed(by))
      ..onGoing = ((_) => notifyListeners())
      ..onEnd = ((gid, end) => unawaited(node.logGroupCall(gid, end)));
  }

  SkiboLink get link => node.link;

  /// How things stand with a contact: connected or not, and in what way.
  LinkStatus status(String cid) => link.status(cid);
  bool isOnline(String cid) => status(cid).phase == LinkPhase.active;

  void start() => unawaited(link.startLinks());

  /// Tries to reach a contact again now, whatever was planned.
  void retry(String cid) => link.retry(cid);

  @override
  void dispose() {
    _events.cancel();
    link.removeListener(_onChange);
    media.dispose();
    super.dispose();
  }

  void _onChange() {
    media.linksChanged();
    _legacy.removeWhere((cid) => !link.links.isOnline(cid));
    for (final cid in _photosLater.toList()) {
      if (!_direct(cid)) continue;
      _photosLater.remove(cid);
      _sendStrands(cid);
    }
    notifyListeners();
  }

  bool _direct(String cid) {
    final s = status(cid);
    return s.phase == LinkPhase.active && s.kind != PathKind.contact;
  }

  void _onEvent(KEvent e) {
    final cid = e.cid;
    switch (e.type) {
      case 'me':
        link.links.online.forEach(_sendProfile);
      case 'strands-mine':
        link.links.online.forEach(_sendStrands);
      case 'groups' when cid != null:
        link.rooms.membersChanged(cid);
      case 'message' || 'deleted' || 'cleared' || 'synced' || 'status' || 'blocked' || 'media-ready' when cid != null:
        media.statusChanged(cid);
        if (e.type == 'blocked' && call.value is RoomCall) link.rooms.membersChanged(call.value!.cid);
      case 'accepted' when cid != null:
        media.refresh(cid);
        _sendStrands(cid);
      case 'linked' when cid != null:
        media.refresh(cid);
        _sendProfile(cid);
        _sendStrands(cid);
    }
  }

  // ------------------------------------------------- profile and strands

  /// Who I am now: my name and my photo's version. A contact whose phone
  /// holds another version asks for the photo.
  void _sendProfile(String cid) {
    final me = node.me;
    if (me != null) link.sendData(cid, {'k': 'profile', 'n': me.name, 'pv': node.myPhotoV, 'media': 1, 'groups': 1});
  }

  /// My live strands, to contacts I chose. The list is complete: a strand
  /// missing from it was deleted.
  void _sendStrands(String cid) {
    final c = node.contacts[cid];
    if (c != null && c.known && !c.blocked) link.sendData(cid, {'k': 'strands', 'l': node.strandList()});
  }

  /// Data channel messages stay well under the size every phone accepts.
  static const _chunk = 48 * 1024;

  Future<void> _sendStrandImage(String cid, String id) async {
    final c = node.contacts[cid];
    if (c == null || !c.known || c.blocked || !node.strandsOf('').any((s) => s.id == id)) return;
    if (!_direct(cid)) {
      _photosLater.add(cid);
      return;
    }
    final image = await node.strandImage('', id);
    if (image == null) return;
    final data = b64(image);
    final n = (data.length + _chunk - 1) ~/ _chunk;
    for (var i = 0; i < n; i++) {
      final part = data.substring(i * _chunk, min(data.length, (i + 1) * _chunk));
      if (!link.sendData(cid, {'k': 'strand-part', 'id': id, 'i': i, 'n': n, 'd': part})) return;
    }
  }

  Future<void> _onStrandPart(String cid, Map<String, dynamic> m) async {
    final id = m['id'], i = m['i'], n = m['n'], d = m['d'];
    if (id is! String || i is! int || n is! int || d is! String) return;
    if (n < 1 || n > 64 || i < 0 || i >= n || d.length > _chunk) return;
    // Only for a photo strand this contact listed, and only a few at a time.
    if (!node.strandsOf(cid).any((s) => s.id == id && s.kind == 'photo')) return;
    final key = '$cid/$id';
    if (!_parts.containsKey(key) && _parts.length >= 16) _parts.remove(_parts.keys.first);
    final parts = _parts[key] ??= List<String?>.filled(n, null);
    if (parts.length != n) return;
    parts[i] = d;
    if (parts.any((p) => p == null)) return;
    _parts.remove(key);
    try {
      await node.onStrandImage(cid, id, unb64(parts.join()));
    } catch (_) {}
  }

  Future<void> _onData(String cid, Map<String, dynamic> m) async {
    switch (m['k']) {
      case 'media-get' || 'media-part' || 'media-missing' || 'media-busy':
        await media.handle(cid, m);
      case 'groups' || 'group-ids' || 'group-pass' || 'group-photo-get' || 'group-photo':
        await node.onGroupData(cid, m);
      case 'profile':
        final changed = m['media'] == 1 ? _legacy.remove(cid) : _legacy.add(cid);
        if (changed) notifyListeners();
        await node.setGroups(cid, m['groups'] == 1);
        final n = m['n'], pv = m['pv'];
        if (n is String && pv is String && await node.onProfile(cid, n, pv)) {
          link.sendData(cid, {'k': 'photo-get'});
        }
      case 'photo-get':
        final photo = node.myPhoto;
        if (photo != null && !(node.contacts[cid]?.blocked ?? true)) {
          link.sendData(cid, {'k': 'photo', 'pv': node.myPhotoV, 'media': 1, 'p': b64(photo)});
        }
      case 'photo':
        final pv = m['pv'], p = m['p'];
        if (pv is String && p is String && p.length < 400 * 1024) {
          try {
            await node.onPhoto(cid, pv, unb64(p));
          } catch (_) {}
        }
      case 'strands':
        for (final id in await node.onStrands(cid, m['l'])) {
          link.sendData(cid, {'k': 'strand-get', 'id': id});
        }
      case 'strand-get':
        if (m['id'] is String) await _sendStrandImage(cid, m['id'] as String);
      case 'strand-part':
        await _onStrandPart(cid, m);
    }
  }

  // ------------------------------------------------------------------ calls

  /// The call going on, ringing or being made; null for none.
  ValueNotifier<AnyCall?> get call => link.calls.current;

  /// Starts a call. Returns an error message to show, or null.
  Future<String?> startCall(String cid, {required bool video}) async {
    final name = node.contacts[cid]?.name ?? 'them';
    switch (await link.call(cid, video: video)) {
      case null:
        return null;
      case CallProblem.inCall:
        return 'You are already in a call.';
      case CallProblem.noMicrophone:
        return 'Skibo needs microphone${video ? ' and camera' : ''} access for calls.';
      case CallProblem.unreachable:
        await node.logCall(cid, out: true, video: video, result: CallResult.failed);
        unawaited(node.sendMissedNote(cid, video: video));
        return "Couldn't reach $name. They'll see a missed call.";
      case CallProblem.helperBusy:
        unawaited(node.sendMissedNote(cid, video: video));
        return "The phone that connects you and $name can't carry a call right now. They'll see a missed call.";
    }
  }

  /// Calls the whole group, or comes into its call. [video]: with my camera on.
  /// Returns what to show, or null.
  Future<String?> startGroupCall(String gid, {required bool video}) async =>
      switch (await link.rooms.start(gid, video: video)) {
        null => null,
        CallProblem.inCall => 'You are already in a call.',
        CallProblem.noMicrophone => 'Skibo needs microphone access for calls.',
        _ => 'Nobody else is in this group yet.',
      };

  /// Who is in the group's call right now, besides me.
  List<String> inGroupCall(String gid) => link.rooms.inside(gid);

  /// Whether that call is one with cameras.
  bool groupCallHasVideo(String gid) => link.rooms.isVideo(gid);

  /// Whether there is room for my camera in the group's call.
  bool canFilm(String gid) => inGroupCall(gid).length < Rooms.cameras;

  /// Whether the group's call button can do anything: someone can be reached.
  bool canCallGroup(String gid) => inGroupCall(gid).isNotEmpty || node.callable(gid).any((id) => status(id).canCall);

  /// Asks someone to come into the group call I am in.
  void ringInGroup(String cid) => link.rooms.ring(cid);

  /// Watches who is speaking in a group call.
  void listen(bool on) => link.rooms.listen(on);

  bool get _inGroup => call.value is RoomCall;
  Future<void> accept({required bool withVideo}) =>
      _inGroup ? link.rooms.accept(camera: withVideo) : link.calls.accept(withVideo: withVideo);

  /// A video call rings: this phone's own camera behind it, nothing sent.
  Future<void> preview() => _inGroup ? link.rooms.preview() : link.calls.preview();
  Future<void> stopPreview() => _inGroup ? link.rooms.stopPreview() : link.calls.stopPreview();
  Future<void> decline() => _inGroup ? link.rooms.decline() : link.calls.decline();
  Future<void> hangup() => _inGroup ? link.rooms.leave() : link.calls.hangup();
  void toggleMute() => _inGroup ? link.rooms.toggleMute() : link.calls.toggleMute();
  void toggleCamera() => _inGroup ? link.rooms.toggleCamera() : link.calls.toggleCamera();
  Future<void> switchCamera() => _inGroup ? link.rooms.switchCamera() : link.calls.switchCamera();
  Future<void> toggleSpeaker() => _inGroup ? link.rooms.toggleSpeaker() : link.calls.toggleSpeaker();
}
