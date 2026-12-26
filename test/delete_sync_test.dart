import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:skibo/core/backup.dart';
import 'package:skibo/core/media_backup.dart';
import 'package:skibo/core/node.dart';
import 'package:skibo/core/store.dart';

import 'phones.dart';

void main() {
  test('an offline deletion survives a sender restart and reaches the other phone', () async {
    final w = await Phones.create();
    addTearDown(w.close);
    final a = await w.phone('Alice', Net.home()), b = await w.phone('Bob', Net.home());
    await w.meet(a, b);
    final m = await a.node.sendText(b.id, 'see you');
    await a.state(b, m, 'delivered');
    await b.off();
    expect(await a.node.deleteMessage(b.id, m, everyone: true), isTrue);
    await a.off();
    await a.on();
    await b.on();
    final chat = await b.node.messages(a.id);
    await until(() => chat.isEmpty, what: 'delete after reconnect');
    expect(b.node.contacts[a.id]!.unread, 0);
    final followup = await a.node.sendText(b.id, 'new message');
    await a.state(b, followup, 'delivered');
    expect(await b.chat(a), ['they: new message']);
  });

  group('deletion and history sync', () {
    late Directory tmp;
    late SkiboNode alice, bob;
    late String a, b;

    Future<SkiboNode> engine(String name) async {
      final n = SkiboNode(Store(Directory('${tmp.path}/$name')), MemoryVault(), port: 0, lan: false);
      await n.load();
      await n.createIdentity(name);
      return n;
    }

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('skibo-delete');
      alice = await engine('Alice');
      bob = await engine('Bob');
      a = alice.me!.id;
      b = bob.me!.id;
      await bob.addFromInvite(await alice.inviteLink());
      await alice.link.onRing!(b, 'hello', await bob.greeting(a));
      await alice.accept(b);
    });

    tearDown(() async {
      await alice.stop();
      await bob.stop();
      await tmp.delete(recursive: true);
    });

    Future<Msg> deliver(Msg m) async {
      final env = alice.pending(b).singleWhere((e) => e['id'] == m.id);
      expect(await bob.receive(a, env), m.id);
      await alice.ack(b, m.id);
      return (await bob.messages(a)).last;
    }

    Future<bool> request(Msg m, {int? sent, int? at}) =>
        bob.link.onRing!(a, 'delete-message', {'id': m.id, 'sent': sent ?? m.ts, 'at': at ?? m.ts + 1});

    test('the time limit is checked on both choices, never on reconnect', () async {
      final old = Msg('abcdefghijklmnop', true, 1000, 'old', 'text', 'delivered');
      expect(old.canDeleteAt(999), isFalse);
      expect(old.canDeleteAt(601000), isTrue);
      expect(old.canDeleteAt(601001), isFalse);
      (await alice.messages(b)).add(old);
      for (final everyone in [true, false]) {
        expect(await alice.deleteMessage(b, old, everyone: everyone), isFalse);
      }
      final theirOld = Msg(old.id, false, old.ts, old.text, 'text', 'received');
      (await bob.messages(a)).add(theirOld);
      expect(await request(old, at: 601001), isFalse);
      expect(await request(old, at: 999), isFalse);
      expect(await request(old, sent: 999), isFalse);
      expect(await request(old, at: 601000), isTrue);
      expect(await request(old, at: 601000), isTrue);
      expect(await bob.messages(a), isEmpty);
      final mine = await bob.sendText(a, 'mine');
      expect(await request(mine), isFalse);
      expect(await bob.messages(a), [mine]);
    });

    test('delete for me never retracts the other copy, even for a queued text', () async {
      final m = await alice.sendText(b, 'for Bob');
      expect(await alice.deleteMessage(b, m, everyone: false), isTrue);
      final other = await deliver(m);
      expect(other.text, 'for Bob');
      expect(await bob.deleteMessage(a, other, everyone: true), isFalse);
      expect(await alice.messages(b), isEmpty);
      expect(await bob.deleteMessage(a, other, everyone: false), isTrue);
      expect(bob.contacts[a]!.lastText, isNull);
      expect(bob.contacts[a]!.unread, 0);
      expect(jsonEncode(await bob.store.readDoc('outbox')), isNot(contains('delete-message')));
    });

    test('a deletion ahead of delivery suppresses the envelope, repeats and later quotes', () async {
      final m = await alice.sendText(b, 'vanishing text');
      final env = alice.pending(b).single;
      final followup = await alice.sendText(b, 'still here', reply: ReplyRef.to(m));
      expect(await alice.deleteMessage(b, m, everyone: true), isTrue);
      expect(alice.pending(b).single['id'], followup.id);
      expect(await request(m), isTrue);
      expect(await bob.receive(a, env), m.id);
      expect(await bob.receive(a, env), m.id);
      expect(await bob.messages(a), isEmpty);
      final received = await deliver(followup);
      expect(received.reply, isNull);
      expect(bob.contacts[a]!.unread, 1);
      expect(jsonEncode(await bob.exportArchive()), isNot(contains('vanishing text')));
      expect(jsonEncode(await alice.exportArchive()), isNot(contains('vanishing text')));
    });

    test('written while blocked and coming twice: confirmed both times, also after a restart, shown never', () async {
      await bob.setBlocked(a, true);
      final m = await alice.sendText(b, 'why?'), env = alice.pending(b).singleWhere((e) => e['id'] == m.id);
      expect(await bob.receive(a, env), isNull, reason: 'still blocked');
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await bob.setBlocked(a, false);
      expect(await bob.receive(a, env), m.id);
      expect(await bob.receive(a, env), m.id, reason: 'the same message by another way');
      await bob.store.settle();
      final again = SkiboNode(Store(Directory('${tmp.path}/Bob')), bob.vault, port: 0, lan: false);
      await again.load();
      expect(await again.receive(a, env), m.id, reason: 'and after a restart');
      expect(await again.messages(a), isEmpty);
      await again.stop();
    });

    test('deleting a pending file locally retains only the sealed transfer until receipt', () async {
      final m = await alice.sendMedia(b, MediaKind.file, Uint8List(1800), caption: 'local caption');
      final inbound = await deliver(m);
      expect(await alice.deleteMessage(b, m, everyone: false), isTrue);
      expect(await alice.messages(b), isEmpty);
      expect(jsonEncode(await alice.exportArchive()), isNot(contains('local caption')));
      final hidden = (await alice.outgoingFile(b, m.id))!;
      final bytes = await alice.mediaFiles.window(b, m.id, hidden.media!, 0, 1);
      await bob.requestMedia(a, inbound);
      await bob.appendMedia(a, inbound, 0, bytes);
      await bob.finishMedia(a, inbound);
      expect(await bob.mediaBytes(a, inbound), Uint8List(1800));
      await alice.link.onRing!(b, 'media-ok', {'id': m.id});
      expect(await alice.outgoingFile(b, m.id), isNull);
      expect(await alice.mediaFiles.sealedFile(b, m.id, true).exists(), isFalse);
    });

    test('an older backup restores missing history once, never deleted content or previews', () async {
      final m = await alice.sendText(b, 'secret snippet');
      await deliver(m);
      final reply = await alice.sendText(b, 'surviving reply', reply: ReplyRef.to(m));
      await deliver(reply);
      final before = await bob.exportArchive();
      expect(await request(m), isTrue);
      final after = await bob.exportArchive();
      expect(jsonEncode(after), isNot(contains('secret snippet')));
      expect((await bob.messages(a)).single.reply, isNull);
      // Simulate a missing log on another device with the same identity.
      final other = await engine('New');
      addTearDown(other.stop);
      await other.importArchive({...before, 'logs': <String, dynamic>{}});
      final newer = await other.sendText(a, 'newer local message');
      final outbox = jsonEncode(other.pending(a));
      for (var i = 0; i < 2; i++) {
        await other.mergeHistory([other.checkSyncArchive(before), other.checkSyncArchive(after)]);
        final merged = await other.messages(a);
        expect(merged.map((m) => m.id), [reply.id, newer.id]);
        expect(merged.first.reply, isNull);
        expect(jsonEncode(other.pending(a)), outbox);
        expect(jsonEncode(await other.exportArchive()), isNot(contains('secret snippet')));
      }
      expect(() => alice.checkSyncArchive(before), throwsFormatException);
    });

    test('a deletion interrupted before rewriting the log resumes after restart', () async {
      final m = await alice.sendText(b, 'gone after restart');
      await deliver(m);
      final before = await bob.exportArchive();
      expect(await request(m), isTrue);
      final marks = await bob.store.readDoc('deletions') as Map;
      (marks[a] as List).single['cleaning'] = true;
      await bob.store.writeDoc('deletions', marks);
      final old = (before['logs'] as Map).entries.single;
      await bob.store.writeLog(old.key, List<Map<String, dynamic>>.from(old.value));
      await bob.store.writeDoc('contacts', before['docs']['contacts']);
      final again = SkiboNode(bob.store, bob.vault, port: 0, lan: false);
      addTearDown(again.stop);
      await again.load();
      expect(await again.messages(a), isEmpty);
      expect(again.contacts[a]!.lastText, isNull);
      expect(await again.store.readLog(old.key), isEmpty);
      expect(jsonEncode(await again.exportArchive()), isNot(contains('gone after restart')));
    });

    test('a saved chat does not recreate an intentionally removed contact', () async {
      await deliver(await alice.sendText(b, 'old conversation'));
      final before = await bob.exportArchive();
      await bob.deleteContact(a);
      await bob.mergeHistory([bob.checkSyncArchive(before)]);
      expect(bob.contacts, isEmpty);
      await bob.addFromInvite(await alice.inviteLink());
      await bob.mergeHistory([bob.checkSyncArchive(before)]);
      expect(await bob.messages(a), isEmpty);
    });

    test('deleting during a large restore leaves no staged file or chat entry', () async {
      final m = await alice.sendMedia(b, MediaKind.file, Uint8List(76000));
      await deliver(m);
      await alice.link.onRing!(b, 'media-ok', {'id': m.id});
      final file = File('${tmp.path}/media.skibo');
      final key = await BackupKey.fromPassword('backup', memory: 8192, iterations: 1);
      await writeMediaBackup(alice, key, file);
      final backup = await BackupSource.read(file);
      final archive = await openBackupWithKeys(backup.metadata, [key]);
      final copy = await backup.prepareSync(alice, archive);
      final private = alice.mediaFiles.sealedFile(b, m.id, true);
      await private.delete();
      final stage = copy.files[(b, m.id)]!;
      copy.files[(b, m.id)] = (item) async {
        final tmpFile = await stage(item);
        expect(await alice.deleteMessage(b, m, everyone: true), isTrue);
        return tmpFile;
      };
      await alice.mergeHistory([copy]).timeout(const Duration(seconds: 4));
      expect(await private.exists(), isFalse);
      expect(await File('${private.path}.restore').exists(), isFalse);
      expect(await alice.messages(b), isEmpty);
      expect(jsonEncode(await alice.exportArchive()), isNot(contains(m.media!.toJson()['key'])));
    });

    test('a damaged backup never replaces an existing attachment', () async {
      final bytes = Uint8List(100000)..[14] = 77;
      final m = await alice.sendMedia(b, MediaKind.voice, bytes);
      final file = File('${tmp.path}/bad.skibo');
      final key = await BackupKey.fromPassword('backup', memory: 8192, iterations: 1);
      await writeMediaBackup(alice, key, file);
      final data = await file.readAsBytes();
      data.last ^= 1;
      await file.writeAsBytes(data);
      final backup = await BackupSource.read(file);
      final archive = await openBackupWithKeys(backup.metadata, [key]);
      await expectLater(backup.prepareSync(alice, archive), throwsA(isA<BackupError>()));
      expect(await alice.mediaBytes(b, m), bytes);
    });

    test('restoring a backup keeps a pending deletion and never queues a local-only one', () async {
      final first = await alice.sendText(b, 'only on this phone');
      final second = await alice.sendText(b, 'remove on both');
      await alice.deleteMessage(b, first, everyone: false);
      await alice.deleteMessage(b, second, everyone: true);
      final restored = await engine('New');
      addTearDown(restored.stop);
      await restored.importArchive(await alice.exportArchive());
      final outbox = (await restored.store.readDoc('outbox') as Map)[b] as List;
      final deletion = outbox.where((e) => e['r'] == 'delete-message').single;
      expect(deletion['b']['id'], second.id);
      expect(await restored.messages(b), isEmpty);
      await restored.ack(b, deletion['id']);
      final restarted = SkiboNode(restored.store, restored.vault, port: 0, lan: false);
      await restarted.load();
      addTearDown(restarted.stop);
      expect(jsonEncode(await restarted.store.readDoc('outbox')), isNot(contains('delete-message')));
    });

    test('Gallery loss restores the photo, an in-app deletion removes it from subsequent backups', () async {
      final bytes = Uint8List(81000)..setAll(0, [0xff, 0xd8]);
      final m = await alice.sendMedia(b, MediaKind.photo, bytes, caption: 'old photo');
      final item = await deliver(m);
      await bob.requestMedia(a, item);
      for (var i = 0; i < m.media!.count; i++) {
        await bob.appendMedia(a, item, i, await alice.mediaFiles.window(b, m.id, m.media!, i, i + 1));
      }
      await bob.finishMedia(a, item);
      final gallery = <String, Uint8List>{};
      var counter = 0;
      bob.publishGallery = (media, stream) async {
        final data = BytesBuilder();
        await for (final part in stream) {
          data.add(part);
        }
        final location = 'original-${++counter}';
        gallery[location] = data.takeBytes();
        return location;
      };
      bob.validGallery = (location, size) async => gallery[location]?.length == size;
      bob.readGallery = (location) => Stream.value(gallery[location]!);
      bob.deleteGallery = (location, size) async => gallery.remove(location) != null;
      await bob.publish(a, item);
      final key = await BackupKey.fromPassword('backup', memory: 8192, iterations: 1);
      final file = File('${tmp.path}/full.skibo');
      await writeMediaBackup(bob, key, file);
      final backup = await BackupSource.read(file);
      final archive = await openBackupWithKeys(backup.metadata, [key]);
      final source = await backup.prepareSync(bob, archive);
      expect(source.files, hasLength(1));
      await bob.mergeHistory([source]);
      expect(counter, 1);
      gallery['moved'] = gallery.remove(item.location)!;
      await bob.mergeHistory([source]);
      expect(gallery[item.location], bytes);
      expect(counter, 2);
      expect(await request(m), isTrue);
      expect(gallery.keys, ['moved']);
      await bob.mergeHistory([source]);
      expect(await bob.messages(a), isEmpty);
      expect(counter, 2);
      final next = File('${tmp.path}/next.skibo');
      await writeMediaBackup(bob, key, next);
      final cleaned = await BackupSource.read(next);
      final decoded = await openBackupWithKeys(cleaned.metadata, [key]);
      expect(decoded['attachments'], isEmpty);
      expect(jsonEncode(decoded), isNot(contains('old photo')));
      expect(await next.length(), cleaned.offset);
    });

    // -------------------------------------------------- clearing a whole chat

    Future<void> answer(Msg m) async {
      expect(await alice.receive(b, bob.pending(a).singleWhere((e) => e['id'] == m.id)), m.id);
      await bob.ack(a, m.id);
    }

    Future<List<String>> said(SkiboNode n, String cid) async => [for (final m in await n.messages(cid)) m.text];

    Future<SkiboNode> restarted(SkiboNode n) async {
      await n.store.settle();
      final again = SkiboNode(Store(n.store.dir), n.vault, port: 0, lan: false);
      addTearDown(again.stop);
      await again.load();
      return again;
    }

    test('clearing a chat empties it here only, and both go on writing', () async {
      final first = await alice.sendText(b, 'one'), env = alice.pending(b).single;
      await deliver(first);
      await answer(await bob.sendText(a, 'two'));
      await deliver(await alice.sendText(b, 'three'));
      final c = bob.contacts[a]!, last = c.lastTs, events = <String>[];
      expect(c.unread, 2);
      final sub = bob.events.listen((e) => events.add(e.type));
      final outbox = jsonEncode(await bob.store.readDoc('outbox'));
      await bob.clearChat(a);
      expect(await bob.messages(a), isEmpty);
      expect((c.unread, c.lastText, c.lastTs, c.clearing), (0, null, last, false));
      expect(events, contains('cleared'));
      await sub.cancel();
      expect(jsonEncode(await bob.store.readDoc('outbox')), outbox, reason: 'nobody is told');
      expect(await said(alice, b), ['one', 'two', 'three']);
      final export = jsonEncode(await bob.exportArchive());
      for (final word in ['one', 'two', 'three']) {
        expect(export, isNot(contains('"$word"')));
      }
      // The same message once more, by another way.
      expect(await bob.receive(a, env), first.id);
      expect(await bob.messages(a), isEmpty);

      await deliver(await alice.sendText(b, 'four', reply: ReplyRef.to(first)));
      await answer(await bob.sendText(a, 'five'));
      expect((await said(bob, a), c.unread, c.lastText).toString(), '([four, five], 1, five)');
      expect(await said(alice, b), ['one', 'two', 'three', 'four', 'five']);
      final again = await restarted(bob);
      expect(await said(again, a), ['four', 'five']);
      expect(await again.receive(a, env), first.id);
      expect(await said(again, a), ['four', 'five']);
    });

    test('what was not delivered when I cleared the chat still arrives, even if they start over', () async {
      final text = await alice.sendText(b, 'on its way');
      final file = await alice.sendMedia(b, MediaKind.file, Uint8List(1800), caption: 'the plan');
      await alice.clearChat(b);
      expect(await alice.messages(b), isEmpty);
      final again = await restarted(alice);
      expect(await again.messages(b), isEmpty);
      expect(again.pending(b).map((e) => e['id']), [text.id, file.id]);
      // Bob has a new phone meanwhile: all of it has to be sealed once more.
      final other = await engine('Other');
      addTearDown(other.stop);
      await other.importArchive(await bob.exportArchive());
      final sealed = jsonEncode(again.pending(b));
      for (final env in other.pending(a)) {
        await again.receive(b, env);
      }
      expect(again.pending(b).map((e) => e['id']), [text.id, file.id]);
      expect(jsonEncode(again.pending(b)), isNot(sealed));
      for (final env in again.pending(b)) {
        expect(await other.receive(a, env), env['id']);
        await again.ack(b, env['id']);
      }
      expect(await said(other, a), ['on its way', 'the plan']);
      final inbound = (await other.messages(a)).last, hidden = (await again.outgoingFile(b, file.id))!;
      await other.requestMedia(a, inbound);
      await other.appendMedia(a, inbound, 0, await again.mediaFiles.window(b, file.id, hidden.media!, 0, 1));
      await other.finishMedia(a, inbound);
      expect(await other.mediaBytes(a, inbound), Uint8List(1800));
      await again.link.onRing!(b, 'media-ok', {'id': file.id});
      // Now nothing of it is left here.
      expect(await again.outgoingFile(b, file.id), isNull);
      expect(await again.mediaFiles.sealedFile(b, file.id, true).exists(), isFalse);
      expect(await again.store.readDoc('delivery-only'), {b: isEmpty});
      expect(await again.messages(b), isEmpty);
    });

    test('clearing removes the files Skibo holds, and none in the gallery', () async {
      final gallery = <String, Uint8List>{};
      bob.publishGallery = (media, stream) async {
        final data = BytesBuilder();
        await for (final part in stream) {
          data.add(part);
        }
        // Still being saved when the chat is cleared.
        await Future<void>.delayed(const Duration(milliseconds: 60));
        gallery['photo'] = data.takeBytes();
        return 'photo';
      };
      bob.deleteGallery = (location, size) async => gallery.remove(location) != null;
      Future<Msg> get(MediaKind kind, Uint8List bytes) async {
        final m = await alice.sendMedia(b, kind, bytes), item = await deliver(m);
        await bob.requestMedia(a, item);
        for (var i = 0; i < m.media!.count; i++) {
          await bob.appendMedia(a, item, i, await alice.mediaFiles.window(b, m.id, m.media!, i, i + 1));
        }
        await bob.finishMedia(a, item);
        return item;
      }

      final bytes = Uint8List(81000)..setAll(0, [0xff, 0xd8]);
      final photo = await get(MediaKind.photo, bytes);
      await bob.clearChat(a);
      expect(gallery['photo'], bytes);
      bob.publishGallery = null;
      final doc = await get(MediaKind.file, Uint8List(500));
      expect(await bob.mediaFiles.filesOf(a), hasLength(1));
      final waiting = await deliver(await alice.sendMedia(b, MediaKind.file, Uint8List(9000)));
      expect(bob.contacts[a]!.waitingMedia, isTrue);
      await bob.clearChat(a);
      expect(await bob.mediaFiles.filesOf(a), isEmpty);
      expect(gallery['photo'], bytes);
      expect([photo.st, doc.st, waiting.st], everyElement('deleted'));
      expect(bob.contacts[a]!.waitingMedia, isFalse);
      final key = await BackupKey.fromPassword('backup', memory: 8192, iterations: 1);
      final file = File('${tmp.path}/cleared.skibo');
      await writeMediaBackup(bob, key, file);
      final decoded = await openBackupWithKeys((await BackupSource.read(file)).metadata, [key]);
      expect(decoded['attachments'], isEmpty);
    });

    test('a backup from before a chat was cleared does not bring it back', () async {
      await deliver(await alice.sendText(b, 'old'));
      // The clock of the other phone is an hour ahead.
      final ahead = DateTime.now().millisecondsSinceEpoch + 3600 * 1000;
      final odd = Msg('ahead-of-its-tim', false, ahead, 'ahead', 'text', 'received');
      (await bob.messages(a)).add(odd);
      final late = await alice.sendText(b, 'written before, here after');
      final before = await bob.exportArchive();
      await bob.clearChat(a);
      await bob.mergeHistory([bob.checkSyncArchive(before)]);
      expect(await bob.messages(a), isEmpty);
      await deliver(late);
      final after = await bob.exportArchive();
      await bob.mergeHistory([bob.checkSyncArchive(before), bob.checkSyncArchive(after)]);
      expect(await said(bob, a), ['written before, here after']);

      // On a phone set up from the old backup, the newer one says it is gone.
      final other = await engine('Other');
      addTearDown(other.stop);
      await other.importArchive(before);
      expect(await said(other, a), ['old', 'ahead']);
      for (var i = 0; i < 2; i++) {
        await other.mergeHistory([other.checkSyncArchive(before), other.checkSyncArchive(after)]);
        expect(await said(other, a), ['written before, here after']);
        expect(other.contacts[a]!.clearedAt, bob.contacts[a]!.clearedAt);
      }
      // Cleared again: that goes for the newer backup as well.
      await bob.clearChat(a);
      await bob.mergeHistory([bob.checkSyncArchive(before), bob.checkSyncArchive(after)]);
      expect(await bob.messages(a), isEmpty);
      expect((await restarted(bob)).contacts[a]!.clearedAt, bob.contacts[a]!.clearedAt);
    });

    test('the list of calls stays when a chat is cleared, and none of them comes twice', () async {
      await bob.logCall(a, out: true, video: false, result: CallResult.ok, secs: 40);
      final note = {'id': 'note-1', 'at': DateTime.now().millisecondsSinceEpoch, 'video': true};
      expect(await bob.link.onRing!(a, 'note', note), isTrue);
      final before = await bob.exportArchive();
      // Never read apart from the chats so far, as after an update from 1.0.1.
      await bob.store.deleteDoc('calls');
      final again = await restarted(bob);
      await again.clearChat(a);
      expect(await again.messages(a), isEmpty);
      expect((await again.calls()).map((e) => e.$2.result), [CallResult.missed, CallResult.ok]);
      expect(await again.link.onRing!(a, 'note', note), isTrue);
      await again.mergeHistory([again.checkSyncArchive(before)]);
      expect(await again.messages(a), isEmpty);
      expect(await (await restarted(again)).calls(), hasLength(2));
    });

    test('clearing that was cut short goes on after a restart', () async {
      await deliver(await alice.sendText(b, 'gone after restart'));
      final file = await deliver(await alice.sendMedia(b, MediaKind.file, Uint8List(700)));
      final before = await bob.exportArchive();
      await bob.clearChat(a);
      final contacts = await bob.store.readDoc('contacts') as List;
      (contacts.single as Map)['cg'] = true;
      await bob.store.writeDoc('contacts', contacts);
      final old = (before['logs'] as Map).entries.single;
      await bob.store.writeLog(old.key, List<Map<String, dynamic>>.from(old.value));
      final part = bob.mediaFiles.sealedFile(a, file.id, false);
      await part.create(recursive: true);
      final again = await restarted(bob);
      expect(await again.messages(a), isEmpty);
      expect(again.contacts[a]!.clearing, isFalse);
      expect(await again.store.readLog(old.key), isEmpty);
      expect(await part.exists(), isFalse);
      expect((await restarted(again)).contacts[a]!.clearing, isFalse);
    });

    test('someone I blocked is added again only if I say so, without what they wrote meanwhile', () async {
      bob.contacts[a]!.alias = 'Al';
      await bob.setBlocked(a, true);
      final link = await alice.inviteLink();
      await expectLater(
        bob.addFromInvite(link),
        throwsA(isA<FormatException>().having((e) => e.message, 'message', 'You blocked Al.')),
      );
      expect(bob.contacts[a]!.blocked, isTrue);
      final m = await alice.sendText(b, 'why?'), env = alice.pending(b).last;
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await bob.addFromInvite(link, unblock: true);
      expect((bob.contacts[a]!.blocked, bob.contacts[a]!.alias), (false, 'Al'));
      expect(await bob.receive(a, env), m.id);
      await alice.ack(b, m.id);
      expect(await bob.messages(a), isEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect((await deliver(await alice.sendText(b, 'thanks'))).text, 'thanks');
    });
  });
}
