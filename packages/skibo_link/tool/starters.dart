// Makes the list of phone-book members that Skibo starts from
// (lib/src/starters.dart). In packages/skibo_link:
//
//   dart run tool/starters.dart
//
// It takes about five minutes. Run it at least twice, with hours or better
// days in between: each run asks the members met before whether they are
// still there, meets new ones, and writes down those that have been there
// longest. What it knows is kept in build/starters.json. Do it again before
// a release.
//
// Only computers in data centres are taken. They keep their address for
// months or years, and no private person's address ends up in the app.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:skibo_link/core.dart';
import 'package:skibo_link/src/book.dart';

const _wanted = 100, _searches = 150, _file = 'build/starters.json';

/// Names of computers at companies that rent them out.
final _rented = RegExp(
  r'hetzner|your-server|\bovh|kimsufi|leaseweb|online\.net$|scaleway|poneytelecom|contabo|feral|seedbox|seedhost'
  r'|whatbox|bytesized|usbx|digitalocean|linode|vultr|choopa|m247|datapacket|colocrossing|hostwinds|worldstream'
  r'|nforce|serverius|racknerd|dedicated|\bvps|server',
  caseSensitive: false,
);

Future<bool> _inDataCentre(Member m) async {
  try {
    final name = await m.ip.reverse().timeout(const Duration(seconds: 4));
    return _rented.hasMatch(name.host);
  } catch (_) {
    return false; // no name
  }
}

/// Whether a member's ID fits its address (BEP 42), as it does with ordinary
/// programs. Whoever chooses an ID freely may want to listen somewhere.
bool _ordinary(Member m) {
  final ip = m.ip.rawAddress;
  final b = [for (var i = 0; i < 4; i++) ip[i] & const [0x03, 0x0f, 0x3f, 0xff][i]];
  b[0] |= (m.id[19] & 7) << 5;
  var crc = 0xffffffff;
  for (final x in b) {
    crc ^= x;
    for (var i = 0; i < 8; i++) {
      crc = crc & 1 == 1 ? crc >> 1 ^ 0x82f63b78 : crc >> 1;
    }
  }
  crc ^= 0xffffffff;
  return m.id[0] == crc >> 24 && m.id[1] == (crc >> 16 & 255) && m.id[2] & 0xf8 == crc >> 8 & 0xf8;
}

Future<void> main() async {
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  // Packed member -> when it was first met.
  final before = <Member, int>{
    if (File(_file).existsSync())
      for (final e in (jsonDecode(File(_file).readAsStringSync()) as Map).entries)
        for (final m in Member.unpackAll(e.key as String)) m: e.value as int,
  };
  final door = Door(preferredPort: 47990);
  await door.open();
  final book = Book(door, const LinkTimes(), members: before.keys.take(60));

  // Who is still there, and would keep a note?
  final there = <String, (Member, int)>{};
  final all = before.keys.toList();
  for (var i = 0; i < all.length; i += 40) {
    final part = all.sublist(i, min(i + 40, all.length));
    for (var turn = 0; turn < 2 && part.isNotEmpty; turn++) {
      for (final r in await book.ask([...part], randomBytes(20), need: part.length, wait: 2)) {
        part.remove(r.member);
        if (r.token != null) there[r.member.key] = (r.member, before[r.member]!);
      }
    }
  }
  stdout.writeln('${there.length} of ${all.length} members met before are still there');

  // New ones for the next time.
  final fresh = <String, Member>{};
  for (var i = 0; i < _searches; i++) {
    for (final r in await book.lookup(randomBytes(20))) {
      if (r.token != null && !there.containsKey(r.member.key)) fresh[r.member.key] = r.member;
    }
  }
  book.stop();
  door.close();
  final met = fresh.values.where(_ordinary).toList();
  for (var i = 0; i < met.length; i += 30) {
    await Future.wait([
      for (final m in met.skip(i).take(30))
        _inDataCentre(m).then((yes) {
          if (yes) there[m.key] = (m, now);
        }),
    ]);
  }
  File(_file)
    ..createSync(recursive: true)
    ..writeAsStringSync(jsonEncode({for (final (m, at) in there.values) Member.packAll([m]): at}));
  stdout.writeln('${fresh.length} others met, ${there.length} known now that are in data centres');

  // The longest there first; not more than three from one corner of the
  // internet.
  final list = <Member>[], corners = <String, int>{};
  var hours = 0;
  for (final (m, at) in there.values.toList()..sort((a, b) => a.$2 - b.$2)) {
    final corner = m.ip.rawAddress.take(2).join('.');
    if (list.length == _wanted || now - at < 3600 || (corners[corner] ?? 0) >= 3) continue;
    corners[corner] = (corners[corner] ?? 0) + 1;
    list.add(m);
    hours = (now - at) ~/ 3600;
  }
  if (list.length < 40) {
    stdout.writeln('Only ${list.length} have been there for more than an hour: run this again later.');
    exit(0);
  }
  final s = Member.packAll(list);
  File('lib/src/starters.dart').writeAsStringSync('''
/// Phone-book members the app starts from: computers in data centres that
/// have been in the book for a long time. One that still answers is enough.
/// Made by tool/starters.dart on ${DateTime.now().toIso8601String().substring(0, 10)}: ${list.length} members, there for $hours hours or more.
const kStarters =
${[for (var i = 0; i < s.length; i += 100) "    '${s.substring(i, min(i + 100, s.length))}'"].join('\n')};
''');
  stdout.writeln('${list.length} members written to lib/src/starters.dart');
  exit(0);
}
