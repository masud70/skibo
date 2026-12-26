// Calls of a whole group between phones of the pretend internet: ringing,
// coming later, leaving, and phones that go away in the middle of it.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:skibo_link/skibo_link.dart';

import 'fake_media.dart';
import 'fake_rtc.dart';
import 'sim.dart';
import 'support.dart';
import 'world.dart';

void main() {
  late World w;
  setUp(() {
    FakeMedia.install();
    FakePeer.loud.clear();
    w = World();
  });
  tearDown(() async {
    final all = [for (final p in w.phones) ...p.log]
      ..sort((a, b) => int.parse(a.split(' ').first) - int.parse(b.split(' ').first));
    printOnFailure(all.join('\n'));
    await w.close();
  });

  RoomCall? now(Phone p) => p.link.currentCall.value as RoomCall?;
  String? phase(Phone p) => now(p)?.phase;
  Seat? seat(Phone p, Phone other) => now(p)?.people[other.id]?.seat;
  bool hear(Phone a, Phone b) => seat(a, b) == Seat.talking && seat(b, a) == Seat.talking;

  /// What each phone thinks of the others, for a wait that was in vain.
  String picture(List<Phone> all) => [
    for (final p in all)
      '${p.host.name} ${phase(p)}: ${[for (final o in all)
        if (o != p) '${o.host.name} ${seat(p, o)?.name}'].join(', ')}',
  ].join(' | ');

  Future<void> talking(List<Phone> all, {int ms = 6000}) async {
    try {
      await until(
        () => [
          for (final a in all)
            for (final b in all)
              if (a != b) hear(a, b),
        ].every((x) => x),
        ms: ms,
      );
    } catch (_) {
      throw StateError('not all hear each other: ${picture(all)}');
    }
  }

  /// Many phones share one processor, and their clock runs slower.
  int patience(int ms) => w.scale > .1 ? (ms * w.scale * 10).round() : ms;

  Future<List<Phone>> group(List<String> names, {Net Function(int i)? at, bool linked = true}) async {
    final all = <Phone>[];
    for (final (i, name) in names.indexed) {
      all.add(
        await w.phone(name, at?.call(i) ?? (i.isEven ? Net.home() : Net.mobile(ipv6: V6.open)))
          ..inGroup(),
      );
    }
    w.friends(all);
    await Future.wait([for (final p in all) p.on(wifi: p.at.net.inside)]);
    if (linked) {
      await until(
        () => all.every((a) => all.every((b) => a == b || a.linkedTo(b))),
        what: 'the links',
        ms: patience(8000),
      );
    }
    return all;
  }

  Future<void> ringing(List<Phone> all) =>
      until(() => all.every((p) => phase(p) == 'ringing'), what: 'the phones to ring', ms: patience(6000));

  Future<void> over(List<Phone> all) async {
    await until(() => all.every((p) => now(p) == null), what: 'the call to be over', ms: patience(6000));
    await until(() => FakeMedia.open.isEmpty, what: 'the microphones to be given back');
  }

  test('it rings at everyone, all hear each other, and who called can leave without ending it', () async {
    final [a, b, c] = await group(['Anna', 'Ben', 'Cleo']);
    expect(await a.link.rooms.start('group'), isNull);
    expect((phase(a), now(a)!.outgoing), ('calling', true));
    await ringing([b, c]);
    expect((now(b)!.by, now(b)!.cid, now(b)!.video), (a.id, 'group', false));
    await until(() => seat(a, b) == Seat.ringing && seat(a, c) == Seat.ringing, what: 'word that it rings');
    await b.link.rooms.accept();
    await talking([a, b]);
    expect((phase(a), phase(b), phase(c)), ('active', 'active', 'ringing'));
    await c.link.rooms.accept();
    await talking([a, b, c]);
    // One connection for each two, besides the link they have anyway.
    expect(FakePeer.alive, 6 + 6);
    expect(now(a)!.started, isNotNull);

    await a.link.rooms.leave();
    await until(() => seat(b, a) == Seat.left && seat(c, a) == Seat.left, what: 'word that Anna left');
    expect(hear(b, c), isTrue);
    expect(a.link.rooms.inside('group'), unorderedEquals([b.id, c.id]), reason: 'she can come back');
    expect(await a.link.rooms.start('group'), isNull);
    expect((phase(a), now(a)!.outgoing), ('connecting', false));
    await talking([a, b, c]);

    await a.link.rooms.leave();
    await b.link.rooms.leave();
    await over([a, b, c]); // alone, Cleo is in no call any more
    await until(
      () => [a, b, c].every((p) => p.link.rooms.inside('group').isEmpty),
      what: 'all to know that it is over',
    );
    expect((a.ended.first.result, a.ended.first.out, a.ended.first.met), (CallResult.ok, true, 2));
    expect((b.ended.single.result, b.ended.single.out, b.ended.single.by), (CallResult.ok, false, a.id));
    expect(c.ended.single.result, CallResult.ok);
    await until(() => FakePeer.alive == 6, what: 'the connections to be given back');
  });

  test('declined, busy, not answered, given up, not allowed', () async {
    final [a, b, c] = await group(['Anna', 'Ben', 'Cleo']);
    await a.link.rooms.start('group');
    await ringing([b, c]);
    await b.link.rooms.decline();
    await until(() => seat(a, b) == Seat.declined, what: 'the no');
    expect(phase(a), 'calling', reason: 'Cleo may still come');
    await c.link.rooms.decline();
    await over([a, b, c]);
    expect((a.ended.last.result, b.ended.last.result), (CallResult.declined, CallResult.declined));

    // Ben talks to someone else.
    await b.link.call(c.id, video: false);
    await until(() => c.link.currentCall.value?.phase == 'ringing', what: 'the other call');
    await a.link.rooms.start('group');
    await until(() => a.ended.length == 2, what: 'the busy sign');
    expect(a.ended.last.result, CallResult.busy);
    expect((b.ended.last.result, b.ended.last.by), (CallResult.missed, a.id));
    // And who is in a call of a group is busy for others.
    await b.link.calls.hangup();
    await until(() => c.link.currentCall.value == null, what: 'the end of it');
    await a.link.rooms.start('group');
    await ringing([b, c]);
    expect(await b.link.call(c.id, video: false), CallProblem.inCall);
    await a.link.rooms.leave();
    await over([a, b, c]);
    expect((a.ended.last.result, c.ended.last.result), (CallResult.cancelled, CallResult.missed));

    await a.link.rooms.start('group'); // and nobody answers, for 45 s
    await until(() => a.ended.length == 4, what: 'the end of ringing', ms: 7000);
    await over([a, b, c]);
    expect((a.ended.last.result, b.ended.last.result), (CallResult.noAnswer, CallResult.missed));
    expect(a.ended.last.unreached, isEmpty);

    b.link.rooms.allowed = (_, by) => by != a.id;
    await a.link.rooms.start('group');
    await ringing([c]);
    await until(() => b.ended.last.result == CallResult.silenced, what: 'the silenced call');
    expect(phase(b), isNull);
    await c.link.rooms.accept();
    await talking([a, c]);
    // It did not ring, but there is a call, and Ben can come in.
    await b.link.rooms.start('group');
    await talking([a, b, c]);
  });

  test('two who start at the same moment are in one call', () async {
    final [a, b, c] = await group(['Anna', 'Ben', 'Cleo']);
    await Future.wait([a.link.rooms.start('group'), b.link.rooms.start('group')]);
    await talking([a, b]);
    await ringing([c]);
    await c.link.rooms.accept();
    await talking([a, b, c]);
  });

  test('phones that are not linked are found; one that is off is not, and that is told', () async {
    final all = await group(['Anna', 'Ben', 'Cleo'], linked: false);
    final [a, b, c] = all;
    for (final p in all) {
      p.link.finder.maxOpen = 0; // nobody is looked for without a reason
    }
    await c.link.stop();
    await a.link.rooms.start('group');
    await ringing([b]);
    expect(seat(a, c), Seat.away);
    await b.link.rooms.accept();
    await talking([a, b]);
    await until(() => seat(a, c) == Seat.unreached, what: 'the search for Cleo to end', ms: 8000);
    // The links stay, although there is room for none: they carry the call.
    expect((a.linkedTo(b), hear(a, b)), (true, true));
    await a.link.rooms.leave();
    await over([a, b]);
    expect(a.ended.single.unreached, [c.id]);
    await until(() => !a.linkedTo(b), what: 'the link to be put to rest', ms: 4000);
  });

  test('a phone that changes network is heard again; one that goes off is gone after a while', () async {
    final [a, b, c] = await group(['Anna', 'Ben', 'Cleo']);
    await a.link.rooms.start('group');
    await ringing([b, c]);
    await Future.wait([b.link.rooms.accept(), c.link.rooms.accept()]);
    await talking([a, b, c]);
    final started = now(a)!.started;
    await b.move(Net.home(ipv6: false));
    await ms(600); // six seconds
    await talking([a, b, c], ms: 8000);
    expect(now(a)!.started, started, reason: 'still the same call');
    // Its battery is empty: no goodbye.
    c.at.net.udp = false;
    await until(() => seat(a, c) == Seat.left && seat(b, c) == Seat.left, what: 'Cleo to be gone', ms: 8000);
    expect(hear(a, b), isTrue);
    expect(a.link.rooms.inside('group'), [b.id]);
  });

  test('no way between two of them: a third one passes it on, or they hear only the others', () async {
    // Two on mobile data that lets nothing in, and one at home.
    Net at(int i) => i == 0 ? Net.home() : Net.mobile();
    final [a, b, c] = await group(['Anna', 'Ben', 'Cleo'], at: at);
    await b.link.rooms.start('group');
    await ringing([a, c]);
    await Future.wait([a.link.rooms.accept(), c.link.rooms.accept()]);
    await talking([a, b, c]);
    expect(now(b)!.people[c.id]!.kind, PathKind.contact);
    expect(now(b)!.people[a.id]!.kind, isNot(PathKind.contact));
    // Anna's phone helps no more.
    a.link.helpContacts = false;
    await until(() => seat(b, c) == Seat.apart && seat(c, b) == Seat.apart, what: 'the way to be gone', ms: 12000);
    expect((hear(a, b), hear(a, c)), (true, true));
    expect((phase(b), phase(c)), ('active', 'active'));
  });

  test('muted, and who is speaking', () async {
    final [a, b, c] = await group(['Anna', 'Ben', 'Cleo']);
    await a.link.rooms.start('group');
    await ringing([b, c]);
    await b.link.rooms.accept();
    await talking([a, b]);
    a.link.rooms.toggleMute();
    expect(now(a)!.local!.getAudioTracks().single.enabled, isFalse);
    await until(() => now(b)!.people[a.id]!.muted, what: 'word that Anna is muted');
    // Who comes later hears of it too.
    await c.link.rooms.accept();
    await until(() => now(c)!.people[a.id]?.muted ?? false, what: 'the same at Cleo\'s');
    a.link.rooms.toggleMute();
    await until(() => !now(b)!.people[a.id]!.muted, what: 'word that she is not');
    await talking([a, b, c]);
    FakePeer.loud[b.at] = 0.2;
    a.link.rooms.listen(true);
    b.link.rooms.listen(true);
    await until(() => now(a)!.people[b.id]!.speaking && now(b)!.speaking, what: 'Ben to be seen speaking');
    expect((now(a)!.people[c.id]!.speaking, now(a)!.speaking), (false, false));
    b.link.rooms.toggleMute();
    await until(() => !now(a)!.people[b.id]!.speaking && !now(b)!.speaking, what: 'Ben to be quiet');
    a.link.rooms.listen(false);
    b.link.rooms.listen(false);
  });

  test('out of the group is out of its call', () async {
    final [a, b, c] = await group(['Anna', 'Ben', 'Cleo']);
    await a.link.rooms.start('group');
    await ringing([b, c]);
    await Future.wait([b.link.rooms.accept(), c.link.rooms.accept()]);
    await talking([a, b, c]);
    // The admin's page is at everyone's, at Cleo's last.
    a.group = b.group = [a, b];
    a.link.rooms.membersChanged('group');
    b.link.rooms.membersChanged('group');
    expect([...now(a)!.people.keys, ...now(b)!.people.keys], [b.id, a.id]);
    await ms(800);
    expect([...now(a)!.people.keys, ...now(b)!.people.keys], [b.id, a.id], reason: 'she cannot come back in');
    c.group = [];
    c.link.rooms.membersChanged('group');
    await until(() => now(c) == null, what: 'the end at Cleo\'s');
    expect(hear(a, b), isTrue);
    // A stranger's ring is no ring.
    c.group = null;
    await a.link.rooms.leave();
    await until(() => now(b) == null, what: 'the end');
    expect(await c.link.rooms.start('group'), isNull);
    await ms(300);
    expect((phase(a), phase(b)), (null, null));
  });

  test('no microphone, and hanging up while Android asks for it', () async {
    final [a, b] = await group(['Anna', 'Ben']);
    FakeMedia.allowed = false;
    expect(await a.link.rooms.start('group'), CallProblem.noMicrophone);
    expect((a.ended.single.result, b.ended.length), (CallResult.failed, 0));
    FakeMedia.allowed = true;
    final grant = Completer<void>();
    FakeMedia.permission = grant.future;
    final starting = a.link.rooms.start('group');
    await until(() => FakeMedia.asked.last == 'getUserMedia', what: 'the question');
    await a.link.rooms.leave();
    grant.complete();
    expect(await starting, isNull);
    await over([a, b]);
    FakeMedia.permission = null;
    expect((a.ended.last.result, b.ended.length), (CallResult.cancelled, 0));
    await a.link.rooms.start('group');
    await ringing([b]);
    FakeMedia.allowed = false;
    await b.link.rooms.accept();
    await over([a, b]);
    expect((a.ended.last.result, b.ended.last.result), (CallResult.declined, CallResult.failed));
  });

  test('many at once', () async {
    await w.close();
    w = World(scale: crowd);
    final all = await group([for (var i = 0; i < 9; i++) 'P$i']);
    await all.first.link.rooms.start('group');
    await ringing(all.skip(1).toList());
    await Future.wait([for (final p in all.skip(1)) p.link.rooms.accept()]);
    await talking(all, ms: patience(20000));
    await all.first.link.rooms.leave();
    await until(() => all.skip(1).every((p) => seat(p, all.first) == Seat.left), what: 'word that one left');
    await talking(all.skip(1).toList());
  }, timeout: const Timeout(Duration(minutes: 4)));

  /// [a] has [b]'s picture on the screen, and [b]'s phone sends it.
  bool sees(Phone a, Phone b) =>
      now(a)?.people[b.id]?.picture != null && now(a)!.people[b.id]!.camera && FakePeer.film(b.at, a.at).$1 != null;
  Future<void> seen(List<(Phone, Phone)> who, {List<(Phone, Phone)> not = const [], int ms = 6000}) async {
    try {
      await until(() => who.every((p) => sees(p.$1, p.$2)), ms: ms);
      await until(
        () =>
            not.every((p) => now(p.$1)?.people[p.$2.id]?.picture == null && FakePeer.film(p.$2.at, p.$1.at).$1 == null),
        ms: ms,
      );
    } catch (_) {
      String line((Phone, Phone) p) =>
          '${p.$1.host.name} sees ${p.$2.host.name}: ${sees(p.$1, p.$2)}, '
          'camera ${now(p.$1)?.people[p.$2.id]?.camera}, sent ${FakePeer.film(p.$2.at, p.$1.at).$1 != null}';
      throw StateError([...who.map(line), '-- not:', ...not.map(line)].join('\n'));
    }
  }

  /// The cameras that are open, and not the microphones.
  Iterable<RoomCall> filming(List<Phone> all) => all.map(now).nonNulls.where((s) => s.films);

  test('cameras: a video call: with a camera or without, and changing it', () async {
    final [a, b, c] = await group(['Anna', 'Ben', 'Cleo']);
    expect(await a.link.rooms.start('group', video: true), isNull);
    expect((now(a)!.video, now(a)!.films, now(a)!.speaker), (true, true, true));
    expect(now(a)!.picture, isNotNull);
    await ringing([b, c]);
    expect((now(b)!.video, now(b)!.films), (true, false));

    // While it rings, Ben sees himself. Nobody else does.
    await b.link.rooms.preview();
    final mine = now(b)!.picture;
    expect((now(b)!.films, mine != null), (true, true));
    await b.link.rooms.stopPreview();
    expect((now(b)!.films, now(b)!.picture), (false, null));
    await b.link.rooms.preview();
    final film = now(b)!.picture;
    await b.link.rooms.accept(camera: true);
    expect(now(b)!.picture, same(film), reason: 'the picture carries on');
    await c.link.rooms.preview();
    await c.link.rooms.accept();
    await talking([a, b, c]);
    await seen([(a, b), (b, a), (c, a), (c, b)], not: [(a, c), (b, c)]);
    expect((filming([a, b, c]).length, now(c)!.camera, now(c)!.speaker), (2, false, false));
    expect(FakePeer.film(a.at, b.at).$2!.maxBitrate, Rooms.quality(2).bits);

    c.link.rooms.toggleCamera();
    await seen([(a, c), (b, c), (a, b), (b, a)]);
    expect(now(c)!.speaker, isTrue);
    a.link.rooms.toggleCamera();
    await seen([(b, c), (c, b)], not: [(b, a), (c, a)]);
    await until(() => now(a)!.picture == null, what: 'her own picture to go');
    expect(now(a)!.watched, isTrue); // the others

    // With fewer people, each picture is larger.
    await c.link.rooms.leave();
    await seen([(a, b)]);
    await until(() => FakePeer.film(b.at, a.at).$2!.maxBitrate == Rooms.quality(1).bits, what: 'a larger picture');
    await a.link.rooms.leave();
    await over([a, b, c]);
    expect(
      [
        for (final p in [a, b, c]) p.ended.last.video,
      ],
      [true, true, true],
    );
  });

  test('cameras: a voice call gets a camera; whoever comes later sees that, and can bring one', () async {
    final [a, b, c] = await group(['Anna', 'Ben', 'Cleo']);
    await a.link.rooms.start('group');
    await ringing([b, c]);
    await b.link.rooms.preview();
    expect(now(b)!.films, isFalse, reason: 'a voice call has nothing to show');
    await b.link.rooms.accept();
    await c.link.rooms.decline();
    await talking([a, b]);
    await until(() => c.link.rooms.inside('group').length == 2, what: 'Cleo to see the call');
    expect((now(a)!.video, now(a)!.watched, c.link.rooms.isVideo('group')), (false, false, false));
    a.link.rooms.toggleCamera();
    await seen([(b, a)], not: [(a, b)]);
    await until(() => c.link.rooms.isVideo('group'), what: 'Cleo to see that it is video now');
    expect((now(b)!.video, now(b)!.watched), (true, true));

    expect(await c.link.rooms.start('group', video: true), isNull);
    await seen([(a, c), (b, c), (c, a), (b, a)], not: [(a, b), (c, b)]);

    // Another network: the connection is made again, and the picture with it.
    await a.move(Net.home(ipv6: false));
    await ms(600);
    await talking([a, b, c], ms: 15000);
    await seen([(a, c), (b, c), (c, a), (b, a)], ms: 8000);
    for (final p in [a, b, c]) {
      await p.link.rooms.leave();
    }
    await over([a, b, c]);
    await until(() => !c.link.rooms.isVideo('group'), what: 'the end of it');
  });

  test('cameras: no camera: the call goes on with sound', () async {
    final [a, b] = await group(['Anna', 'Ben']);
    FakeMedia.camera = false;
    expect(await a.link.rooms.start('group', video: true), isNull);
    expect((now(a)!.noCamera, now(a)!.camera, now(a)!.films), (true, false, false));
    await ringing([b]);
    await b.link.rooms.preview();
    expect((now(b)!.picture, phase(b)), (null, 'ringing'));
    await b.link.rooms.accept(camera: true);
    await talking([a, b]);
    expect((now(b)!.noCamera, now(b)!.camera), (true, false));
    FakeMedia.camera = true;
    b.link.rooms.toggleCamera();
    await seen([(a, b)], not: [(b, a)]);
    expect(now(b)!.noCamera, isFalse);
    // On and off faster than a camera opens; what counts is the last word.
    for (var i = 0; i < 5; i++) {
      b.link.rooms.toggleCamera();
    }
    await seen([], not: [(a, b), (b, a)]);
    await until(() => FakeMedia.open.length == 2, what: 'two microphones and nothing else');
    // Hung up while the camera opens.
    b.link.rooms.toggleCamera();
    await b.link.rooms.leave();
    await over([a, b]);
  });

  test('cameras: too many people: the cameras go off, and only a person turns them on again', () async {
    await w.close();
    w = World(scale: crowd);
    final all = await group([for (var i = 0; i < 9; i++) 'P$i']), last = all.last, rest = all.take(8).toList();
    await all.first.link.rooms.start('group', video: true);
    await ringing(all.skip(1).toList());
    await Future.wait([for (final p in rest.skip(1)) p.link.rooms.accept(camera: p == rest[1])]);
    await talking(rest, ms: patience(20000));
    await seen([
      for (final p in rest.skip(2)) ...[(p, rest[0]), (p, rest[1])],
    ], ms: patience(9000));
    expect(FakePeer.film(rest[0].at, rest[5].at).$2!.scaleResolutionDownBy, Rooms.quality(7).down);
    expect(now(rest[0])!.crowded, isFalse);

    await last.link.rooms.accept(camera: true);
    await talking(all, ms: patience(20000));
    await until(() => filming(all).isEmpty, what: 'the cameras to go off', ms: patience(9000));
    expect((now(rest[0])!.crowded, now(rest[0])!.camera), (true, false));
    rest[0].link.rooms.toggleCamera();
    expect(now(rest[0])!.camera, isFalse);
    await last.link.rooms.leave();
    await until(() => !now(rest[0])!.crowded, what: 'word that one left');
    await ms(1000);
    expect(filming(all), isEmpty);
    rest[0].link.rooms.toggleCamera();
    await seen([for (final p in rest.skip(1)) (p, rest[0])], ms: patience(9000));
  }, timeout: const Timeout(Duration(minutes: 4)));

  test('cameras: together, the pictures stay at about 1 Mbit/s', () {
    for (var n = 1; n < Rooms.cameras; n++) {
      final q = Rooms.quality(n);
      expect(q.bits * n, inInclusiveRange(800000, 1100000), reason: '$n others');
      // Whole pixels, and an even number of them, as the packing of pictures wants it.
      for (final side in const [640, 360]) {
        final to = side / q.down;
        expect((to - to.round()).abs() < 1e-9 && to.round().isEven, isTrue, reason: '$n others: $to');
      }
    }
    // A contact's phone passes 40 KB/s on, with the sound and the link in it.
    expect(Rooms.quality(1, helped: true).bits / 8, lessThan(15000));
  });

  test('cameras: only one way to pack a picture is offered', () {
    const head = 'v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=rtpmap:111 opus/48000/2\r\n';
    expect(
      Rooms.lean(
        '${head}m=video 9 UDP/TLS/RTP/SAVPF 96 97 98 99 127\r\na=mid:1\r\na=rtpmap:96 VP8/90000\r\n'
        'a=rtcp-fb:96 nack\r\na=rtpmap:97 rtx/90000\r\na=fmtp:97 apt=96\r\na=rtpmap:98 H264/90000\r\n'
        'a=rtcp-fb:98 nack\r\na=fmtp:98 profile-level-id=42e01f\r\na=rtpmap:99 rtx/90000\r\na=fmtp:99 apt=98\r\n'
        'a=rtpmap:127 red/90000\r\na=ssrc:1 cname:x\r\n',
      ),
      '${head}m=video 9 UDP/TLS/RTP/SAVPF 96 97\r\na=mid:1\r\na=rtpmap:96 VP8/90000\r\n'
      'a=rtcp-fb:96 nack\r\na=rtpmap:97 rtx/90000\r\na=fmtp:97 apt=96\r\na=ssrc:1 cname:x\r\n',
    );
    const other = '${head}m=video 9 UDP/TLS/RTP/SAVPF 98\r\na=rtpmap:98 H264/90000\r\n';
    expect(Rooms.lean(other), other);
  });

  test('sound for many takes less room', () {
    const sdp =
        'v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111 63\r\na=rtpmap:111 opus/48000/2\r\n'
        'a=fmtp:111 minptime=10;useinbandfec=1\r\na=rtpmap:63 red/48000/2\r\na=fmtp:63 111/111\r\n';
    expect(
      Rooms.lean(sdp),
      sdp.replaceFirst('useinbandfec=1\r\n', 'useinbandfec=1;usedtx=1;maxaveragebitrate=24000\r\na=ptime:40\r\n'),
    );
    expect(Rooms.lean('v=0\r\n'), 'v=0\r\n');
  });
}
