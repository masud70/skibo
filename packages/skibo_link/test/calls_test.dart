// Calls between phones of the pretend internet: ringing, answering, and
// everything that can come in between.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:skibo_link/skibo_link.dart';

import 'fake_media.dart';
import 'sim.dart';
import 'support.dart';
import 'world.dart';

void main() {
  late World w;
  setUp(() {
    FakeMedia.install();
    w = World();
  });
  tearDown(() async {
    final all = [for (final p in w.phones) ...p.log]
      ..sort((a, b) => int.parse(a.split(' ').first) - int.parse(b.split(' ').first));
    printOnFailure(all.join('\n'));
    await w.close();
  });

  CallSession? now(Phone p) => p.link.currentCall.value as CallSession?;
  String? phase(Phone p) => now(p)?.phase;

  Future<void> linked(Phone a, Phone b, {int ms = 5000}) =>
      until(() => a.linkedTo(b) && b.linkedTo(a), what: 'a link ${a.host.name} – ${b.host.name}', ms: ms);

  Future<(Phone, Phone)> two({Net? at, Net? other}) async {
    final a = await w.phone('Anna', at ?? Net.home()), b = await w.phone('Ben', other ?? Net.mobile(ipv6: V6.open));
    w.friends([a, b]);
    await Future.wait([a.on(), b.on(wifi: false)]);
    await linked(a, b);
    return (a, b);
  }

  Future<void> talking(Phone a, Phone b) =>
      until(() => phase(a) == 'active' && phase(b) == 'active', what: 'both to talk');

  Future<void> over(List<Phone> all) async {
    await until(() => all.every((p) => now(p) == null), what: 'the call to be over');
    await until(() => FakeMedia.open.isEmpty, what: 'microphone and pictures to be given back');
  }

  test('hanging up while Android grants permission releases late media', () async {
    final (a, b) = await two();
    final grant = Completer<void>();
    FakeMedia.permission = grant.future;
    final ringing = a.link.call(b.id, video: true);
    await until(() => FakeMedia.asked.contains('getUserMedia'), what: 'the permission prompt');
    await a.link.calls.hangup();
    grant.complete();
    await ringing;
    await over([a, b]);
    expect(a.called.single.$3, CallResult.cancelled);
    expect(b.called, isEmpty);
  });

  test('a video call rings with my own camera behind it; Accept carries it on, nothing goes before', () async {
    final (a, b) = await two();
    await a.link.call(b.id, video: true);
    await until(() => phase(b) == 'ringing', what: 'Ben\'s phone to ring');
    final asked = FakeMedia.asked.where((m) => m == 'getUserMedia').length;
    await b.link.calls.preview();
    final preview = now(b)!.preview!;
    expect((preview.getVideoTracks().length, now(b)!.local, now(b)!.pc), (1, null, null));
    // Asked again, nothing new is opened.
    await b.link.calls.preview();
    expect(FakeMedia.asked.where((m) => m == 'getUserMedia').length, asked + 1);
    await b.link.calls.accept(withVideo: true);
    expect(identical(now(b)!.local, preview), isTrue, reason: 'the same camera, no second one');
    expect((now(b)!.preview, FakeMedia.asked.where((m) => m == 'getUserMedia').length), (null, asked + 1));
    await talking(a, b);
    await a.link.calls.hangup();
    await over([a, b]);
  });

  test('voice only, declining or leaving the screen give the ringing camera back', () async {
    final (a, b) = await two();
    // Voice only: the call goes on without the camera.
    await a.link.call(b.id, video: true);
    await until(() => phase(b) == 'ringing', what: 'ringing');
    await b.link.calls.preview();
    final preview = now(b)!.preview!;
    await b.link.calls.accept(withVideo: false);
    expect(now(b)!.local!.getVideoTracks(), isEmpty);
    expect(FakeMedia.open, isNot(contains('stream ${preview.id}')));
    await talking(a, b);
    await b.link.calls.hangup();
    await over([a, b]);
    // Skibo leaves the screen while it rings, then comes back.
    await a.link.call(b.id, video: true);
    await until(() => phase(b) == 'ringing', what: 'ringing again');
    await b.link.calls.preview();
    final first = now(b)!.preview!;
    await b.link.calls.stopPreview();
    expect((now(b)!.preview, FakeMedia.open.contains('stream ${first.id}')), (null, false));
    await b.link.calls.preview();
    expect(now(b)!.preview, isNotNull);
    await b.link.calls.decline();
    await over([a, b]);
    // A voice call has no picture to show.
    await a.link.call(b.id, video: false);
    await until(() => phase(b) == 'ringing', what: 'a voice call to ring');
    await b.link.calls.preview();
    expect(now(b)!.preview, isNull);
    await b.link.calls.decline();
    await over([a, b]);
  });

  test('a call that ends while the ringing camera opens gives it back', () async {
    final (a, b) = await two();
    await a.link.call(b.id, video: true);
    await until(() => phase(b) == 'ringing', what: 'ringing');
    final grant = Completer<void>();
    FakeMedia.permission = grant.future;
    final opening = b.link.calls.preview();
    await a.link.calls.hangup();
    await until(() => now(b) == null, what: 'the call to end on Ben\'s phone');
    grant.complete();
    await opening;
    await over([a, b]);
  });

  test('stopping the protocol releases an active call', () async {
    final (a, b) = await two();
    await a.link.call(b.id, video: false);
    await until(() => phase(b) == 'ringing', what: 'ringing');
    await b.link.calls.accept(withVideo: false);
    await talking(a, b);
    await a.link.stop();
    expect(now(a), isNull);
    await b.link.calls.hangup();
    await over([a, b]);
  });

  test('a call: it rings, they answer, both hear each other, one hangs up', () async {
    final (a, b) = await two();
    expect(a.status(b).canCall, isTrue);
    expect(await a.link.call(b.id, video: false), isNull);
    expect((phase(a), now(a)!.outgoing), ('calling', true));
    await until(() => phase(b) == 'ringing', what: 'Ben\'s phone to ring');
    expect((now(b)!.outgoing, now(b)!.video, now(b)!.cid), (false, false, a.id));
    // A second call at the same time is not possible.
    expect(await a.link.call(b.id, video: true), CallProblem.inCall);
    await b.link.calls.accept(withVideo: false);
    await talking(a, b);
    expect((now(a)!.kind, now(b)!.kind), (PathKind.ipv6, PathKind.ipv6));
    expect(now(a)!.remote!.getAudioTracks(), hasLength(1));
    expect(now(a)!.started, isNotNull);
    await b.link.calls.hangup();
    await over([a, b]);
    expect(a.called, [('Ben', true, CallResult.ok)]);
    expect(b.called, [('Anna', false, CallResult.ok)]);
  });

  test('declined, given up, not answered, busy, not allowed', () async {
    final (a, b) = await two();
    final c = await w.phone('Cleo', Net.home());
    w.friends([a, b, c]);
    await c.on();
    await linked(c, b);

    await a.link.call(b.id, video: false);
    await until(() => phase(b) == 'ringing', what: 'the first ring');
    // Someone else calls Ben meanwhile.
    expect(await c.link.call(b.id, video: false), isNull);
    await until(() => c.called.isNotEmpty, what: 'the busy sign');
    expect(c.called.single, ('Ben', true, CallResult.busy));
    expect((now(c), phase(b), now(b)!.cid), (null, 'ringing', a.id));
    await b.link.calls.decline();
    await over([a, b]);
    expect((a.called.last, b.called.last), (('Ben', true, CallResult.declined), ('Anna', false, CallResult.declined)));

    await a.link.call(b.id, video: false);
    await until(() => phase(b) == 'ringing', what: 'the second ring');
    await a.link.calls.hangup();
    await over([a, b]);
    expect((a.called.last, b.called.last), (('Ben', true, CallResult.cancelled), ('Anna', false, CallResult.missed)));

    await a.link.call(b.id, video: false); // and nobody answers, for 40 s
    expect((phase(a), now(a)!.rings), ('calling', false));
    await until(() => now(a)!.rings, what: 'word that it rings there');
    await until(() => a.called.length == 3 && b.called.length == 3, what: 'the end of ringing', ms: 6000);
    expect((a.called.last, b.called.last), (('Ben', true, CallResult.noAnswer), ('Anna', false, CallResult.missed)));

    b.link.calls.allowed = (_) => false;
    await a.link.call(b.id, video: false);
    await until(() => b.called.length == 4, what: 'the silenced call');
    expect(b.called.last, ('Anna', false, CallResult.silenced));
    await until(() => now(a)!.rings, what: 'word that it rings, though it does not');
    expect((phase(b), phase(a)), (null, 'calling'), reason: 'to Anna it just rings');
    await a.link.calls.hangup();
    await over([a, b]);
  });

  test('no microphone, on either side', () async {
    final (a, b) = await two();
    FakeMedia.allowed = false;
    expect(await a.link.call(b.id, video: false), CallProblem.noMicrophone);
    await over([a, b]);
    expect(a.called, [('Ben', true, CallResult.failed)]);
    expect(b.called, isEmpty);
    FakeMedia.allowed = true;
    await a.link.call(b.id, video: false);
    await until(() => phase(b) == 'ringing', what: 'the ring');
    FakeMedia.allowed = false;
    await b.link.calls.accept(withVideo: false);
    await over([a, b]);
    expect((a.called.last, b.called.last), (('Ben', true, CallResult.declined), ('Anna', false, CallResult.failed)));
  });

  test('a video call: a camera that is off is told, and the sound can be muted', () async {
    final (a, b) = await two();
    await a.link.call(b.id, video: true);
    await until(() => phase(b) == 'ringing', what: 'the ring');
    expect(now(b)!.video, isTrue);
    await b.link.calls.accept(withVideo: false);
    await talking(a, b);
    await until(() => now(a)!.peerCamOff, what: 'word that Ben\'s camera is off');
    expect(now(a)!.remote!.getVideoTracks(), isEmpty);
    a.link.calls.toggleCamera();
    await until(() => now(b)!.peerCamOff, what: 'word that Anna\'s camera is off');
    a.link.calls.toggleCamera();
    await until(() => !now(b)!.peerCamOff, what: 'word that it is on again');
    a.link.calls.toggleMute();
    expect(now(a)!.local!.getAudioTracks().single.enabled, isFalse);
    await a.link.calls.toggleSpeaker();
    expect(now(a)!.speaker, isFalse, reason: 'video calls start on the loudspeaker');
    await a.link.calls.hangup();
    await over([a, b]);
  });

  test('someone who is not linked yet is found first; someone who is not there is not', () async {
    final a = await w.phone('Anna', Net.home()), b = await w.phone('Ben', Net.home());
    w.friends([a, b]);
    a.link.finder.maxOpen = b.link.finder.maxOpen = 0; // nobody is looked for without a reason
    await Future.wait([a.on(), b.on()]);
    await ms(300);
    expect(a.linkedTo(b), isFalse);
    expect(await a.link.call(b.id, video: false), isNull);
    await until(() => phase(b) == 'ringing', what: 'the ring');
    await a.link.calls.hangup();
    await over([a, b]);
    await b.link.stop();
    await until(() => !a.linkedTo(b), what: 'Ben to be gone', ms: 4000);
    final since = Stopwatch()..start();
    expect(await a.link.call(b.id, video: false), CallProblem.unreachable);
    expect(since.elapsedMilliseconds, inInclusiveRange(2300, 3500));
    expect(now(a), isNull);
  });

  test('in the middle of a call one phone changes to another network', () async {
    final (a, b) = await two();
    await a.link.call(b.id, video: false);
    await until(() => phase(b) == 'ringing', what: 'the ring');
    await b.link.calls.accept(withVideo: false);
    await talking(a, b);
    final mine = now(a), theirs = now(b);
    await b.move(Net.home(ipv6: false));
    await until(() => now(a)?.kind == PathKind.ipv4 && now(b)?.kind == PathKind.ipv4, what: 'the other way', ms: 4000);
    await until(() => !mine!.reconnecting && !theirs!.reconnecting, what: 'the sound to be back', ms: 4000);
    await ms(500);
    expect((identical(now(a), mine), identical(now(b), theirs)), (true, true), reason: 'still the same call');
    expect((phase(a), phase(b)), ('active', 'active'));
    await linked(a, b);
    await a.link.calls.hangup();
    await over([a, b]);
    expect(b.called.single.$3, CallResult.ok);
  });

  test('through a contact\'s phone: one call at a time', () async {
    final a = await w.phone('Anna', Net.mobile()), b = await w.phone('Ben', Net.mobile());
    final d = await w.phone('Dora', Net.mobile()), e = await w.phone('Emil', Net.mobile());
    final c = await w.phone('Cleo', Net.home());
    w.friends([a, b, c]);
    w.friends([d, e, c]);
    await c.on();
    await Future.wait([
      for (final p in [a, b, d, e]) p.on(wifi: false),
    ]);
    await Future.wait([linked(a, b), linked(d, e)]);
    expect(await a.link.call(b.id, video: false), isNull);
    await until(() => phase(b) == 'ringing', what: 'the ring');
    await b.link.calls.accept(withVideo: false);
    await talking(a, b);
    expect(now(a)!.kind, PathKind.contact);
    expect(await d.link.call(e.id, video: false), CallProblem.helperBusy);
    expect(d.called.single, ('Emil', true, CallResult.failed));
    await b.link.calls.hangup();
    await over([a, b]);
    await ms(200);
    expect(await d.link.call(e.id, video: false), isNull);
    await until(() => phase(e) == 'ringing', what: 'the other two to have their turn');
    await e.link.calls.decline();
    await over([d, e]);
  });
}
