// Groups without a server: whole phones, some of whose owners have never met,
// and what someone who does not play by the rules can and cannot do.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals, setEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:skibo/core/backup.dart';
import 'package:skibo/core/invite.dart';
import 'package:skibo/core/media_backup.dart';
import 'package:skibo/core/node.dart';
import 'package:skibo/core/store.dart';
import 'package:skibo_link/skibo_link.dart';

import '../packages/skibo_link/test/fake_media.dart';
import 'phones.dart';

/// Someone with keys, and no phone.
class Person {
  final Identity me;
  Person(this.me);
  static Future<Person> named(String name) async => Person(await Identity.create(name));
  String get id => me.id;
  Uint8List get seed => me.edSeed;
  Future<GroupMember> card(String gid) =>
      GroupMember.sign(seed, gid, PeerCard(me.name, me.ed, me.x, me.doorbell, const [], bellAt: me.bellAt));
}

void main() {
  group('the page of a group', () {
    late Person ada, bo, cy, eve;
    late String nonce, gid;
    setUp(() async {
      [ada, bo, cy, eve] = [
        for (final n in const ['Ada', 'Bo', 'Cy', 'Eve']) await Person.named(n),
      ];
      nonce = newId(16);
      gid = GroupState.idFor(ada.me.ed, nonce);
    });

    Future<GroupState> page(
      Person by,
      int version,
      List<GroupMember> members, {
      List<Handover> handed = const [],
      List<Notice> out = const [],
      String name = 'Trip',
      String photo = '',
    }) => GroupState.sign(
      by.seed,
      nonce: nonce,
      creator: ada.me.ed,
      version: version,
      name: name,
      approval: false,
      photo: photo,
      members: members,
      handed: handed,
      out: out,
    );

    test('only the admin can make one, with members who said yes themselves', () async {
      final a = (await ada.card(gid)).admitted(1000, ada.id), b = (await bo.card(gid)).admitted(2000, ada.id);
      final p1 = await page(ada, 1, [a, b]);
      expect(GroupState.isId(gid), isTrue);
      expect((p1.id, p1.admin, p1.name, p1.members.length), (gid, ada.id, 'Trip', 2));
      expect(await p1.genuine(), isTrue);
      expect((await GroupState.tryParse(p1.toJson())!.genuine()), isTrue);

      // Someone else's signature; a changed page; a card nobody signed.
      expect(await (await page(eve, 2, [a, b])).genuine(p1), isFalse);
      final other = await page(ada, 2, [a, b], name: 'Trap');
      expect(await GroupState.tryParse({'d': other.raw, 's': p1.sig})!.genuine(), isFalse);
      final forged = GroupMember(PeerCard('Bo', bo.me.ed, eve.me.x, eve.me.doorbell, const []), b.at, b.sig);
      expect(await (await page(ada, 2, [a, forged])).genuine(p1), isFalse);
      // A card for one group is none for another.
      final elsewhere = (await bo.card('g:${'x' * 24}')).admitted(1, ada.id);
      expect(await (await page(ada, 2, [a, elsewhere])).genuine(), isFalse);
      // An admin who is not in it.
      expect(await (await page(ada, 2, [b])).genuine(p1), isFalse);
      for (final bad in [
        null,
        'x',
        {},
        {'d': 'x', 's': 'y'},
        {'d': 7, 's': p1.sig},
      ]) {
        expect(GroupState.tryParse(bad), isNull);
      }
    });

    test('handed over: the next admin counts, and the last one no longer', () async {
      final all = [
        for (final p in [ada, bo, cy]) (await p.card(gid)).admitted(1000, ada.id),
      ];
      final p1 = await page(ada, 5, all);
      final h1 = await Handover.sign(ada.seed, gid, 0, bo.me.ed, 6);
      final p2 = await page(ada, 6, all, handed: [h1]);
      expect((p2.admin, await p2.genuine(p1), p2.follows(p1)), (bo.id, true, true));
      final p3 = await page(bo, 7, all, handed: [h1]);
      expect(await p3.genuine(p2), isTrue);
      // Ada goes on as if nothing had happened: older than Bo's, whatever its number.
      final late = await page(ada, 90, all);
      expect(GroupState.compare(late.age, p2.age), lessThan(0));
      expect(await (await page(ada, 91, all, handed: [h1])).genuine(), isFalse);
      // Or hands it to someone else as well.
      final h2 = await Handover.sign(ada.seed, gid, 0, cy.me.ed, 8);
      final split = await page(ada, 8, all, handed: [h2]);
      expect((await split.genuine(), split.follows(p3)), (true, false));
      // Someone who never was admin hands it on.
      final h3 = await Handover.sign(eve.seed, gid, 1, eve.me.ed, 9);
      expect(await (await page(eve, 9, all, handed: [h1, h3])).genuine(), isFalse);
    });

    test('word of a removal can be passed on by anyone and forged by no one', () async {
      final all = [
        for (final p in [ada, bo, cy]) (await p.card(gid)).admitted(1000, ada.id),
      ];
      final p1 = await page(ada, 3, all);
      final h = await Handover.sign(ada.seed, gid, 0, bo.me.ed, 4);
      final p5 = await page(
        bo,
        5,
        all.sublist(0, 2),
        handed: [h],
        out: [await Notice.sign(bo.seed, gid, cy.id, 5, left: false)],
      );
      final n = p5.noticeFor(cy.id)!;
      expect(await p1.tellsOut(cy.id, n), isTrue);
      expect(p5.noticeFor(ada.id), isNull);
      expect(await p1.tellsOut(bo.id, n), isFalse);
      expect(await p1.tellsOut(cy.id, {...n, 'v': 6}), isFalse);
      expect(await p1.tellsOut(cy.id, {...n, 'l': true}), isFalse);
      expect(await p1.tellsOut(cy.id, {...n}..remove('h')), isFalse);
      // An older one says nothing about someone who came back since.
      expect(await (await page(bo, 8, all, handed: [h])).tellsOut(cy.id, n), isFalse);
      final forged = await Notice.sign(eve.seed, gid, cy.id, 5, left: false);
      expect(await p1.tellsOut(cy.id, {'v': 5, 's': forged.sig}), isFalse);
    });

    test('a full group still fits into the phone book', () async {
      final people = [for (var i = 0; i < kMaxGroup; i++) await Person.named('Somebody Number $i')];
      final p = await page(
        ada,
        1000,
        [
          for (final p in [ada, ...people.skip(1)]) (await p.card(gid)).admitted(1798200000000, ada.id),
        ],
        out: [for (var i = 0; i < GroupState.maxOut; i++) await Notice.sign(ada.seed, gid, eve.id, i, left: false)],
        photo: GroupState.photoId(Uint8List(30000)),
      );
      expect(await p.genuine(), isTrue);
      // Eight notes of 947 bytes, with some room for the receipts beside it.
      final size = pack({'g': gid, ...p.toJson()}).length;
      expect(size, lessThan(8 * 947 - 150), reason: '$size bytes');
    });

    test('a group and its messages are the same after being written down', () async {
      final a = (await ada.card(gid)).admitted(1000, ada.id), b = await bo.card(gid);
      final g = Group(gid, Standing.member, state: await page(ada, 1, [a]), by: ada.id, tag: a.tag, lastText: 'Hi')
        ..place(bo.id)
        ..names[bo.id] = 'Bo'
        ..invited[bo.id] = 7
        ..requests[bo.id] = JoinRequest(b, cy.id, 9)
        ..answered.add(b.tag)
        ..gone.add(cy.id)
        ..stale = true;
      expect(Group.fromJson(g.toJson(), g.state).toJson(), g.toJson());

      final l = await GroupLetter.sign(ada.seed, gid: gid, id: newId(), ts: 5, words: 'Hé', age: (0, 1));
      final back = GroupLetter.tryParse(l.toJson())!;
      expect((back.words, back.gid, back.age), ('Hé', gid, (0, 1)));
      expect((await back.genuine(ada.me.ed), await back.genuine(bo.me.ed)), (true, false));
      expect(GroupLetter.tryParse({'d': l.raw.replaceFirst('Hé', 'Ho'), 's': l.sig}), isNotNull);
      expect(
        await GroupLetter.tryParse({'d': l.raw.replaceFirst('Hé', 'Ho'), 's': l.sig})!.genuine(ada.me.ed),
        isFalse,
      );
    });
  });

  group('whole phones', () {
    late Phones w;
    setUp(() async => w = await Phones.create());
    tearDown(() async {
      printOnFailure(w.log);
      await w.close();
    });

    /// Many phones share one processor here, and their clock runs slower: they
    /// get as much more time.
    int patience(int ms) => w.scale > .1 ? (ms * w.scale * 10).round() : ms;

    /// Contacts of each other, who both chose the other.
    Future<void> friends(Phone a, Phone b) async {
      await w.meet(a, b);
      await until(
        () => a.node.contacts[b.id]!.groups && b.node.contacts[a.id]!.groups,
        what: '${a.name} and ${b.name} to know that groups work',
        ms: patience(9000),
      );
    }

    Group at(Phone p, String gid) => p.node.groups[gid]!;
    Set<String> names(Phone p, String gid) => {for (final m in at(p, gid).members) m.card.name};

    /// What the group shows on a phone, without the news.
    Future<List<String>> said(Phone p, String gid) async => [
      for (final m in await p.node.messages(gid))
        if (m.kind == 'text') '${p.node.nameIn(at(p, gid), m.out ? p.id : at(p, gid).at(m.by))}: ${m.text}',
    ];
    Future<List<String>> news(Phone p, String gid) async => [
      for (final m in await p.node.messages(gid))
        if (m.kind == 'news') p.node.newsText(at(p, gid), m),
    ];
    Future<void> lately(Phone p, String gid, String text) async {
      final end = DateTime.now().add(const Duration(seconds: 5));
      while ((await news(p, gid)).last != text) {
        if (DateTime.now().isAfter(end)) return expect((await news(p, gid)).last, text);
        await ms(20);
      }
    }

    Future<void> standing(Phone p, String gid, String st) =>
        until(() => p.node.groups[gid]?.standing == st, what: '${p.name} to be "$st"', ms: patience(12000));
    Future<void> size(Iterable<Phone> all, String gid, int n) async {
      for (final p in all) {
        await until(
          () =>
              p.node.groups[gid]?.members.length == n &&
              at(p, gid).members.every((m) => m.id == p.id || p.node.contacts.containsKey(m.id)),
          what: '${p.name} to see $n members',
          ms: patience(12000),
        );
      }
    }

    Future<void> hears(Phone p, String gid, String text) async {
      final end = DateTime.now().add(Duration(milliseconds: patience(12000)));
      while (!(await said(p, gid)).any((s) => s.endsWith(': $text'))) {
        if (DateTime.now().isAfter(end)) throw StateError('${p.name} never got "$text": ${await said(p, gid)}');
        await ms(20);
      }
    }

    Future<void> reached(Msg m, String st) =>
        until(() => m.st == st, what: '"${m.text}" to be $st, it is ${m.st}', ms: patience(12000));

    /// [admin] makes a group and the others, who are contacts, join.
    Future<String> made(Phone admin, List<Phone> others, {bool approval = false}) async {
      final g = await admin.node.createGroup('Trip', invite: [for (final p in others) p.id], approval: approval);
      for (final p in others) {
        await standing(p, g.id, Standing.invited);
        await p.node.joinGroup(g.id);
        await standing(p, g.id, Standing.member);
      }
      await size([admin, ...others], g.id, others.length + 1);
      return g.id;
    }

    test('invited by someone I have not accepted yet: it waits until I do', () async {
      final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
      final cy = await w.phone('Cy', Net.home());
      for (final p in [bo, cy]) {
        await ada.node.addFromInvite(await p.node.inviteLink());
        await until(() => ada.node.contacts[p.id]!.groups, what: 'Ada to know that groups work', ms: 9000);
        expect(p.node.contacts[ada.id]!.known, isFalse);
      }
      final gid = (await ada.node.createGroup('Trip', invite: [bo.id, cy.id])).id;
      final too = (await ada.node.createGroup('Choir', invite: [bo.id])).id;
      await ms(1500);
      // Nobody new gets my attention, whatever they send.
      expect({...bo.node.groups, ...cy.node.groups}, isEmpty);

      // The phone goes off and on in between. Then Bo accepts Ada.
      await bo.off();
      await bo.on();
      expect(bo.node.groups, isEmpty);
      await bo.node.accept(ada.id);
      expect(
        {for (final g in bo.node.groups.values) g.name: g.standing},
        {'Trip': Standing.invited, 'Choir': Standing.invited},
      );
      expect(await news(bo, gid), ['Ada invited you to join']);
      await bo.node.joinGroup(gid);
      await standing(bo, gid, Standing.member);
      await bo.node.declineGroup(too);

      // Cy wants nothing from her, and hears no more of it: also when they meet again later.
      await cy.node.deleteContact(ada.id);
      await w.meet(cy, ada);
      await ms(800);
      expect(cy.node.groups, isEmpty);
      // Asked once more, it is there at once.
      await ada.node.inviteToGroup(gid, cy.id);
      await standing(cy, gid, Standing.invited);
      await cy.node.joinGroup(gid);
      await size([ada, bo, cy], gid, 3);
    });

    test('three people, two of whom never met: joining, writing, ticks', () async {
      final ada = await w.phone('Ada', Net.home());
      final bo = await w.phone('Bo', Net.home()), cy = await w.phone('Cy', Net.mobile(ipv6: V6.open), wifi: false);
      await friends(ada, bo);
      await friends(ada, cy);

      final g = await ada.node.createGroup('Trip', invite: [bo.id, cy.id]);
      final gid = g.id;
      await standing(bo, gid, Standing.invited);
      // Before joining: the name and how many, and nobody's keys.
      expect((at(bo, gid).name, at(bo, gid).size, at(bo, gid).adminName), ('Trip', 1, 'Ada'));
      expect((at(bo, gid).members.length, at(bo, gid).unread), (0, 1));
      expect(await news(bo, gid), ['Ada invited you to join']);
      await expectLater(bo.node.sendText(gid, 'too early'), throwsA(isA<GroupProblem>()));

      await bo.node.joinGroup(gid);
      await standing(bo, gid, Standing.member);
      await standing(cy, gid, Standing.invited);
      await cy.node.joinGroup(gid);
      await size([ada, bo, cy], gid, 3);
      expect(names(cy, gid), {'Ada', 'Bo', 'Cy'});
      expect(await news(ada, gid), [
        'You created the group', 'You invited Bo', 'You invited Cy', //
        'Bo joined, invited by you', 'Cy joined, invited by you',
      ]);

      // Bo and Cy reach each other now, and still are no contacts.
      expect(bo.node.people.map((c) => c.name), ['Ada']);
      expect(bo.node.contacts[cy.id]!.groupOnly, isTrue);
      final hi = await bo.node.sendText(gid, 'Hello everyone');
      expect(hi.st, 'pending');
      await hears(ada, gid, 'Hello everyone');
      await hears(cy, gid, 'Hello everyone');
      await reached(hi, 'delivered');
      expect((at(cy, gid).unread, at(cy, gid).lastText), (3, 'Hello everyone')); // invited, in, and this

      // Seen, once both have read it.
      await cy.node.markRead(gid);
      await until(() => hi.saw.length == 1, what: 'Cy to have seen it', ms: 9000);
      expect((hi.st, at(cy, gid).unread), ('delivered', 0));
      await ada.node.markRead(gid);
      await reached(hi, 'seen');

      final back = await cy.node.sendText(gid, 'Hi Bo', reply: ReplyRef.to((await cy.node.messages(gid)).last));
      await hears(bo, gid, 'Hi Bo');
      final got = (await bo.node.messages(gid)).last;
      expect((got.reply!.mine, got.reply!.text), (true, 'Hello everyone'));
      await reached(back, 'delivered');
      final seenByAda = (await ada.node.messages(gid)).last.reply!;
      expect((seenByAda.mine, ada.node.nameIn(at(ada, gid), at(ada, gid).at(seenByAda.by))), (false, 'Bo'));

      // Nothing outside the group between those two: no chat, no calls.
      await expectLater(cy.node.sendText(bo.id, 'psst'), throwsStateError);
      expect(cy.rtc.link.calls.allowed(bo.id), isFalse);
      expect([...await bo.node.messages(cy.id), ...await cy.node.messages(bo.id)], isEmpty);

      // All of it is still there after a restart, and goes on.
      for (final p in [ada, bo, cy]) {
        await p.off();
      }
      for (final p in [ada, bo, cy]) {
        await p.on();
      }
      expect(await said(bo, gid), ['You: Hello everyone', 'Cy: Hi Bo']);
      expect((await bo.node.messages(gid)).firstWhere((m) => m.text == 'Hello everyone').st, 'seen');
      final again = await cy.node.sendText(gid, 'Morning');
      await hears(bo, gid, 'Morning');
      await reached(again, 'delivered');
    });

    test('with approval, the admin decides about the ones others invited', () async {
      final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
      final cy = await w.phone('Cy', Net.home());
      await friends(ada, bo);
      await friends(bo, cy);
      final gid = await made(ada, [bo], approval: true); // no need to approve whom Ada invited
      await bo.node.inviteToGroup(gid, cy.id);
      await standing(cy, gid, Standing.invited);
      expect(at(cy, gid).asksAdmin, isTrue);
      await cy.node.joinGroup(gid);
      await until(() => at(ada, gid).requests.containsKey(cy.id), what: 'the request', ms: 12000);
      await lately(ada, gid, 'Cy wants to join. Bo invited them.');
      expect(at(cy, gid).standing, Standing.asked);

      await ada.node.denyMember(gid, cy.id);
      await standing(cy, gid, Standing.denied);
      await lately(cy, gid, 'The admin didn’t let you in');
      expect(names(bo, gid), {'Ada', 'Bo'});

      // Invited once more, and this time Ada says yes.
      await bo.node.inviteToGroup(gid, cy.id);
      await standing(cy, gid, Standing.invited);
      await cy.node.joinGroup(gid);
      await until(() => at(ada, gid).requests.containsKey(cy.id), what: 'the second request', ms: 12000);
      await ada.node.approveMember(gid, cy.id);
      await size([ada, bo, cy], gid, 3);
      expect(at(ada, gid).requests, isEmpty);
      await cy.node.sendText(gid, 'Thanks');
      await hears(ada, gid, 'Thanks');
      await hears(bo, gid, 'Thanks');

      // Turned off: the next one comes in without being asked about.
      await expectLater(bo.node.setApproval(gid, false), throwsA(isA<GroupProblem>()));
      await ada.node.setApproval(gid, false);
      final dee = await w.phone('Dee', Net.home());
      await friends(cy, dee);
      await until(() => !at(cy, gid).state!.approval, what: 'Cy to know');
      await cy.node.inviteToGroup(gid, dee.id);
      await standing(dee, gid, Standing.invited);
      expect(at(dee, gid).asksAdmin, isFalse);
      await dee.node.joinGroup(gid);
      await size([ada, bo, cy, dee], gid, 4);
      await lately(ada, gid, 'Dee joined, invited by Cy');

      // And no thank you is an answer, too.
      await friends(ada, dee);
      final g2 = await ada.node.createGroup('Other', invite: [dee.id]);
      await standing(dee, g2.id, Standing.invited);
      await dee.node.declineGroup(g2.id);
      await until(() => at(ada, g2.id).invited.isEmpty, what: 'Ada to hear no', ms: 9000);
      await lately(ada, g2.id, 'Dee said no to the invitation');
      expect(dee.node.groups.keys, [gid]);
    });

    test('taken out: told so, cannot write, and the phones forget each other', () async {
      final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
      final cy = await w.phone('Cy', Net.home());
      await friends(ada, bo);
      await friends(ada, cy);
      final gid = await made(ada, [bo, cy]);
      await bo.node.sendText(gid, 'I was here');
      await hears(cy, gid, 'I was here');
      final bell = cy.node.me!.bellAt;

      await expectLater(bo.node.removeFromGroup(gid, cy.id), throwsA(isA<GroupProblem>()));
      await ada.node.removeFromGroup(gid, bo.id);
      await standing(bo, gid, Standing.removed);
      await lately(bo, gid, 'Ada removed you from the group');
      expect(at(bo, gid).unread, greaterThan(0));
      await expectLater(bo.node.sendText(gid, 'wait'), throwsA(isA<GroupProblem>()));
      expect(await said(bo, gid), ['You: I was here']); // still there to read
      await size([ada, cy], gid, 2);
      await lately(cy, gid, 'Ada removed Bo');

      // Cy only knew Bo from here. Bo can no longer find Cy.
      await until(() => !cy.knows(bo) && !bo.knows(cy), what: 'Bo and Cy to part', ms: 12000);
      await until(() => cy.node.me!.bellAt > bell, what: 'Cy to be found elsewhere');
      expect(bo.knows(ada), isTrue);
      await ada.node.sendText(gid, 'Without Bo');
      await hears(cy, gid, 'Without Bo');
      await ms(500);
      expect(await said(bo, gid), ['You: I was here']);
      expect(await said(cy, gid), ['Bo: I was here', 'Ada: Without Bo']);

      // Invited again, he starts from here: nothing of what he missed.
      await ada.node.inviteToGroup(gid, bo.id);
      await standing(bo, gid, Standing.invited);
      await bo.node.joinGroup(gid);
      await size([ada, bo, cy], gid, 3);
      final m = await bo.node.sendText(gid, 'Back');
      await hears(cy, gid, 'Back');
      await reached(m, 'delivered');
      await cy.node.sendText(gid, 'Welcome back');
      await hears(bo, gid, 'Welcome back');
      expect(await said(bo, gid), ['You: I was here', 'You: Back', 'Cy: Welcome back']);
    });

    test('a phone that was off catches up with everything', () async {
      final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
      final cy = await w.phone('Cy', Net.home()), dee = await w.phone('Dee', Net.home());
      await friends(ada, bo);
      await friends(ada, cy);
      await friends(ada, dee);
      final gid = await made(ada, [bo, cy]);
      await cy.off();
      await ada.node.renameGroup(gid, 'Long trip');
      final m = await bo.node.sendText(gid, 'Cy is away');
      await ada.node.inviteToGroup(gid, dee.id);
      await standing(dee, gid, Standing.invited);
      await dee.node.joinGroup(gid);
      await size([ada, bo, dee], gid, 4);
      // Someone Cy has not heard of writes to him.
      await dee.node.sendText(gid, 'Hi, I am Dee');
      await hears(bo, gid, 'Hi, I am Dee');
      await ms(300);
      expect(m.st, 'sent');
      await ada.node.removeFromGroup(gid, bo.id);
      await standing(bo, gid, Standing.removed);
      await dee.off();
      await ada.off();

      await cy.on();
      await dee.on();
      await ada.on();
      await size([cy], gid, 3);
      await hears(cy, gid, 'Hi, I am Dee');
      expect(at(cy, gid).name, 'Long trip');
      expect(names(cy, gid), {'Ada', 'Cy', 'Dee'});
      await until(() => cy.node.contacts.length == 2, what: 'Cy to forget Bo', ms: 12000);
    });

    test('handing the group over, and leaving it', () async {
      final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
      final cy = await w.phone('Cy', Net.home());
      await friends(ada, bo);
      await friends(ada, cy);
      final gid = await made(ada, [bo, cy]);
      await expectLater(ada.node.leaveGroup(gid), throwsA(isA<GroupProblem>()));
      await ada.node.makeAdmin(gid, bo.id);
      expect(ada.node.isAdmin(at(ada, gid)), isFalse);
      await until(() => bo.node.isAdmin(at(bo, gid)), what: 'Bo to be admin', ms: 9000);
      await lately(bo, gid, 'You are the admin now');
      await until(() => at(cy, gid).admin == bo.id, what: 'Cy to know', ms: 9000);
      await expectLater(ada.node.renameGroup(gid, 'Mine'), throwsA(isA<GroupProblem>()));

      final open = await ada.node.sendText(gid, 'Bye');
      await reached(open, 'delivered');
      await ada.node.leaveGroup(gid);
      await size([bo, cy], gid, 2);
      expect(at(ada, gid).standing, Standing.left);
      await lately(ada, gid, 'You left the group');
      expect((await news(cy, gid)).where((n) => n == 'Ada left'), hasLength(1));
      expect((await news(bo, gid)).where((n) => n.contains('Ada left')), hasLength(1));
      await until(() => bo.knows(ada), what: 'contacts to stay');
      await bo.node.renameGroup(gid, 'Bo and Cy');
      await until(() => at(cy, gid).name == 'Bo and Cy', what: 'the new name', ms: 9000);
      await ada.node.deleteGroup(gid);
      expect(ada.node.groups, isEmpty);
      expect(await ada.node.messages(gid), isEmpty);
    });

    test('a contact who is deleted, or blocked, but still in a group with me', () async {
      final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
      await friends(ada, bo);
      final gid = await made(ada, [bo]);
      await ada.node.sendText(bo.id, 'Private');
      await until(() => bo.node.contacts[ada.id]!.unread == 1, what: 'the private message');
      await bo.node.deleteContact(ada.id);
      expect((bo.node.people.length, bo.node.contacts[ada.id]!.groupOnly), (0, true));
      expect(await bo.node.messages(ada.id), isEmpty);
      final m = await ada.node.sendText(gid, 'For the group');
      await hears(bo, gid, 'For the group');
      await reached(m, 'delivered');
      // For Bo she is no contact: what she writes to him alone does not arrive.
      final p = await ada.node.sendText(bo.id, 'Only for you');
      await ms(800);
      expect((p.st, (await bo.node.messages(ada.id)).length), ('sent', 0));
      final b = await bo.node.sendText(gid, 'I got it');
      await hears(ada, gid, 'I got it');
      await reached(b, 'delivered');
      // With her invite, she is a contact again.
      await bo.node.addFromInvite(await ada.node.inviteLink());
      expect(bo.node.people.single.known, isTrue);
      final again = await ada.node.sendText(bo.id, 'Hello again');
      await reached(again, 'delivered');

      await bo.node.setBlocked(ada.id, true);
      await ada.node.sendText(gid, 'Not for Bo');
      final alone = await bo.node.sendText(gid, 'Anyone?');
      await ms(800);
      expect((await said(bo, gid)).last, 'You: Anyone?');
      expect((alone.st, (await said(ada, gid)).last), ('sent', 'You: Not for Bo'));
      await bo.node.setBlocked(ada.id, false);
      await ada.node.sendText(gid, 'And now?');
      await hears(bo, gid, 'And now?');
      expect((await said(bo, gid)), isNot(contains('Ada: Not for Bo')));
    });

    test('a new phone from a backup is back in its groups, also in later ones', () async {
      final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
      final cy = await w.phone('Cy', Net.home());
      await friends(ada, bo);
      await friends(ada, cy);
      final gid = await made(ada, [bo]);
      await bo.node.sendText(gid, 'Before the backup');
      await hears(ada, gid, 'Before the backup');
      final adas = await ada.node.exportArchive(), bos = await bo.node.exportArchive();
      // Both change after that.
      final later = await made(ada, [bo, cy]);
      await ada.node.inviteToGroup(gid, cy.id);
      await standing(cy, gid, Standing.invited);
      await cy.node.joinGroup(gid);
      await size([ada, bo, cy], gid, 3);

      // Bo's phone: it finds a group it has never heard of.
      await bo.off();
      await bo.on(archive: bos);
      await size([bo], gid, 3);
      expect(await said(bo, gid), ['You: Before the backup']);
      await ada.node.sendText(later, 'Bo?');
      await hears(bo, later, 'Bo?');
      expect(names(bo, later), {'Ada', 'Bo', 'Cy'});
      final m = await bo.node.sendText(later, 'Here');
      await hears(cy, later, 'Here');
      await reached(m, 'delivered');

      // Ada's phone: she is the admin, and her page is out of date.
      await ada.off();
      await ada.on(archive: adas);
      expect(at(ada, gid).stale, isTrue);
      await expectLater(ada.node.renameGroup(gid, 'Too soon'), throwsA(isA<GroupProblem>()));
      await size([ada], gid, 3);
      await until(() => !at(ada, gid).stale, what: 'Ada to be up to date', ms: 12000);
      await ada.node.renameGroup(gid, 'In time');
      await until(() => at(cy, gid).name == 'In time', what: 'the new name', ms: 12000);
      await cy.node.sendText(gid, 'Hi Ada');
      await hears(ada, gid, 'Hi Ada');
    });

    test('restored from before I left: I am still out', () async {
      final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
      final cy = await w.phone('Cy', Net.home());
      await friends(ada, bo);
      await friends(ada, cy);
      final gid = await made(ada, [bo, cy]);
      final bos = await bo.node.exportArchive(), cys = await cy.node.exportArchive();
      await bo.node.leaveGroup(gid);
      await size([ada, cy], gid, 2);
      await bo.off();
      await bo.on(archive: bos);
      await standing(bo, gid, Standing.left);
      await ada.node.removeFromGroup(gid, cy.id);
      await standing(cy, gid, Standing.removed);
      await cy.off();
      await cy.on(archive: cys);
      await standing(cy, gid, Standing.removed);
      expect(names(ada, gid), {'Ada'});
    });

    test('ten people', () async {
      await w.close();
      w = await Phones.create(scale: crowd);
      final all = [
        for (var i = 0; i < 10; i++) await w.phone('P$i', i.isEven ? Net.home() : Net.mobile(ipv6: V6.open)),
      ];
      final ada = all.first, rest = all.skip(1).toList();
      for (final p in rest) {
        await friends(ada, p);
      }
      final gid = (await ada.node.createGroup('Ten', invite: [for (final p in rest) p.id])).id;
      await Future.wait([
        for (final p in rest)
          () async {
            await standing(p, gid, Standing.invited);
            await p.node.joinGroup(gid);
          }(),
      ]);
      await size(all, gid, 10);
      final sent = [for (final p in all) await p.node.sendText(gid, 'I am ${p.name}')];
      for (final p in all) {
        for (final o in all) {
          await hears(p, gid, 'I am ${o.name}');
        }
      }
      for (final m in sent) {
        await reached(m, 'delivered');
      }
      for (final p in all) {
        await p.node.markRead(gid);
      }
      for (final m in sent) {
        await reached(m, 'seen');
      }
      expect(all[4].node.people, hasLength(1));
    }, timeout: const Timeout(Duration(minutes: 4)));

    // ------------------------------------------- missed messages and files

    Future<Msg> got(Phone p, String gid, String id) async {
      final end = DateTime.now().add(Duration(milliseconds: patience(12000)));
      while (true) {
        final m = (await p.node.messages(gid)).where((m) => m.id == id).firstOrNull;
        if (m != null) return m;
        if (DateTime.now().isAfter(end)) throw StateError('${p.name} never got $id');
        await ms(20);
      }
    }

    Future<Msg> file(Phone p, String gid, String id) async {
      final m = await got(p, gid, id);
      await until(() => m.complete, what: '${p.name} to have the file, it is ${m.st}', ms: patience(15000));
      return m;
    }

    Uint8List picture(int length, [int seed = 7]) => Uint8List.fromList([
      0xff, 0xd8, 0xff, 0xe0, //
      for (var i = 4; i < length; i++) (i * seed + (i >> 8)) & 255,
    ]);

    test('whoever was off gets it from the others, though its author is off now', () async {
      final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
      final cy = await w.phone('Cy', Net.home());
      await friends(ada, bo);
      await friends(ada, cy);
      final gid = await made(ada, [bo, cy]);
      await cy.node.sendText(gid, 'Good night');
      await hears(bo, gid, 'Good night');
      await cy.off();
      final one = await bo.node.sendText(gid, 'One'), two = await bo.node.sendText(gid, 'Two');
      final oops = await bo.node.sendText(gid, 'Oops');
      await hears(ada, gid, 'Oops');
      await hears(ada, gid, 'Two');
      expect(await bo.node.deleteMessage(gid, oops, everyone: true), isTrue);
      await until(() => at(ada, gid).lastText == 'Two', what: 'the deletion', ms: 9000);
      await bo.off();
      final three = await ada.node.sendText(gid, 'Three');

      await cy.on();
      await hears(cy, gid, 'Two');
      await hears(cy, gid, 'Three');
      await reached(three, 'sent');
      final all = ['Cy: Good night', 'Bo: One', 'Bo: Two', 'Ada: Three'];
      expect((await said(cy, gid)).map((s) => s.replaceFirst('You', 'Cy')), all);
      expect(at(cy, gid).lastText, 'Three');

      // Bo hears that Cy has them, and does not send them again.
      await bo.on();
      final mine = await bo.node.messages(gid);
      Msg again(Msg m) => mine.firstWhere((x) => x.id == m.id);
      await reached(again(one), 'delivered');
      await reached(again(two), 'delivered');
      await hears(bo, gid, 'Three');
      await reached(three, 'delivered');
      await ms(1500);
      expect(await said(cy, gid), hasLength(4));
      // Still in this order after a restart.
      await cy.off();
      await cy.on();
      expect((await said(cy, gid)).map((s) => s.replaceFirst('You', 'Cy')), all);
      expect((await cy.node.messages(gid)).any((m) => m.id == oops.id && m.st != 'deleted'), isFalse);
    });

    test('nothing from before I came in, and what someone wrote before they were taken out', () async {
      final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
      final cy = await w.phone('Cy', Net.home()), dee = await w.phone('Dee', Net.home());
      for (final p in [bo, cy, dee]) {
        await friends(ada, p);
      }
      final gid = await made(ada, [bo, cy]);
      await bo.node.sendText(gid, 'Before Dee');
      await hears(cy, gid, 'Before Dee');
      await ada.node.inviteToGroup(gid, dee.id);
      await standing(dee, gid, Standing.invited);
      await dee.node.joinGroup(gid);
      await size([ada, bo, cy, dee], gid, 4);
      await bo.node.sendText(gid, 'Hello Dee');
      await hears(dee, gid, 'Hello Dee');

      await cy.off();
      await bo.node.sendText(gid, 'My last words');
      await hears(ada, gid, 'My last words');
      await hears(dee, gid, 'My last words');
      await ada.node.removeFromGroup(gid, bo.id);
      await standing(bo, gid, Standing.removed);
      await bo.off();
      await cy.on();
      await size([cy], gid, 3);
      await hears(cy, gid, 'My last words');
      expect(await said(dee, gid), ['Bo: Hello Dee', 'Bo: My last words']);
    });

    test('deleting for everyone: only one\'s own, on every phone, also where it comes too early', () async {
      final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
      final cy = await w.phone('Cy', Net.home());
      await friends(ada, bo);
      await friends(ada, cy);
      final gid = await made(ada, [bo, cy]);
      final m = await bo.node.sendText(gid, 'Wrong group');
      await hears(ada, gid, 'Wrong group');
      await hears(cy, gid, 'Wrong group');
      await reached(m, 'delivered');

      // Ada can take it off her own phone only, and Bo's stays.
      final hers = await got(ada, gid, m.id);
      expect(await ada.node.deleteMessage(gid, hers, everyone: true), isFalse);
      Future<void> pass(Person by, String id, int ts, {String words = '', int? gone}) async {
        final age = at(ada, gid).state!.age;
        final l = await GroupLetter.sign(by.seed, gid: gid, id: id, ts: ts, words: words, goneAt: gone, age: age);
        await cy.node.onGroupData(ada.id, {
          'k': 'group-pass',
          'g': gid,
          'l': [
            {...l.toJson(), 'a': by.id},
          ],
        });
      }

      await pass(Person(ada.node.me!), m.id, m.ts, gone: m.ts + 5);
      await pass(await Person.named('Eve'), m.id, m.ts, gone: m.ts + 5);
      await pass(await Person.named('Eve'), newId(), m.ts, words: 'I am not in it');
      expect(await said(cy, gid), ['Bo: Wrong group']);

      // The deletion of something that is not here yet. Then it comes.
      final early = newId(), now = DateTime.now().millisecondsSinceEpoch;
      await pass(Person(bo.node.me!), early, now, gone: now + 5);
      await pass(Person(bo.node.me!), early, now, words: 'Too late');
      expect(await said(cy, gid), ['Bo: Wrong group']);

      expect(await bo.node.deleteMessage(gid, m, everyone: true), isTrue);
      for (final p in [ada, bo, cy]) {
        final end = DateTime.now().add(const Duration(seconds: 9));
        while ((await said(p, gid)).isNotEmpty && DateTime.now().isBefore(end)) {
          await ms(20);
        }
        expect(await said(p, gid), isEmpty, reason: p.name);
      }

      // Only here: the others keep it.
      final n = await bo.node.sendText(gid, 'Right group');
      await hears(ada, gid, 'Right group');
      await hears(cy, gid, 'Right group');
      expect(await ada.node.deleteMessage(gid, await got(ada, gid, n.id), everyone: false), isTrue);
      await ms(2500); // it is not handed back to her
      expect(await said(ada, gid), isEmpty);
      expect(await said(cy, gid), ['Bo: Right group']);
      await ada.off();
      await ada.on();
      await ms(2000);
      expect(await said(ada, gid), isEmpty);
    });

    test('a photo: from who sent it, or from someone who has it already', () async {
      final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
      final cy = await w.phone('Cy', Net.mobile(ipv6: V6.open), wifi: false);
      await friends(ada, bo);
      await friends(ada, cy);
      final gid = await made(ada, [bo, cy]);
      final data = picture(500000);
      await cy.off();
      final m = await bo.node.sendMedia(gid, MediaKind.photo, data, caption: 'The sea');
      expect((m.out, m.text, m.media!.kind), (true, 'The sea', MediaKind.photo));
      final hers = await file(ada, gid, m.id);
      expect((hers.text, at(ada, gid).lastText), ('The sea', 'Photo · The sea'));
      expect(await ada.node.mediaBytes(gid, hers), orderedEquals(data));
      await until(() => m.got.length == 1, what: 'Bo to know that Ada has it', ms: 9000);
      expect(m.st, 'sent');
      await bo.off();

      await cy.on();
      final his = await file(cy, gid, m.id);
      expect(await cy.node.mediaBytes(gid, his), orderedEquals(data));
      expect(cy.node.nameIn(at(cy, gid), at(cy, gid).at(his.by)), 'Bo');
      await bo.on();
      final mine = (await bo.node.messages(gid)).firstWhere((x) => x.id == m.id);
      await reached(mine, 'delivered');
      for (final p in [ada, cy]) {
        await p.node.markRead(gid);
      }
      await reached(mine, 'seen');

      // Deleted for everyone, the file is gone from every phone too.
      await bo.node.deleteMessage(gid, mine, everyone: true);
      for (final (p, x) in [(ada, hers), (cy, his)]) {
        await until(() => x.st == 'deleted' || x.st == 'cancelled', what: 'the photo to go, it is ${x.st}', ms: 9000);
        final f = p.node.mediaFiles.sealedFile(gid, x.id, false);
        await until(() => !f.existsSync(), what: 'the file to go', ms: 5000);
        await expectLater(p.node.mediaBytes(gid, x), throwsA(anything));
      }
    });

    test('clearing a group: here only, nothing comes back, and others still get what they missed', () async {
      final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
      final cy = await w.phone('Cy', Net.home());
      await friends(ada, bo);
      await friends(ada, cy);
      final gid = await made(ada, [bo, cy]);
      await ada.node.sendText(gid, 'One');
      await hears(bo, gid, 'One');
      await hears(cy, gid, 'One');
      await cy.off();
      final data = picture(90000), photo = await bo.node.sendMedia(gid, MediaKind.photo, data);
      await bo.node.sendText(gid, 'Two');
      await hears(ada, gid, 'Two');
      await ada.node.sendText(gid, 'Three');
      await hears(bo, gid, 'Three');
      await file(ada, gid, photo.id);

      await bo.node.clearChat(gid);
      expect(await bo.node.messages(gid), isEmpty);
      final g = at(bo, gid);
      expect((g.unread, g.lastText, g.lastBy, g.active), (0, null, null, true));
      expect(await said(ada, gid), ['You: One', 'Bo: Two', 'You: Three']);
      // Only Bo's phone is there, for what he wrote and for what Ada did.
      await ada.off();
      await cy.on();
      await hears(cy, gid, 'Two');
      await hears(cy, gid, 'Three');
      final his = await file(cy, gid, photo.id);
      expect(await cy.node.mediaBytes(gid, his), orderedEquals(data));
      expect(await bo.node.messages(gid), isEmpty);

      await ada.on();
      await ada.node.sendText(gid, 'Four');
      await hears(bo, gid, 'Four');
      await bo.node.sendText(gid, 'Five');
      for (final p in [ada, cy]) {
        await hears(p, gid, 'Five');
      }
      await ms(1500);
      expect(await said(bo, gid), ['Ada: Four', 'You: Five']);
      await bo.off();
      await bo.on();
      await ms(1500);
      expect(await said(bo, gid), ['Ada: Four', 'You: Five']);
      expect(await bo.node.messages(gid), hasLength(2));
    });

    test('a big file waits for a tap, and a file nobody has any more says so', () async {
      final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
      final cy = await w.phone('Cy', Net.home());
      await friends(ada, bo);
      await friends(ada, cy);
      final gid = await made(ada, [bo, cy]);
      await ada.node.applyRule(ReceiveRule.ask);
      await cy.node.applyRule(ReceiveRule.ask);
      final data = Uint8List(700001)..[555555] = 3;
      final doc = Attachment.describe(MediaKind.file, data.length, name: 'plan.pdf');
      final m = await bo.node.sendFile(gid, doc, Stream.value(data));
      final text = await bo.node.sendText(gid, 'Look at it');
      await reached(text, 'delivered');
      final hers = await got(ada, gid, m.id), his = await got(cy, gid, m.id);
      expect((hers.st, his.st, m.st, m.got.length), ('offered', 'offered', 'sent', 0));
      await ada.node.requestMedia(gid, hers);
      await until(() => hers.complete, what: 'Ada to have it', ms: 12000);
      expect(await ada.node.mediaBytes(gid, hers), orderedEquals(data));
      expect(his.st, 'offered');

      // Bo's phone has lost it. Cy still gets it, from Ada.
      await bo.node.mediaFiles.remove(gid, m.id, true);
      await cy.node.requestMedia(gid, his);
      await until(() => his.complete, what: 'Cy to have it from Ada, it is ${his.st}', ms: 15000);

      // One that nobody has.
      final lost = await bo.node.sendFile(gid, doc, Stream.value(data));
      final x = await got(cy, gid, lost.id);
      await bo.node.mediaFiles.remove(gid, lost.id, true);
      await cy.node.requestMedia(gid, x);
      await until(() => x.st == 'failed', what: 'Cy to be told, it is ${x.st}', ms: 15000);
    });

    test('on mobile data, a phone does not hand on what is big', () async {
      final ada = await w.phone('Ada', Net.mobile(ipv6: V6.open), wifi: false), bo = await w.phone('Bo', Net.home());
      final cy = await w.phone('Cy', Net.home());
      await friends(ada, bo);
      await friends(ada, cy);
      final gid = await made(ada, [bo, cy]);
      final data = Uint8List(ReceiveRule.threshold)..[4000000] = 3;
      final film = Attachment.describe(MediaKind.file, data.length, name: 'film.mp4');
      final m = await bo.node.sendFile(gid, film, Stream.value(data));
      final hers = await got(ada, gid, m.id), his = await got(cy, gid, m.id);
      await ada.node.requestMedia(gid, hers);
      await until(() => hers.complete, what: 'Ada to have it, it is ${hers.st}', ms: 15000);
      await bo.off();
      await cy.node.requestMedia(gid, his);
      await until(() => cy.linkedTo(ada), what: 'Cy to reach Ada', ms: 9000);
      await ms(1500);
      expect((his.st, cy.rtc.media.progress(his)), ('waiting', null));
      await ada.move(Net.home());
      await until(() => his.complete, what: 'Cy to have it from Ada, it is ${his.st}', ms: 20000);
    });

    test('extra copies go once nobody needs them, and never the only one', () async {
      final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
      final cy = await w.phone('Cy', Net.home());
      await friends(ada, bo);
      await friends(ada, cy);
      final gid = await made(ada, [bo, cy]);
      for (final p in [ada, bo]) {
        p.node
          ..publishGallery = (a, source) async {
            await source.drain<void>();
            return a.kind == MediaKind.photo ? 'Pictures/Skibo/${p.name}.jpg' : '';
          }
          ..validGallery = (_, _) async => true;
      }
      await cy.off();
      final m = await ada.node.sendMedia(gid, MediaKind.photo, picture(60000));
      final doc = Attachment.describe(MediaKind.file, 5000, name: 'a.pdf');
      final d = await ada.node.sendFile(gid, doc, Stream.value(Uint8List(5000)));
      final his = await file(bo, gid, m.id);
      await file(bo, gid, d.id);
      await until(() => ada.node.inGallery(m) && bo.node.inGallery(his), what: 'both to have it in the gallery');
      bool has(Phone p, Msg x) => p.node.mediaFiles.sealedFile(gid, x.id, x.out).existsSync();
      final theirs = (await bo.node.messages(gid)).firstWhere((x) => x.id == d.id);
      Future<void> after(int days) async {
        for (final p in [ada, bo]) {
          await p.node.tidyShared(now: DateTime.now().millisecondsSinceEpoch + days * 24 * 3600 * 1000);
        }
      }

      await after(0);
      expect((has(ada, m), has(bo, his)), (true, true));
      await after(4);
      expect((has(ada, m), has(bo, his)), (true, false)); // Cy does not have it yet
      await after(15);
      expect((has(ada, m), has(bo, his)), (false, false));
      // Not in the gallery: these are the only ones.
      await after(400);
      expect((has(ada, d), has(bo, theirs)), (true, true));
    });

    test('the photo of the group is the one the admin chose', () async {
      final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
      final cy = await w.phone('Cy', Net.home());
      await friends(ada, bo);
      await friends(ada, cy);
      final gid = await made(ada, [bo]);
      final one = picture(30000), two = picture(20000, 11);
      await expectLater(bo.node.setGroupPhoto(gid, one), throwsA(isA<GroupProblem>()));
      await expectLater(ada.node.setGroupPhoto(gid, Uint8List(500)), throwsA(isA<GroupProblem>()));
      await ada.node.setGroupPhoto(gid, one);
      Future<void> shows(Phone p, Uint8List? x) =>
          until(() => listEquals(p.node.photos[gid], x), what: '${p.name} to see the picture', ms: 9000);
      await shows(ada, one);
      await shows(bo, one);
      await lately(bo, gid, 'Ada changed the group photo');
      // Not the one a member sends.
      await ada.node.onGroupData(bo.id, {'k': 'group-photo', 'g': gid, 'p': 'x', 'd': b64(two)});
      await shows(ada, one);

      await ada.node.inviteToGroup(gid, cy.id);
      await standing(cy, gid, Standing.invited);
      await cy.node.joinGroup(gid);
      await shows(cy, one);
      await bo.off();
      await bo.on();
      await shows(bo, one);
      await ada.node.setGroupPhoto(gid, two);
      await shows(bo, two);
      await shows(cy, two);
      await ada.node.setGroupPhoto(gid, null);
      await shows(bo, null);
      await shows(cy, null);
    });

    test('the photo of a group changed twice in a row: everyone ends up with the last one', () async {
      final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
      await friends(ada, bo);
      final gid = await made(ada, [bo]);
      for (final x in [picture(30000), picture(20000, 11), picture(25000, 13)]) {
        await ada.node.setGroupPhoto(gid, x);
        await until(() => listEquals(bo.node.photos[gid], x), what: 'Bo to see ${x.length}', ms: 6000);
      }
    });

    test('a backup with photos has those of groups as well', () async {
      final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
      await friends(ada, bo);
      final gid = await made(ada, [bo]);
      final data = picture(150000);
      final m = await ada.node.sendMedia(gid, MediaKind.photo, data);
      await file(bo, gid, m.id);
      final key = await BackupKey.fromPassword('password', memory: 8192, iterations: 1);
      final f = File('${w.dir.path}/restore.skibo');
      await writeMediaBackup(bo.node, key, f);
      final src = await BackupSource.read(f), archive = await openBackup(src.metadata, 'password');
      final restored = SkiboNode(Store(Directory('${w.dir.path}/restored')), MemoryVault());
      await restored.importArchive(archive, restored: await src.extract(restored, archive));
      final back = (await restored.messages(gid)).firstWhere((x) => x.id == m.id);
      expect(back.complete, isTrue);
      expect(await restored.mediaBytes(gid, back), orderedEquals(data));
    });

    group('voice calls:', () {
      setUp(FakeMedia.install);

      RoomCall? call(Phone p) => p.rtc.call.value as RoomCall?;
      Future<void> links(List<Phone> all) async {
        for (final a in all) {
          for (final b in all) {
            if (a != b) await until(() => a.linkedTo(b), what: 'a link ${a.name} – ${b.name}', ms: 15000);
          }
        }
      }

      Future<void> rings(Phone p) => until(() => call(p)?.phase == 'ringing', what: 'it to ring at ${p.name}');
      Future<void> over(Iterable<Phone> all) async {
        for (final p in all) {
          await until(() => p.rtc.call.value == null, what: 'the end at ${p.name}', ms: 12000);
        }
      }

      /// Everyone of these hears everyone else.
      Future<void> together(List<Phone> all) async {
        for (final a in all) {
          await until(
            () =>
                call(a)?.phase == 'active' &&
                call(a)!.inside.length == all.length - 1 &&
                all.every((b) => b == a || call(a)!.people[b.id]?.seat == Seat.talking),
            what: '${a.name} to hear all: ${[for (final p in call(a)?.people.values ?? const <Talker>[]) p.seat.name]}',
            ms: 12000,
          );
        }
      }

      /// The calls in this chat: whose, and what it says, without how long.
      Future<List<String>> kept(Phone p, String gid) async => [
        for (final m in await p.node.messages(gid))
          if (m.kind == 'call')
            '${m.out
                ? 'me'
                : m.by == null
                ? '-'
                : p.node.nameIn(at(p, gid), at(p, gid).at(m.by))}: ${m.text.replaceAll(RegExp(r' · \d.*'), '')}',
      ];

      /// The list of all calls is written a moment after the chat.
      Future<List<(String, Msg)>> listed(Phone p, int n) async {
        for (var i = 0; i < 200 && (await p.node.calls()).length < n; i++) {
          await ms(20);
        }
        return p.node.calls();
      }

      Future<void> keeps(Phone p, String gid, List<String> what) async {
        final end = DateTime.now().add(const Duration(seconds: 12));
        while (!listEquals(await kept(p, gid), what)) {
          if (DateTime.now().isAfter(end)) return expect(await kept(p, gid), what, reason: p.name);
          await ms(20);
        }
      }

      test('it rings everywhere, one comes later, and the one who started it leaves first', () async {
        final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
        final cy = await w.phone('Cy', Net.mobile(ipv6: V6.open), wifi: false);
        await friends(ada, bo);
        await friends(ada, cy);
        final gid = await made(ada, [bo, cy]);
        await links([ada, bo, cy]);
        await until(() => at(cy, gid).unread == 2, what: 'Cy to count the invitation and joining');
        final before = at(cy, gid).unread;
        expect(ada.rtc.canCallGroup(gid), isTrue);
        expect(await ada.rtc.startGroupCall(gid, video: false), isNull);
        expect(await ada.rtc.startGroupCall(gid, video: false), 'You are already in a call.');
        expect(await ada.rtc.startCall(bo.id, video: false), 'You are already in a call.');
        await rings(bo);
        await rings(cy);
        expect((call(bo)!.by, call(bo)!.outgoing, call(ada)!.outgoing), (ada.id, false, true));
        await bo.rtc.accept(withVideo: false);
        await cy.rtc.decline();
        await together([ada, bo]);
        await until(() => call(ada)!.people[cy.id]!.seat == Seat.declined, what: 'Ada to know Cy said no');

        // Cy sees that it goes on, and who is there, and comes in after all.
        await until(() => cy.rtc.inGroupCall(gid).length == 2, what: 'Cy to see who is in it');
        expect(await cy.rtc.startGroupCall(gid, video: false), isNull);
        await together([ada, bo, cy]);
        expect(call(cy)!.outgoing, isFalse);

        // Bo and Cy, who are no contacts, go on without Ada.
        await ms(1100);
        await ada.rtc.hangup();
        await together([bo, cy]);
        await until(() => ada.rtc.inGroupCall(gid).length == 2, what: 'Ada to see it goes on');
        await bo.rtc.hangup();
        await over([ada, bo, cy]);
        for (final p in [ada, bo, cy]) {
          await until(() => p.rtc.inGroupCall(gid).isEmpty, what: '${p.name} to see it is over');
        }
        await keeps(ada, gid, ['me: Voice call']);
        await keeps(bo, gid, ['Ada: Voice call']);
        await keeps(cy, gid, ['Ada: Declined voice call', '-: Voice call']);
        expect(at(cy, gid).unread, before); // nothing was missed
        final mine = (await ada.node.messages(gid)).last;
        expect(mine.result, CallResult.ok);
        expect(mine.secs, inInclusiveRange(1, 9));
        expect([for (final (cid, m) in await listed(ada, 1)) (cid, m.id)], [(gid, mine.id)]);
        expect(FakeMedia.open, isEmpty); // every microphone was given back
      });

      test('a video call: who is seen, who only talks, and what is written down', () async {
        final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
        final cy = await w.phone('Cy', Net.home()), di = await w.phone('Di', Net.home());
        await friends(ada, bo);
        await friends(ada, cy);
        await friends(ada, di);
        final gid = await made(ada, [bo, cy, di]);
        await links([ada, bo, cy]);
        await di.off();
        expect(await ada.rtc.startGroupCall(gid, video: true), isNull);
        await rings(bo);
        await rings(cy);
        expect(call(bo)!.video, isTrue);
        await until(() => call(ada)!.rings, what: 'Ada to hear it ring');
        await bo.rtc.preview();
        expect(call(bo)!.picture, isNotNull);
        await bo.rtc.stopPreview();
        expect(call(bo)!.picture, isNull);
        await bo.rtc.accept(withVideo: true);
        await cy.rtc.accept(withVideo: false);
        await together([ada, bo, cy]);

        Future<void> sees(Phone p, List<Phone> whom) => until(
          () => setEquals(
            {
              for (final t in call(p)!.inside)
                if (t.camera && t.picture != null) t.id,
            },
            {for (final x in whom) x.id},
          ),
          what: '${p.name} to see ${[for (final x in whom) x.name]}',
        );
        await sees(ada, [bo]);
        await sees(bo, [ada]);
        await sees(cy, [ada, bo]);
        expect((call(cy)!.films, cy.rtc.groupCallHasVideo(gid), cy.rtc.canFilm(gid)), (false, true, true));
        cy.rtc.toggleCamera();
        bo.rtc.toggleCamera();
        await sees(ada, [cy]);
        await sees(bo, [ada, cy]);
        for (final p in [ada, bo, cy]) {
          await p.rtc.hangup();
        }
        await over([ada, bo, cy]);
        await keeps(ada, gid, ['me: Video call']);
        await keeps(bo, gid, ['Ada: Video call']);
        await keeps(cy, gid, ['Ada: Video call']);
        await until(() => FakeMedia.open.isEmpty, what: 'every camera and picture to be given back');

        // Whoever was off learns what kind of call it was.
        await di.on();
        await keeps(di, gid, ['Ada: Missed video call']);
        expect([for (final (_, m) in await listed(di, 1)) m.video], [true]);
      });

      test('a phone that was off learns that it missed one, and only once', () async {
        final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
        final cy = await w.phone('Cy', Net.home());
        await friends(ada, bo);
        await friends(ada, cy);
        final gid = await made(ada, [bo, cy]);
        await links([ada, bo]);
        await until(() => at(cy, gid).unread == 2, what: 'Cy to count the invitation and joining');
        final before = at(cy, gid).unread;
        await cy.off();
        expect(await ada.rtc.startGroupCall(gid, video: false), isNull);
        await rings(bo);
        await bo.rtc.accept(withVideo: false);
        await together([ada, bo]);
        await ada.rtc.hangup();
        await over([ada, bo]);
        await keeps(bo, gid, ['Ada: Voice call']);

        await cy.on();
        await keeps(cy, gid, ['Ada: Missed voice call']);
        expect(at(cy, gid).unread, before + 1);
        expect([for (final (cid, m) in await listed(cy, 1)) (cid, m.text)], [(gid, 'Missed voice call')]);
        await cy.off();
        await cy.on();
        await ms(600);
        expect(await kept(cy, gid), ['Ada: Missed voice call']);
        expect(await kept(bo, gid), ['Ada: Voice call']);
      });

      test('taken out of the group: out of its call as well', () async {
        final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
        final cy = await w.phone('Cy', Net.home());
        await friends(ada, bo);
        await friends(ada, cy);
        final gid = await made(ada, [bo, cy]);
        await links([ada, bo, cy]);
        expect(await cy.rtc.startGroupCall(gid, video: false), isNull);
        await rings(ada);
        await rings(bo);
        await ada.rtc.accept(withVideo: false);
        await bo.rtc.accept(withVideo: false);
        await together([ada, bo, cy]);
        await ada.node.removeFromGroup(gid, cy.id);
        await standing(cy, gid, Standing.removed);
        await over([cy]);
        await together([ada, bo]);
        expect(call(bo)!.people.keys, [ada.id]);
        expect(cy.rtc.inGroupCall(gid), isEmpty);
        expect(
          (cy.rtc.canCallGroup(gid), await cy.rtc.startGroupCall(gid, video: false)),
          (false, 'Nobody else is in this group yet.'),
        );
        await keeps(cy, gid, ['me: Voice call']);

        // Someone I blocked is not in a call with me either.
        await bo.node.setBlocked(ada.id, true);
        await over([bo]);
        await over([ada]);
      });

      test('one call at a time, whether of a group or not', () async {
        final ada = await w.phone('Ada', Net.home()), bo = await w.phone('Bo', Net.home());
        final cy = await w.phone('Cy', Net.home());
        await friends(ada, bo);
        await friends(ada, cy);
        final gid = await made(ada, [bo, cy]);
        await links([ada, bo, cy]);
        expect(await ada.rtc.startCall(bo.id, video: false), isNull);
        await until(() => bo.rtc.call.value?.phase == 'ringing', what: 'it to ring');
        await bo.rtc.accept(withVideo: false);
        await until(() => ada.rtc.call.value?.phase == 'active', what: 'the call of two');
        final two = ada.rtc.call.value;
        expect(await cy.rtc.startGroupCall(gid, video: false), isNull);
        await over([cy]);
        await keeps(cy, gid, ['me: Voice call · Busy']);
        await keeps(ada, gid, ['Cy: Missed voice call']);
        await keeps(bo, gid, ['Cy: Missed voice call']);
        expect((identical(ada.rtc.call.value, two), two!.phase), (true, 'active'));
        await ada.rtc.hangup();
        await over([ada, bo]);

        // Calls that may not ring here are written down, without a sound.
        bo.rtc.callAllowed = (cid) => cid != cy.id;
        ada.rtc.callAllowed = (_) => false;
        expect(await cy.rtc.startGroupCall(gid, video: false), isNull);
        await keeps(bo, gid, ['Cy: Missed voice call', 'Cy: Silenced voice call']);
        expect(bo.rtc.call.value, isNull);
        // Whoever calls hears it ring, and can be joined all the same.
        await until(() => call(cy)!.people[bo.id]!.seat == Seat.ringing, what: 'Cy to hear it ring');
        await until(() => bo.rtc.inGroupCall(gid).isNotEmpty, what: 'Bo to see it');
        expect(await bo.rtc.startGroupCall(gid, video: false), isNull);
        await together([bo, cy]);
        await cy.rtc.hangup();
        await over([bo, cy]);

        FakeMedia.allowed = false;
        expect(await cy.rtc.startGroupCall(gid, video: false), 'Skibo needs microphone access for calls.');
        expect(cy.rtc.call.value, isNull);
      });
    });

    test('ten people get a photo, and the one who sent it is off after the first few', () async {
      await w.close();
      w = await Phones.create(scale: crowd);
      final all = [
        for (var i = 0; i < 10; i++) await w.phone('P$i', i.isEven ? Net.home() : Net.mobile(ipv6: V6.open)),
      ];
      final ada = all.first, rest = all.skip(1).toList();
      for (final p in rest) {
        await friends(ada, p);
      }
      final gid = (await ada.node.createGroup('Ten', invite: [for (final p in rest) p.id])).id;
      await Future.wait([
        for (final p in rest)
          () async {
            await standing(p, gid, Standing.invited);
            await p.node.joinGroup(gid);
          }(),
      ]);
      await size(all, gid, 10);
      final data = picture(400000), m = await rest.first.node.sendMedia(gid, MediaKind.photo, data);
      final others = [
        for (final p in all)
          if (p != rest.first) p,
      ];
      final theirs = [for (final p in others) await got(p, gid, m.id)];
      await until(
        () => theirs.where((x) => x.complete).length >= 3,
        what: 'the first three to have it',
        ms: patience(10000),
      );
      await rest.first.off();
      await until(
        () => theirs.every((x) => x.complete),
        what: 'all to have it: ${[for (final x in theirs) x.st]}',
        ms: patience(15000),
      );
      expect(await others.last.node.mediaBytes(gid, theirs.last), orderedEquals(data));
      await rest.first.on();
      final mine = (await rest.first.node.messages(gid)).firstWhere((x) => x.id == m.id);
      await until(
        () => mine.st == 'delivered',
        what: 'the sender to know, ${mine.got.length} so far',
        ms: patience(15000),
      );
    }, timeout: const Timeout(Duration(minutes: 8)));
  });
}
