import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:skibo/core/dht.dart';
import 'package:skibo/core/node.dart';
import 'package:skibo/core/store.dart';
import 'package:skibo/rtc/rtc.dart';

const _lan = 'candidate:1 1 udp 100 10.0.0.5 5031 typ host';
const _public = 'candidate:2 1 udp 90 203.0.113.5 6050 typ srflx';

String _sdp(bool withPublic) =>
    'v=0\r\na=mid:0\r\na=$_lan\r\n${withPublic ? 'a=$_public\r\n' : ''}';

// Exercise the production Rtc timers and event handling with deterministic
// platform callbacks. No actual SDP negotiation takes place in these tests.
class _Peer extends RTCPeerConnection {
  final added = <String>[];
  RTCSessionDescription? local;
  bool closed = false;

  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) async {}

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
  Future<void> addCandidate(RTCIceCandidate candidate) async {
    added.add(candidate.candidate!);
  }

  @override
  Future<void> close() async => closed = true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Channel extends RTCDataChannel {
  final messages = <Map>[];
  @override
  RTCDataChannelState get state => RTCDataChannelState.RTCDataChannelOpen;
  @override
  Future<void> send(RTCDataChannelMessage message) async {
    messages.add(jsonDecode(message.text) as Map);
  }

  @override
  Future<void> close() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Node extends SkiboNode {
  _Node() : super(Store(Directory.systemTemp), MemoryVault());

  final incoming = StreamController<KEvent>.broadcast();
  final answers = <String>[];
  @override
  Stream<KEvent> get events => incoming.stream;
  @override
  bool get started => true;
  @override
  final Dht dht = Dht(lan: false)..debugInterfaces = {'wifi': ['10.0.0.1:47801']};

  void offer(String sid, {bool withPublic = false}) {
    incoming.add(KEvent('offer', 'contact', {'sid': sid, 'sdp': _sdp(withPublic)}));
  }

  @override
  Future<bool> sendRing(String cid, String type, Map<String, dynamic> body) async {
    expectSync(type, 'answer');
    answers.add(body['sdp'] as String);
    return true;
  }
}

void main() {
  testWidgets('retry a lost answer, add late ICE once and stop on channel open', (tester) async {
    final node = _Node();
    final peer = _Peer();
    final rtc = Rtc(node, createPeer: (config) async {
      expectSync(config['iceServers'], isEmpty);
      expectSync(config['tcpCandidatePolicy'], 'enabled');
      return peer;
    });
    node.offer('a');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 2500));
    expect(node.answers, [_sdp(false)]);
    await tester.pump(const Duration(seconds: 5));
    expect(node.answers, hasLength(2)); // First DHT write succeeded but the phone missed it.
    peer.local = RTCSessionDescription(_sdp(true), 'answer');
    peer.onIceCandidate!(RTCIceCandidate(_public, '0', 0));
    await tester.pump(const Duration(milliseconds: 300));
    expect(node.answers.last, _sdp(true));
    node.offer('a', withPublic: true);
    node.offer('a', withPublic: true);
    await tester.pump();
    expect(peer.added, [_public]);
    final dc = _Channel();
    peer.onDataChannel!(dc);
    dc.onDataChannelState!(dc.state);
    await tester.pump();
    expect(rtc.isOnline('contact'), isTrue);
    expect(dc.messages.single['na'], ['10.0.0.1:47801']);
    await rtc.refreshAddresses();
    expect(dc.messages, hasLength(1));
    node.dht.debugInterfaces!['mobile'] = ['[2001:db8::1]:47801'];
    await rtc.refreshAddresses();
    expect(dc.messages.last['na'], contains('[2001:db8::1]:47801'));
    final sent = node.answers.length;
    await tester.pump(const Duration(seconds: 35));
    expect(node.answers, hasLength(sent));
    rtc.dispose();
    await node.incoming.close();
  });

  testWidgets('a stale offer cannot tear down its replacement', (tester) async {
    final node = _Node();
    final peers = <_Peer>[];
    final rtc = Rtc(node, createPeer: (_) async {
      peers.add(_Peer());
      return peers.last;
    });
    node.offer('old');
    await tester.pump();
    node.offer('current');
    await tester.pump();
    node.offer('old');
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(peers, hasLength(2));
    expect(peers.first.closed, isTrue);
    expect(peers.last.closed, isFalse);
    expect(node.answers, hasLength(1));
    rtc.dispose();
    await node.incoming.close();
  });
}
