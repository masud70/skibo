// One link by itself: what comes late, twice or at the same time while
// WebRTC sets it up, and what counts as a link.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:skibo_link/core.dart';
import 'package:skibo_link/src/entrance.dart';
import 'package:skibo_link/src/links.dart';
import 'package:skibo_link/src/pairs.dart';
import 'package:skibo_link/src/paths.dart';
import 'package:skibo_link/src/rings.dart';

import 'support.dart';

const _lan = 'candidate:1 1 udp 100 10.0.0.5 5031 typ host';
const _late = 'candidate:2 1 udp 90 203.0.113.5 6050 typ srflx';

String _sdp(bool withLate) => 'v=0\r\na=mid:0\r\na=$_lan\r\n${withLate ? 'a=$_late\r\n' : ''}';

/// The timers and the order of events are the real ones; WebRTC's answers are
/// given by hand.
class _Peer extends RTCPeerConnection {
  final added = <String>[];
  final channel = _Channel()..state = RTCDataChannelState.RTCDataChannelConnecting;
  Completer<void>? settingRemote;
  RTCSessionDescription? local;
  bool closed = false, disposed = false;

  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) async => settingRemote?.future;
  @override
  Future<RTCDataChannel> createDataChannel(String label, RTCDataChannelInit init) async => channel;
  @override
  Future<RTCSessionDescription> createOffer([Map<String, dynamic>? constraints]) async =>
      RTCSessionDescription(_sdp(false), 'offer');
  @override
  Future<RTCSessionDescription> createAnswer([Map<String, dynamic>? constraints]) async =>
      RTCSessionDescription(_sdp(false), 'answer');

  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {
    local = description;
    onIceCandidate!(RTCIceCandidate(_lan, '0', 0));
  }

  @override
  Future<RTCSessionDescription?> getLocalDescription() async => local;
  @override
  Future<void> addCandidate(RTCIceCandidate candidate) async => added.add(candidate.candidate!);
  @override
  Future<void> close() async => closed = true;

  @override
  Future<void> dispose() async {
    disposed = true;
    await close();
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Channel extends RTCDataChannel {
  final messages = <Map>[];
  @override
  RTCDataChannelState state = RTCDataChannelState.RTCDataChannelOpen;

  void receive(Map m) => onMessage!(RTCDataChannelMessage(jsonEncode(m)));
  void open() => onDataChannelState!(state = RTCDataChannelState.RTCDataChannelOpen);

  /// Sends the number back that was asked for last.
  void pong() => receive({'k': 'path-pong', 'id': messages.lastWhere((m) => m['k'] == 'path-ping')['id']});

  @override
  Future<void> send(RTCDataChannelMessage m) async => messages.add(jsonDecode(m.text) as Map);
  @override
  Future<void> close() async {}
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// A way to everyone is open.
class _Open extends Paths {
  _Open(super.door, super.pairs, super.t);
  final _way = LinkPath(InternetAddress('10.0.0.5'), 47801, PathKind.sameWifi, const Duration(milliseconds: 5));
  @override
  LinkPath? best(String id) => _way;
}

class _Rings extends Rings {
  final offers = <String>[], answers = <String>[];
  _Rings(TestHost host, Door door) : super(host, Wire(door), const LinkTimes());
  @override
  Future<bool> sendTo(String id, String addr, String type, Map<String, dynamic> body) async {
    expectSync(addr, '10.0.0.5:47801');
    type == 'offer' ? offers.add(body['sid'] as String) : answers.add(body['sdp'] as String);
    return true;
  }
}

void main() {
  late String bob;
  late _Rings rings;
  late Links links;
  late Future<RTCPeerConnection> Function(Map<String, dynamic>) create;

  setUp(() async {
    // Bob's key is the larger one: Alice gives way.
    late TestHost me;
    for (var ok = false; !ok;) {
      me = await TestHost.create('Alice');
      final other = await TestHost.create('Bob');
      ok = compareBytes(me.me.ed, other.me.ed) < 0;
      bob = me.meet(other).id;
    }
    final door = Door(preferredPort: 0), paths = _Open(door, Pairs(me), const LinkTimes());
    rings = _Rings(me, door);
    links = Links(
      host: me,
      rings: rings,
      paths: paths,
      entrance: Entrance(carry: paths.carry, smaller: (_) => true),
      t: const LinkTimes(),
      createPeer: (c) => create(c),
    )..onDown = (id) => unawaited(links.connect(id));
  });

  void offer(String sid, {bool withLate = false}) => unawaited(links.onOffer(bob, sid, _sdp(withLate)));

  /// The offer is answered, and the channel of it opens at once.
  Future<_Channel> linked(WidgetTester tester, List<_Peer> peers, String sid) async {
    offer(sid);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1200));
    final channel = _Channel();
    peers.last.onDataChannel!(channel);
    channel.pong();
    expect(links.isOnline(bob), isTrue);
    return channel;
  }

  /// What happens when this phone goes to another network.
  void moved() {
    links
      ..dropAttempts()
      ..checkAll();
    unawaited(links.connect(bob));
  }

  testWidgets('mobile data is skipped for links only while the phone is on Wi-Fi', (tester) async {
    final policies = <Object?>[];
    create = (config) async {
      policies.add(config['candidateNetworkPolicy']);
      return _Peer();
    };
    // On mobile data alone, 'low_cost' can only lose paths: keep every network.
    offer('cellular');
    await tester.pump();
    links.onWifi = true;
    offer('wifi');
    await tester.pump();
    expect(policies, ['all', 'low_cost']);
    await tester.pump(const Duration(seconds: 10)); // let ICE gathering time out
    links.stop();
  });

  testWidgets('a lost answer is repeated, late addresses follow once, and only a number that came back is a link', (
    tester,
  ) async {
    final peer = _Peer();
    create = (config) async {
      expectSync(config['tcpCandidatePolicy'], 'enabled');
      return peer;
    };
    offer('a');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1100));
    expect(rings.answers, [_sdp(false)]);
    await tester.pump(const Duration(seconds: 2));
    expect(rings.answers, hasLength(2)); // Their phone may have missed the first one.
    peer.local = RTCSessionDescription(_sdp(true), 'answer');
    peer.onIceCandidate!(RTCIceCandidate(_late, '0', 0));
    await tester.pump(const Duration(milliseconds: 300));
    expect(rings.answers.last, _sdp(true));
    offer('a', withLate: true);
    offer('a', withLate: true);
    await tester.pump();
    expect(peer.added, [_late]);
    final dc = _Channel(), sent = rings.answers.length;
    peer.onDataChannel!(dc);
    dc.onDataChannelState!(dc.state);
    await tester.pump();
    expect((links.isOnline(bob), links.isConnecting(bob)), (false, true));
    dc.receive({'k': 'path-pong', 'id': 'wrong'});
    expect(links.isOnline(bob), isFalse);
    dc.pong();
    expect(links.isOnline(bob), isTrue);
    for (var i = 0; i < 7; i++) {
      await tester.pump(const Duration(seconds: 5));
      dc.pong();
    }
    expect(rings.answers, hasLength(sent));
    links.stop();
  });

  testWidgets('a silent failure is detected even when WebRTC still reports open', (tester) async {
    final peers = <_Peer>[];
    create = (_) async => (peers..add(_Peer())).last;
    final dc = await linked(tester, peers, 'quiet');
    final n = dc.messages.length;
    await tester.pump(const Duration(seconds: 4));
    dc.receive({'k': 'data'});
    await tester.pump(const Duration(seconds: 4));
    expect(dc.messages, hasLength(n));
    await tester.pump(const Duration(seconds: 1));
    expect(dc.messages.last['k'], 'path-ping');
    expect(dc.messages, hasLength(n + 1));
    dc.receive({'k': 'path-pong', 'id': 'stale'});
    await tester.pump(const Duration(seconds: 4));
    expect(links.isOnline(bob), isFalse);
    expect(peers.first.disposed, isTrue);
    expect(peers, hasLength(2));
    links.stop();
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('a channel that opens but stays silent is given up', (tester) async {
    final peer = _Peer();
    create = (_) async => peer;
    var failed = 0;
    links.onFail = (_) => failed++;
    offer('a');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1100));
    peer.onDataChannel!(_Channel());
    await tester.pump(const Duration(seconds: 5));
    expect((links.isOnline(bob), links.isConnecting(bob), failed, peer.disposed), (false, false, 1, true));
  });

  testWidgets('a stale offer cannot tear down its replacement', (tester) async {
    final peers = <_Peer>[];
    create = (_) async => (peers..add(_Peer())).last;
    for (final sid in ['old', 'current', 'old']) {
      offer(sid);
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 1200));
    expect(peers, hasLength(2));
    expect(peers.first.closed, isTrue);
    expect(peers.last.closed, isFalse);
    expect(rings.answers, hasLength(1));
    links.stop();
  });

  testWidgets('keep an open channel across a handover when the new path answers', (tester) async {
    final peers = <_Peer>[];
    create = (config) async {
      expectSync(config['continualGatheringPolicy'], 'gather_continually');
      return (peers..add(_Peer())).last;
    };
    final channel = await linked(tester, peers, 'current'), peer = peers.single;
    moved();
    offer('delayed'); // A stale offer not seen before.
    await tester.pump();
    channel.pong();
    channel.receive({'k': 'path-ping', 'id': 'remote'});
    expect(channel.messages.last, {'k': 'path-pong', 'id': 'remote'});
    peer.onIceCandidate!(RTCIceCandidate(_late, '0', 0));
    expect(channel.messages.last, {'k': 'link-ice', 'c': _late});
    channel.receive(channel.messages.last);
    offer('delayed');
    await tester.pump(const Duration(seconds: 5));
    channel.pong();
    await tester.pump(const Duration(seconds: 4));
    expect(peer.added, [_late]);
    expect((links.isOnline(bob), peers.length, peer.closed), (true, 1, false));
    links.stop();
  });

  testWidgets('replace a silent Wi-Fi channel after switching to mobile, despite stale callbacks', (tester) async {
    final peers = <_Peer>[];
    create = (_) async => (peers..add(_Peer())).last;
    final stale = await linked(tester, peers, 'wifi');
    moved();
    stale.receive({'k': 'path-pong', 'id': 'wrong'});
    await tester.pump(const Duration(seconds: 8));
    expect(peers, hasLength(2));
    expect(peers.first.disposed, isTrue);
    expect(links.isConnecting(bob), isTrue);
    stale.open();
    offer('wifi');
    await tester.pump(const Duration(milliseconds: 1200));
    expect(rings.offers, hasLength(1));
    expect(peers, hasLength(2));
    peers.last.channel
      ..open()
      ..pong();
    expect(links.isOnline(bob), isTrue);
    peers.last.channel.onDataChannelState!(RTCDataChannelState.RTCDataChannelClosed);
    await tester.pump();
    expect(peers, hasLength(3)); // No wait for the next attempt.
    links.stop();
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('use the new offer if the old path fails its check', (tester) async {
    final peers = <_Peer>[];
    create = (_) async => (peers..add(_Peer())).last;
    await linked(tester, peers, 'wifi');
    offer('mobile');
    await tester.pump();
    expect(links.isOnline(bob), isTrue);
    await tester.pump(const Duration(milliseconds: 1300)); // They have a new one ready: this does not take long.
    expect(peers, hasLength(2));
    expect(peers.first.disposed, isTrue);
    await tester.pump(const Duration(milliseconds: 1200));
    expect(rings.offers, isEmpty);
    expect(rings.answers, hasLength(2));
    final channel = _Channel();
    peers.last.onDataChannel!(channel);
    channel.pong();
    expect(links.isOnline(bob), isTrue);
    links.stop();
  });

  testWidgets('a move retires an offer even while WebRTC is still being set up', (tester) async {
    final opening = Completer<_Peer>();
    final old = _Peer(), next = _Peer();
    var creates = 0;
    create = (_) => ++creates == 1 ? opening.future : Future.value(next);
    offer('old');
    await tester.pump();
    moved();
    offer('old');
    opening.complete(old);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1200));
    expect(creates, 2);
    expect(old.disposed, isTrue);
    expect(next.closed, isFalse);
    expect(rings.answers, isEmpty);
    expect(rings.offers, hasLength(1));
    links.stop();
  });

  testWidgets('candidates that come during the set-up are kept', (tester) async {
    final incoming = _Peer(), outgoing = _Peer()..settingRemote = Completer<void>();
    final opening = Completer<_Peer>();
    var creates = 0;
    create = (_) => ++creates == 1 ? opening.future : Future.value(outgoing);
    offer('a');
    offer('a', withLate: true);
    await tester.pump();
    opening.complete(incoming);
    await tester.pump();
    expect(incoming.added, [_late]);
    moved();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1200));
    for (final late in [false, true, true]) {
      unawaited(links.onAnswer(bob, rings.offers.single, _sdp(late)));
    }
    await tester.pump();
    expect(outgoing.added, isEmpty);
    outgoing.settingRemote!.complete();
    await tester.pump();
    expect(outgoing.added, [_late]);
    links.stop();
  });
}
