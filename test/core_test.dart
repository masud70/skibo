import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:skibo/core/backup.dart';
import 'package:skibo/core/invite.dart';
import 'package:skibo/core/node.dart';
import 'package:skibo/core/search.dart';
import 'package:skibo/core/ratchet.dart';
import 'package:skibo/core/store.dart';
import 'package:skibo_link/skibo_link.dart';

// What Skibo keeps and hands out: messages, sessions, invites and backups.
// How two phones find each other is tested in packages/skibo_link, and the
// two together in phones_test.dart.

void main() {
  late Directory tmp;
  setUp(() async => tmp = await Directory.systemTemp.createTemp('skibo-core'));
  tearDown(() => tmp.delete(recursive: true));

  test('a conversation can grow while a delivery receipt is written', () async {
    final node = SkiboNode(Store(tmp), MemoryVault());
    await node.load();
    final history = await node.messages('contact');
    history.add(Msg('first', true, 1, 'Hello', 'text', 'pending'));
    await Future.wait([
      node.markSent('contact', 'first'),
      node.logCall('contact', out: false, video: false, result: CallResult.missed),
    ]);
    await node.ack('contact', 'first');
    expect(history.first.st, 'delivered');
    expect(history.last.text, 'Missed voice call');
    // Word of an earlier step can come later: it takes nothing back.
    await node.markSent('contact', 'first');
    expect(history.first.st, 'delivered');
  });

  group('ratchet', () {
    Future<(Ratchet, Ratchet, List<int>, List<int>)> pair() async {
      final as = randomBytes(32), bs = randomBytes(32);
      final ap = await Crypto.xPub(as), bp = await Crypto.xPub(bs);
      final ae = randomBytes(32), be = randomBytes(32);
      final sk = Ratchet.sharedSecret(await Crypto.dh(as, bp), ae, be);
      expect(sk, Ratchet.sharedSecret(await Crypto.dh(bs, ap), be, ae));
      final a = await Ratchet.start(initiator: true, sk: sk, myStaticSeed: as, myStaticPub: ap, theirStaticPub: bp);
      final b = await Ratchet.start(initiator: false, sk: sk, myStaticSeed: bs, myStaticPub: bp, theirStaticPub: ap);
      return (a, b, [...ae, ...be], [...be, ...ae]);
    }

    Future<String> dec(Ratchet r, Map<String, dynamic> m, List<int> ad) async =>
        utf8.decode(await r.decrypt(jsonDecode(jsonEncode(m)), ad));

    test('either side can send first, then they alternate', () async {
      final (a, b, ab, ba) = await pair();
      final b1 = await b.encrypt(utf8b('responder first'), ba);
      final b2 = await b.encrypt(utf8b('responder again'), ba);
      expect(await dec(a, b2, ba), 'responder again');
      expect(await dec(a, b1, ba), 'responder first');
      for (var i = 0; i < 5; i++) {
        expect(await dec(b, await a.encrypt(utf8b('a$i'), ab), ab), 'a$i');
        expect(await dec(a, await b.encrypt(utf8b('b$i'), ba), ba), 'b$i');
      }
    });

    test('out of order, survives a restore, rejects tampering', () async {
      var (a, b, ab, ba) = await pair();
      final ms = [for (var i = 0; i < 6; i++) await a.encrypt(utf8b('m$i'), ab)];
      expect(await dec(b, ms[3], ab), 'm3');
      b = Ratchet.fromJson(jsonDecode(jsonEncode(b.toJson())));
      expect(await dec(b, ms[0], ab), 'm0');
      final bad = jsonDecode(jsonEncode(ms[5])) as Map<String, dynamic>;
      final c = unb64(bad['c']);
      c[30] ^= 1;
      bad['c'] = b64(c);
      await expectLater(b.decrypt(bad, ab), throwsA(anything));
      expect(await dec(b, ms[5], ab), 'm5');
      expect(await dec(b, ms[4], ab), 'm4');
      expect(await dec(a, await b.encrypt(utf8b('back'), ba), ba), 'back');
    });
  });

  test('invite link round trip and safety numbers', () async {
    final card = PeerCard('Alice', randomBytes(32), randomBytes(32), randomBytes(32), [
      '10.0.0.2:47801',
      '[2001:db8::1]:47801',
    ]);
    final link = Invite(card, 'tok').toLink();
    // A web address, so messaging apps make it tappable; the code after "#"
    // stays on the phone.
    expect(link, startsWith('https://masud70.github.io/skibo/add/#'));
    expect(link.substring(link.indexOf('#') + 1), matches(RegExp(r'^[A-Za-z0-9_-]+$')));
    final code = link.substring(link.indexOf('#') + 1);
    // Without "https://", as some apps show it, and the skibo:// links of 1.0.0.
    for (final old in ['masud70.github.io/skibo/add/#$code', 'skibo://add/$code']) {
      expect(Invite.parse('Add me: $old')?.card.name, 'Alice', reason: old);
    }
    expect(hasSkiboLink('see $link'), isTrue);
    expect(hasSkiboLink('https://masud70.github.io/skibo/'), isFalse);
    final inv = Invite.parse('Add me on Skibo: $link thanks')!;
    expect(inv.card.name, 'Alice');
    expect(inv.card.ed, card.ed);
    expect(inv.card.addrs, card.addrs);
    expect(Invite.parse('skibo://add/garbage'), isNull);
    expect(Invite.parse('https://masud70.github.io/skibo/add/#garbage'), isNull);
    final x = randomBytes(32), y = randomBytes(32);
    expect(safetyNumber(x, y), safetyNumber(y, x));
    expect(safetyNumber(x, y).split(' ').length, 12);
  });

  test('an invite is signed: whoever passes it on cannot put a key of their own in it', () async {
    final alice = await Identity.create('Alice'), mallory = await Identity.create('Mallory');
    PeerCard card({Uint8List? x, Uint8List? bell}) =>
        PeerCard('Alice', alice.ed, x ?? alice.x, bell ?? alice.doorbell, const [], bellAt: 5);
    final made = await Invite.make(alice.edSeed, card(), alice.token, members: 'Wj8PAQID');
    final inv = Invite.parse(made.toLink())!;
    expect(await inv.genuine(), isTrue);
    expect((inv.members, inv.card.bellAt), ('Wj8PAQID', 5));
    for (final (what, bad) in [
      ('the key messages are sealed to', Invite(card(x: mallory.x), alice.token, sig: inv.sig)),
      ('where Alice is found', Invite(card(bell: mallory.doorbell), alice.token, sig: inv.sig)),
      ('the token', Invite(card(), mallory.token, sig: inv.sig)),
      ('no signature', Invite(card(), alice.token)),
      ('someone else signed', await Invite.make(mallory.edSeed, card(x: mallory.x), alice.token)),
    ]) {
      expect(await Invite.parse(bad.toLink())!.genuine(), isFalse, reason: what);
    }

    // The app says so, and adds nobody.
    final bob = SkiboNode(Store(tmp), MemoryVault());
    await bob.load();
    await bob.createIdentity('Bob');
    Matcher says(String words) => throwsA(isA<FormatException>().having((e) => e.message, 'message', contains(words)));
    await expectLater(
      bob.addFromInvite(Invite(card(x: mallory.x), alice.token, sig: inv.sig).toLink()),
      says('damaged'),
    );
    await expectLater(bob.addFromInvite(Invite(card(), alice.token).toLink()), says('older Skibo'));
    expect(bob.contacts, isEmpty);
    expect((await bob.addFromInvite(made.toLink())).proven, isTrue);
  });

  test('a QR code can hold an invite', () async {
    // Version 40 is the largest there is; phones read up to about 25 well.
    final a = await Identity.create('Someone with quite a long name, as they can be');
    final link = (await Invite.make(
      a.edSeed,
      PeerCard(a.name, a.ed, a.x, a.doorbell, [
        '[2001:db8:1234:5678:9abc:def0:1234:5678]:47801',
        '[2001:db8:1234:5678:1111:2222:3333:4444]:47801',
        '203.0.113.200:47801',
        '192.168.178.123:47801',
      ], bellAt: DateTime.now().millisecondsSinceEpoch),
      a.token,
      members: b64(randomBytes(48)),
    )).toLink();
    expect(link.length, lessThan(800), reason: 'what a version 25 code holds at the lowest level is 1269 bytes');
  });

  test('a backup file opens only with its password and shows nothing without it', () async {
    final key = await BackupKey.fromPassword('blue kite 42', memory: 8192, iterations: 1);
    final archive = {
      'v': 1,
      'identity': 'secret keys',
      'logs': {
        'm-1': [
          {'x': 'Meet at noon'},
        ],
      },
    };
    final file = await sealBackup(archive, key);
    expect(isBackup(file), isTrue);
    expect(utf8.decode(file, allowMalformed: true), isNot(contains('noon')));
    expect(utf8.decode(file, allowMalformed: true), isNot(contains('secret')));
    expect(await openBackup(file, 'blue kite 42'), archive);
    await expectLater(
      openBackup(file, 'blue kite 43'),
      throwsA(isA<BackupError>().having((e) => e.reason, 'reason', BackupError.wrongPassword)),
    );
    // The same password and salt give the same key: the daily backup needs no password.
    expect((await BackupKey.fromPassword('blue kite 42', salt: key.salt, memory: 8192, iterations: 1)).key, key.key);
    // Any other file is refused before any work.
    expect(isBackup(Uint8List.fromList(utf8.encode('hello\nworld\n'))), isFalse);
    await expectLater(
      openBackup(Uint8List.fromList([1, 2, 3]), 'x'),
      throwsA(isA<BackupError>().having((e) => e.reason, 'reason', BackupError.notBackup)),
    );
  });

  test('a search is blind to case, accents and curly quotes, and keeps every place', () {
    expect(fold('José’s ÇA İstanbul “é”'), 'jose\'s ca İstanbul "e"'.replaceFirst('İ', fold('İ')));
    for (final s in ['İİ é', 'Straße 👩‍👧 ÉCOLE', 'বাংলা Ünal', '']) {
      expect(fold(s).length, s.length, reason: s);
    }
    expect(placesOf(fold('école'), '👩‍👧 École, ECOLE'), [(6, 11), (13, 18)]);
    expect(placesOf('aa', 'aaaa'), [(0, 2), (2, 4)]);
    expect(placesOf('', 'a'), isEmpty);
    expect(namesMatch('work ana', ['Ana (work)', 'Anabel']), isTrue);
    expect(namesMatch('ana bo', ['Ana', 'Rosa']), isFalse);
  });

  test('what is written while a write is under way is written once, and last', () async {
    final store = Store(tmp);
    await store.open(MemoryVault());
    var made = 0;
    final writes = [
      for (var i = 0; i < 50; i++)
        store.writeDoc('d', () {
          made++;
          return {'n': i};
        }),
    ];
    await Future.wait(writes);
    expect(await store.readDoc('d'), {'n': 49});
    expect(made, lessThanOrEqualTo(2), reason: 'fifty messages at once do not write the contacts fifty times');
    // Each write after that counts again, and a deleted one stays away.
    await store.writeDoc('d', {'n': 50});
    expect(await store.readDoc('d'), {'n': 50});
    final late = store.writeDoc('d', {'n': 51});
    await store.deleteDoc('d');
    await late;
    expect(await store.readDoc('d'), isNull);
  });

  test('the list of calls: with everyone, newest first, and read from old conversations once', () async {
    final vault = MemoryVault();
    var node = SkiboNode(Store(tmp), vault);
    await node.load();
    await node.createIdentity('Me');
    final cids = <String>[];
    for (final name in ['Rosa', 'Sam']) {
      final o = await Identity.create(name);
      final c = Contact(PeerCard(name, o.ed, o.x, o.doorbell, const []), const []);
      node.contacts[c.id] = c;
      cids.add(c.id);
    }
    final [rosa, sam] = cids;
    expect(await node.calls(), isEmpty);
    await node.logCall(rosa, out: true, video: false, result: CallResult.ok, secs: 5);
    await node.logCall(sam, out: false, video: true, result: CallResult.missed);
    await node.sendText(sam, 'no call');
    List<(String, String)> list(List<(String, Msg)> all) => [for (final (cid, m) in all) (cid, m.result)];
    expect(list(await node.calls()), [(sam, CallResult.missed), (rosa, CallResult.ok)]);

    // After a restart, and where the list did not exist yet (from 1.0.1).
    for (final forget in [false, true]) {
      if (forget) await node.store.deleteDoc('calls');
      node = SkiboNode(node.store, vault);
      await node.load();
      expect(list(await node.calls()), [(sam, CallResult.missed), (rosa, CallResult.ok)]);
    }
    await node.deleteContact(sam);
    expect(list(await node.calls()), [(rosa, CallResult.ok)]);
    node = SkiboNode(node.store, vault);
    await node.load();
    expect(list(await node.calls()), [(rosa, CallResult.ok)]);
  });

  test('contacts and identities from 1.0.1 are read as they were', () async {
    final a = await Identity.create('Alice');
    final id = a.toJson()..remove('da');
    expect(Identity.fromJson(id).bellAt, 1);
    expect(Identity.fromJson(id).oldBells, isEmpty);
    final card = PeerCard('Bob', randomBytes(32), randomBytes(32), randomBytes(32), const []);
    // They answered: then what was sealed to the keys in their card was read.
    final answered = Contact.fromJson({'c': card.toJson(), 'a': const <String>[], 'ad': 1});
    expect((answered.proven, answered.known, answered.bellAt), (true, true, 1));
    // Not yet: an invite of 1.0.1 was not signed.
    final waiting = Contact.fromJson({'c': card.toJson(), 'ad': 1, 'tk': 'token'});
    expect((waiting.proven, waiting.tok, waiting.bellAt), (false, 'token', 0));
  });
}
