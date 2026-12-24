// Mail by Google Drive, and a new doorbell secret.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:skibo_link/skibo_link.dart';
import 'package:skibo_link/src/drive.dart';

import 'sim.dart';
import 'support.dart';
import 'world.dart';

void main() {
  late World w;
  setUp(() => w = World());
  tearDown(() async {
    final all = [for (final p in w.phones) ...p.log]
      ..sort((a, b) => int.parse(a.split(' ').first) - int.parse(b.split(' ').first));
    printOnFailure(all.join('\n'));
    await w.close();
  });

  Future<void> linked(Phone a, Phone b) =>
      until(() => a.linkedTo(b) && b.linkedTo(a), what: 'a link ${a.host.name} – ${b.host.name}');

  test('a pending request cannot cause Drive reads and disabling cancels delayed writes', () async {
    final a = await w.phone('Anna', Net.home()), b = await w.phone('Ben', Net.home());
    final peer = a.host.meet(b.host)..known = false;
    final box = DriveBox(host: a.host, mail: a.link.mail, t: const LinkTimes(0.01))..use(a.drive, on: true);
    addTearDown(box.stop);
    const hint = {'k': 'drive', 'f': 'contact_file_123'};
    await box.onLink(b.id, hint);
    expect(await box.check(b.id), isFalse);
    expect(a.drive.reads, 0);
    peer.known = true;
    await box.onLink(b.id, hint);
    peer.blocked = true;
    await box.tick(foreground: true, wifi: true);
    expect(a.drive.reads, 0);
    peer.blocked = false;
    box.linked = (_) => true;
    box.send = (id, m) {
      if (m['k'] == 'drive') box.onLink(id, {'k': 'drive-ok', 'f': m['f']});
      return true;
    };
    box.up(b.id);
    await until(() => box.ready(b.id));
    box.linked = (_) => false;
    expect(await box.write(b.id, Uint8List(20)), isTrue);
    final queued = box.write(b.id, Uint8List(25));
    box.use(a.drive, on: false);
    expect(await queued, isFalse);
    expect(a.drive.writes, 1);
  });

  test('partial receipts replace only the delivered page and retry cleanup after restart', () async {
    final a = await w.phone('Anna', Net.home()), b = await w.phone('Ben', Net.home());
    w.friends([a, b]);
    final box = DriveBox(host: a.host, mail: a.link.mail, t: const LinkTimes(.01))..use(a.drive, on: true);
    box.linked = (_) => true;
    box.send = (id, m) {
      if (m['k'] == 'drive') box.onLink(id, {'k': 'drive-ok', 'f': m['f']});
      return true;
    };
    box.up(b.id);
    await until(() => box.ready(b.id));
    box.linked = (_) => false;
    await a.link.sendMessage(b.id, 'first', {'k': 'test'});
    await a.link.sendMessage(b.id, 'second', {'k': 'test'});
    final (page, ids) = await a.link.mail.drivePage(b.id);
    expect(ids, {'first', 'second'});
    expect(await box.write(b.id, page, ids), isTrue);
    List saved() => (a.host.docs['drive'] as Map)['mine'][b.id] as List;
    final first = saved()[2] as String;
    await a.link.mail.onLink(b.id, {'k': 'ack', 'id': 'first'});
    await until(() => !FakeDrive.files.containsKey(first));
    expect(saved()[3], ['second']);
    final remaining = saved()[2] as String;
    expect(FakeDrive.files[remaining], isNotEmpty);
    a.drive.down = true;
    await a.link.mail.onLink(b.id, {'k': 'ack', 'id': 'second'});
    await ms(20);
    box.stop();
    a.drive.down = false;
    final retry = DriveBox(host: a.host, mail: a.link.mail, t: const LinkTimes(.01))..use(a.drive, on: true);
    addTearDown(retry.stop);
    await retry.start();
    await retry.tick(foreground: true, wifi: true);
    await until(() => !FakeDrive.files.containsKey(remaining));
    expect(FakeDrive.files[saved()[0]], isEmpty);
  });

  test('on a network where nothing else gets out, mail goes by Drive at once, and word of it comes back', () async {
    final a = await w.phone('Anna', Net.home()), b = await w.phone('Ben', Net.home());
    w.friends([a, b]);
    for (final p in [a, b]) {
      p.link.useDrive(p.drive, on: true);
    }
    await Future.wait([a.on(), b.on()]);
    await linked(a, b);
    await until(() => FakeDrive.files.length >= 2 && a.host.docs['drive'] != null, what: 'the files');
    await ms(100);
    // Anna checks in at a hotel.
    await a.move(Net.blocked());
    final m = await a.send(b, 'the Wi-Fi here lets nothing through');
    await until(() => a.drive.writes > 0, what: 'the message to lie in Drive', ms: 3000);
    final address = ((a.host.docs['drive'] as Map)['mine'][b.id] as List)[0] as String;
    final pointer = String.fromCharCodes(FakeDrive.files[address]!);
    expect(pointer, startsWith('skibo-page/2/'));
    final body = pointer.split('/').last;
    expect(FakeDrive.files[body], isNotEmpty);
    expect(a.sent, contains(m));
    expect(a.status(b).phase, isNot(LinkPhase.active));
    await until(() => b.got.any((g) => g.$2 == m), what: 'the message', ms: 13000);
    await until(() => a.delivered.contains(m), what: 'word that it arrived', ms: 5000);
    await until(() => !FakeDrive.files.containsKey(body), what: 'temporary page deleted');
    expect(FakeDrive.files[address], isEmpty, reason: 'the address remains usable for the next message');
    expect(a.status(b).phase, LinkPhase.messagesOnly);
    // An answer is quicker: both look more often now.
    final since = Stopwatch()..start();
    final r = await b.send(a, 'poor you');
    await until(() => a.got.any((g) => g.$2 == r), what: 'the answer', ms: 5000);
    // ignore: avoid_print
    print('an answer by Drive took ${since.elapsedMilliseconds / 100} s');
    expect([for (final g in b.got) g.$2], [m]);
    await a.move(Net.home());
    await linked(a, b);
  });

  test('someone without Drive reads what lies in mine; when I turn it off, they stop', () async {
    final a = await w.phone('Anna', Net.home()), b = await w.phone('Ben', Net.home());
    w.friends([a, b]);
    a.link.useDrive(a.drive, on: true);
    b.link.useDrive(b.drive, on: false);
    await Future.wait([a.on(), b.on()]);
    await linked(a, b);
    await until(() => '${b.host.docs['drive']}'.contains('file_'), what: 'Ben to know the file');
    await ms(100);
    await a.move(Net.blocked());
    final m = await a.send(b, 'can you read this?');
    await until(() => b.got.any((g) => g.$2 == m), what: 'the message', ms: 15000);
    expect(b.drive.writes, 0);
    expect(a.delivered, isEmpty, reason: 'there is no way back yet');
    await a.move(Net.home());
    await until(() => a.delivered.contains(m), what: 'delivery', ms: 6000);
    expect(b.got, hasLength(1));
    await linked(a, b); // the mail may have been quicker
    a.link.useDrive(a.drive, on: false);
    await until(() => !'${b.host.docs['drive']}'.contains('file_'), what: 'Ben to forget the file');
  });

  test('after a new secret, the old place no longer says where I am, but still takes rings', () async {
    final a = await w.phone('Anna', Net.home()), b = await w.phone('Ben', Net.home());
    final x = await w.phone('Xaver', Net.home());
    w.friends([a, b]);
    w.friends([a, x]);
    await Future.wait([a.on(), b.on(), x.on()]);
    await Future.wait([linked(a, b), linked(a, x)]);
    a.host.people[x.id]!.blocked = true;
    a.link.forget(x.id);
    await a.changeBell();
    await b.link.stop();
    await ms(500);
    // Xaver has the old secret. He finds nobody there any more.
    final note = await x.link.bell.read(x.host.people[a.id]!);
    expect(note?.at.isEmpty ?? true, isTrue);
    expect(x.linkedTo(a), isFalse);
    // Anna moves. Ben, who was away, only has the old secret as well, and is
    // elsewhere: he can still ring her.
    await a.move(Net.home());
    await ms(300);
    final b2 = await w.phone('Ben again', Net.mobile(ipv6: V6.replies));
    b2.host.me = b.host.me;
    b2.host.meet(a.host).bell = a.host.me.oldBells.first;
    await b2.on(wifi: false);
    await until(() => b2.linkedTo(a), what: 'Ben to get through');
    await ms(3000);
    expect(x.linkedTo(a), isFalse);
  });
}
