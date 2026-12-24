import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:skibo/core/drive_backup.dart';

void main() {
  const owner = 'test-identity';
  final name = DriveBackup.nameFor(owner);
  late HttpServer server;
  late Uri origin;
  late DriveBackup drive;
  late Directory dir;
  late File archive;
  late List<String?> tokens;
  late List<String> requests;
  late Map<String, Object> entry;
  late List<Map<String, Object>> files;
  late BytesBuilder uploaded;
  late int total;
  late Map<String, String> about;
  late bool redirect;
  late bool incomplete;

  Matcher fails(String reason) => throwsA(isA<DriveBackupError>().having((e) => e.reason, 'reason', reason));

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('skibo-drive-test-');
    archive = await File('${dir.path}/archive').writeAsBytes([2, 4, 6]);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin = Uri.http('127.0.0.1:${server.port}');
    requests = [];
    tokens = [];
    uploaded = BytesBuilder();
    total = 0;
    about = {};
    redirect = incomplete = false;
    entry = {'id': 'file_1', 'name': name, 'version': '1', 'size': '3', 'modifiedTime': '2026-12-24T09:30:00Z'};
    files = [];
    drive = DriveBackup((bad) async {
      tokens.add(bad);
      return bad == null ? 'old' : 'renewed';
    }, api: origin);
    server.listen((req) async {
      final res = req.response;
      try {
        final auth = req.headers.value(HttpHeaders.authorizationHeader);
        if (auth == 'Bearer old') {
          res.statusCode = HttpStatus.unauthorized;
          return;
        }
        expect(auth, 'Bearer renewed');
        final q = req.uri.queryParameters;
        final request = '${req.method} ${req.uri.path}';
        requests.add(request);
        switch (request) {
          case 'GET /drive/v3/about':
            res.write(
              jsonEncode({
                'user': {'emailAddress': 'backup@example.org'},
              }),
            );
          case 'GET /drive/v3/files':
            expect(q['spaces'], 'appDataFolder');
            expect(
              q['q'],
              anyOf("trashed = false and name = '$name'", "trashed = false and name contains 'skibo-backup-v1-'"),
            );
            res.write(jsonEncode({'files': files, 'incompleteSearch': incomplete}));
          case 'POST /upload/drive/v3/files':
          case 'PATCH /upload/drive/v3/files/file_1':
            expect(q['uploadType'], 'resumable');
            final body = jsonDecode(await utf8.decoder.bind(req).join());
            if (req.method == 'POST') {
              expect(body, {
                'name': name,
                'parents': ['appDataFolder'],
                'mimeType': 'application/octet-stream',
                if (about.isNotEmpty) 'appProperties': about,
              });
            } else {
              expect(body, {if (about.isNotEmpty) 'appProperties': about});
            }
            if (about.isNotEmpty) entry['appProperties'] = about;
            total = int.parse(req.headers.value('X-Upload-Content-Length')!);
            uploaded = BytesBuilder();
            res.headers.set(HttpHeaders.locationHeader, redirect ? 'https://invalid.example/upload' : '$origin/upload');
          case 'PUT /upload':
            final offset = uploaded.length;
            await for (final bytes in req) {
              uploaded.add(bytes);
            }
            final last = uploaded.length - 1;
            expect(req.headers.value('content-range'), 'bytes $offset-$last/$total');
            if (uploaded.length < total) {
              res.statusCode = 308;
              res.headers.set(HttpHeaders.rangeHeader, 'bytes=0-$last');
            } else {
              entry['size'] = total.toString();
              entry['version'] = files.isEmpty ? '1' : '2';
              files = [entry];
              res.write(jsonEncode(entry));
            }
          case 'GET /drive/v3/files/file_1':
            expect(q['alt'], 'media');
            res.add(uploaded.toBytes());
          case 'DELETE /drive/v3/files/file_1':
            res.statusCode = files.isEmpty ? 404 : 204;
            files.clear();
          default:
            fail('Unexpected request $request');
        }
      } finally {
        await res.close();
      }
    });
  });

  tearDown(() async {
    drive.close();
    await server.close(force: true);
    await dir.delete(recursive: true);
  });

  test('private backup refreshes its token, uploads in chunks and updates the same file', () async {
    expect(await drive.account(), 'backup@example.org');
    expect(tokens, [null, 'old']);
    expect(name, isNot(contains(owner)));
    final bytes = Uint8List(4 * 1024 * 1024 + 35)..last = 123;
    await archive.writeAsBytes(bytes);
    await drive.save(owner, null, archive);
    expect(requests.where((s) => s == 'PUT /upload'), hasLength(2));
    final snapshot = (await drive.list()).single;
    final output = File('${dir.path}/out');
    await drive.download(snapshot, output);
    expect(await output.length(), bytes.length);
    expect((await output.readAsBytes()).last, 123);
    await archive.writeAsBytes([1, 2, 3]);
    await drive.save(owner, snapshot, archive);
    final updated = (await drive.find(owner))!;
    expect((updated.id, updated.version, updated.size), (snapshot.id, '2', 3));
    expect(requests, contains('PATCH /upload/drive/v3/files/file_1'));
    await drive.delete(updated);
    expect(await drive.find(owner), isNull);
    await drive.delete(updated); // gone already
    expect(tokens, [null, 'old']);
  });

  test('each file says whose it is, how many contacts are in it and that it needs no password', () async {
    // Skibo 1.3.3 wrote none of this.
    files = [entry];
    final old = (await drive.list()).single;
    expect((old.owner, old.contacts, old.open), (null, null, false));
    // Google takes 124 bytes; a long name is cut between two characters.
    final long = 'মাসুদ ' * 20;
    about = DriveBackup.aboutFile(long, 12);
    await drive.save(owner, old, archive, about: about);
    final saved = (await drive.list()).single;
    expect(long, startsWith(saved.owner!));
    expect(utf8.encode(saved.owner!).length, inInclusiveRange(95, 100));
    expect((saved.contacts, saved.open), (12, true));
  });

  test('a network policy change between upload chunks leaves the prior backup intact', () async {
    files = [entry];
    final before = await drive.find(owner);
    await archive.writeAsBytes(Uint8List(4 * 1024 * 1024 + 1));
    await expectLater(drive.save(owner, before, archive, canUpload: () async => uploaded.isEmpty), fails('paused'));
    expect(requests.where((s) => s == 'PUT /upload'), hasLength(1));
    final after = (await drive.find(owner))!;
    expect((after.version, after.size), ('1', 3));
  });

  test('a concurrent change, disappearing file or ambiguous lookup blocks any overwrite', () async {
    files = [entry];
    final snapshot = await drive.find(owner);
    entry['version'] = '2';
    await expectLater(drive.save(owner, snapshot, archive), fails('changed'));
    await expectLater(drive.save(owner, null, archive), fails('changed'));
    files.clear();
    await expectLater(drive.save(owner, snapshot, archive), fails('changed'));
    files = [
      entry,
      {...entry, 'id': 'other'},
    ];
    await expectLater(drive.save(owner, snapshot, archive), fails('duplicates'));
    incomplete = true;
    files.clear();
    await expectLater(drive.save(owner, null, archive), fails('failed'));
    expect(requests.toSet(), {'GET /drive/v3/files'});
  });

  test('an incomplete download is rejected and an upload cannot send its token to another origin', () async {
    files = [entry];
    uploaded.add([9]);
    final snapshot = (await drive.find(owner))!;
    await expectLater(drive.download(snapshot, archive), fails('incomplete'));
    redirect = true;
    await expectLater(drive.save(owner, snapshot, archive), fails('invalid-session'));
    expect(requests.where((s) => s.startsWith('PUT ')), isEmpty);
  });
}
