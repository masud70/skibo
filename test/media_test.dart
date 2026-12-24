import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:skibo/app_state.dart';
import 'package:skibo/core/backup.dart';
import 'package:skibo/core/media.dart';
import 'package:skibo/core/media_backup.dart';
import 'package:skibo/core/models.dart' show Msg, ReplyRef;
import 'package:skibo/core/node.dart' show SkiboNode;
import 'package:skibo/core/store.dart';
import 'package:skibo_link/core.dart';

import 'phones.dart';

Uint8List photo(int length) => Uint8List(length)
  ..fillRange(0, length, 31)
  ..setAll(0, [0xff, 0xd8, 0xff, 0xe0]);

void main() {
  test('Android routes every picker and permission result to a distinct request', () {
    const root = 'android/app/src/main/kotlin/app/skibo/messenger';
    final codes = <String, String>{};
    for (final name in ['Platform', 'Drive']) {
      final source = File('$root/$name.kt').readAsStringSync();
      for (final match in RegExp(r'const val ((?:REQUEST|PERMISSION)[A-Z_]*) = (\d+)').allMatches(source)) {
        expect(codes[match[2]], isNull, reason: 'request collision with ${match[1]}');
        codes[match[2]!] = match[1]!;
      }
    }
    expect(
      codes.values,
      containsAll(['REQUEST_MEDIA', 'REQUEST', 'PERMISSION_VOICE', 'PERMISSION_GALLERY', 'PERMISSION_AUDIO']),
    );
  });

  test('separate reception rules, backup policy and defaults survive restart', () {
    final p = Prefs.fromJson(null);
    expect((p.helpContacts, p.mailbox, p.mailboxAccount), (true, true, ''));
    expect((p.wifiMedia, p.cellularMedia, p.mediaBackup), (ReceiveRule.ask, ReceiveRule.ask, MediaBackup.off));
    for (final rule in ReceiveRule.values) {
      expect(rule.allows(4999999), rule == ReceiveRule.all || rule == ReceiveRule.small);
      expect(rule.allows(5000000), rule == ReceiveRule.all || rule == ReceiveRule.large);
      expect(rule.allows(1 << 35), rule == ReceiveRule.all || rule == ReceiveRule.large);
    }
    p
      ..cellularMedia = ReceiveRule.large
      ..wifiMedia = ReceiveRule.small
      ..mediaBackup = MediaBackup.wifi;
    final saved = Prefs.fromJson(p.toJson());
    expect(
      (saved.wifiMedia, saved.cellularMedia, saved.mediaBackup),
      (ReceiveRule.small, ReceiveRule.large, MediaBackup.wifi),
    );
    expect(Attachment.describe(MediaKind.file, 12, name: '../report.pdf').name, '.._report.pdf');
  });

  test('check media limits and descriptions before opening files', () {
    final a = Attachment.create(MediaKind.photo, photo(200));
    expect(Attachment.tryParse(a.toJson())!.kind, MediaKind.photo);
    for (final bad in [
      null,
      {},
      {...a.toJson(), 'kind': 'executable'},
      {...a.toJson(), 'size': 0},
      {...a.toJson(), 'size': 0x7fffffffffffffff},
      {...a.toJson(), 'key': 'x' * 42},
      {...a.toJson(), 'key': '?' * 43},
    ]) {
      expect(Attachment.tryParse(bad), isNull);
    }
    expect(() => Attachment.create(MediaKind.photo, Uint8List(100)), throwsFormatException);
    expect(() => Attachment.create(MediaKind.audio, Uint8List(0)), throwsFormatException);
    expect(Attachment.tryParse({...a.toJson(), 'size': 1 << 34})!.size, 1 << 34);
  });

  test('how long a voice note plays goes with it; a length that makes no sense is left out, not the note', () {
    final v = Attachment.describe(MediaKind.voice, 4200, ms: 7400);
    expect(v.toJson()['ms'], 7400);
    expect(Attachment.tryParse(v.toJson())!.ms, 7400);
    for (final bad in [-1, 0, 25 * 3600 * 1000, 'long', 7.5]) {
      final a = Attachment.tryParse({...v.toJson(), 'ms': bad});
      expect((a?.kind, a?.ms), (MediaKind.voice, 0), reason: '$bad');
    }
    // Only what plays has a length; older notes have none.
    expect(Attachment.describe(MediaKind.file, 10, ms: 5000).toJson().containsKey('ms'), isFalse);
    expect(Attachment.tryParse({...v.toJson()}..remove('ms'))!.ms, 0);
  });

  test('a reply keeps what it answers; anything odd in it is no reply, never a lost message', () {
    final m = Msg('abcdefghijklmnop', true, 1, 'line one\n\nline two ${'x' * 200}', 'text', 'seen');
    final r = ReplyRef.to(m);
    expect(r.text.startsWith('line one line two'), isTrue);
    expect(r.text.runes.length, ReplyRef.maxSnippet);
    final kept = Msg.fromJson(Msg('b', false, 2, 'Yes', 'text', 'received', reply: r).toJson()).reply!;
    expect((kept.id, kept.text, kept.mine), (r.id, r.text, true));
    // From the other phone, "mine" is said from their side.
    expect(ReplyRef.tryParse(r.toJson(), theirs: true)!.mine, isFalse);
    for (final bad in [
      null,
      'abc',
      {'x': 'hi', 'mine': true},
      {'id': '../x', 'x': 'hi', 'mine': true},
      {'id': 'abc', 'x': 5, 'mine': true},
      {'id': 'abc', 'x': 'hi'},
      {'id': 'abc', 'x': 'y' * 1000, 'mine': true},
    ]) {
      expect(ReplyRef.tryParse(bad), isNull, reason: '$bad');
      expect(
        Msg.fromJson({'id': 'c', 'o': false, 'ts': 3, 'x': 'Hi', 'k': 'text', 'st': 'received', 're': bad}).text,
        'Hi',
      );
    }
  });

  test('stored chunks are authenticated, bound to their positions, resumable and deleted with the chat', () async {
    final dir = await Directory.systemTemp.createTemp('skibo-media');
    addTearDown(() => dir.delete(recursive: true));
    final files = MediaFiles(dir), data = photo(Attachment.chunk * 2 + 1);
    final a = Attachment.create(MediaKind.photo, data);
    const cid = '../person', id = '../item';
    await files.save(cid, id, a, data);
    final first = await files.window(cid, id, a, 0, 1);
    expect(first, isNot(orderedEquals(data.take(first.length))));
    expect(await files.next(cid, id, a), 0);
    await expectLater(files.append(cid, id, a, 0, Uint8List.fromList(first)..[50] ^= 1), throwsA(anything));
    await expectLater(files.append(cid, id, a, 0, await files.window(cid, id, a, 1, 2)), throwsA(anything));
    await expectLater(files.append(cid, 'other', a, 0, first), throwsA(anything));
    expect(await files.next(cid, id, a), 0);
    await files.append(cid, id, a, 0, first);
    await expectLater(files.append(cid, id, a, 0, first), throwsFormatException);
    final restart = MediaFiles(dir);
    expect(await restart.next(cid, id, a), 1);
    for (var i = 1; i < a.count; i++) {
      await restart.append(cid, id, a, i, await files.window(cid, id, a, i, i + 1));
    }
    expect(await restart.next(cid, id, a), a.count);
    expect(bytesEqual(await restart.read(cid, id, false, a), data), isTrue);
    expect(await dir.list(recursive: true).where((f) => f is File).length, 2);
    await restart.deleteChat(cid);
    expect(await dir.list().isEmpty, isTrue);
  });

  group('media on two phones', () {
    late Phones w;
    setUp(() async => w = await Phones.create());
    tearDown(() async {
      printOnFailure(w.log);
      await w.close();
    });

    test('a reply and the length of a voice note reach the other phone, seen from its side', () async {
      final home = Net.home();
      final a = await w.phone('A', home), b = await w.phone('B', home);
      await w.meet(a, b);
      final ask = await a.node.sendText(b.id, 'Are you coming?');
      await a.state(b, ask, 'delivered');
      final atB = await b.node.messages(a.id);
      final answer = await b.node.sendText(a.id, 'Yes', reply: ReplyRef.to(atB.single));
      await b.state(a, answer, 'delivered');
      expect(answer.reply!.mine, isFalse);
      final atA = await a.node.messages(b.id);
      final got = atA.last;
      // On A, the message it answers is A's own.
      expect((got.text, got.reply?.id, got.reply?.text, got.reply?.mine), ('Yes', ask.id, 'Are you coming?', true));
      // A voice note, answering that answer, with how long it plays.
      final voice = await a.node.sendFile(
        b.id,
        Attachment.describe(MediaKind.voice, 3000, ms: 7400),
        Stream.value(Uint8List(3000)),
        reply: ReplyRef.to(got),
      );
      await until(() => atB.any((m) => m.id == voice.id));
      final note = atB.firstWhere((m) => m.id == voice.id);
      expect((note.media!.ms, note.reply?.id, note.reply?.mine), (7400, answer.id, true));
      // Both keep it over a restart of the chat log.
      final kept = Msg.fromJson(note.toJson());
      expect((kept.media!.ms, kept.reply?.id), (7400, answer.id));
    });

    test('cancel during local preparation leaves no file or offer and never blocks text', () async {
      final home = Net.home();
      final a = await w.phone('A', home), b = await w.phone('B', home);
      await w.meet(a, b);
      final parts = StreamController<Uint8List>();
      final future = a.node.sendFile(b.id, Attachment.describe(MediaKind.file, 200000), parts.stream);
      parts.add(Uint8List(100000));
      await until(() => a.node.preparing(b.id).firstOrNull?.prepared == .5);
      final m = a.node.preparing(b.id).single;
      final other = await a.node.sendText(b.id, 'still here');
      await a.state(b, other, 'delivered');
      await a.node.unsend(b.id, m);
      parts.add(Uint8List(100000));
      await parts.close();
      expect((await future).st, 'cancelled');
      expect(a.node.preparing(b.id), isEmpty);
      expect((await b.node.messages(a.id)).single.text, 'still here');
      expect(await a.node.mediaFiles.sealedFile(b.id, m.id, true).exists(), isFalse);
    });

    test('permission, simultaneous offers, text and unsend survive a restart', () async {
      final home = Net.home();
      final a = await w.phone('A', home), b = await w.phone('B', home);
      await w.meet(a, b);
      await b.node.applyRule(ReceiveRule.ask);
      final first = await a.node.sendMedia(b.id, MediaKind.voice, Uint8List(500));
      final data = Uint8List(234567)..[556] = 88;
      final file = await a.node.sendFile(
        b.id,
        Attachment.describe(MediaKind.file, data.length, name: 'book.pdf'),
        Stream.fromIterable([Uint8List.sublistView(data, 0, 123), Uint8List.sublistView(data, 123)]),
      );
      final text = await a.node.sendText(b.id, 'hello');
      await a.state(b, text, 'delivered');
      final messages = await b.node.messages(a.id);
      await until(() => messages.length == 3);
      final voice = messages.firstWhere((m) => m.id == first.id);
      final doc = messages.firstWhere((m) => m.id == file.id);
      expect(voice.st, 'offered');
      await until(() => first.awaitingPermission && file.awaitingPermission, what: 'receiver permission status');
      expect(doc.st, 'offered');
      expect(await b.node.mediaFiles.next(a.id, doc.id, doc.media!), 0);
      await b.node.requestMedia(a.id, doc);
      await a.state(b, file, 'delivered');
      expect(doc.approved, isTrue);
      expect(doc.preview, 'book.pdf');
      expect(await b.node.mediaBytes(a.id, doc), orderedEquals(data));
      await a.node.unsend(b.id, file);
      expect(file.st, 'delivered');
      await a.node.unsend(b.id, first);
      await until(() => voice.st == 'cancelled', what: 'withdrawal');
      expect(await a.node.mediaFiles.sealedFile(b.id, first.id, true).exists(), isFalse);
      await b.node.requestMedia(a.id, voice);
      await a.node.markSent(b.id, first.id);
      expect((first.st, voice.st), ('cancelled', 'cancelled'));
      await b.off();
      await b.on();
      final saved = await b.node.messages(a.id);
      expect(saved.firstWhere((m) => m.id == file.id).approved, isTrue);
      expect(saved.firstWhere((m) => m.id == first.id).st, 'cancelled');
    });

    test('a received file saves itself under its name, and the sender gets no second copy', () async {
      final home = Net.home();
      final a = await w.phone('A', home), b = await w.phone('B', home);
      await w.meet(a, b);
      await b.node.applyRule(ReceiveRule.ask);
      final saved = <(String, Uint8List)>[];
      var full = true;
      Future<String> save(Attachment a, Stream<Uint8List> source) async {
        final bytes = BytesBuilder();
        await for (final part in source) {
          bytes.add(part);
        }
        saved.add((a.label, bytes.takeBytes()));
        if (full) throw const FileSystemException('No space left');
        return 'Download/Skibo/${a.label}';
      }

      a.node.publishGallery = (_, _) async => fail('the sender has this file already');
      b.node.publishGallery = save;
      final data = Uint8List(234567)..[556] = 88;
      final sent = await a.node.sendFile(
        b.id,
        Attachment.describe(MediaKind.file, data.length, name: 'book.pdf'),
        Stream.value(data),
      );
      await until(() => b.node.contacts[a.id]!.unread == 1, what: 'the offer');
      final got = (await b.node.messages(a.id)).single;
      expect(got.st, 'offered');
      expect(saved, isEmpty);
      // Allowed once: everything after that happens by itself.
      await b.node.requestMedia(a.id, got);
      await a.state(b, sent, 'delivered');
      await until(() => saved.length == 1, what: 'the first try');
      await ms(50);
      // No room for it: it stays here, encrypted, for another try.
      expect(b.node.inGallery(got), isFalse);
      expect(await b.node.mediaBytes(a.id, got), orderedEquals(data));
      full = false;
      await Future.wait([b.node.publish(a.id, got), b.node.publish(a.id, got)]);
      expect(saved.length, 2, reason: 'one more, though asked twice');
      expect(saved.last.$1, 'book.pdf');
      expect(saved.last.$2, orderedEquals(data));
      expect(got.location, 'Download/Skibo/book.pdf');
      expect(await b.node.mediaFiles.sealedFile(a.id, got.id, false).exists(), isFalse);
      // Seen too: still nothing is saved on the sender's phone.
      await b.node.markRead(a.id);
      await a.state(b, sent, 'seen');
      await ms(50);
      expect(a.node.inGallery(sent), isFalse);
      expect(await a.node.mediaBytes(b.id, sent), orderedEquals(data));
    });

    test('a policy change pauses automatic downloads without revoking explicit approval', () async {
      final a = await w.phone('A', Net.mobile(), wifi: false), b = await w.phone('B', Net.mobile(), wifi: false);
      await w.meet(a, b);
      final msg = await a.node.sendMedia(b.id, MediaKind.audio, Uint8List(500));
      await until(() => b.node.contacts[a.id]!.unread == 1, ms: 10000);
      final got = (await b.node.messages(a.id)).single;
      expect(got.st, 'waiting');
      await b.node.applyRule(ReceiveRule.ask);
      expect(got.st, 'offered');
      await b.node.applyRule(ReceiveRule.all);
      expect(got.st, 'waiting');
      await b.node.applyRule(ReceiveRule.ask);
      await b.node.requestMedia(a.id, got);
      await b.node.applyRule(ReceiveRule.large);
      expect(got.st, 'waiting');
      final home = Net.home();
      await Future.wait([a.move(home), b.move(home)]);
      await a.state(b, msg, 'delivered', ms: 14000);
    });

    test('gallery locations are local and authoritative, full backups restore authenticated media', () async {
      final home = Net.home();
      final a = await w.phone('A', home), b = await w.phone('B', home);
      await w.meet(a, b);
      final data = photo(125000);
      const location = 'Pictures/Skibo/private-to-this-phone.jpg';
      var exists = true;
      b.node.publishGallery = (a, source) async {
        final bytes = BytesBuilder();
        await for (final part in source) {
          bytes.add(part);
        }
        expect(bytes.takeBytes(), orderedEquals(data));
        return location;
      };
      b.node.validGallery = (loc, size) async => loc == location && exists;
      b.node.readGallery = (_) => Stream.value(data);
      final sent = await a.node.sendMedia(b.id, MediaKind.photo, data, caption: 'backup');
      await a.state(b, sent, 'delivered');
      final got = (await b.node.messages(a.id)).single;
      await until(() => got.location == location);
      expect(sent.location, isNot(contains(location)));
      expect(jsonEncode(await b.node.exportArchive()), contains(location));
      expect(await b.node.available(a.id, got), isTrue);
      final key = await BackupKey.fromPassword('password', memory: 8192, iterations: 1);
      final file = File('${w.dir.path}/restore.skibo');
      await writeMediaBackup(b.node, key, file);
      final src = await BackupSource.read(file);
      expect(src.metadata.length, lessThan(data.length));
      final archive = await openBackup(src.metadata, 'password');
      final restored = SkiboNode(Store(Directory('${w.dir.path}/restored')), MemoryVault());
      final recovered = await src.extract(restored, archive);
      await restored.importArchive(archive, restored: recovered);
      final m = (await restored.messages(a.id)).single;
      expect(m.complete, isTrue);
      expect(await restored.mediaBytes(a.id, m), orderedEquals(data));
      exists = false;
      expect(await b.node.available(a.id, got), isFalse);
      final bytes = await file.readAsBytes();
      bytes.last ^= 1;
      await file.writeAsBytes(bytes);
      final bad = SkiboNode(Store(Directory('${w.dir.path}/bad')), MemoryVault());
      await expectLater(src.extract(bad, archive), throwsA(isA<BackupError>()));
      expect(bad.hasIdentity, isFalse);
      await writeMediaBackup(b.node, key, file);
      final missing = await BackupSource.read(file);
      expect((await openBackup(missing.metadata, 'password'))['attachments'], isEmpty);
    });

    test('photo over Wi-Fi and cellular, followed by audio, with captions and read receipts', () async {
      final a = await w.phone('A', Net.home()), b = await w.phone('B', Net.mobile(ipv6: V6.open), wifi: false);
      await w.meet(a, b);
      final data = photo(Attachment.chunk * 7 + 9);
      final sent = await a.node.sendMedia(b.id, MediaKind.photo, data, caption: '  Morning!  ');
      final sound = await b.node.sendMedia(a.id, MediaKind.audio, Uint8List(8000));
      await a.state(b, sent, 'delivered', ms: 14000);
      await b.state(a, sound, 'delivered');
      final got = (await b.node.messages(a.id)).singleWhere((m) => !m.out);
      expect(got.preview, 'Photo · Morning!');
      expect(sound.preview, 'Audio');
      expect(bytesEqual(await b.node.mediaBytes(a.id, got), data), isTrue);
      await b.node.markRead(a.id);
      await a.state(b, sent, 'seen');
      await b.off();
      await b.on();
      final saved = (await b.node.messages(a.id)).singleWhere((m) => !m.out);
      expect(bytesEqual(await b.node.mediaBytes(a.id, saved), data), isTrue);
      expect(saved.st, 'opened');
      await b.node.deleteContact(a.id);
      await expectLater(b.node.mediaBytes(a.id, saved), throwsA(isA<FileSystemException>()));
    });

    test('a large video waits for a tap even after reading its caption, without holding up text', () async {
      final home = Net.home();
      final a = await w.phone('A', home), b = await w.phone('B', home);
      await w.meet(a, b);
      final bytes = Uint8List(ReceiveRule.threshold);
      final video = await a.node.sendMedia(b.id, MediaKind.video, bytes, caption: 'Movie');
      final text = await a.node.sendText(b.id, 'Still here');
      await a.state(b, text, 'delivered');
      await b.node.markRead(a.id);
      await a.state(b, text, 'seen');
      expect(video.st, 'sent');
      final got = (await b.node.messages(a.id)).firstWhere((m) => m.media != null);
      expect(got.st, 'offered');
      expect(await b.node.mediaFiles.next(a.id, got.id, got.media!), 0);
      await b.node.requestMedia(a.id, got);
      await a.state(b, video, 'delivered', ms: 20000);
      expect(bytesEqual(await b.node.mediaBytes(a.id, got), bytes), isTrue);
      await b.node.markRead(a.id);
      await a.state(b, video, 'seen');
    });

    test('restoring keeps captions, allows re-fetch and does not re-send missing files', () async {
      final home = Net.home();
      final a = await w.phone('A', home), b = await w.phone('B', home);
      await w.meet(a, b);
      final data = photo(120000);
      final got = await a.node.sendMedia(b.id, MediaKind.photo, data, caption: 'An icon');
      await a.state(b, got, 'delivered');
      final mine = await b.node.sendMedia(a.id, MediaKind.audio, Uint8List(200));
      await b.state(a, mine, 'delivered');
      await b.off();
      final archive = await b.node.exportArchive();
      expect(jsonEncode(archive).length, lessThan(30000));
      await b.on(archive: archive);
      final messages = await b.node.messages(a.id);
      expect(messages.map((m) => m.st), ['offered', 'unavailable']);
      expect(messages.first.text, 'An icon');
      expect(b.node.pending(a.id).where((e) => e['id'] == mine.id), isEmpty);
      await b.node.requestMedia(a.id, messages.first);
      await until(() => messages.first.st == 'received', what: 're-download', ms: 10000);
      expect(bytesEqual(await b.node.mediaBytes(a.id, messages.first), data), isTrue);
    });

    test('a mutual helper can carry a caption, while the body waits for a direct path', () async {
      final a = await w.phone('A', Net.mobile(), wifi: false), b = await w.phone('B', Net.mobile(), wifi: false);
      final c = await w.phone('C', Net.home());
      await w.meet(a, c);
      await w.meet(b, c);
      await w.meet(a, b);
      await until(() => a.linkedTo(b) && b.linkedTo(a), what: 'helper', ms: 9000);
      expect(a.status(b).via, c.id);
      final sent = await a.node.sendMedia(b.id, MediaKind.photo, photo(20000), caption: 'Later');
      await until(() => b.node.contacts[a.id]!.unread == 1, what: 'caption');
      final got = (await b.node.messages(a.id)).single;
      await b.node.markRead(a.id);
      await ms(400);
      expect(got.st, 'waiting');
      expect(sent.st, 'sent');
      expect(await b.node.mediaFiles.next(a.id, got.id, got.media!), 0);
      final home = Net.home();
      await Future.wait([a.move(home), b.move(home)]);
      await a.state(b, sent, 'delivered', ms: 12000);
      expect(bytesEqual(await b.node.mediaBytes(a.id, got), photo(20000)), isTrue);
    });

    test('unaccepted requests do not download, even on a live link', () async {
      final home = Net.home();
      final a = await w.phone('A', home), b = await w.phone('B', home);
      await a.node.addFromInvite(await b.node.inviteLink());
      final m = await a.node.sendMedia(b.id, MediaKind.photo, photo(10000));
      await until(() => b.knows(a) && b.node.contacts[a.id]!.unread > 0, what: 'media request');
      await until(() => a.node.pending(b.id).isEmpty, what: 'description ack');
      expect(m.st, 'sent');
      final got = (await b.node.messages(a.id)).single;
      expect(await b.node.mediaFiles.next(a.id, got.id, got.media!), 0);
      await b.node.accept(a.id);
      await a.state(b, m, 'delivered');
      await b.node.setBlocked(a.id, true);
      await expectLater(b.node.sendMedia(a.id, MediaKind.audio, Uint8List(50)), throwsStateError);
    });

    test('only a small sealed description travels through mail, files resume on a direct link', () async {
      final home = Net.home();
      final a = await w.phone('A', home), b = await w.phone('B', home);
      await w.meet(a, b);
      await until(() => a.linkedTo(b), what: 'link');
      await Future.wait([a.move(Net.mobile(), wifi: false), b.move(Net.mobile(), wifi: false)]);
      await until(() => !a.linkedTo(b) && !b.linkedTo(a), what: 'direct path gone');
      final data = photo(130000);
      final m = await a.node.sendMedia(b.id, MediaKind.photo, data, caption: 'Private caption');
      final env = jsonEncode(a.node.pending(b.id));
      expect(env.length, lessThan(1600));
      expect(env, isNot(contains('Private caption')));
      await until(() => b.node.contacts[a.id]!.unread == 1, what: 'description', ms: 10000);
      await b.node.markRead(a.id);
      final got = (await b.node.messages(a.id)).single;
      expect(got.st, 'waiting');
      expect(m.st, 'sent');
      expect(await b.node.mediaFiles.next(a.id, got.id, got.media!), 0);
      await b.off();
      await b.on();
      await Future.wait([a.move(home), b.move(home)]);
      await a.state(b, m, 'delivered', ms: 14000);
      expect(bytesEqual(await b.node.mediaBytes(a.id, (await b.node.messages(a.id)).single), data), isTrue);
    });
  });
}
