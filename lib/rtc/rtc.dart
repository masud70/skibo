import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../core/bytes.dart';
import '../core/node.dart';

enum LinkState { offline, connecting, online, unreachable }

class _Conn {
  final String sid;
  final bool outgoing;
  final RTCPeerConnection pc;
  RTCDataChannel? dc;
  Timer? timer;
  Timer? retry, disconnected, lateIce;
  String? advertised;
  final remoteCandidates = <String>{};
  bool remoteReady = false;
  int sends = 0;
  bool answered = false;
  String? sdp; // our offer or answer, to ring again if it got lost
  DateTime? sentAt;
  _Conn(this.sid, this.outgoing, this.pc);
}

class CallSession extends ChangeNotifier {
  final String cid;
  final String id;
  final bool video;
  final bool outgoing;
  String phase; // calling | ringing | connecting | active | ended
  RTCPeerConnection? pc;
  MediaStream? local;
  MediaStream? remote;
  final localR = RTCVideoRenderer();
  final remoteR = RTCVideoRenderer();
  bool muted = false, camOff = false, speaker = false, remoteSet = false;

  /// The other phone turned its camera off: show who it is, not black video.
  bool peerCamOff = false;
  String path = '';
  DateTime? started;
  String? offerSdp;
  Timer? ringTimer;

  /// This side said no to the incoming call (it is not a missed call).
  bool declined = false;
  final pendingIce = <RTCIceCandidate>[];

  CallSession(this.cid, this.id, this.video, this.outgoing, this.phase);

  void set(String p) {
    phase = p;
    notifyListeners();
  }

  void changed() => notifyListeners();
}

/// Direct links between phones. Every connection starts with a sealed offer
/// rung on the contact's doorbell; there is no signaling server and no relay.
class Rtc extends ChangeNotifier {
  final SkiboNode node;
  final Future<RTCPeerConnection> Function(Map<String, dynamic>) _createPeer;
  final _conns = <String, _Conn>{};
  final _opening = <String, String>{};
  final _retired = <String>{};
  final _states = <String, LinkState>{};
  final call = ValueNotifier<CallSession?>(null);
  final _attempts = <String, int>{};
  final _nextTry = <String, DateTime>{};
  final _backoff = <String, int>{};
  final _reachAt = <String, DateTime>{};
  Timer? _retry, _initial;
  bool _disposed = false;

  /// Whether this contact's calls may ring here (the privacy settings).
  /// A call that may not is logged as silenced and left unanswered.
  bool Function(String cid) callAllowed = (_) => true;

  /// Photo strands arriving in parts, by contact and strand.
  final _parts = <String, List<String?>>{};

  /// "Seen" for strands, waiting for a link to their owner.
  final _unsentSeen = <String, Set<String>>{};
  late final StreamSubscription<KEvent> _events;

  Rtc(this.node, {Future<RTCPeerConnection> Function(Map<String, dynamic>)? createPeer})
      : _createPeer = createPeer ?? createPeerConnection {
    _events = node.events.listen(_onEvent);
  }

  LinkState stateOf(String cid) => _states[cid] ?? LinkState.offline;
  bool isOnline(String cid) => stateOf(cid) == LinkState.online;

  void _set(String cid, LinkState s) {
    if (_disposed) return;
    _states[cid] = s;
    notifyListeners();
  }

  void start() {
    unawaited(_warmUp());
    _initial = Timer(const Duration(seconds: 2), () {
      for (final cid in node.contacts.keys) {
        connect(cid);
      }
    });
    _retry = Timer.periodic(const Duration(seconds: 15), (_) => _tick());
  }

  /// While Skibo is open, keep trying contacts that are not linked, waiting
  /// longer after each round that fails (30 s, 1 min, 2 min ... up to 10 min).
  /// In between, knock: a knock costs one small packet, and the moment one
  /// gets through (see [SkiboNode.knock]) the link is tried again at once.
  void _tick() {
    unawaited(refreshAddresses());
    final now = DateTime.now();
    for (final cid in node.contacts.keys) {
      final s = stateOf(cid);
      if (s == LinkState.online) continue;
      final next = _nextTry[cid];
      if (s == LinkState.connecting || (next != null && now.isBefore(next))) {
        unawaited(node.knock(cid));
      } else {
        connect(cid);
      }
    }
  }

  /// Keep the next network's addresses up to date while this one still
  /// works. A secondary cellular interface can change without a default
  /// network event. Only transmit when the list changes, on the direct link.
  Future<void> refreshAddresses() async {
    if (!node.started || !_conns.keys.any(isOnline)) return;
    final addresses = await node.dht.advertised();
    final stamp = addresses.join(' ');
    for (final entry in _conns.entries) {
      final c = entry.value;
      if (isOnline(entry.key) && c.advertised != stamp &&
          _sendDc(entry.key, {'k': 'addresses', 'na': addresses})) {
        c.advertised = stamp;
      }
    }
  }

