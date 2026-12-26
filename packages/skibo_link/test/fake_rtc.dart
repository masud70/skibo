// Stands in for WebRTC in tests. It speaks TURN with the entrance over real
// loopback sockets, as Android's WebRTC does, looks for a pair of addresses
// that works, and then has a data channel that delivers in order. On the
// same network it also finds the direct way, without the entrance.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hc;
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:skibo_link/core.dart';

import 'fake_media.dart';
import 'sim.dart';

/// The TURN messages WebRTC uses.
class TurnClient {
  static const _cookie = [0x21, 0x12, 0xA4, 0x42];
  final RawDatagramSocket _s;
  final InternetAddress _ip;
  final int _port;
  final String _user, _pass;
  String _realm = '', _nonce = '';
  final _wait = <String, Completer<(int, Map<int, Uint8List>)>>{};

  /// A packet from the peer at this port.
  void Function(int port, Uint8List data)? onData;

  TurnClient._(this._s, this._ip, this._port, this._user, this._pass) {
    _s.listen((e) {
      if (e != RawSocketEvent.read) return;
      for (var d = _s.receive(); d != null; d = _s.receive()) {
        final b = d.data, at = _attrs(b);
        if (b[0] << 8 | b[1] == 0x0017) {
          onData?.call(at[0x12]![2] << 8 ^ 0x2100 | at[0x12]![3] ^ 0x12, at[0x13]!);
        } else {
          _wait.remove(hex(b.sublist(8, 20)))?.complete((b[0] << 8 | b[1], at));
        }
      }
    });
  }

  static Future<TurnClient> open(Map server) async {
    final m = RegExp(r'^turn:(.+):(\d+)\?').firstMatch(server['urls'] as String)!;
    return TurnClient._(
      await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0),
      InternetAddress(m[1]!),
      int.parse(m[2]!),
      server['username'] as String,
      server['credential'] as String,
    );
  }

  static List<int> _u16(int v) => [v >> 8 & 255, v & 255];
  static List<int> _xor(InternetAddress a, int p) => [
    0, 1, ..._u16(p ^ 0x2112), //
    for (var i = 0; i < 4; i++) a.rawAddress[i] ^ _cookie[i],
  ];

  static Map<int, Uint8List> _attrs(Uint8List b) {
    final at = <int, Uint8List>{};
    for (var i = 20; i + 4 <= b.length;) {
      final n = b[i + 2] << 8 | b[i + 3];
      at[b[i] << 8 | b[i + 1]] = b.sublist(i + 4, i + 4 + n);
      i += 4 + n + (4 - n % 4) % 4;
    }
    return at;
  }

  Uint8List _message(int type, List<int> tx, List<(int, List<int>)> attrs, bool sign) {
    final body = <int>[];
    for (final (t, v) in attrs) {
      body.addAll([..._u16(t), ..._u16(v.length), ...v, for (var i = v.length; i % 4 != 0; i++) 0]);
    }
    final m = [..._u16(type), ..._u16(body.length + (sign ? 24 : 0)), ..._cookie, ...tx, ...body];
    if (sign) {
      final key = hc.md5.convert(utf8.encode('$_user:$_realm:$_pass')).bytes;
      m.addAll([..._u16(8), ..._u16(20), ...hc.Hmac(hc.sha1, key).convert(m).bytes]);
    }
    return Uint8List.fromList(m);
  }

  Future<(int, Map<int, Uint8List>)> _ask(int type, List<(int, List<int>)> what) async {
    final tx = randomBytes(12), signed = _realm.isNotEmpty;
    final c = _wait[hex(tx)] = Completer();
    final m = _message(type, tx, [
      ...what,
      if (signed) ...[(6, utf8.encode(_user)), (0x14, utf8.encode(_realm)), (0x15, utf8.encode(_nonce))],
    ], signed);
    // A packet can get lost on the loopback too, when many phones are busy.
    // WebRTC asks again after 250 ms, and then waits twice as long each time.
    Timer? again;
    void ask(Duration wait) {
      _s.send(m, _ip, _port);
      again = Timer(wait, () => ask(wait * 2));
    }

    ask(const Duration(milliseconds: 250));
    final (int, Map<int, Uint8List>) r;
    try {
      r = await c.future.timeout(const Duration(seconds: 8));
    } finally {
      again?.cancel();
      _wait.remove(hex(tx));
    }
    if (r.$2[0x14] != null) _realm = utf8.decode(r.$2[0x14]!);
    if (r.$2[0x15] != null) _nonce = utf8.decode(r.$2[0x15]!);
    return r;
  }

  Future<(String, int)> allocate() async {
    await _ask(0x0003, [(0x19, [17, 0, 0, 0])]);
    final (type, at) = await _ask(0x0003, [(0x19, [17, 0, 0, 0])]);
    if (type != 0x0103) throw StateError('no place at the entrance');
    final x = at[0x16]!;
    final ip = InternetAddress.fromRawAddress(Uint8List.fromList([for (var i = 0; i < 4; i++) x[4 + i] ^ _cookie[i]]));
    return (ip.address, (x[2] << 8 | x[3]) ^ 0x2112);
  }

  Future<void> permit(String ip, int port) async {
    await _ask(0x0008, [(0x12, _xor(InternetAddress(ip), port))]);
  }

  void send(String ip, int port, List<int> data) =>
      _s.send(_message(0x0016, randomBytes(12), [(0x12, _xor(InternetAddress(ip), port)), (0x13, data)], false), _ip, _port);

  void close() {
    _s.close();
    for (final pending in _wait.values) {
      pending.completeError(StateError('test socket closed'));
    }
    _wait.clear();
  }
}

