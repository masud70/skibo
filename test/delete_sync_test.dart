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
  });
}