  /// The contact was just heard from (a knock either way), so a path is
  /// open right now: use it before it closes.
  void _onReach(String cid) {
    if (isOnline(cid)) return;
    final c = _conns[cid];
    if (c != null && stateOf(cid) == LinkState.connecting) {
      // An attempt is under way, but what we rang may have gone out while
      // there was no path. Ring it again through the one just opened.
      final since = DateTime.now().difference(c.sentAt ?? DateTime.now());
      if (c.sdp != null && !c.answered && since.inSeconds >= 3) unawaited(_resend(cid, c));
      return;
    }
    // Knocks can get through where a link still can't; then this waits a
    // minute, and the usual backoff applies to everything else.
    final last = _reachAt[cid];
    if (last != null && DateTime.now().difference(last) < const Duration(minutes: 1)) return;
    _reachAt[cid] = DateTime.now();
    if (c != null) _drop(cid, c, LinkState.offline);
    if (stateOf(cid) == LinkState.unreachable) _set(cid, LinkState.offline);
    connect(cid);
  }

  bool _polite(String cid) => compareBytes(node.me!.ed, unb64(cid)) < 0;

  /// The phone changed network, or Skibo came back to the foreground. With
  /// [fresh], attempts begun on the old network are dropped: their offers
  /// carry dead addresses and may never have reached anyone.
  void kick({bool fresh = false}) {
    unawaited(refreshAddresses());
    for (final cid in node.contacts.keys) {
      _nextTry.remove(cid);
      _backoff.remove(cid);
      if (fresh) _reachAt.remove(cid);
      if (isOnline(cid)) {
        if (fresh) unawaited(node.knock(cid));
        continue;
      }
      final c = _conns[cid];
      if (fresh && c != null) _drop(cid, c, LinkState.offline);
      connect(cid);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _events.cancel();
    _initial?.cancel();
    _retry?.cancel();
    _opening.clear();
    for (final e in _conns.entries.toList()) {
      _drop(e.key, e.value, LinkState.offline);
    }
    super.dispose();
  }

  /// Allow all direct ICE candidates. Only Skibo devices provide STUN.
  Map<String, dynamic> get _linkConfig => {
        'iceServers': node.iceServers(),
        'sdpSemantics': 'unified-plan',
        'tcpCandidatePolicy': 'enabled',
        'candidateNetworkPolicy': 'all',
        'maxIPv6Networks': 6,
      };

  /// Calls trickle candidates over the link, so they keep gathering as
  /// networks change (Wi-Fi to mobile data, for example).
  Map<String, dynamic> get _callConfig => {
        ..._linkConfig,
        'continualGatheringPolicy': 'gather_continually',
      };

  static const _dataOnly = {
    'mandatory': {'OfferToReceiveAudio': false, 'OfferToReceiveVideo': false},
    'optional': [],
  };

  /// Android's WebRTC learns the phone's networks only after its first peer
  /// connection starts. Until then it sees just loopback, and the first link
  /// after launch would go out with no usable address. Starting one early fixes it.
  Future<void> _warmUp() async {
    try {
      final pc = await _createPeer(_linkConfig);
      await pc.createDataChannel('warm', RTCDataChannelInit());
      await pc.setLocalDescription(await pc.createOffer(_dataOnly));
      await Future<void>.delayed(const Duration(seconds: 4));
      await pc.close();
    } catch (_) {}
  }

  /// Waits until the description holds at least one candidate another phone
  /// could actually reach, then a short while longer for the rest.
  Future<void> _gathering(String cid, _Conn conn) {
    final pc = conn.pc;
    final done = Completer<void>();
    var usable = false, complete = false;
    void finish() {
      if (!done.isCompleted) done.complete();
    }

    pc.onIceCandidate = (c) {
      final f = (c.candidate ?? '').split(' ');
      // candidate:<foundation> <component> <udp> <priority> <ip> <port> typ <type>
      if (f.length > 5 && !f[4].startsWith('127.') && f[4] != '::1') {
        usable = true;
        if (complete) finish();
        // A public STUN candidate may arrive after the first local offer.
        // Batch late candidates in a fresh snapshot of the same session.
        if (conn.sdp != null && !isOnline(cid)) {
          conn.lateIce?.cancel();
          conn.lateIce = Timer(const Duration(milliseconds: 250), () => _resend(cid, conn));
        }
      }
    };
    pc.onIceGatheringState = (s) {
      if (s == RTCIceGatheringState.RTCIceGatheringStateComplete) {
        complete = true;
        if (usable) finish();
      }
    };
    Timer(const Duration(milliseconds: 2500), () {
      if (usable) finish();
    });
    return done.future.timeout(const Duration(seconds: 8), onTimeout: () {});
  }

  /// One failed attempt is often just bad timing (a network still coming up,
  /// or the other phone busy); try once more before telling the user.
  void _failed(String cid, _Conn conn) {
    _drop(cid, conn, LinkState.unreachable);
    final n = (_attempts[cid] ?? 0) + 1;
    _attempts[cid] = n;
    if (n < 2) {
      // Keep the periodic retry out of the way until this second try runs.
      _nextTry[cid] = DateTime.now().add(const Duration(seconds: 10));
      Timer(Duration(seconds: _polite(cid) ? 2 : 5), () {
        if (stateOf(cid) == LinkState.unreachable) {
          _set(cid, LinkState.offline);
          connect(cid, retry: true);
        }
      });
    } else {
      final wait = min(600, (_backoff[cid] ?? 15) * 2);
      _backoff[cid] = wait;
      _nextTry[cid] = DateTime.now().add(Duration(seconds: wait));
    }
  }

  /// A DHT write confirms storage, not delivery. Repeat a bounded number of
  /// times even if a peer accepted the first copy. Do not block a call on a
  /// full lookup through stale peers when the direct copy already got through.
  Future<void> _resend(String cid, _Conn conn) async {
    if (_conns[cid] != conn || isOnline(cid)) return;
    String? sdp;
    try {
      sdp = (await conn.pc.getLocalDescription())?.sdp;
    } catch (_) {
      // The old connection may be closing while the platform call runs.
      if (_conns[cid] != conn) return;
      sdp = conn.sdp;
    }
    if (_conns[cid] != conn || isOnline(cid) || sdp == null) return;
    conn.sdp = sdp;
    conn.sentAt = DateTime.now();
    conn.retry?.cancel();
    if (++conn.sends < 4 && !conn.answered) {
      conn.retry = Timer(Duration(seconds: 3 + conn.sends * 2), () {
        if (_conns[cid] == conn && !conn.answered && !isOnline(cid)) _resend(cid, conn);
      });
    }
    unawaited(node.sendRing(cid, conn.outgoing ? 'offer' : 'answer',
        {'sid': conn.sid, 'sdp': sdp}));
  }

  void _onEvent(KEvent e) {
    switch (e.type) {
      case 'me':
        for (final cid in _linked) {
          _sendProfile(cid);
        }
        return;
      case 'strands-mine':
        for (final cid in _linked) {
          _sendStrands(cid);
        }
        return;
    }
    final cid = e.cid;
    if (cid == null) return;
    switch (e.type) {
      case 'blocked':
        disconnect(cid);
      case 'unblocked':
        connect(cid);
      case 'accepted':
        _sendStrands(cid);
      case 'deliver':
        final env = e.data as Map<String, dynamic>;
        if (_sendDc(cid, {'k': 'msg', 'env': env})) node.markSent(cid, env['id'] as String);
      case 'offer':
        final d = e.data as Map;
        _onOffer(cid, d['sid'] as String, d['sdp'] as String);
      case 'answer':
        final d = e.data as Map;
        _onAnswer(cid, d['sid'] as String, d['sdp'] as String);
      case 'contact-added':
        connect(cid);
      case 'reconnect':
        final c = _conns[cid];
        if (c != null && !isOnline(cid)) _drop(cid, c, LinkState.offline);
        connect(cid);
      case 'reach':
        _onReach(cid);
    }
  }

  // --------------------------------------------------------------- the link

  /// Opens a direct link to a contact by ringing their doorbell with an offer.
  Future<void> connect(String cid, {bool retry = false}) async {
    final contact = node.contacts[cid];
    if (_disposed || contact == null || contact.blocked || !node.started) return;
    final s = stateOf(cid);
    if (s == LinkState.online || s == LinkState.connecting) return;
    if (!retry) _attempts[cid] = 0;
    _set(cid, LinkState.connecting);
    // Opens our router for their answer while the offer is being prepared.
    unawaited(node.knock(cid));
    final sid = _opening[cid] = newId(8);
    try {
      final pc = await _createPeer(_linkConfig);
      if (_opening[cid] != sid) {
        await pc.close();
        return;
      }
      final conn = _Conn(sid, true, pc);
      _conns[cid] = conn;
      _wirePc(cid, conn);
      final dc = await pc.createDataChannel('skibo', RTCDataChannelInit()..ordered = true);
      _wireDc(cid, conn, dc);
      final gathered = _gathering(cid, conn);
      await pc.setLocalDescription(await pc.createOffer(_dataOnly));
      await gathered;
      if (_conns[cid] != conn) return;
      conn.timer = Timer(const Duration(seconds: 25), () {
        if (_conns[cid] == conn && !isOnline(cid)) _failed(cid, conn);
      });
      await _resend(cid, conn);
    } catch (e) {
      if (_opening[cid] != sid) return;
      node.log?.call('connect failed: $e');
      _setupFailed(cid);
    }
  }

  void _setupFailed(String cid) {
    final c = _conns[cid];
    if (c == null) {
      _opening.remove(cid);
      _set(cid, LinkState.unreachable);
    } else {
      _failed(cid, c);
    }
  }

  // The link has exactly one media section (the data channel). Same-session
  // snapshots can arrive in any order. Install each additional candidate once.
  Iterable<String> _candidates(String sdp) => const LineSplitter().convert(sdp)
      .where((l) => l.startsWith('a=candidate:')).map((l) => l.substring(2));

  Future<void> _addCandidates(_Conn c, String sdp) async {
    if (!c.remoteReady) return;
    final mid = RegExp(r'^a=mid:(\S+)', multiLine: true).firstMatch(sdp)?.group(1);
    for (final line in _candidates(sdp)) {
      if (!c.remoteCandidates.add(line)) continue;
      try {
        await c.pc.addCandidate(RTCIceCandidate(line, mid, 0));
      } catch (_) {
        c.remoteCandidates.remove(line);
      }
    }
  }

  Future<void> _onOffer(String cid, String sid, String sdp) async {
    if (_retired.contains('$cid/$sid') || node.contacts[cid]?.blocked == true) return;
    final old = _conns[cid];
    if (old == null && _opening.containsKey(cid) &&
        (_opening[cid] == sid || !_polite(cid))) {
      return;
    }
    if (old != null) {
      if (old.sid == sid) {
        if (!old.outgoing && !isOnline(cid)) {
          await _addCandidates(old, sdp);
          if (old.sentAt != null && DateTime.now().difference(old.sentAt!).inSeconds >= 2) {
            unawaited(_resend(cid, old));
          }
        }
        return;
      }
      // Both rang at once: the side with the smaller key yields.
      if (old.outgoing && stateOf(cid) == LinkState.connecting && !_polite(cid)) {
        _retire(cid, sid);
        // Keep ours, but make sure they have it: it may have gone out before
        // this phone had any peers, and then they would wait for it forever.
        final since = DateTime.now().difference(old.sentAt ?? DateTime(0));
        if (old.sdp != null && !old.answered && since.inSeconds >= 3) unawaited(_resend(cid, old));
        return;
      }
      _drop(cid, old, LinkState.offline);
    }
    _set(cid, LinkState.connecting);
    _opening[cid] = sid;
    try {
      final pc = await _createPeer(_linkConfig);
      if (_opening[cid] != sid) {
        await pc.close();
        return;
      }
      final conn = _Conn(sid, false, pc);
      _conns[cid] = conn;
      _wirePc(cid, conn);
      pc.onDataChannel = (dc) => _wireDc(cid, conn, dc);
      await pc.setRemoteDescription(RTCSessionDescription(sdp, 'offer'));
      conn.remoteCandidates.addAll(_candidates(sdp));
      conn.remoteReady = true;
      final gathered = _gathering(cid, conn);
      await pc.setLocalDescription(await pc.createAnswer());
      await gathered;
      if (_conns[cid] != conn || isOnline(cid)) return;
      conn.timer = Timer(const Duration(seconds: 25), () {
        if (_conns[cid] == conn && !isOnline(cid)) _failed(cid, conn);
      });
      await _resend(cid, conn);
    } catch (e) {
      if (_opening[cid] != sid) return;
      node.log?.call('answer failed: $e');
      _setupFailed(cid);
    }
  }

  Future<void> _onAnswer(String cid, String sid, String sdp) async {
    final conn = _conns[cid];
    if (conn == null || conn.sid != sid || !conn.outgoing || isOnline(cid)) return;
    if (conn.answered) return _addCandidates(conn, sdp);
    conn.answered = true;
    try {
      await conn.pc.setRemoteDescription(RTCSessionDescription(sdp, 'answer'));
      conn.remoteCandidates.addAll(_candidates(sdp));
      conn.remoteReady = true;
    } catch (e) {
      conn.answered = false;
      node.log?.call('bad answer: $e');
    }
  }

  void _wirePc(String cid, _Conn conn) {
    conn.pc.onConnectionState = (s) {
      if (_conns[cid] != conn) return;
      conn.disconnected?.cancel();
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected && isOnline(cid)) {
        conn.disconnected = Timer(const Duration(seconds: 5), () {
          if (_conns[cid] != conn) return;
          _drop(cid, conn, LinkState.offline);
          connect(cid);
        });
      }
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          s == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
        if (isOnline(cid)) {
          // A working link died (often a switch between Wi-Fi and mobile
          // data): the other phone was just there, so try again right away.
          _drop(cid, conn, LinkState.offline);
          Timer(Duration(seconds: _polite(cid) ? 2 : 5), () => connect(cid));
        } else {
          _failed(cid, conn);
        }
      }
    };
  }

  void _wireDc(String cid, _Conn conn, RTCDataChannel dc) {
    conn.dc = dc;
    dc.onDataChannelState = (s) {
      if (_conns[cid] != conn) return;
      if (s == RTCDataChannelState.RTCDataChannelOpen) {
        conn.timer?.cancel();
        conn.retry?.cancel();
        conn.lateIce?.cancel();
        _attempts[cid] = 0;
        _backoff.remove(cid);
        _nextTry.remove(cid);
        _reachAt.remove(cid);
        _set(cid, LinkState.online);
        unawaited(refreshAddresses());
        for (final env in node.pending(cid)) {
          if (_sendDc(cid, {'k': 'msg', 'env': env})) node.markSent(cid, env['id'] as String);
        }
        _sendProfile(cid);
        _sendStrands(cid);
        for (final id in _unsentSeen.remove(cid) ?? const <String>{}) {
          _sendDc(cid, {'k': 'strand-seen', 'id': id});
        }
      } else if (s == RTCDataChannelState.RTCDataChannelClosed) {
        _drop(cid, conn, LinkState.offline);
      }
    };
    dc.onMessage = (m) {
      if (_conns[cid] == conn) _onDc(cid, m.text);
    };
  }

  void _retire(String cid, String sid) {
    _retired.add('$cid/$sid');
    if (_retired.length > 512) _retired.remove(_retired.first);
  }

  /// Contacts with an open link now.
  Iterable<String> get _linked => _conns.keys.where(isOnline).toList();

  /// Closes the link to a contact (one just blocked) and does not reopen it.
  void disconnect(String cid) {
    final c = _conns[cid];
    _opening.remove(cid);
    if (c != null) _drop(cid, c, LinkState.offline);
    _set(cid, LinkState.offline);
  }

  // ------------------------------------------------- profile and strands

  /// Who I am now: my name and my photo's version. A contact whose phone
  /// holds another version asks for the photo.
  void _sendProfile(String cid) {
    final me = node.me;
    if (me != null) _sendDc(cid, {'k': 'profile', 'n': me.name, 'pv': node.myPhotoV});
  }

  /// My live strands, to contacts I chose. The list is complete: a strand
  /// missing from it was deleted.
  void _sendStrands(String cid) {
    final c = node.contacts[cid];
    if (c != null && c.known && !c.blocked) _sendDc(cid, {'k': 'strands', 'l': node.strandList()});
  }

  /// Tells a contact I saw their strand, now or when next linked.
  void strandSeen(String cid, String id) {
    if (!_sendDc(cid, {'k': 'strand-seen', 'id': id})) (_unsentSeen[cid] ??= {}).add(id);
  }

  /// Data channel messages stay well under the size every phone accepts.
  static const _chunk = 48 * 1024;

  Future<void> _sendStrandImage(String cid, String id) async {
    final c = node.contacts[cid];
    if (c == null || !c.known || c.blocked || !node.strandsOf('').any((s) => s.id == id)) return;
    final image = await node.strandImage('', id);
    if (image == null) return;
    final data = b64(image);
    final n = (data.length + _chunk - 1) ~/ _chunk;
    for (var i = 0; i < n; i++) {
      final part = data.substring(i * _chunk, min(data.length, (i + 1) * _chunk));
      if (!_sendDc(cid, {'k': 'strand-part', 'id': id, 'i': i, 'n': n, 'd': part})) return;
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

  void _drop(String cid, _Conn conn, LinkState state) {
    conn.timer?.cancel();
    conn.retry?.cancel();
    conn.disconnected?.cancel();
    conn.lateIce?.cancel();
    _retire(cid, conn.sid);
    if (_conns[cid] != conn) return;
    _conns.remove(cid);
    _opening.remove(cid);
    try {
      conn.dc?.close();
      conn.pc.close();
    } catch (_) {}
    _set(cid, state);
  }

  bool _sendDc(String cid, Map<String, dynamic> m) {
    final c = _conns[cid];
    final dc = c?.dc;
    if (c == null || dc == null || dc.state != RTCDataChannelState.RTCDataChannelOpen) return false;
    dc.send(RTCDataChannelMessage(jsonEncode(m))).catchError((Object error) {
      // The radio can disappear between checking the state and sending.
      // Reopen the link so the next channel drains the pending outbox.
      if (_conns[cid] != c) return;
      _drop(cid, c, LinkState.offline);
      unawaited(connect(cid));
    });
    return true;
  }

  Future<void> _onDc(String cid, String text) async {
    final Map<String, dynamic> m;
    try {
      m = jsonDecode(text) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    switch (m['k']) {
      case 'addresses':
        final a = m['na'];
        if (a is List) await node.rememberAddresses(cid, a.whereType<String>());
      case 'msg':
        final id = await node.receive(cid, Map<String, dynamic>.from(m['env'] as Map));
        if (id != null) _sendDc(cid, {'k': 'ack', 'id': id});
      case 'ack':
        await node.ack(cid, m['id'] as String);
      case 'call-offer':
        await _onCallOffer(cid, m);
      case 'call-answer':
        await _onCallAnswer(cid, m);
      case 'call-ice':
        await _onCallIce(cid, m);
      case 'call-end':
        await _onCallEnd(cid, m);
      case 'call-cam':
        final s = call.value;
        if (s != null && s.id == m['id']) {
          s.peerCamOff = m['off'] == true;
          s.changed();
        }
      case 'profile':
        final n = m['n'], pv = m['pv'];
        if (n is String && pv is String && await node.onProfile(cid, n, pv)) {
          _sendDc(cid, {'k': 'photo-get'});
        }
      case 'photo-get':
        final photo = node.myPhoto;
        if (photo != null && !(node.contacts[cid]?.blocked ?? true)) {
          _sendDc(cid, {'k': 'photo', 'pv': node.myPhotoV, 'p': b64(photo)});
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
          _sendDc(cid, {'k': 'strand-get', 'id': id});
        }
      case 'strand-get':
        if (m['id'] is String) await _sendStrandImage(cid, m['id'] as String);
      case 'strand-part':
        await _onStrandPart(cid, m);
      case 'strand-seen':
        if (m['id'] is String) await node.onStrandSeen(cid, m['id'] as String);
    }
  }

  Future<bool> _waitOnline(String cid, Duration d) async {
    final end = DateTime.now().add(d);
    while (DateTime.now().isBefore(end)) {
      if (isOnline(cid)) return true;
      if (stateOf(cid) == LinkState.unreachable) return false;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    return isOnline(cid);
  }

  // ------------------------------------------------------------------ calls

  /// Starts a call. Returns an error message to show, or null.
  Future<String?> startCall(String cid, {required bool video}) async {
    if (call.value != null) return 'You are already in a call.';
    final name = node.contacts[cid]?.name ?? 'them';
    if (!isOnline(cid)) {
      if (stateOf(cid) == LinkState.unreachable) _set(cid, LinkState.offline);
      await connect(cid);
      if (!await _waitOnline(cid, const Duration(seconds: 20))) {
        await node.logCall(cid, out: true, video: video, result: CallResult.failed);
        unawaited(node.sendMissedNote(cid, video: video));
        return "Couldn't reach $name directly from this network. They'll see a missed call.";
      }
    }
    final s = CallSession(cid, newId(8), video, true, 'calling');
    call.value = s;
    try {
      await s.localR.initialize();
      await s.remoteR.initialize();
      s.local = await navigator.mediaDevices.getUserMedia(
          {'audio': true, 'video': video ? {'facingMode': 'user'} : false});
    } catch (e) {
      await _endCall(s, CallResult.failed);
      return 'Skibo needs microphone${video ? ' and camera' : ''} access for calls.';
    }
    s.localR.srcObject = s.local;
    final pc = s.pc = await _createPeer(_callConfig);
    _wireCall(s);
    for (final t in s.local!.getTracks()) {
      await pc.addTrack(t, s.local!);
    }
    final offer = await pc.createOffer();
    await pc.setLocalDescription(offer);
    _sendDc(cid, {'k': 'call-offer', 'id': s.id, 'sdp': offer.sdp, 'video': video});
    s.speaker = video;
    unawaited(Helper.setSpeakerphoneOn(video));
    s.ringTimer = Timer(const Duration(seconds: 40), () {
      if (s.phase == 'calling') hangup(timedOut: true);
    });
    s.changed();
    return null;
  }

  void _wireCall(CallSession s) {
    final pc = s.pc!;
    pc.onIceCandidate = (c) {
      if (c.candidate == null) return;
      _sendDc(s.cid, {'k': 'call-ice', 'id': s.id, 'c': c.candidate, 'm': c.sdpMid, 'i': c.sdpMLineIndex});
    };
    pc.onTrack = (e) {
      if (e.streams.isEmpty) return;
      s.remote = e.streams.first;
      s.remoteR.srcObject = s.remote;
      s.changed();
    };
    pc.onConnectionState = (st) {
      if (st == RTCPeerConnectionState.RTCPeerConnectionStateConnected && s.phase != 'active') {
        s.started = DateTime.now();
        s.set('active');
        _readPath(s);
        // WebRTC may move to a better pair once checks finish; read it again.
        for (final t in const [3, 10]) {
          Timer(Duration(seconds: t), () {
            if (call.value == s && s.phase == 'active') _readPath(s);
          });
        }
      } else if (st == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        _endCall(s, s.started == null ? CallResult.failed : null);
      }
    };
  }

  Future<void> _onCallOffer(String cid, Map<String, dynamic> m) async {
    if (call.value != null) {
      _sendDc(cid, {'k': 'call-end', 'id': m['id'], 'r': 'busy'});
      return;
    }
    if (!callAllowed(cid)) {
      // No ring and no answer: to the caller it rings out.
      await node.logCall(cid, out: false, video: m['video'] == true, result: CallResult.silenced);
      return;
    }
    final s = CallSession(cid, m['id'] as String, m['video'] == true, false, 'ringing')
      ..offerSdp = m['sdp'] as String;
    call.value = s;
    await s.localR.initialize();
    await s.remoteR.initialize();
    // The phone itself rings (see AppState). The caller gives up after 40 s
    // and says so; stop a little later in case that word never arrives.
    s.ringTimer = Timer(const Duration(seconds: 45), () {
      if (s.phase == 'ringing') _endCall(s, CallResult.missed);
    });
  }

  Future<void> accept({required bool withVideo}) async {
    final s = call.value;
    if (s == null || s.phase != 'ringing') return;
    s.ringTimer?.cancel();
    s.set('connecting');
    try {
      s.local = await navigator.mediaDevices.getUserMedia(
          {'audio': true, 'video': s.video && withVideo ? {'facingMode': 'user'} : false});
    } catch (_) {
      _sendDc(s.cid, {'k': 'call-end', 'id': s.id, 'r': 'declined'});
      await _endCall(s, CallResult.failed);
      return;
    }
    s.localR.srcObject = s.local;
    s.camOff = s.video && !withVideo;
    s.changed();
    final pc = s.pc = await _createPeer(_callConfig);
    _wireCall(s);
    for (final t in s.local!.getTracks()) {
      await pc.addTrack(t, s.local!);
    }
    await pc.setRemoteDescription(RTCSessionDescription(s.offerSdp, 'offer'));
    s.remoteSet = true;
    final ans = await pc.createAnswer();
    await pc.setLocalDescription(ans);
    _sendDc(s.cid, {'k': 'call-answer', 'id': s.id, 'sdp': ans.sdp});
    if (s.camOff) _sendDc(s.cid, {'k': 'call-cam', 'id': s.id, 'off': true});
    for (final c in s.pendingIce) {
      await pc.addCandidate(c);
    }
    s.pendingIce.clear();
    s.speaker = s.video;
    unawaited(Helper.setSpeakerphoneOn(s.video));
  }

  Future<void> decline() async {
    final s = call.value;
    if (s == null) return;
    s.declined = true;
    _sendDc(s.cid, {'k': 'call-end', 'id': s.id, 'r': 'declined'});
    await _endCall(s, CallResult.declined);
  }

  /// Ends the call. [timedOut]: nobody answered in time, as opposed to the
  /// caller giving up.
  Future<void> hangup({bool timedOut = false}) async {
    final s = call.value;
    if (s == null) return;
    final unanswered = s.phase == 'calling';
    _sendDc(s.cid, {'k': 'call-end', 'id': s.id, 'r': unanswered ? 'missed' : 'hangup'});
    await _endCall(s, unanswered ? (timedOut ? CallResult.noAnswer : CallResult.cancelled) : null);
  }

  Future<void> _onCallAnswer(String cid, Map<String, dynamic> m) async {
    final s = call.value;
    if (s == null || s.id != m['id'] || !s.outgoing || s.remoteSet) return;
    s.ringTimer?.cancel();
    s.set('connecting');
    await s.pc!.setRemoteDescription(RTCSessionDescription(m['sdp'] as String, 'answer'));
    s.remoteSet = true;
    for (final c in s.pendingIce) {
      await s.pc!.addCandidate(c);
    }
    s.pendingIce.clear();
  }

  Future<void> _onCallIce(String cid, Map<String, dynamic> m) async {
    final s = call.value;
    if (s == null || s.id != m['id']) return;
    final c = RTCIceCandidate(m['c'] as String?, m['m'] as String?, m['i'] as int?);
    if (s.pc != null && s.remoteSet) {
      await s.pc!.addCandidate(c);
    } else {
      s.pendingIce.add(c);
    }
  }

  Future<void> _onCallEnd(String cid, Map<String, dynamic> m) async {
    final s = call.value;
    if (s == null || s.id != m['id']) return;
    final result = switch (m['r']) {
      'busy' => CallResult.busy,
      'declined' => s.outgoing ? CallResult.declined : CallResult.missed,
      'missed' => CallResult.missed,
      _ => null,
    };
    await _endCall(s, result);
  }

  /// Ends the call and logs it. [result] null: it ended normally, so log the
  /// time talked, or if it never connected, a cancelled or missed call.
  Future<void> _endCall(CallSession s, String? result) async {
    if (s.phase == 'ended') return;
    s.ringTimer?.cancel();
    final start = s.started;
    s.set('ended');
    if (call.value == s) call.value = null;
    try {
      for (final t in s.local?.getTracks() ?? const <MediaStreamTrack>[]) {
        await t.stop();
      }
      await s.local?.dispose();
      await s.pc?.close();
      s.localR.srcObject = null;
      s.remoteR.srcObject = null;
      await s.localR.dispose();
      await s.remoteR.dispose();
    } catch (_) {}
    final secs = start == null ? 0 : DateTime.now().difference(start).inSeconds;
    final r = result ??
        (start != null ? CallResult.ok : (s.outgoing ? CallResult.cancelled : CallResult.missed));
    await node.logCall(s.cid, out: s.outgoing, video: s.video, result: r, secs: r == CallResult.ok ? secs : 0);
  }

  /// Same IPv6 /64 or IPv4 /24.
  static bool _sameNetwork(String a, String b) {
    final x = InternetAddress.tryParse(a), y = InternetAddress.tryParse(b);
    if (x == null || y == null || x.type != y.type) return false;
    final n = x.type == InternetAddressType.IPv6 ? 8 : 3;
    for (var i = 0; i < n; i++) {
      if (x.rawAddress[i] != y.rawAddress[i]) return false;
    }
    return true;
  }

  Future<void> _readPath(CallSession s) async {
    try {
      final stats = await s.pc!.getStats();
      final byId = {for (final r in stats) r.id: r};
      // Prefer the pair the transport actually selected, then a nominated one.
      final selected = {
        for (final r in stats)
          if (r.type == 'transport' && r.values['selectedCandidatePairId'] != null)
            r.values['selectedCandidatePairId'].toString(),
      };
      int rank(StatsReport r) =>
          selected.contains(r.id) ? 0 : (r.values['nominated'] == true ? 1 : 2);
      final pairs = stats.where((r) => r.type == 'candidate-pair').toList()
        ..sort((a, b) => rank(a) - rank(b));
      for (final r in pairs) {
        if (!selected.contains(r.id) && r.values['state'] != 'succeeded') continue;
        final local = byId[r.values['localCandidateId']];
        if (local == null) continue;
        String ipOf(StatsReport? c) => (c?.values['ip'] ?? c?.values['address'] ?? '').toString();
        final ip = ipOf(local);
        final remote = ipOf(byId[r.values['remoteCandidateId']]);
        // Host candidates alone don't mean one network: over IPv6, a phone at
        // home and one on mobile data talk host to host.
        s.path = 'Direct · ${ip.contains(':') ? 'IPv6' : 'IPv4'}'
            '${_sameNetwork(ip, remote) ? ' · same network' : ''}';
        s.changed();
        return;
      }
      s.path = 'Direct';
      s.changed();
    } catch (_) {}
  }

  void toggleMute() {
    final s = call.value;
    if (s == null) return;
    s.muted = !s.muted;
    for (final t in s.local?.getAudioTracks() ?? const <MediaStreamTrack>[]) {
      t.enabled = !s.muted;
    }
    s.changed();
  }

  void toggleCamera() {
    final s = call.value;
    if (s == null) return;
    s.camOff = !s.camOff;
    for (final t in s.local?.getVideoTracks() ?? const <MediaStreamTrack>[]) {
      t.enabled = !s.camOff;
    }
    _sendDc(s.cid, {'k': 'call-cam', 'id': s.id, 'off': s.camOff});
    s.changed();
  }

  Future<void> switchCamera() async {
    final t = call.value?.local?.getVideoTracks();
    if (t != null && t.isNotEmpty) await Helper.switchCamera(t.first);
  }

  Future<void> toggleSpeaker() async {
    final s = call.value;
    if (s == null) return;
    s.speaker = !s.speaker;
    await Helper.setSpeakerphoneOn(s.speaker);
    s.changed();
  }
}
