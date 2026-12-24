import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'bytes.dart';
import 'door.dart';
import 'entrance.dart';
import 'host.dart';
import 'paths.dart';
import 'rings.dart';
import 'times.dart';

typedef PeerMaker = Future<RTCPeerConnection> Function(Map<String, dynamic> config);

/// Which way a WebRTC connection runs.
class Way {
  PathKind? kind;

  /// Through the [Entrance]: then it runs as the best of the [Paths] does.
  bool carried = false;

  /// The last one known, while the paths are being tried again.
  PathKind? was;
}

class _Conn {
  final String sid;
  final bool outgoing;
  RTCPeerConnection? pc;
  RTCDataChannel? dc;
  Timer? timer, retry, lateIce, probe, doubt, idle;
  String? probeId;
  DateTime? asked; // when the number went out
  bool open = false;
  (String, String)? replacement;
  final remoteCandidates = <String>{}, pendingCandidates = <String>{};
  String? mid;
  bool remoteReady = false, answered = false;
  int sends = 0;
  String? sdp; // our offer or answer, to ring again if it got lost
  String? owed; // their number, to send back once the channel is open here too
  DateTime? sentAt;
  Way way = Way();
  _Conn(this.sid, this.outgoing);
}

/// Links: one encrypted WebRTC connection per contact, for messages, data
/// and the signals of calls.
///
/// A link is only started once a path to the contact was tried ([Paths]), and
/// counts only when a number sent over it came back.
class Links {
  final LinkHost host;
  final Rings rings;
  final Paths paths;
  final Entrance entrance;
  final LinkTimes t;
  final PeerMaker _create;
  final _conns = <String, _Conn>{};
  final _online = <String>{};
  final _retired = <String>{};
  bool _stopped = false;

  /// Whether Android's default network is Wi-Fi or Ethernet. Only then do
  /// links skip mobile data ([config]); with mobile data alone there is
  /// nothing cheaper to prefer, and every network WebRTC sees may be needed.
  bool onWifi = false;

  void Function(String id)? onUp, onDown, onFail;

  /// Nothing was heard over this link for a few seconds. It is being checked.
  void Function(String id)? onQuiet;

  /// The state shown for this contact changed.
  void Function(String id)? onChange;

  /// Everything that is not about the link itself.
  FutureOr<void> Function(String id, Map<String, dynamic> m)? onData;
  void Function(String msg)? log;

  Links({
    required this.host,
    required this.rings,
    required this.paths,
    required this.entrance,
    required this.t,
    PeerMaker? createPeer,
  }) : _create = createPeer ?? nativePeer;

  bool isOnline(String id) => _online.contains(id);

  /// The link is being checked, and the answer takes longer than usual.
  bool inDoubt(String id) {
    final c = _conns[id];
    return c?.asked != null && !t.within(c!.asked, 0.95);
  }

  bool isConnecting(String id) => _conns.containsKey(id) && !isOnline(id);

  /// Contacts with an open link now.
  List<String> get online => _online.toList();

  /// How the link to them runs.
  PathKind? kindOf(String id) => isOnline(id) ? kindOfWay(id, _conns[id]!.way) : null;

  PathKind? kindOfWay(String id, Way w) {
    final best = paths.likely(id)?.kind;
    return w.was = (w.carried ? best ?? w.kind : w.kind ?? best) ?? w.was;
  }

  /// The side with the smaller key gives way when both offer at once.
  bool polite(String id) => compareBytes(host.identity.ed, unb64(id)) < 0;

  // ----------------------------------------------------------------- WebRTC

  /// Android's WebRTC counts loopback as a network, the cheapest of all. With
  /// the 'low_cost' policy ([config]) it then dropped every network costlier
  /// than Wi-Fi: on mobile data alone, ICE ran on loopback only and no link
  /// came up. Loopback never reaches another phone, so ignore it. The plugin
  /// reads this once, before its first peer connection ([warmUp]).
  static Future<RTCPeerConnection> nativePeer(Map<String, dynamic> config) async {
    await WebRTC.initialize(
      options: {
        'networkIgnoreMask': [AdapterType.adapterTypeLoopback.name],
      },
    );
    return createPeerConnection(config);
  }

  Future<RTCPeerConnection> create(String id) => _create(config(id));

