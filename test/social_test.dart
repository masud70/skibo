import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:skibo/core/node.dart';
import 'package:skibo/core/store.dart';

// Who may reach whom, what each phone remembers of a call, profiles and
// strands: two real engines over loopback, with the data channel's part
// played by direct calls.

Future<T> within<T>(Future<T> f, [int s = 10]) => f.timeout(Duration(seconds: s));

/// A JPEG's first bytes, then filler: enough to pass as a photo.
Uint8List jpeg(int size, [int fill = 7]) => Uint8List(size)
  ..fillRange(0, size, fill)
  ..setAll(0, [0xFF, 0xD8, 0xFF, 0xE0]);

void main() {
  late Directory tmp;
  late SkiboNode alice, bob;
  late String a, b;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('skibo-social');
    alice = SkiboNode(Store(Directory('${tmp.path}/a')), MemoryVault(), port: 0, lan: false);
    bob = SkiboNode(Store(Directory('${tmp.path}/b')), MemoryVault(), port: 0, lan: false);
    for (final (n, name) in [(alice, 'Alice'), (bob, 'Bob')]) {
      await n.load();
      await n.createIdentity(name);
      await n.start();
    }
    // Bob adds Alice with her invite: Bob chose Alice, Alice did not choose Bob.
    final added = alice.events.firstWhere((e) => e.type == 'contact-added');
    await bob.addFromInvite(await alice.inviteLink());
    await within(added);
    a = alice.me!.id;
    b = bob.me!.id;
  });

  tearDown(() async {
    await alice.stop();
    await bob.stop();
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

  test('a blocked contact gets no answer: no knock, ring, message or strand', () async {
    await alice.accept(b);
    final env = (await bob.sendText(a, 'before')).id;
    expect(await alice.receive(b, bob.pending(a).single), env);

    await alice.setBlocked(b, true);
    // Knocks go unanswered, as if Alice's phone were not there.
    bob.contacts[a]!.addrs = ['127.0.0.1:${alice.dht.port}'];
    expect(await bob.knock(a), isFalse);
    // Rings are dropped unread.
    var rang = false;
    final sub = alice.events.where((e) => e.type == 'offer' || e.type == 'message').listen((_) => rang = true);
    await bob.sendRing(a, 'offer', {'sid': 'x', 'sdp': 'v=0'});
    await bob.sendMissedNote(a, video: false);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(rang, isFalse);
    await sub.cancel();
    // Messages are not taken, so Bob's phone never sees them delivered.
    await bob.sendText(a, 'after');
    expect(await alice.receive(b, bob.pending(a).last), isNull);
    expect(alice.contacts[b]!.unread, 0); // blocking cleared it, and nothing new counts
    // Nor are profiles or strands.
    expect(await alice.onProfile(b, 'Robert', 'v1'), isFalse);
    expect(alice.contacts[b]!.name, 'Bob');
    await bob.postStrand(kind: 'text', text: 'hello');
    expect(await alice.onStrands(b, bob.strandList()), isEmpty);
    expect(alice.strandsOf(b), isEmpty);

    // Unblocked, Bob is heard again, but what he wrote while blocked is
    // only taken off his phone, never shown.
    await alice.setBlocked(b, false);
    expect(await bob.knock(a), isTrue);
    expect(await alice.receive(b, bob.pending(a).last), isNotNull);
    expect((await alice.messages(b)).map((m) => m.text), isNot(contains('after')));
    await bob.sendText(a, 'unblocked');
    expect(await alice.receive(b, bob.pending(a).last), isNotNull);
    expect((await alice.messages(b)).last.text, 'unblocked');
    expect(alice.contacts[b]!.unread, 1);
  });

  /// Hands every envelope waiting on [from] for [to] over, as the data channel does.
  Future<int> deliver(SkiboNode from, SkiboNode to) async {
    var n = 0;
    for (final env in from.pending(to.me!.id)) {
      final id = await to.receive(from.me!.id, env);
      if (id != null) {
        await from.ack(to.me!.id, id);
        n++;
      }
    }
    return n;
  }

  test('a backup restored on a new phone: the same person, the history, and chats go on', () async {
    await alice.accept(b);
    await bob.sendText(a, 'Hi Alice');
    await alice.sendText(b, 'Hi Bob');
    expect((await deliver(bob, alice), await deliver(alice, bob)), (1, 1));
    final archive = await alice.exportArchive();
    final history = [for (final m in await alice.messages(b)) m.text];
    expect(history, unorderedEquals(['Hi Alice', 'Hi Bob']));
    expect(archive['docs'], isNot(contains('sessions')));

    // After the backup the chat goes on, then Alice's phone is lost.
    await bob.sendText(a, 'Lunch?');
    expect(await deliver(bob, alice), 1);

    // A new phone, restored from the backup: same identity, contacts and history.
    final phone = SkiboNode(Store(Directory('${tmp.path}/a2')), MemoryVault(), port: 0, lan: false);
    await phone.load();
    await phone.importArchive(archive);
    expect(phone.me!.id, a);
    expect(phone.contacts[b]!.name, 'Bob');
    expect([for (final m in await phone.messages(b)) m.text], history);
    expect(phone.safetyNumberWith(b), alice.safetyNumberWith(b));

    // Bob still writes in the old session: the new phone cannot read that,
    // and asks him to start over (its "sync" was already waiting for him).
    await bob.sendText(a, 'Are you there?');
    expect(await phone.receive(b, bob.pending(a).last), isNull);
    expect(await deliver(phone, bob), 1);
    // Bob starts over too and seals what the new phone has not had again.
    expect(await deliver(bob, phone), 1);
    expect([for (final m in await phone.messages(b)) m.text].last, 'Are you there?');
    // And both write on.
    await phone.sendText(b, 'New phone!');
    expect(await deliver(phone, bob), 1);
    expect((await bob.messages(a)).last.text, 'New phone!');
    await bob.sendText(a, 'Welcome back');
    expect(await deliver(bob, phone), 1);
    expect((await phone.messages(b)).last.text, 'Welcome back');
    expect(phone.contacts[b]!.epoch, bob.contacts[a]!.epoch);
  });

  test('a new invite link turns the old ones off', () async {
    final carol = SkiboNode(Store(Directory('${tmp.path}/c')), MemoryVault(), port: 0, lan: false);
    await carol.load();
    await carol.createIdentity('Carol');
    await carol.start();
    final old = await alice.inviteLink();
    await alice.resetInvite();
    await carol.addFromInvite(old);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(alice.contacts.containsKey(carol.me!.id), isFalse);
    // Bob, already a contact, is not affected.
    final heard = alice.events.firstWhere((e) => e.type == 'offer');
    await bob.sendRing(a, 'offer', {'sid': 'y', 'sdp': 'v=0'});
    expect((await within(heard)).cid, b);
    await carol.stop();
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
    expect([for (final m in calls) (m.out, m.video, m.result, m.secs)], [
      (true, false, CallResult.ok, 136),
      (false, true, CallResult.missed, 0),
      (true, true, CallResult.noAnswer, 0),
      (false, false, CallResult.silenced, 0),
    ]);

    // Calls logged before these details existed are read from their words.
    Msg old(String text) => Msg.fromJson({'id': 'x', 'o': true, 'ts': 1, 'x': text, 'k': 'call', 'st': 'delivered'});
    expect((old('Missed video call').out, old('Missed video call').result), (false, CallResult.missed));
    expect((old('Call · 2:16').secs, old('Call · 2:16').result), (136, CallResult.ok));
    expect(old('Video call · Declined').result, CallResult.declined);
    expect(old('Call · Cancelled').result, CallResult.cancelled);
    expect(old('Call failed: no direct path').result, CallResult.failed);
    expect(Msg.talkTime(45), '45 sec');
    expect(Msg.talkTime(3600 + 5 * 60), '1 hr 5 min');

    // A call that could not get through leaves a note on the other phone.
    final note = bob.events.firstWhere((e) => e.type == 'message');
    await alice.sendMissedNote(b, video: true);
    final m = (await within(note)).data as Msg;
    expect((m.out, m.video, m.result, m.text), (false, true, CallResult.missed, 'Missed video call'));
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
    expect(await bob.onProfile(a, 'Alicia', ''), isFalse);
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

    // Seen: once, and Bob learns who saw it.
    expect(await alice.markStrandSeen(b, photoId), isTrue);
    expect(await alice.markStrandSeen(b, photoId), isFalse);
    await bob.onStrandSeen(a, photoId);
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
