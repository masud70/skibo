// The ready-made Google Drive mailbox, against a small stand-in for Google.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:skibo_link/google_drive.dart';

class _File {
  final Map<String, dynamic> about;
  List<int> data;
  bool shared = false;
  _File(this.about, this.data);
}

/// As much of Google as the mailbox uses, checked strictly.
class FakeGoogle {
  final HttpServer server;
  final files = <String, _File>{};
  final asked = <String>[];
  String good = 'token-1';
  int _n = 0;

  /// Answers this instead: (what the request starts with) → status, reason.
  final fail = <String, (int, String)>{};
  FakeGoogle._(this.server) {
    server.listen((r) => _answer(r).whenComplete(r.response.close));
  }
  static Future<FakeGoogle> start() async => FakeGoogle._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
  Uri get at => Uri.parse('http://127.0.0.1:${server.port}');

  Future<void> _answer(HttpRequest r) async {
    final what = '${r.method} ${r.uri.path}', q = r.uri.queryParameters;
    asked.add(what);
    final body = [for (final part in await r.toList()) ...part];
    void json(Object? j, [int status = 200]) => r.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(j));
    void no(int status, String reason) => json({
      'error': {
        'code': status,
        'errors': [
          {'reason': reason},
        ],
      },
    }, status);

    if (r.uri.path == '/download') {
      expect(r.headers['authorization'], isNull, reason: 'contacts’ files are read without signing in');
      final f = files[q['id']];
      if (fail[what] case (final status, _)) {
        r.response
          ..statusCode = status
          ..headers.contentType = ContentType.html
          ..write('<html>Sorry</html>');
      } else if (f == null) {
        r.response.statusCode = 404;
      } else if (!f.shared) {
        await r.response.redirect(at.replace(host: 'accounts.google.com', path: '/ServiceLogin'));
      } else {
        r.response
          ..headers.contentType = ContentType('application', 'octet-stream')
          ..add(f.data);
      }
      return;
    }
    if (r.headers.value('authorization') != 'Bearer $good') return no(401, 'authError');
    for (final e in fail.entries) {
      if (what.startsWith(e.key)) return no(e.value.$1, e.value.$2);
    }
    final parts = r.uri.pathSegments;
    switch ((r.method, r.uri.path)) {
      case ('GET', '/drive/v3/about'):
        expect(q['fields'], 'user(emailAddress)');
        json({
          'user': {'emailAddress': 'someone@example.com'},
        });
      case ('GET', '/drive/v3/files'):
        final mark = RegExp(r"^appProperties has \{ key='skibo' and value='(.+)' \} and trashed = false$").firstMatch(q['q']!);
        final name = RegExp(r"^name = '(.+)' and mimeType = '(.+)' and trashed = false$").firstMatch(q['q']!);
        bool fits(Map about) => mark != null
            ? ((about['appProperties'] ?? const {}) as Map)['skibo'] == mark[1]
            : about['name'] == name![1] && about['mimeType'] == name[2];
        json({
          'files': [
            for (final e in files.entries)
              if (fits(e.value.about) && e.value.about['trashed'] != true)
                {'id': e.key, 'appProperties': ?e.value.about['appProperties']},
          ],
        });
      case ('POST', '/drive/v3/files'):
        final id = 'folder_${++_n}';
        files[id] = _File(jsonDecode(utf8.decode(body)) as Map<String, dynamic>, const []);
        json({'id': id});
      case ('POST', '/upload/drive/v3/files'):
        expect(q['uploadType'], 'multipart');
        final edge = r.headers.contentType!.parameters['boundary']!;
        expect(r.headers.contentType!.mimeType, 'multipart/related');
        final text = latin1.decode(body), pieces = text.split('--$edge');
        expect(pieces, hasLength(4), reason: 'two parts and the end');
        expect(pieces.last, '--\r\n');
        final about = pieces[1].split('\r\n\r\n'), data = pieces[2];
        final info = jsonDecode(about[1].trim()) as Map<String, dynamic>;
        final parent = (info['parents'] as List).single;
        if (!files.containsKey(parent)) return no(404, 'notFound');
        final id = 'file_${++_n}';
        final from = data.indexOf('\r\n\r\n') + 4;
        files[id] = _File(info, latin1.encode(data.substring(from, data.length - 2)));
        json({'id': id});
      case ('POST', _) when parts.last == 'permissions':
        expect(jsonDecode(utf8.decode(body)), {'type': 'anyone', 'role': 'reader', 'allowFileDiscovery': false});
        files[parts[3]]!.shared = true;
        json({'id': 'anyoneWithLink'});
      case ('PATCH', _):
        expect(q, {'uploadType': 'media', 'fields': 'id,trashed'});
        final f = files[parts.last];
        if (f == null) return no(404, 'notFound');
        f.data = body;
        json({'id': parts.last, 'trashed': f.about['trashed'] == true});
      case ('DELETE', _):
        if (files.remove(parts.last) == null) return no(404, 'notFound');
        files.removeWhere((_, f) => (f.about['parents'] as List?)?.contains(parts.last) ?? false);
        r.response.statusCode = 204;
      default:
        no(400, 'unexpected');
    }
  }
}