  /// Direct paths only. The "relay" in it is no relay but this phone's own
  /// [Entrance].
  ///
  /// On Wi-Fi ([onWifi]), 'low_cost': links and calls never go over mobile
  /// data, even if Android keeps it up in the background. This relies on
  /// loopback being ignored (see [nativePeer]). A link made on mobile data
  /// moves to Wi-Fi by itself: ICE prefers the cheaper network.
  Map<String, dynamic> config([String? id]) => {
    'iceServers': id == null ? const <Map<String, dynamic>>[] : entrance.servers(id),
    'sdpSemantics': 'unified-plan',
    'tcpCandidatePolicy': 'enabled',
    'candidateNetworkPolicy': onWifi ? 'low_cost' : 'all',
    'maxIPv6Networks': 6,
    // Keep learning Wi-Fi and cellular routes after the channel opens.
    'continualGatheringPolicy': 'gather_continually',
  };

  static const _dataOnly = {
    'mandatory': {'OfferToReceiveAudio': false, 'OfferToReceiveVideo': false},
    'optional': [],
  };

  /// Android's WebRTC learns the phone's networks only after its first peer
  /// connection starts. Until then it sees just loopback, and the first link
  /// after launch would go out with no usable address. Starting one early fixes it.
  Future<void> warmUp() async {
    RTCPeerConnection? pc;
    try {
      pc = await _create(config());
      await pc.createDataChannel('warm', RTCDataChannelInit());
      await pc.setLocalDescription(await pc.createOffer(_dataOnly));
      await Future<void>.delayed(t.s(4));
    } catch (_) {
      // A real contact's connection will also start network discovery.
    } finally {
      if (pc != null) await release(pc);
    }
  }

  /// close() alone leaves the Android observer and its event subscriptions
  /// registered. Repeated reconnects must release them too.
  static Future<void> release(RTCPeerConnection pc) async {
    try {
      await pc.dispose();
    } catch (_) {
      try {
        await pc.close();
      } catch (_) {}
    }
  }

  void stop() {
    _stopped = true;
    for (final e in _conns.entries.toList()) {
      _drop(e.key, e.value);
    }
  }

  // ------------------------------------------------------------- setting up

  /// Starts a link, if there is none yet and a path is open.
  Future<void> connect(String id) async {
    if (_stopped || host.peer(id)?.blocked != false || _conns.containsKey(id) || paths.best(id) == null) return;
    await _negotiate(id, newId(8));
  }

  /// Register the session before the first native await. A handover or a
  /// simultaneous offer can retire it even while createPeer is still running.
  Future<void> _negotiate(String id, String sid, {String? offer}) async {
    final conn = _conns[id] = _Conn(sid, offer == null);
    onChange?.call(id);
    bool current() => _conns[id] == conn;

    // Bound native setup too: a lost platform callback must not keep this
    // contact in "Connecting" forever, ignoring all future retries.
    conn.timer = Timer(t.s(8), () {
      if (current() && !isOnline(id)) _failed(id, conn);
    });
    try {
      final pc = await create(id);
      if (!current()) {
        await release(pc);
        return;
      }
      conn.pc = pc;
      _wirePc(id, conn);
      if (offer == null) {
        final dc = await pc.createDataChannel('skibo', RTCDataChannelInit()..ordered = true);
        if (!current()) return;
        _wireDc(id, conn, dc);
      } else {
        pc.onDataChannel = (dc) => _wireDc(id, conn, dc);
        await _setRemote(conn, offer, 'offer');
        if (!current()) return;
      }
      final gathered = _gathering(id, conn);
      final local = offer == null ? await pc.createOffer(_dataOnly) : await pc.createAnswer();
      if (!current()) return;
      await pc.setLocalDescription(local);
      await gathered;
      if (!current() || conn.open) return;
      conn.sdp = local.sdp;
      await _resend(id, conn);
    } catch (e) {
      if (!current()) return;
      log?.call('link setup failed: $e');
      _failed(id, conn);
    }
  }

  /// Waits for the entrance's candidate: the path was tried, so that one is
  /// all it takes. Without it, a moment for whatever else there is.
  Future<void> _gathering(String id, _Conn conn) {
    final pc = conn.pc!;
    final done = Completer<void>();
    var usable = false, complete = false;
    void finish() {
      if (!done.isCompleted) done.complete();
    }

    pc.onIceCandidate = (c) {
      if (_conns[id] != conn) return;
      final f = (c.candidate ?? '').split(' ');
      // candidate:<foundation> <component> <udp> <priority> <ip> <port> typ <type>
      if (f.length < 6 || f[4].startsWith('127.') || f[4] == '::1') return;
      if (conn.open) {
        _write(id, conn, {'k': 'link-ice', 'c': c.candidate});
        return;
      }
      usable = true;
      if (complete || Entrance.isMadeUp(f[4])) finish();
      // Others may come after the offer went out: send them together, in a
      // fresh snapshot of the same session.
      if (conn.sdp != null) {
        conn.lateIce?.cancel();
        conn.lateIce = Timer(t.s(0.25), () => _resend(id, conn));
      }
    };
    pc.onIceGatheringState = (s) {
      if (s == RTCIceGatheringState.RTCIceGatheringStateComplete) {
        complete = true;
        if (usable) finish();
      }
    };
    Timer(t.s(1), () {
      complete = true;
      if (usable) finish();
    });
    return done.future.timeout(t.s(8), onTimeout: () {});
  }