class FakePeer extends RTCPeerConnection {
  final Host host;
  final LinkTimes t;
  final Map<String, dynamic> config;
  static final _direct = <String, FakePeer>{}; // 'ip:port' of its own socket
  static int _next = 50000, made = 0, alive = 0;
  final _id = newId(6), _mine = <String>[], _theirs = <String>{};
  TurnClient? _turn;
  FakeChannel? channel;
  bool _offers = false, _closed = false;
  RTCSessionDescription? _local;
  Timer? _timer;
  (String, String)? _pair; // my candidate, theirs
  DateTime? _heard, _pinged;
  RTCPeerConnectionState _state = RTCPeerConnectionState.RTCPeerConnectionStateNew;
  @override
  RTCPeerConnectionState? get connectionState => _state;

  /// How loud each phone's microphone is, from 0 to 1.
  static final loud = <Host, double>{};
  static final _byId = <String, FakePeer>{};
  FakePeer? _other;

  FakePeer(this.host, this.t, this.config) {
    made++;
    alive++;
    _byId[_id] = this;
  }

  @override
  Future<List<StatsReport>> getStats([MediaStreamTrack? track]) async => [
    StatsReport('1', 'media-source', 0, {'kind': 'audio', 'audioLevel': loud[host] ?? 0.0}),
    StatsReport('2', 'inbound-rtp', 0, {'kind': 'audio', 'audioLevel': loud[_other?.host] ?? 0.0}),
  ];

  static List<String> _f(String line) => line.split(' ');

  Future<void> _gather() async {
    void add(String line) {
      if (_closed) return;
      _mine.add(line);
      onIceCandidate?.call(RTCIceCandidate(line, '0', 0));
    }

    if (host.v4 != null) {
      final port = _next++;
      _direct['${host.v4}:$port'] = this;
      add('candidate:1 1 udp 2122260223 ${host.v4} $port typ host');
    }
    await Future<void>.delayed(t.s(0.05));
    for (final s in (config['iceServers'] as List).cast<Map>().take(1)) {
      if (!'${s['urls']}'.startsWith('turn:') || _closed) continue;
      final turn = _turn = await TurnClient.open(s);
      if (_closed) return turn.close();
      final (ip, port) = await turn.allocate();
      if (_closed) return;
      turn.onData = (from, data) => _on(data, (local) => local.contains('typ relay'), '$from');
      add('candidate:2 1 udp 41885439 $ip $port typ relay raddr 0.0.0.0 rport 0');
      for (final c in _theirs.toList()) {
        _permit(c);
      }
    }
    onIceGatheringState?.call(RTCIceGatheringState.RTCIceGatheringStateComplete);
  }

  void _permit(String line) {
    final f = _f(line);
    if (!_closed && _turn != null && f[4].startsWith('198.18.')) {
      unawaited(_turn!.permit(f[4], int.parse(f[5])).catchError((Object e) {
        if (!_closed) throw e;
      }));
    }
  }

  String get _sdp =>
      'v=0\r\na=mid:0\r\na=ice-ufrag:$_id\r\n'
      '${[for (final k in _sends) 'm=$k\r\n'].join()}${[for (final c in _mine) 'a=$c\r\n'].join()}';

  // Sound and picture: only that there are some is told.
  final _sends = <String>{};
  FakeWay? _way;

  /// The camera track that goes from one phone to another now, and how large.
  static (MediaStreamTrack?, RTCRtpEncoding?) film(Host from, Host to) {
    for (final p in _byId.values) {
      final s = p._way?.sender;
      if (p.host == from && p._other?.host == to && s?.track != null) return (s!.track, s.size);
    }
    return (null, null);
  }

