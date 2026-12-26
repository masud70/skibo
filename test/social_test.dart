import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:skibo/core/invite.dart';
import 'package:skibo/core/node.dart';
import 'package:skibo/core/store.dart';
import 'package:skibo_link/core.dart';

// Who may reach whom, what each phone remembers of a call, profiles and
// strands: two engines without a network, with the links' part played by
// direct calls. phones_test.dart has the same with everything in between.

Future<T> within<T>(Future<T> f, [int s = 10]) => f.timeout(Duration(seconds: s));

/// A JPEG's first bytes, then filler: enough to pass as a photo.
Uint8List jpeg(int size, [int fill = 7]) => Uint8List(size)
  ..fillRange(0, size, fill)
  ..setAll(0, [0xFF, 0xD8, 0xFF, 0xE0]);

void main() {
  late Directory tmp;
  late SkiboNode alice, bob;
  late String a, b;

  Future<SkiboNode> engine(String name) async {
    final n = SkiboNode(Store(Directory('${tmp.path}/$name')), MemoryVault(), port: 0, lan: false);
    await n.load();
    await n.createIdentity(name);
    return n;
  }

  /// A ring from [from] arrives at [to], its signature checked.
  Future<bool> ring(SkiboNode from, SkiboNode to, String type, Map<String, dynamic> body) =>
      to.link.onRing!(from.me!.id, type, body);

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('skibo-social');
    alice = await engine('Alice');
    bob = await engine('Bob');
    a = alice.me!.id;
    b = bob.me!.id;
    // Bob adds Alice with her invite: Bob chose Alice, Alice did not choose Bob.
    final added = alice.events.firstWhere((e) => e.type == 'contact-added');
    await bob.addFromInvite(await alice.inviteLink());
    expect(await ring(bob, alice, 'hello', await bob.greeting(a)), isTrue);
    expect((await within(added)).cid, b);
  });

  tearDown(() async {
    for (final n in [alice, bob]) {
      await n.stop();
    }
    await tmp.delete(recursive: true);
  });

  test('someone who adds me is unknown until I accept them or write back', () async {
    expect(bob.contacts[a]!.known, isTrue);
    expect(alice.contacts[b]!.known, isFalse);
    final accepted = alice.events.firstWhere((e) => e.type == 'accepted');
    await alice.sendText(b, 'Hi Bob');
    expect((await within(accepted)).cid, b);
    expect(alice.contacts[b]!.known, isTrue);
    // Contacts from before this existed count as known.
    expect(Contact.fromJson({'c': alice.contacts[b]!.card.toJson()}).known, isTrue);
  });

  test('who may ring: contacts, and whoever holds my invite of today', () async {
    final carol = await engine('Carol'), c = carol.me!.id;
    PeerCard card(SkiboNode n, {Uint8List? bell, int at = 1, String? name}) =>
        PeerCard(name ?? n.me!.name, n.me!.ed, n.me!.x, bell ?? n.me!.doorbell, const [], bellAt: at);
    // A stranger: nothing, not even with a card, a guessed secret, or a card
    // that names someone else.
    expect(await ring(carol, alice, 'seen', {'ids': const []}), isFalse);
    expect(await ring(carol, alice, 'hello', {'card': card(carol).toJson()}), isFalse);
    expect(await ring(carol, alice, 'hello', {'card': card(carol).toJson(), 'tok': newId(9)}), isFalse);
    expect(await ring(carol, alice, 'hello', {'card': card(bob).toJson(), 'tok': alice.me!.token}), isFalse);
    expect(await ring(carol, alice, 'hello', {'tok': alice.me!.token}), isFalse);
    expect(alice.contacts.keys, [b]);

    // Bob's hello may come again with the old secret: my welcome did not
    // reach him yet. For Carol it is worth nothing any more.
    final old = alice.me!.token;
    await alice.resetInvite();
    expect(await ring(bob, alice, 'hello', {'card': card(bob).toJson(), 'tok': old}), isTrue);
    expect(await ring(carol, alice, 'hello', {'card': card(carol).toJson(), 'tok': old}), isFalse);
    expect(await ring(carol, alice, 'hello', {'card': card(carol).toJson(), 'tok': alice.me!.token}), isTrue);
    expect(alice.contacts.containsKey(c), isTrue);

    // Bob has a new doorbell. An older card that took longer changes nothing.
    final fresh = randomBytes(32);
    expect(await ring(bob, alice, 'welcome', {'card': card(bob, bell: fresh, at: 900).toJson()}), isTrue);
    expect(await ring(bob, alice, 'welcome', {'card': card(bob, at: 5).toJson()}), isTrue);
    expect((alice.contacts[b]!.card.bellAt, b64(alice.contacts[b]!.bell)), (900, b64(fresh)));

    await alice.setBlocked(b, true);
    expect(await ring(bob, alice, 'welcome', {'card': card(bob, name: 'Robert', at: 1000).toJson()}), isFalse);
    expect(alice.contacts[b]!.name, 'Bob');
    await carol.stop();
  });

  test('read receipts: only for messages of mine, each counted once', () async {
    await bob.sendText(a, 'one');
    await bob.sendText(a, 'two');
    final [one, two] = await bob.messages(a);
    var told = 0;
    final sub = bob.events.where((e) => e.type == 'status').listen((_) => told++);
    // "Seen" can come before word of the delivery: then they have it, too.
    expect(
      await ring(alice, bob, 'seen', {
        'ids': [two.id, 'not mine', 7],
      }),
      isTrue,
    );
    await pumpEventQueue();
    expect((one.st, two.st, told), ('pending', 'seen', 1));
    expect(bob.pending(a).map((e) => e['id']), [one.id]);
    await bob.ack(a, two.id);
    expect(two.st, 'seen');
    expect(
      await ring(alice, bob, 'seen', {
        'ids': [two.id],
      }),
      isTrue,
    );
    expect(await ring(alice, bob, 'seen', {'ids': 'rubbish'}), isTrue);
    await pumpEventQueue();
    expect(told, 1);
    await sub.cancel();
    // It is all on the disk.
    final again = SkiboNode(bob.store, bob.vault, port: 0, lan: false);
    await again.load();
    expect([for (final m in await again.messages(a)) m.st], ['pending', 'seen']);
  });

  test('each call is kept with who made it, how it ended and how long it took', () async {
    await alice.logCall(b, out: true, video: false, result: CallResult.ok, secs: 136);
    await alice.logCall(b, out: false, video: true, result: CallResult.missed);
    await alice.logCall(b, out: true, video: true, result: CallResult.noAnswer);
    await alice.logCall(b, out: false, video: false, result: CallResult.silenced);
    final texts = [for (final m in await alice.messages(b)) m.text];
    expect(texts, ['Voice call · 2 min 16 sec', 'Missed video call', 'Video call · No answer', 'Silenced voice call']);
    expect(alice.contacts[b]!.lastText, 'Silenced voice call');

    // Read back after a restart.
    final again = SkiboNode(alice.store, alice.vault, port: 0, lan: false);
    await again.load();
    final calls = await again.messages(b);
    expect(
      [for (final m in calls) (m.out, m.video, m.result, m.secs)],
      [
        (true, false, CallResult.ok, 136),
        (false, true, CallResult.missed, 0),
        (true, true, CallResult.noAnswer, 0),
        (false, false, CallResult.silenced, 0),
      ],
    );

    // Calls logged before these details existed are read from their words.
    Msg old(String text) => Msg.fromJson({'id': 'x', 'o': true, 'ts': 1, 'x': text, 'k': 'call', 'st': 'delivered'});
    expect((old('Missed video call').out, old('Missed video call').result), (false, CallResult.missed));
    expect((old('Call · 2:16').secs, old('Call · 2:16').result), (136, CallResult.ok));
    expect(old('Video call · Declined').result, CallResult.declined);
    expect(old('Call · Cancelled').result, CallResult.cancelled);
    expect(old('Call failed: no direct path').result, CallResult.failed);
    expect(Msg.talkTime(45), '45 sec');
    expect(Msg.talkTime(3600 + 5 * 60), '1 hr 5 min');

    // A call that could not get through leaves a note on the other phone. The
    // same one twice is one, and a broken one is none.
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final body in [
      {'video': true, 'id': 'note-1', 'at': now},
      {'video': false, 'id': 'note-2', 'at': now + 1},
      {'video': false, 'id': 'note-2', 'at': now + 1},
      {'video': false, 'at': 'now'},
    ]) {
      expect(await ring(alice, bob, 'note', body), isTrue);
    }
    expect(
      [for (final m in await bob.messages(a)) (m.out, m.video, m.result, m.text, m.ts)],
      [
        (false, true, CallResult.missed, 'Missed video call', now),
        (false, false, CallResult.missed, 'Missed voice call', now + 1),
      ],
    );
    expect(bob.contacts[a]!.unread, 2);
  });

  test('a new name is only a name: the identity, keys and safety number stay', () async {
    final id = alice.me!.id, ed = alice.me!.ed, x = alice.me!.x, token = alice.me!.token;
    final safety = alice.safetyNumberWith(b);
    final named = alice.events.firstWhere((e) => e.type == 'me');
    await alice.rename('Alicia');
    await within(named);
    expect((alice.me!.id, alice.me!.ed, alice.me!.x, alice.me!.token), (id, ed, x, token));
    expect(alice.safetyNumberWith(b), safety);
    expect(bob.safetyNumberWith(a), safety);
    // It survives a restart, still the same identity.
    final again = SkiboNode(alice.store, alice.vault, port: 0, lan: false);
    await again.load();
    expect((again.me!.name, again.me!.id), ('Alicia', id));
    // Bob keeps the same contact and only learns the new name.
    await bob.setAlias(a, 'My sister');
    expect(await bob.onProfile(a, 'Alicia', ''), isFalse);
    // Her new name is kept beside what I call her. What I send never has it.
    expect((bob.contacts[a]!.name, bob.contacts[a]!.ownName), ('My sister', 'Alicia'));
    expect(jsonEncode(bob.contacts[a]!.card.toJson()), isNot(contains('sister')));
    await bob.setAlias(a, ' ');
    expect((bob.contacts.length, bob.contacts[a]!.name), (1, 'Alicia'));
  });

  test('profiles: a new name and photo reach contacts; removing the photo too', () async {
    await bob.setPhoto(jpeg(2000));
    expect(bob.myPhotoV, isNotEmpty);
    // What the data channel carries: Bob's name and photo version.
    expect(await alice.onProfile(b, 'Bobby', bob.myPhotoV), isTrue);
    expect(alice.contacts[b]!.name, 'Bobby');
    await alice.onPhoto(b, bob.myPhotoV, bob.myPhoto);
    expect(alice.photos[b], bob.myPhoto);
    // The same version again: nothing to fetch.
    expect(await alice.onProfile(b, 'Bobby', bob.myPhotoV), isFalse);
    // Not a picture, or far too big: ignored.
    await alice.onPhoto(b, 'v2', Uint8List.fromList(List.filled(100, 1)));
    await alice.onPhoto(b, 'v3', jpeg(300 * 1024));
    expect(alice.photos[b], bob.myPhoto);

    // Both survive a restart.
    final again = SkiboNode(alice.store, alice.vault, port: 0, lan: false);
    await again.load();
    expect(again.photos[b], bob.myPhoto);
    final bobAgain = SkiboNode(bob.store, bob.vault, port: 0, lan: false);
    await bobAgain.load();
    expect(bobAgain.myPhotoV, bob.myPhotoV);

    await bob.setPhoto(null);
    expect(await alice.onProfile(b, 'Bobby', ''), isFalse);
    expect(alice.photos.containsKey(b), isFalse);
  });

  test('strands: shared with known contacts, photos fetched, seen, gone after a day', () async {
    final photo = jpeg(150 * 1024, 3);
    await bob.postStrand(kind: 'text', text: 'Morning!', bg: 2);
    await bob.postStrand(kind: 'photo', text: 'The view', image: photo);
    expect(bob.strandsOf(''), hasLength(2));

    // Alice has not accepted Bob: his strands are not taken.
    expect(await alice.onStrands(b, bob.strandList()), isEmpty);
    expect(alice.strandsOf(b), isEmpty);

    await alice.accept(b);
    final need = await alice.onStrands(b, bob.strandList());
    final photoId = bob.strandsOf('').last.id;
    expect(need, [photoId]);
    expect(alice.strandsOf(b).map((s) => s.text), ['Morning!', 'The view']);
    expect(alice.strandOwners, [b]);
    expect(await alice.strandImage(b, photoId), isNull);
    await alice.onStrandImage(b, photoId, (await bob.strandImage('', photoId))!);
    expect(await alice.strandImage(b, photoId), photo);
    expect(await alice.onStrands(b, bob.strandList()), isEmpty); // nothing more to fetch

    // Seen: Bob learns who saw it, and nobody else can say so.
    expect(alice.strandSeen(b, photoId), isFalse);
    await alice.markStrandSeen(b, photoId);
    expect(alice.strandSeen(b, photoId), isTrue);
    expect(await ring(alice, bob, 'strand-seen', {'id': photoId}), isTrue);
    expect(await ring(await engine('Carol'), bob, 'strand-seen', {'id': photoId}), isFalse);
    expect(bob.viewersOf(photoId), {a});

    // Malformed entries from another phone are dropped.
    await alice.onStrands(b, [
      ...bob.strandList(),
      {'id': '../etc', 'ts': DateTime.now().millisecondsSinceEpoch, 't': 'text', 'x': 'x'},
      {'id': 'abcdef', 'ts': 'now', 't': 'text', 'x': 'x'},
      {'id': 'abcdeg', 'ts': DateTime.now().millisecondsSinceEpoch, 't': 'video', 'x': 'x'},
    ]);
    expect(alice.strandsOf(b), hasLength(2));

    // Bob deletes one: his next list no longer has it, and Alice lets it go.
    await bob.deleteStrand(photoId);
    await alice.onStrands(b, bob.strandList());
    expect(alice.strandsOf(b).map((s) => s.id), isNot(contains(photoId)));
    expect(await alice.strandImage(b, photoId), isNull);

    // A day later, strands are gone from both phones.
    final day = DateTime.now().subtract(const Duration(hours: 25)).millisecondsSinceEpoch;
    await alice.onStrands(b, [
      {'id': 'oldone', 'ts': day, 't': 'text', 'x': 'yesterday'},
    ]);
    expect(alice.strandsOf(b), isEmpty);
    expect(alice.strandOwners, isEmpty);
  });

  test('my strands and who saw them survive a restart', () async {
    final s = await bob.postStrand(kind: 'text', text: 'Still here', bg: 1);
    await bob.onStrandSeen(a, s.id);
    final again = SkiboNode(bob.store, bob.vault, port: 0, lan: false);
    await again.load();
    expect(again.strandsOf('').single.text, 'Still here');
    expect(again.viewersOf(s.id), {a});
  });
}