  void _failed(String id, _Conn conn) {
    if (_conns[id] != conn) return;
    _drop(id, conn);
    onFail?.call(id);
  }

  /// That a device took it does not mean the phone has it. Repeat a bounded
  /// number of times even if a peer accepted the first copy. Do not block a
  /// call on a full lookup through stale peers when the direct copy already
  /// got through.
  Future<void> _resend(String id, _Conn conn) async {
    if (_conns[id] != conn || conn.open) return;
    String? sdp;
    try {
      sdp = (await conn.pc!.getLocalDescription())?.sdp ?? conn.sdp;
    } catch (_) {
      // The old connection may be closing while the platform call runs.
      if (_conns[id] != conn) return;
      sdp = conn.sdp;
    }
    if (_conns[id] != conn || conn.open || sdp == null) return;
    conn.sdp = sdp;
    conn.sentAt = DateTime.now();
    conn.retry?.cancel();
    if (++conn.sends < 4 && !conn.answered) {
      conn.retry = Timer(t.s(1.8), () {
        if (_conns[id] == conn && !conn.answered && !conn.open) unawaited(_resend(id, conn));
      });
    }
    final type = conn.outgoing ? 'offer' : 'answer', body = {'sid': conn.sid, 'sdp': sdp};
    final path = paths.best(id);
    unawaited(path != null ? rings.sendTo(id, path.addr, type, body) : rings.send(id, type, body));
  }

  // The link has exactly one media section (the data channel). Same-session
  // snapshots can arrive in any order. Install each additional candidate once.
  Iterable<String> _candidates(String sdp) =>
      const LineSplitter().convert(sdp).where((l) => l.startsWith('a=candidate:')).map((l) => l.substring(2));

  Future<void> _setRemote(_Conn c, String sdp, String type) async {
    await c.pc!.setRemoteDescription(RTCSessionDescription(sdp, type));
    c.mid = RegExp(r'^a=mid:(\S+)', multiLine: true).firstMatch(sdp)?.group(1);
    c.remoteCandidates.addAll(_candidates(sdp));
    c.remoteReady = true;
    await _addCandidates(c, c.pendingCandidates);
    c.pendingCandidates.clear();
  }

  Future<void> _addCandidates(_Conn c, Iterable<String> lines) async {
    // A more complete snapshot can beat createPeer or setRemoteDescription.
    // Keep its candidates rather than dropping a possibly unique public path.
    if (!c.remoteReady) {
      c.pendingCandidates.addAll(lines);
      return;
    }
    for (final line in lines) {
      if (!c.remoteCandidates.add(line)) continue;
      try {
        await c.pc!.addCandidate(RTCIceCandidate(line, c.mid, 0));
      } catch (_) {
        c.remoteCandidates.remove(line);
      }
    }
  }

  /// They want a link.
  Future<void> onOffer(String id, String sid, String sdp) async {
    if (_stopped || _retired.contains('$id/$sid') || host.peer(id)?.blocked != false) return;
    final old = _conns[id];
    if (old != null) {
      if (old.sid == sid) {
        if (!old.outgoing) {
          await _addCandidates(old, _candidates(sdp));
          if (old.sentAt != null && !t.within(old.sentAt, 1)) unawaited(_resend(id, old));
        }
        return;
      }
      if (isOnline(id)) {
        old.replacement = (sid, sdp);
        _check(id, old);
        return;
      }
      // Both rang at once: the side with the smaller key yields.
      if (old.outgoing && !old.open && !polite(id)) {
        _retire(id, sid);
        // Keep ours, but make sure they have it: it may have gone out before
        // this phone had any peers, and then they would wait for it forever.
        if (old.sdp != null && !old.answered && !t.within(old.sentAt, 1)) unawaited(_resend(id, old));
        return;
      }
      _drop(id, old);
    }
    await _negotiate(id, sid, offer: sdp);
  }