  @override
  Future<RTCRtpTransceiver> addTransceiver({
    MediaStreamTrack? track,
    RTCRtpMediaType? kind,
    RTCRtpTransceiverInit? init,
  }) async {
    _sends.add('video');
    return _way = FakeWay(this);
  }

  @override
  Future<List<RTCRtpTransceiver>> getTransceivers() async => [?_way];

  @override
  Future<RTCRtpSender> addTrack(MediaStreamTrack track, [MediaStream? stream]) async {
    _sends.add(track.kind!);
    return FakeSender();
  }

  @override
  Future<RTCSessionDescription> createOffer([Map<String, dynamic>? constraints]) async {
    _offers = true;
    return RTCSessionDescription(_sdp, 'offer');
  }

  @override
  Future<RTCSessionDescription> createAnswer([Map<String, dynamic>? constraints]) async =>
      RTCSessionDescription(_sdp, 'answer');

  @override
  Future<void> setLocalDescription(RTCSessionDescription d) async {
    _local = d;
    unawaited(_gather().catchError((Object _) {}));
    _begin();
  }

  @override
  Future<RTCSessionDescription?> getLocalDescription() async => RTCSessionDescription(_sdp, _local?.type);

  @override
  Future<void> setRemoteDescription(RTCSessionDescription d) async {
    final lines = const LineSplitter().convert(d.sdp!);
    _other = _byId[lines.firstWhere((l) => l.startsWith('a=ice-ufrag:')).substring(12)];
    for (final l in lines) {
      if (l.startsWith('a=candidate:')) await addCandidate(RTCIceCandidate(l.substring(2), '0', 0));
    }
    final tracks = [for (final l in lines) if (l.startsWith('m=')) FakeTrack(l.substring(2))];
    final stream = FakeStream('from $_id', tracks);
    // As in WebRTC, the one who is asked only looks, until they say otherwise.
    if (tracks.any((t) => t.kind == 'video')) _way ??= FakeWay(this);
    for (final track in tracks) {
      onTrack?.call(RTCTrackEvent(streams: [stream], track: track));
    }
    _begin();
  }

  @override
  Future<void> addCandidate(RTCIceCandidate c) async {
    if (_theirs.add(c.candidate!)) _permit(c.candidate!);
    _begin(); // they may come one by one, after the description
  }

  void _begin() {
    if (_local == null || _theirs.isEmpty || _timer != null || _closed) return;
    _timer = Timer.periodic(t.s(0.1), (_) => _tick());
    _tick();
  }

  /// Sends from one of my candidates to one of theirs.
  void _send(String from, String to, List<int> data) {
    final a = _f(from), b = _f(to);
    if (a[7] == 'relay') {
      if (b[4].startsWith('198.18.')) _turn?.send(b[4], int.parse(b[5]), data);
    } else if (b[7] == 'host') {
      final other = _direct['${b[4]}:${b[5]}'], net = host.net;
      if (other == null || other.host.net != net || !net.inside || host == other.host) return;
      if (a[4] != host.v4 || b[4] != other.host.v4) return; // from before a move
      Timer(t.s(0.01), () => other._on(Uint8List.fromList(data), (local) => local.contains('typ host'), a[5]));
    }
  }

  void _tick() {
    if (_closed) return;
    final p = _pair;
    if (p == null || !t.within(_heard, 5)) {
      for (final a in _mine) {
        for (final b in _theirs) {
          _send(a, b, const [80]);
        }
      }
    } else if (!t.within(_pinged, 1)) {
      _pinged = DateTime.now();
      _send(p.$1, p.$2, const [80]);
    }
    if (p != null && !t.within(_heard, 5)) {
      _set(
        t.within(_heard, 20)
            ? RTCPeerConnectionState.RTCPeerConnectionStateDisconnected
            : RTCPeerConnectionState.RTCPeerConnectionStateFailed,
      );
    }
    channel?._resend();
  }

  void _set(RTCPeerConnectionState s) {
    if (_state == s) return;
    _state = s;
    onConnectionState?.call(s);
  }

