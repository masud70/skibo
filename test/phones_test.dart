// Two and more whole phones: what people do with Skibo, from the invite to a
// lost phone, wherever they are.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:skibo/core/invite.dart';
import 'package:skibo/core/node.dart';
import 'package:skibo/core/store.dart';
import 'package:skibo/rtc/rtc.dart';
import 'package:skibo_link/core.dart';

import '../packages/skibo_link/test/fake_media.dart';
import 'phones.dart';

/// A JPEG's first bytes, then filler: enough to pass as a photo.
Uint8List jpeg(int size, [int fill = 7]) => Uint8List(size)
  ..fillRange(0, size, fill)
  ..setAll(0, [0xFF, 0xD8, 0xFF, 0xE0]);

void main() {
  late Phones w;
  setUp(() async => w = await Phones.create());
  tearDown(() async {
    printOnFailure(w.log);
    await w.close();
  });

  Future<void> linked(Phone a, Phone b, {int ms = 6000}) =>
      until(() => a.linkedTo(b) && b.linkedTo(a), what: 'a link ${a.name} – ${b.name}', ms: ms);

  test('an invite from far away; then a message: waiting, sent, delivered, seen', () async {
    final a = await w.phone('Anna', Net.home()), b = await w.phone('Ben', Net.mobile(ipv6: V6.open), wifi: false);
    await b.node.addFromInvite(await a.node.inviteLink());
    expect(b.node.isUnconfirmed(a.id), isTrue);
    final hi = await b.node.sendText(a.id, 'Hi Anna, it is Ben');
    expect(hi.st, 'pending');
    await b.state(a, hi, 'delivered');
    await until(() => !b.node.isUnconfirmed(a.id), what: 'Anna to say welcome');
    expect((a.node.contacts[b.id]!.name, a.node.contacts[b.id]!.known), ('Ben', false));
    expect(a.node.contacts[b.id]!.unread, 1);

    // Anna reads it, but has not said yet that she knows Ben: he is not told.
    await a.node.markRead(b.id);
    await ms(500);
    expect(hi.st, 'delivered');
    await a.node.accept(b.id);
    await b.state(a, hi, 'seen');

    // From now on, both see at once what was read.
    final back = await a.node.sendText(b.id, 'Hello Ben!');
    await a.state(b, back, 'delivered');
    await b.node.markRead(a.id);
    await a.state(b, back, 'seen');
    expect(await a.chat(b), ['they: Hi Anna, it is Ben', 'me: Hello Ben! (seen)']);
    expect(await b.chat(a), ['me: Hi Anna, it is Ben (seen)', 'they: Hello Ben!']);

    // It is all still there after a restart, also what "seen" said.
    await b.off();
    await b.on();
    expect(await b.chat(a), ['me: Hi Anna, it is Ben (seen)', 'they: Hello Ben!']);
    await linked(a, b);
    expect(a.node.safetyNumberWith(b.id), b.node.safetyNumberWith(a.id));
  });

  test('the phone that made the invite is off: it lands when it is on again', () async {
    final a = await w.phone('Anna', Net.home()), b = await w.phone('Ben', Net.home());
    final link = await a.node.inviteLink();
    await a.off();
    await b.node.addFromInvite(link);
    final m = await b.node.sendText(a.id, 'Are you there?');
    await b.state(a, m, 'sent');
    expect(b.node.isUnconfirmed(a.id), isTrue);
    expect(b.status(a).canCall, isFalse);
    await b.off(); // and Ben is away when Anna comes
    await a.on();
    await until(() => a.knows(b), what: 'Ben to be there');
    await until(() => a.node.contacts[b.id]!.unread == 1, what: 'his message');
    expect(await a.chat(b), ['they: Are you there?']);
    await b.on();
    await until(() => !b.node.isUnconfirmed(a.id), what: 'the welcome', ms: 8000);
    await b.state(a, (await b.node.messages(a.id)).single, 'delivered');
  });

  test('no way between two phones: messages get across, a call leaves a note', () async {
    final home = Net.home();
    final a = await w.phone('Anna', home), b = await w.phone('Ben', home);
    await w.meet(a, b);
    await linked(a, b);
    expect(a.status(b).kind, PathKind.sameWifi);
    // Both leave, for mobile networks that let nothing in.
    await Future.wait([a.move(Net.mobile(), wifi: false), b.move(Net.mobile(), wifi: false)]);
    final m = await a.node.sendText(b.id, 'On the train now');
    await a.state(b, m, 'delivered', ms: 9000);
    await b.node.markRead(a.id);
    await a.state(b, m, 'seen', ms: 9000);
    expect((a.linkedTo(b), a.status(b).canCall), (false, false));

    final said = await a.rtc.startCall(b.id, video: true);
    expect(said, "Couldn't reach Ben. They'll see a missed call.");
    final before = await b.node.messages(a.id);
    await until(() => before.last.kind == 'call', what: 'the note', ms: 9000);
    expect((before.last.out, before.last.text, before.last.result), (false, 'Missed video call', CallResult.missed));
    expect((await a.node.messages(b.id)).last.text, 'Video call · Couldn’t connect');
    // The list of calls follows a moment after the chat.
    final calls = await b.node.calls();
    await until(() => calls.isNotEmpty, what: 'the call in the list');
    expect([for (final (cid, m) in calls) (cid, m.text)], [(a.id, 'Missed video call')]);
    // Once, however it came.
    await ms(1500);
    expect(before.where((m) => m.kind == 'call'), hasLength(1));
  });

  test('blocking: nothing gets through, and the others follow to a new doorbell', () async {
    final home = Net.home();
    final a = await w.phone('Anna', home), b = await w.phone('Ben', home), c = await w.phone('Cleo', Net.home());
    await w.meet(a, b);
    await w.meet(a, c);
    await Future.wait([linked(a, b), linked(a, c)]);
    await b.node.sendText(a.id, 'before');
    await until(() => a.node.contacts[b.id]!.unread == 1, what: 'the first message');
    final old = a.node.me!.doorbell;

    await a.node.setBlocked(b.id, true);
    expect(a.node.contacts[b.id]!.unread, 0);
    expect(a.node.me!.doorbell, isNot(old));
    await until(() => !b.linkedTo(a), what: 'the link to end');
    // Everything Ben tries now, also after both went elsewhere.
    final m = await b.node.sendText(a.id, 'why?');
    await b.node.sendMissedNote(a.id, video: false);
    await until(() => bytesEqual(c.node.contacts[a.id]!.card.doorbell, a.node.me!.doorbell), what: 'Cleo to be told');
    await Future.wait([a.move(Net.home()), b.move(Net.home())]);
    await b.node.setPhoto(jpeg(900));
    await b.node.rename('Benjamin');
    await b.node.postStrand(kind: 'text', text: 'hello?');
    b.rtc.retry(a.id);
    await ms(4500);
    expect(await a.chat(b), ['they: before']);
    expect((a.linkedTo(b), b.linkedTo(a), m.st == 'delivered'), (false, false, false));
    expect((a.node.contacts[b.id]!.name, a.node.photos[b.id]), ('Ben', null));
    expect(a.node.strandsOf(b.id), isEmpty);
    // Ben still knows the old doorbell only. Nothing there says where Anna is.
    expect(b.node.contacts[a.id]!.card.doorbell, old);
    expect(b.node.contacts[a.id]!.addrs.any((x) => x.contains(a.at.net.v4Public!)), isFalse);

    // Cleo finds her where she went.
    await linked(a, c);
    final hi = await c.node.sendText(a.id, 'New flat?');
    await c.state(a, hi, 'delivered');

    // Unblocked, Ben is heard again; what he wrote meanwhile is not shown.
    await a.node.setBlocked(b.id, false);
    await linked(a, b, ms: 9000);
    await until(() => m.st == 'delivered', what: 'his old message to be taken off his phone');
    final again = await b.node.sendText(a.id, 'Friends again?');
    await b.state(a, again, 'delivered');
    expect(await a.chat(b), ['they: before', 'they: Friends again?']);
    await until(() => a.node.contacts[b.id]!.name == 'Benjamin' && a.node.photos[b.id] != null, what: 'who he is now');
  });

  test('a new invite turns the old ones off; contacts stay', () async {
    final a = await w.phone('Anna', Net.home()), b = await w.phone('Ben', Net.home());
    await w.meet(a, b);
    final old = await a.node.inviteLink();
    await a.node.resetInvite();
    final c = await w.phone('Cleo', Net.home());
    await c.node.addFromInvite(old);
    await c.node.sendText(a.id, 'Hi, got your link');
    await ms(5000);
    expect(a.knows(c), isFalse);
    expect(c.linkedTo(a), isFalse);
    await linked(a, b);
    // With the new one it works.
    await c.node.addFromInvite(await a.node.inviteLink());
    await until(() => a.knows(c), what: 'Cleo', ms: 8000);
    await until(() => a.node.contacts[c.id]!.unread == 1, what: 'what she wrote');
  });

  for (final first in ['the old one', 'the new phone']) {
    test('a lost phone: set up again from a backup, the chat goes on; $first writes first', () async {
      final a = await w.phone('Anna', Net.home()), b = await w.phone('Ben', Net.home());
      await w.meet(a, b);
      final hi = await b.node.sendText(a.id, 'Hi Anna'), hello = await a.node.sendText(b.id, 'Hi Ben');
      await b.state(a, hi, 'delivered');
      await a.state(b, hello, 'delivered');
      final archive = await a.node.exportArchive();
      expect((archive['docs'] as Map).keys, isNot(contains('sessions')));
      final number = a.node.safetyNumberWith(b.id);
      // The chat goes on, then the phone is lost.
      final late = await b.node.sendText(a.id, 'Lunch?');
      await b.state(a, late, 'delivered');
      await a.off();

      Msg? wrote;
      if (first == 'the old one') {
        wrote = await b.node.sendText(a.id, 'Are you there?');
        await b.state(a, wrote, 'sent');
      }
      await a.on(archive: archive);
      expect((await a.chat(b)).toSet(), {'they: Hi Anna', 'me: Hi Ben (delivered)'});
      expect(a.node.safetyNumberWith(b.id), number);
      final now = await a.node.sendText(b.id, 'New phone!');
      await a.state(b, now, 'delivered', ms: 9000);
      if (wrote != null) await b.state(a, wrote, 'delivered', ms: 9000);
      final welcome = await b.node.sendText(a.id, 'Welcome back');
      await b.state(a, welcome, 'delivered');
      await a.node.markRead(b.id);
      await b.state(a, welcome, 'seen');
      expect(a.node.contacts[b.id]!.epoch, b.node.contacts[a.id]!.epoch);
      expect(a.node.contacts[b.id]!.epoch, greaterThan(0));
      expect((await a.chat(b)).toSet(), {
        'they: Hi Anna', 'me: Hi Ben (delivered)', 'me: New phone! (delivered)', 'they: Welcome back', //
        if (wrote != null) 'they: Are you there?',
      });
      expect(await b.chat(a), hasLength(wrote == null ? 5 : 6), reason: 'Ben has everything, once');
    });
  }

  test('a name, a photo and strands: over a direct link at once, big photos not through a contact', () async {
    final a = await w.phone('Anna', Net.mobile(), wifi: false), b = await w.phone('Ben', Net.mobile(), wifi: false);
    final c = await w.phone('Cleo', Net.home());
    await w.meet(a, c);
    await w.meet(b, c);
    await w.meet(a, b);
    await linked(a, b, ms: 9000);
    expect((a.status(b).kind, a.status(b).via), (PathKind.contact, c.id));

    await b.node.rename('Ben K.');
    await b.node.setPhoto(jpeg(40 * 1024));
    await until(() => a.node.photos[b.id] != null, what: 'his photo');
    expect(a.node.contacts[b.id]!.name, 'Ben K.');
    expect(a.node.photos[b.id], b.node.myPhoto);

    final photo = jpeg(150 * 1024, 3);
    final words = await b.node.postStrand(kind: 'text', text: 'Morning!', bg: 2);
    final view = await b.node.postStrand(kind: 'photo', text: 'The view', image: photo);
    await until(() => a.node.strandsOf(b.id).length == 2, what: 'the strands');
    await a.node.markStrandSeen(b.id, words.id);
    await until(() => b.node.viewersOf(words.id).contains(a.id), what: 'word that Anna saw it');
    await ms(800);
    expect(await a.node.strandImage(b.id, view.id), isNull, reason: 'that would take Cleo’s phone too long');

    // At home they have a direct link, and it comes.
    final home = Net.home();
    await Future.wait([a.move(home), b.move(home)]);
    Uint8List? got;
    for (var i = 0; i < 100 && got == null; i++) {
      await ms(100);
      got = await a.node.strandImage(b.id, view.id);
    }
    expect(got, photo);
    expect(a.status(b).kind, PathKind.sameWifi);
    await b.node.deleteStrand(view.id);
    await until(() => a.node.strandsOf(b.id).length == 1, what: 'the deleted one to go');

    // Seen while there is no link: told later.
    final later = await b.node.postStrand(kind: 'text', text: 'Good night');
    await until(() => a.node.strandsOf(b.id).any((s) => s.id == later.id), what: 'the last one');
    await b.off();
    await until(() => !a.linkedTo(b), what: 'Ben to be gone', ms: 9000);
    await a.node.markStrandSeen(b.id, later.id);
    await b.on();
    await until(() => b.node.viewersOf(later.id).contains(a.id), what: 'word of it', ms: 9000);
  });

  test('a call: both phones keep it with who called, how it ended and how long it took', () async {
    FakeMedia.install();
    final home = Net.home();
    final a = await w.phone('Anna', home), b = await w.phone('Ben', home);
    await w.meet(a, b);
    await linked(a, b);
    expect(await a.rtc.startCall(b.id, video: false), isNull);
    expect(await a.rtc.startCall(b.id, video: false), 'You are already in a call.');
    await until(() => b.rtc.call.value?.phase == 'ringing', what: 'it to ring');
    await b.rtc.accept(withVideo: false);
    await until(() => a.rtc.call.value?.phase == 'active' && b.rtc.call.value?.phase == 'active', what: 'the call');
    final call = a.rtc.call.value! as CallSession;
    expect((call.kind, call.outgoing), (PathKind.sameWifi, true));
    await ms(1100);
    await b.rtc.hangup();
    await until(() => a.rtc.call.value == null && b.rtc.call.value == null, what: 'the end');
    await until(() => a.events.contains('message') && b.events.contains('message'), what: 'the note in both chats');
    for (final (p, o, out) in [(a, b, true), (b, a, false)]) {
      final (cid, m) = (await p.node.calls()).single;
      expect((cid, m.out, m.result, m.video), (o.id, out, CallResult.ok, false));
      expect(m.secs, inInclusiveRange(1, 3));
    }

    // Someone whose calls may not ring here hears it ring all the same.
    b.rtc.callAllowed = (_) => false;
    expect(await a.rtc.startCall(b.id, video: true), isNull);
    final hers = await a.node.calls(), his = await b.node.calls();
    await until(() => hers.length == 2 && his.length == 2, what: 'it to give up', ms: 6000);
    expect((a.rtc.call.value, b.rtc.call.value), (null, null));
    expect((hers.first.$2.text, his.first.$2.text), ('Video call · No answer', 'Silenced video call'));

    // Without a microphone there is no call, and it says why.
    FakeMedia.allowed = false;
    expect(await a.rtc.startCall(b.id, video: false), 'Skibo needs microphone access for calls.');
    expect(await a.rtc.startCall(b.id, video: true), 'Skibo needs microphone and camera access for calls.');
  });

  test('a deleted contact is gone, with everything of theirs; added again, it starts anew', () async {
    final home = Net.home();
    final a = await w.phone('Anna', home), b = await w.phone('Ben', home);
    await w.meet(a, b);
    await linked(a, b);
    await b.node.setPhoto(jpeg(2000));
    final m = await b.node.sendText(a.id, 'Remember me');
    await b.state(a, m, 'delivered');
    await until(() => a.node.photos.containsKey(b.id), what: 'his photo');
    final id = b.id;
    await a.node.deleteContact(id);
    expect(a.node.contacts, isEmpty);
    expect(a.node.photos, isEmpty);
    final (docs, logs) = await a.node.store.names();
    expect(logs, isEmpty);
    expect(docs.where((d) => d.startsWith('ph-')), isEmpty);
    await until(() => !b.linkedTo(a), what: 'the link to end');
    await b.node.sendText(a.id, 'Hello?');
    await ms(3500);
    expect(a.knows(b), isFalse, reason: 'a stranger now');

    await a.node.addFromInvite(await b.node.inviteLink());
    await linked(a, b, ms: 9000);
    final again = await a.node.sendText(b.id, 'Sorry, that was a mistake');
    await a.state(b, again, 'delivered');
    await until(() => a.node.contacts[id]!.unread == 1, what: 'what he wrote meanwhile');
    expect((await a.chat(b)).toSet(), {'they: Hello?', 'me: Sorry, that was a mistake (delivered)'});
  });

  test('an old hello does not bring a deleted contact back; using the invite again does', () async {
    final a = await w.phone('Anna', Net.home()), b = await w.phone('Ben', Net.mobile());
    final invite = await a.node.inviteLink();
    await b.node.addFromInvite(invite);
    await until(() => a.knows(b), what: 'his hello');
    // Ben has not heard from her yet, so his phone keeps saying hello.
    await a.node.deleteContact(b.id);
    await ms(3500);
    expect(a.node.contacts, isEmpty);
    // Not after a restart either, when her phone reads her whole note again.
    await a.off();
    await a.on();
    await ms(2500);
    expect(a.node.contacts, isEmpty);

    await b.node.addFromInvite(invite);
    await until(() => a.knows(b), what: 'his new hello', ms: 9000);
    await linked(a, b, ms: 9000);
  });

  group('without any phone book', () {
    setUp(() async {
      await w.close();
      w = await Phones.create(members: 0);
    });

    test('a link sent back by hand finishes an invite, whoever else gets it', () async {
      final a = await w.phone('Anna', Net.home()), b = await w.phone('Ben', Net.home());
      await b.node.addFromInvite(await a.node.inviteLink());
      await ms(1000);
      expect(a.node.contacts, isEmpty, reason: 'her router lets nobody in');
      final back = await b.node.connectionLink(a.id);
      expect(back, startsWith('https://masud70.github.io/skibo/connect/#'));
      await expectLater(b.node.applyConnectionLink(back), throwsFormatException, reason: 'his own');
      await expectLater(a.node.applyConnectionLink('${back.substring(0, 60)}A'), throwsFormatException);
      final c = await w.phone('Cleo', Net.home());
      await expectLater(c.node.applyConnectionLink(back), throwsFormatException, reason: 'not for her');
      expect((await a.node.applyConnectionLink('Open $back now')).id, b.id);
      expect((a.node.contacts[b.id]!.name, a.node.contacts[b.id]!.known), ('Ben', false));
      await linked(a, b, ms: 9000);
      expect(b.node.isUnconfirmed(a.id), isFalse);
      // The form of 1.0.0 is still understood.
      final link = await a.node.connectionLink(b.id);
      final old = 'skibo://connect/${link.substring(link.indexOf('#') + 1)}';
      expect((await b.node.applyConnectionLink(old)).id, a.id);
    });

    test('in the same room an invite lands at once, or as soon as the phone is on again', () async {
      final home = Net.home();
      final a = await w.phone('Anna', home), b = await w.phone('Ben', home), c = await w.phone('Cleo', home);
      await b.node.addFromInvite(await a.node.inviteLink());
      await linked(a, b, ms: 1500);
      expect((b.node.isUnconfirmed(a.id), a.node.contacts[b.id]!.known), (false, false));
      final link = await c.node.inviteLink();
      await c.off();
      await b.node.addFromInvite(link);
      await b.node.sendText(c.id, 'Are you there?');
      await ms(3500);
      expect(b.node.isUnconfirmed(c.id), isTrue);
      await c.on();
      await linked(b, c, ms: 9000);
      await until(() => c.node.contacts[b.id]!.unread == 1, what: 'what Ben wrote');
    });

    test('a home device: phones that both moved find each other over it', () async {
      final home = Net.home();
      final a = await w.phone('Anna', home), b = await w.phone('Ben', home);
      await w.meet(a, b);
      await linked(a, b);
      // tool/skibo_home.dart on a computer that others can reach.
      final d = Wire(Door(preferredPort: 0), keeps: true),
          at = Host('home', 1, Net('open', v4: V4.public, v4Prefix: '51.9.9.'));
      w.sim.add(at, d.door);
      await d.door.open();
      d.start();
      addTearDown(d.stop);
      final addr = '${at.v4}:$kPort';
      expect(await a.node.addHome('51.9.9.77:$kPort'), isFalse, reason: 'nobody is there');
      expect((await a.node.addHome(addr), await b.node.addHome(addr)), (true, true));
      await expectLater(a.node.addHome('my computer'), throwsFormatException);
      expect(a.node.homes, [addr]);
      await Future.wait([a.move(Net.home()), b.move(Net.home())]);
      final m = await a.node.sendText(b.id, 'Found you');
      await a.state(b, m, 'delivered', ms: 12000);
      await linked(a, b);
      // Kept for the next start.
      await a.off();
      await a.on();
      expect(a.node.homes, [addr]);
      await a.node.removeHome(addr);
      expect(a.node.homes, isEmpty);
    });
  });

  test('two phones updated from 1.0.1 find each other, though both are somewhere else now', () async {
    final home = Net.home();
    final a = await w.phone('Anna', home), b = await w.phone('Ben', home);
    await w.meet(a, b);
    final before = await a.node.sendText(b.id, 'Before');
    await a.state(b, before, 'delivered');
    for (final p in [a, b]) {
      await p.off();
      // What 1.0.1 kept, and nothing it did not know.
      final store = p.node.store, me = jsonDecode((await p.vault.read('identity'))!) as Map;
      await p.vault.write('identity', jsonEncode(me..remove('da')));
      final contacts = await store.readDoc('contacts') as List;
      for (final c in contacts.cast<Map>()) {
        c
          ..remove('pr')
          ..remove('mb');
        (c['c'] as Map).remove('da');
      }
      await store.writeDoc('contacts', contacts);
      for (final doc in ['net-link', 'net-helping', 'net-drive']) {
        await store.deleteDoc(doc);
      }
    }
    a.at.net = Net.home();
    b
      ..at.net = Net.mobile(ipv6: V6.replies)
      ..wifi = false;
    await Future.wait([a.on(), b.on()]);
    await linked(a, b, ms: 9000);
    final m = await b.node.sendText(a.id, 'After');
    await b.state(a, m, 'delivered');
    expect(await a.chat(b), ['me: Before (delivered)', 'they: After']);
    // Nothing had to be told again.
    expect([...a.node.pending(b.id), ...b.node.pending(a.id)], isEmpty);
  });

  test('a phone with 1.0.1’s files starts with everything in place', () async {
    // What 1.0.1 left on the phone: no doorbell times, and other phones' addresses.
    final store = Store(Directory('${w.dir.path}/Anna-0')), vault = MemoryVault();
    await store.open(vault);
    final me = await Identity.create('Anna'), o = await Identity.create('Ben');
    await vault.write('identity', jsonEncode(me.toJson()..remove('da')));
    await store.writeDoc('contacts', [
      {
        'c': PeerCard('Ben', o.ed, o.x, o.doorbell, const []).toJson(),
        'a': const ['192.168.1.9:47801'],
        'ad': 1,
        'v': true,
        'lt': 'Old times',
        'ls': 5,
        'u': 2,
        'k': true,
      },
    ]);
    await store.writeDoc('peers', const ['192.168.1.9:47801']);
    final n = SkiboNode(store, vault, port: 0, lan: false);
    await n.load();
    final c = n.contacts.values.single;
    expect((n.me!.name, c.name, c.verified, c.unread, c.lastText), ('Anna', 'Ben', true, 2, 'Old times'));
    expect((c.proven, c.bellAt, n.me!.bellAt), (true, 1, 1), reason: 'he answered, so nothing is left to tell');
    expect(await store.readDoc('peers'), isNull);
    expect(await n.calls(), isEmpty);
  });
}