  Future<void> onAnswer(String id, String sid, String sdp) async {
    final conn = _conns[id];
    if (conn == null || conn.sid != sid || !conn.outgoing || conn.pc == null) return;
    if (conn.answered) return _addCandidates(conn, _candidates(sdp));
    conn.answered = true;
    try {
      await _setRemote(conn, sdp, 'answer');
    } catch (e) {
      conn.answered = false;
      log?.call('bad answer: $e');
    }
  }

  /// The contact was just heard from, so a path is open right now: what was
  /// rung before may have gone out while there was none. Ring it again.
  void nudge(String id) {
    final c = _conns[id];
    if (c == null || c.open || c.answered || c.sdp == null || t.within(c.sentAt, 1)) return;
    unawaited(_resend(id, c));
  }

  // ------------------------------------------------------------- once it is up

  void _wirePc(String id, _Conn conn) {
    watch(conn.pc!, conn.way, () {
      if (_conns[id] == conn && isOnline(id)) onChange?.call(id);
    });
    conn.pc!.onConnectionState = (s) {
      if (_conns[id] != conn) return;
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected && isOnline(id)) {
        onQuiet?.call(id);
        _check(id, conn);
      }
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          s == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
        // A working link died (often a switch between Wi-Fi and mobile
        // data): the other phone was just there, so it is tried again.
        isOnline(id) ? _lost(id, conn) : _failed(id, conn);
      }
    };
  }

  void _wireDc(String id, _Conn conn, RTCDataChannel dc) {
    if (_conns[id] != conn) return;
    conn.dc = dc;
    dc.onDataChannelState = (s) {
      if (_conns[id] != conn || conn.dc != dc) return;
      if (s == RTCDataChannelState.RTCDataChannelOpen) {
        if (conn.open) return;
        conn.open = true;
        conn.retry?.cancel();
        conn.lateIce?.cancel();
        // Open is not enough: a number must come back over it.
        _check(id, conn);
        if (conn.owed != null) _write(id, conn, {'k': 'path-pong', 'id': conn.owed});
      } else if (s == RTCDataChannelState.RTCDataChannelClosed) {
        isOnline(id) ? _lost(id, conn) : _failed(id, conn);
      }
    };
    dc.onMessage = (m) {
      if (_conns[id] == conn && conn.dc == dc) unawaited(_onMessage(id, conn, m.text));
    };
    // Android may hand us an incoming channel that is already open.
    if (dc.state == RTCDataChannelState.RTCDataChannelOpen) dc.onDataChannelState!(dc.state!);
  }

  void _up(String id, _Conn conn) {
    if (!_online.add(id)) return;
    conn.timer?.cancel();
    paths.keep(id, true);
    onUp?.call(id);
    onChange?.call(id);
  }

  // A quiet data channel can silently stop carrying packets without ICE
  // reporting a disconnect. Require a fresh round trip after five idle
  // seconds. Incoming traffic cannot extend an outstanding probe deadline.
  void _watchIdle(String id, _Conn c) {
    c.idle?.cancel();
    if (_conns[id] != c || !isOnline(id) || c.probe != null) return;
    c.idle = Timer(t.s(5), () => checkNow(id));
  }

  /// A channel can still report "open" long after its path vanished. Give
  /// ICE a chance to move, but require a round trip on this very channel. A
  /// delayed offer cannot displace a working link.
  void _check(String id, _Conn c, {num wait = 4}) {
    // They already have a new link ready: they do not wait for this one.
    if (c.probe != null && c.replacement == null && wait >= 4) return;
    c.idle?.cancel();
    c.probe?.cancel();
    c.probeId ??= newId(8);
    c.asked ??= DateTime.now();
    c.probe = Timer(t.s(c.replacement != null ? 1.2 : wait), () => isOnline(id) ? _lost(id, c) : _failed(id, c));
    if (isOnline(id)) c.doubt ??= Timer(t.s(1), () => onChange?.call(id));
    if (!_write(id, c, {'k': 'path-ping', 'id': c.probeId})) isOnline(id) ? _lost(id, c) : _failed(id, c);
  }

  /// Is this link still there? It gets [wait] seconds to answer.
  void checkNow(String id, {num wait = 4}) {
    final c = _conns[id];
    if (c != null && isOnline(id)) _check(id, c, wait: wait);
  }

  /// The phone changed network. WebRTC may find its way over the new one by
  /// itself, which is quicker than a new link, so it gets a little longer.
  void checkAll() {
    for (final id in online) {
      checkNow(id, wait: 8);
    }
  }

  void _lost(String id, _Conn c) {
    if (_conns[id] != c) return;
    final offer = c.replacement;
    _drop(id, c);
    if (offer != null) {
      unawaited(onOffer(id, offer.$1, offer.$2));
    } else {
      log?.call('link to ${host.peer(id)?.name} lost');
      onDown?.call(id);
    }
  }

  void _retire(String id, String sid) {
    _retired.add('$id/$sid');
    if (_retired.length > 512) _retired.remove(_retired.first);
  }

  void _drop(String id, _Conn conn) {
    for (final x in [conn.timer, conn.retry, conn.lateIce, conn.probe, conn.doubt, conn.idle]) {
      x?.cancel();
    }
    _retire(id, conn.sid);
    if (_conns[id] != conn) return;
    _conns.remove(id);
    _online.remove(id);
    paths.keep(id, false);
    final pc = conn.pc;
    if (pc != null) unawaited(release(pc));
    onChange?.call(id);
  }

  /// Closes the link to a contact, or ends the attempt.
  void disconnect(String id) {
    final c = _conns[id];
    if (c != null) _drop(id, c);
  }

  /// Ends attempts that began on another network: their offers carry dead
  /// addresses and may never have reached anyone.
  void dropAttempts() {
    for (final e in _conns.entries.toList()) {
      if (!isOnline(e.key)) _drop(e.key, e.value);
    }
  }

  // ---------------------------------------------------------------- messages

  /// Sends to a linked contact. False if there is no link.
  bool send(String id, Map<String, dynamic> m) {
    final c = _conns[id];
    return c != null && isOnline(id) && _write(id, c, m);
  }

  bool _write(String id, _Conn c, Map<String, dynamic> m) {
    final dc = c.dc;
    if (dc == null || dc.state != RTCDataChannelState.RTCDataChannelOpen) return false;
    dc.send(RTCDataChannelMessage(jsonEncode(m))).catchError((Object _) {
      // The radio can disappear between checking the state and sending.
      if (_conns[id] == c) isOnline(id) ? _lost(id, c) : _failed(id, c);
    });
    return true;
  }

  Future<void> _onMessage(String id, _Conn c, String text) async {
    final Map<String, dynamic> m;
    try {
      m = jsonDecode(text) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    if (m['k'] != 'path-pong') _watchIdle(id, c);
    switch (m['k']) {
      case 'path-ping':
        final number = m['id'];
        if (number is String && !_write(id, c, {'k': 'path-pong', 'id': number})) c.owed = number;
      case 'path-pong':
        if (c.probeId == null || c.probeId != m['id']) return;
        c.probe?.cancel();
        final waited = inDoubt(id);
        c.doubt?.cancel();
        c
          ..probe = null
          ..probeId = null
          ..doubt = null
          ..asked = null;
        if (waited && isOnline(id)) onChange?.call(id);
        final stale = c.replacement;
        if (stale != null) _retire(id, stale.$1);
        c.replacement = null;
        if (!isOnline(id)) _up(id, c);
        _watchIdle(id, c);
      case 'link-ice':
        final line = m['c'];
        if (line is String && line.startsWith('candidate:')) await _addCandidates(c, [line]);
      default:
        // What they send before their number is back here waits for nothing:
        // it arrived, so the link works in this direction.
        try {
          await onData?.call(id, m);
        } catch (e) {
          log?.call('message ${m['k']} not understood: $e');
        }
    }
  }

  // -------------------------------------------------------- what kind of path

  /// Keeps [way] up to date: WebRTC says each time it picks another pair of
  /// addresses.
  void watch(RTCPeerConnection pc, Way way, void Function() changed) {
    pc.onSelectedCandidatePairChanged = (pair) {
      final (kind, carried) = wayOf(pair.local.candidate ?? '', pair.remote.candidate ?? '');
      if (way.kind == kind && way.carried == carried) return;
      way
        ..kind = kind
        ..carried = carried;
      changed();
    };
  }

  /// What two candidate lines say about the way between them.
  static (PathKind?, bool) wayOf(String local, String remote) {
    String ip(String line) {
      final f = line.split(' ');
      return f.length > 5 ? f[4] : '';
    }

    if (Entrance.isMadeUp(ip(local)) || Entrance.isMadeUp(ip(remote))) return (null, true);
    final a = InternetAddress.tryParse(ip(local)), b = InternetAddress.tryParse(ip(remote));
    final any = a ?? b;
    if (any == null) return (null, false);
    // Host candidates alone don't mean one network: over IPv6, a phone at
    // home and one on mobile data talk host to host.
    if (a != null && b != null && sameNetwork(a, b)) return (PathKind.sameWifi, false);
    return (any.type == InternetAddressType.IPv6 ? PathKind.ipv6 : PathKind.ipv4, false);
  }
}