  void _on(Uint8List data, bool Function(String) isMine, String theirPort) {
    if (_closed || _local == null) return;
    final a = _mine.where(isMine).firstOrNull;
    final b = _theirs.where((c) => _f(c)[5] == theirPort).firstOrNull;
    if (a == null || b == null) return;
    switch (data[0]) {
      case 80: // ping
        _send(a, b, const [81]);
      case 81: // pong
        _heard = DateTime.now();
        final better = _pair == null || (_f(a)[7] == 'host' && _f(_pair!.$1)[7] == 'relay');
        if (better || _state != RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          _pair = (a, b);
          onSelectedCandidatePairChanged?.call(RTCIceCandidatePair(RTCIceCandidate(a, '0', 0), RTCIceCandidate(b, '0', 0)));
        }
        _set(RTCPeerConnectionState.RTCPeerConnectionStateConnected);
        if (_offers) channel?._setOpen();
      case 68: // data
        _heard = DateTime.now();
        final c = channel ?? (channel = FakeChannel(this));
        if (!_offers && c._state != RTCDataChannelState.RTCDataChannelOpen) {
          c._state = RTCDataChannelState.RTCDataChannelOpen;
          onDataChannel?.call(c);
          // Android says so once more.
          scheduleMicrotask(() => c.onDataChannelState?.call(RTCDataChannelState.RTCDataChannelOpen));
        }
        c._receive(data);
      case 65: // arrived
        _heard = DateTime.now();
        channel?._arrived(data);
      case 88: // goodbye
        channel?._setClosed();
    }
  }

  @override
  Future<RTCDataChannel> createDataChannel(String label, RTCDataChannelInit init) async => channel = FakeChannel(this);

  @override
  Future<void> close() async {
    if (_closed) return;
    final p = _pair;
    if (p != null) _send(p.$1, p.$2, const [88]);
    _closed = true;
    alive--;
    _byId.remove(_id);
    _timer?.cancel();
    _turn?.close();
    _direct.removeWhere((_, p) => p == this);
  }

  @override
  Future<void> dispose() => close();

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// The part of a connection for a picture each way.
class FakeWay extends RTCRtpTransceiver {
  final FakePeer peer;
  @override
  final FakeSender sender = FakeSender();
  @override
  final receiver = FakeReceiver();
  FakeWay(this.peer);
  @override
  Future<void> setDirection(TransceiverDirection direction) async => peer._sends.add('video');
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class FakeReceiver implements RTCRtpReceiver {
  @override
  final track = FakeTrack('video');
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class FakeSender implements RTCRtpSender {
  @override
  MediaStreamTrack? track;
  RTCRtpEncoding? size;
  @override
  Future<void> replaceTrack(MediaStreamTrack? t) async => track = t;
  @override
  Future<bool> setParameters(RTCRtpParameters p) async {
    size = p.encodings!.single;
    return true;
  }

  @override
  Future<void> setStreams(List<MediaStream> streams) async {}
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class FakeChannel extends RTCDataChannel {
  final FakePeer peer;
  RTCDataChannelState _state = RTCDataChannelState.RTCDataChannelConnecting;
  final _out = <int, List<int>>{}, _in = <int, List<int>>{};
  int _sent = 0, _next = 1;
  List<int> _whole = [];
  FakeChannel(this.peer);

  @override
  RTCDataChannelState? get state => _state;

  void _setOpen() {
    if (_state != RTCDataChannelState.RTCDataChannelConnecting) return;
    _state = RTCDataChannelState.RTCDataChannelOpen;
    _push(const []); // tells the other side that there is a channel
    onDataChannelState?.call(_state);
  }

  void _setClosed() {
    if (_state == RTCDataChannelState.RTCDataChannelClosed) return;
    _state = RTCDataChannelState.RTCDataChannelClosed;
    onDataChannelState?.call(_state);
  }

  // In parts, as SCTP does. The first byte of each says whether more follow.
  void _push(List<int> data) {
    for (var i = 0; ; i += 1000) {
      final last = i + 1000 >= data.length;
      final part = [last ? 1 : 0, ...data.sublist(i, last ? data.length : i + 1000)];
      _out[++_sent] = part;
      if (_out.length <= 32) _put(_sent, part);
      if (last) return;
    }
  }

  void _put(int n, List<int> data) {
    final p = peer._pair;
    if (p != null) peer._send(p.$1, p.$2, [68, n >> 8, n & 255, ...data]);
  }

  void _resend() {
    for (final e in _out.entries.take(32)) {
      _put(e.key, e.value);
    }
  }

  void _arrived(Uint8List b) => _out.remove(b[1] << 8 | b[2]);

  void _receive(Uint8List b) {
    final n = b[1] << 8 | b[2], p = peer._pair;
    if (p != null) peer._send(p.$1, p.$2, [65, b[1], b[2]]);
    if (n < _next) return;
    _in[n] = b.sublist(3);
    while (_in.containsKey(_next)) {
      final m = _in.remove(_next++)!;
      _whole.addAll(m.skip(1));
      if (m[0] == 0) continue;
      final all = _whole;
      _whole = [];
      if (all.isNotEmpty) onMessage?.call(RTCDataChannelMessage(utf8.decode(all)));
    }
  }

  @override
  Future<void> send(RTCDataChannelMessage m) async => _push(utf8.encode(m.text));
  @override
  Future<void> close() async => _setClosed();
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}