void main() {
  late FakeGoogle google;
  final troubles = <DriveTrouble?>[];
  late GoogleDrive drive;
  var signedIn = true;
  final handed = <String?>[];

  GoogleDrive open(String owner) => GoogleDrive(
    owner: owner,
    api: google.at,
    open: google.at,
    onTrouble: troubles.add,
    token: ({bad}) async {
      handed.add(bad);
      return !signedIn ? null : (bad == null ? 'token-1' : google.good);
    },
  );

  setUp(() async {
    google = await FakeGoogle.start();
    troubles.clear();
    handed.clear();
    signedIn = true;
    drive = open('anna');
  });
  tearDown(() async {
    drive.close();
    await google.server.close(force: true);
  });

  Uint8List bytes(int n) => Uint8List.fromList([for (var i = 0; i < n; i++) i * 7 & 255]);

  test('a file for a contact: made, shared, written, read without signing in, removed', () async {
    expect(await drive.account(), 'someone@example.com');
    final id = await drive.create('skibo-x', Uint8List(0));
    expect(await drive.read(id), isEmpty);
    final page = bytes(7600);
    expect(await drive.update(id, page), isTrue);
    expect(await drive.read(id), page);
    final f = google.files[id]!, folder = google.files[(f.about['parents'] as List).single]!;
    expect(f.about['name'], 'skibo-x');
    expect(folder.about['name'], 'Skibo mailbox');
    expect(folder.shared, isFalse, reason: 'nobody else may list what is in it');
    // The next file goes into the same folder, without looking for it again.
    google.asked.clear();
    final other = await drive.create('skibo-y', bytes(10));
    expect(google.files[other]!.about['parents'], f.about['parents']);
    expect(google.asked, ['POST /upload/drive/v3/files', 'POST /drive/v3/files/$other/permissions']);
    await drive.remove(other);
    expect(await drive.read(other), isNull);
    await drive.remove(other); // twice is fine
    expect(troubles, everyElement(isNull));
  });

  test('turning it on tries it all, and turning it off leaves nothing but what is others’', () async {
    final ben = open('ben');
    final his = await ben.create('skibo-his', bytes(5));
    await drive.check();
    expect([for (final f in google.files.values) f.about['name']], isNot(contains('skibo-check')));
    final id = await drive.create('skibo-x', bytes(5));
    // The same phone after it was set up anew: it finds its folder again.
    final again = open('anna');
    final next = await again.create('skibo-z', bytes(5));
    expect(google.files[next]!.about['parents'], google.files[id]!.about['parents']);
    await again.clear();
    expect(google.files.keys, unorderedEquals([his, (google.files[his]!.about['parents'] as List).single]));
    ben.close();
    again.close();
  });

  test('what others left behind goes when asked, and mine stays', () async {
    final ben = open('ben');
    await ben.create('skibo-his', bytes(5));
    final id = await drive.create('skibo-x', bytes(5));
    // A folder of the same name that Skibo did not mark.
    google.files['strange'] = _File({'name': 'Skibo mailbox', 'mimeType': 'application/vnd.google-apps.folder'}, const []);
    await drive.clearOthers();
    expect(google.files.keys, unorderedEquals([id, (google.files[id]!.about['parents'] as List).single, 'strange']));
    ben.close();
  });

  test('an old token is replaced once, and without the user’s yes nothing is asked', () async {
    google.good = 'token-2';
    expect(await drive.account(), 'someone@example.com');
    expect(handed, [null, 'token-1']);
    google.good = 'nobody has this one';
    await expectLater(drive.account(), completes);
    signedIn = false;
    google.asked.clear();
    await expectLater(drive.account(), throwsA(isA<DriveException>().having((e) => e.why, 'why', DriveTrouble.signIn)));
    expect(google.asked, isEmpty);
    expect(troubles.last, DriveTrouble.signIn);
  });

  test('why it does not work: full, not shareable, not set up, busy, no network', () async {
    Future<DriveTrouble> why(Future<Object?> Function() act) async {
      try {
        await act();
      } on DriveException catch (e) {
        expect(troubles.last, e.why);
        return e.why;
      }
      fail('it worked');
    }

    final id = await drive.create('skibo-x', bytes(5));
    google.fail['PATCH'] = (403, 'storageQuotaExceeded');
    expect(await why(() => drive.update(id, bytes(9))), DriveTrouble.full);
    google.fail['PATCH'] = (403, 'accessNotConfigured');
    expect(await why(() => drive.update(id, bytes(9))), DriveTrouble.setup);
    google.fail['PATCH'] = (403, 'insufficientPermissions');
    expect(await why(() => drive.update(id, bytes(9))), DriveTrouble.signIn);
    for (final busy in [(429, 'rateLimitExceeded'), (403, 'userRateLimitExceeded'), (503, 'backendError')]) {
      google.fail['PATCH'] = busy;
      expect(await why(() => drive.update(id, bytes(9))), DriveTrouble.unreachable, reason: '$busy');
    }
    google.fail.clear();
    // A school's account: the file that cannot be shared does not stay.
    final before = google.files.length;
    google.fail['POST /drive/v3/files/'] = (400, 'invalidSharingRequest');
    expect(await why(() => drive.create('skibo-y', bytes(5))), DriveTrouble.sharing);
    expect(google.files, hasLength(before));
    google.fail.clear();
    expect(await drive.update(id, bytes(9)), isTrue);
    expect(troubles.last, isNull);
    await google.server.close(force: true);
    expect(await why(() => drive.update(id, bytes(9))), DriveTrouble.unreachable);
    await expectLater(drive.read(id), throwsA(isA<DriveException>()));
  });

  test('someone tidied up: a file in the trash counts as gone, and a new folder is made', () async {
    final id = await drive.create('skibo-x', bytes(5)), folder = (google.files[id]!.about['parents'] as List).single;
    for (final f in [id, folder]) {
      google.files[f]!.about['trashed'] = true;
    }
    expect(await drive.update(id, bytes(6)), isFalse);
    final next = await drive.create('skibo-y', bytes(5));
    expect((google.files[next]!.about['parents'] as List).single, isNot(folder));
    // Removed for good, while the folder is still remembered.
    google.files.clear();
    await expectLater(drive.create('skibo-z', bytes(5)), throwsA(isA<DriveException>()));
    expect(await drive.read(await drive.create('skibo-z', bytes(5))), bytes(5));
  });

  test('a contact’s file: gone or no longer shared is nothing, a page that says sorry is trouble', () async {
    final id = await drive.create('skibo-x', bytes(5));
    google.files[id]!.shared = false;
    expect(await drive.read(id), isNull);
    google.files[id]!.shared = true;
    for (final status in [200, 403, 429, 503]) {
      google.fail['GET /download'] = (status, '');
      await expectLater(drive.read(id), throwsA(isA<DriveException>()), reason: '$status');
    }
    google.fail.clear();
    google.files[id]!.data = Uint8List(300 * 1024);
    await expectLater(drive.read(id), throwsA(isA<DriveException>()), reason: 'nobody fills this phone’s memory');
    troubles.clear();
    expect(await drive.read('no-such-file'), isNull);
    expect(troubles, isEmpty, reason: 'contacts’ files say nothing about mine');
  });
}
