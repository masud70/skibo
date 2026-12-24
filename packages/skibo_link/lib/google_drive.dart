/// A mailbox in the user's own Google Drive, for `SkiboLink.useDrive`.
///
/// Pure Dart, over Google's Drive API. The app signs the user in and hands
/// over short-lived access tokens for [GoogleDrive.scope]. With such a token
/// nothing in the Drive can be seen but the files made here.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'src/bytes.dart';
import 'src/crypto.dart';
import 'src/drive.dart' show LinkDrive;

export 'src/drive.dart' show LinkDrive;

/// What stands in the way of using the Drive.
enum DriveTrouble {
  /// The user has to say yes (again).
  signIn,

  /// Google cannot be reached from here, or is too busy. It passes.
  unreachable,

  /// The Drive is full.
  full,

  /// This account may not share files by link. Schools and companies can
  /// forbid it.
  sharing,

  /// The app is not set up at Google, or not for Drive.
  setup,
}

class DriveException implements Exception {
  final DriveTrouble why;

  /// For the log. Holds nothing personal.
  final String what;
  const DriveException(this.why, this.what);
  @override
  String toString() => 'DriveException(${why.name}: $what)';
}

/// Every contact gets a small file of their own, in one folder. Whoever has
/// its link can read it, and only that contact can open what is in it.
class GoogleDrive implements LinkDrive {
  /// All that Skibo asks for: files it makes itself.
  static const scope = 'https://www.googleapis.com/auth/drive.file';

  /// An access token, or null if the user has to be asked first. [bad]:
  /// Google did not take this one, so another is needed.
  final Future<String?> Function({String? bad}) token;

  /// Whose mailbox it is. Several phones may use the same Google account.
  final String owner;

  final String folderName, folderAbout;

  /// How the last try to use my own Drive went. Null: well.
  final void Function(DriveTrouble? why)? onTrouble;
  final Uri _api, _open;
  final HttpClient _http;

  GoogleDrive({
    required this.token,
    required this.owner,
    this.folderName = 'Skibo mailbox',
    this.folderAbout =
        'Sealed messages waiting for your Skibo contacts. Only they can open them. '
        'Skibo removes this folder when you turn the mailbox off.',
    this.onTrouble,
    Uri? api,
    Uri? open,
    HttpClient? http,
  }) : _api = api ?? Uri.https('www.googleapis.com'),
       _open = open ?? Uri.https('drive.usercontent.google.com'),
       _http = http ?? HttpClient() {
    _http
      ..connectionTimeout = const Duration(seconds: 10)
      ..idleTimeout = const Duration(seconds: 20);
  }

  void close() => _http.close(force: true);

  // ----------------------------------------------------------- the mailbox

  @override
  Future<String> create(String name, Uint8List data) => _mine(() async {
    final folder = await (_folder ??= _findFolder());
    final edge = 'skibo${newId(12).replaceAll(RegExp('[^A-Za-z0-9]'), '')}';
    final about = jsonEncode({
      'name': name,
      'mimeType': 'application/octet-stream',
      'parents': [folder],
    });
    final body = concat([
      utf8.encode(
        '--$edge\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n$about\r\n'
        '--$edge\r\nContent-Type: application/octet-stream\r\n\r\n',
      ),
      data,
      utf8.encode('\r\n--$edge--\r\n'),
    ]);
    final (status, made) = await _ask(
      'POST',
      '/upload/drive/v3/files',
      {'uploadType': 'multipart', 'fields': 'id'},
      type: 'multipart/related; boundary=$edge',
      body: body,
    );
    if (status == 404) _folder = null; // the folder is gone
    final id = made?['id'];
    if (id is! String) throw DriveException(DriveTrouble.unreachable, 'no file made ($status)');
    try {
      final (status, _) = await _ask(
        'POST',
        '/drive/v3/files/$id/permissions',
        {'fields': 'id'},
        json: {'type': 'anyone', 'role': 'reader', 'allowFileDiscovery': false},
      );
      if (status ~/ 100 != 2) throw DriveException(DriveTrouble.sharing, 'a file cannot be shared ($status)');
    } catch (_) {
      await _delete(id).catchError((_) {});
      rethrow;
    }
    return id;
  });

  @override
  Future<bool> update(String id, Uint8List data) => _mine(() async {
    final (status, file) = await _ask(
      'PATCH',
      '/upload/drive/v3/files/$id',
      {'uploadType': 'media', 'fields': 'id,trashed'},
      type: 'application/octet-stream',
      body: data,
    );
    if (status == 200 && file?['trashed'] != true) return true;
    if (status != 200 && status != 404) throw DriveException(DriveTrouble.unreachable, 'not written ($status)');
    _folder = null; // someone tidied up: the folder may be gone as well
    return false;
  });

  @override
  Future<void> remove(String id) => _mine(() => _delete(id));

  /// Reads a contact's file as anyone can who has its link. This request uses
  /// no access token. The network request still reveals an IP address.
  @override
  Future<Uint8List?> read(String id) async {
    var url = _open.replace(path: '/download', queryParameters: {'export': 'download', 'id': id});
    for (var i = 0; ; i++) {
      final r = await _send('GET', url), to = r.to == null ? null : url.resolveUri(r.to!);
      if (r.status == 404) return null;
      // Google asks to sign in: the file is no longer shared.
      if (to?.host == 'accounts.google.com') return null;
      if (to != null && i < 3 && RegExp(r'(^|\.)(google|googleusercontent)\.com$').hasMatch(to.host)) {
        url = to;
        continue;
      }
      if (r.status != 200 || (r.type ?? '').startsWith('text/html')) {
        throw DriveException(DriveTrouble.unreachable, 'a contact’s file cannot be read now (${r.status})');
      }
      return r.body;
    }
  }

  // --------------------------------------------------------------- the user

  /// The Google account in use, to show it to the user.
  Future<String?> account() => _mine(() async {
    final (_, about) = await _ask('GET', '/drive/v3/about', {'fields': 'user(emailAddress)'});
    final user = about?['user'];
    return user is Map ? user['emailAddress'] as String? : null;
  });

  /// Tries it all once: makes a file, reads it the way a contact would, and
  /// removes it.
  Future<void> check() async {
    final what = randomBytes(48), id = await create('skibo-check', what);
    try {
      Uint8List? got;
      // Google may need a moment until everybody can read a new file.
      for (var i = 0; i < 5 && got == null; i++) {
        if (i > 0) await Future<void>.delayed(const Duration(seconds: 1));
        got = await read(id);
      }
      if (got == null || !bytesEqual(got, what)) {
        onTrouble?.call(DriveTrouble.sharing);
        throw const DriveException(DriveTrouble.sharing, 'nobody else can read the files');
      }
    } finally {
      await remove(id).catchError((_) {});
    }
  }

  /// Removes the mailbox with all that is in it.
  Future<void> clear() => _mine(() async {
    for (final id in await _folders()) {
      await _delete(id);
    }
    _folder = null;
  });

  /// Removes the mailboxes that other owners left in this Google account.
  Future<void> clearOthers() => _mine(() async {
    for (final id in await _folders(others: true)) {
      await _delete(id);
    }
  });

  // ---------------------------------------------------------------- folder

  Future<String>? _folder;
  static const _folderType = 'application/vnd.google-apps.folder';

  /// A new account must resolve its own folder. Existing contents stay
  /// intact until the user explicitly turns off their connected mailbox.
  void forgetFolder() => _folder = null;

  /// Only I can see this mark, and only my own files carry it.
  late final _mark = b64(Crypto.sha256(utf8.encode('skibo drive $owner')).sublist(0, 12));

  Future<List<String>> _folders({bool others = false}) async {
    final which = others
        ? "name = '$folderName' and mimeType = '$_folderType'"
        : "appProperties has { key='skibo' and value='$_mark' }";
    final (status, found) = await _ask('GET', '/drive/v3/files', {
      'q': '$which and trashed = false',
      'fields': 'files(id,appProperties)',
    });
    final files = found?['files'];
    if (status != 200 || files is! List) throw DriveException(DriveTrouble.unreachable, 'no list ($status)');
    return [
      for (final f in files)
        if (f case {'id': final String id, 'appProperties': {'skibo': final String mark}})
          if (others == (mark != _mark)) id,
    ];
  }

  Future<String> _findFolder() async {
    try {
      final had = await _folders();
      if (had.isNotEmpty) return had.first;
      final (status, made) = await _ask(
        'POST',
        '/drive/v3/files',
        {'fields': 'id'},
        json: {
          'name': folderName,
          'description': folderAbout,
          'mimeType': _folderType,
          'appProperties': {'skibo': _mark},
        },
      );
      if (made?['id'] case final String id) return id;
      throw DriveException(DriveTrouble.unreachable, 'no folder made ($status)');
    } catch (_) {
      _folder = null; // look again the next time
      rethrow;
    }
  }

  Future<void> _delete(String id) async {
    final (status, _) = await _ask('DELETE', '/drive/v3/files/$id', const {});
    if (status ~/ 100 != 2 && status != 404) throw DriveException(DriveTrouble.unreachable, 'not removed ($status)');
  }

  // --------------------------------------------------------------- requests

  /// Runs something in my own Drive and says how it went.
  Future<T> _mine<T>(Future<T> Function() act) async {
    try {
      final r = await act();
      onTrouble?.call(null);
      return r;
    } on DriveException catch (e) {
      onTrouble?.call(e.why);
      rethrow;
    }
  }

  /// Asks the Drive API, with a fresh token if the first is not taken.
  /// Returns answers of 2xx and 404; everything else is thrown.
  Future<(int, Map<String, dynamic>?)> _ask(
    String method,
    String path,
    Map<String, String> query, {
    Map<String, dynamic>? json,
    String? type,
    List<int>? body,
  }) async {
    final url = _api.replace(path: path, queryParameters: query.isEmpty ? null : query);
    String? bad;
    while (true) {
      final t = await token(bad: bad);
      if (t == null) throw const DriveException(DriveTrouble.signIn, 'no token');
      final r = await _send(
        method,
        url,
        headers: {
          'authorization': 'Bearer $t',
          'content-type': ?(json == null ? type : 'application/json; charset=UTF-8'),
        },
        body: json == null ? body : utf8.encode(jsonEncode(json)),
      );
      final answer = _json(r.body);
      if (r.status ~/ 100 == 2 || r.status == 404) return (r.status, answer);
      if (r.status == 401 && bad == null) {
        bad = t;
        continue;
      }
      throw _why(r.status, answer);
    }
  }

  static Map<String, dynamic>? _json(Uint8List b) {
    if (b.isEmpty) return null;
    try {
      final j = jsonDecode(utf8.decode(b));
      return j is Map<String, dynamic> ? j : null;
    } catch (_) {
      return null;
    }
  }

  static DriveException _why(int status, Map<String, dynamic>? answer) {
    final e = answer?['error'], reasons = <String>{};
    if (e is Map) {
      for (final x in [...?(e['errors'] as List?), ...?(e['details'] as List?)]) {
        if (x is Map && x['reason'] is String) reasons.add(x['reason'] as String);
      }
    }
    bool has(List<String> any) => any.any(reasons.contains);
    final why = switch (status) {
      401 => DriveTrouble.signIn,
      // The box for Drive was not ticked.
      403 when has(['insufficientPermissions', 'ACCESS_TOKEN_SCOPE_INSUFFICIENT']) => DriveTrouble.signIn,
      403 when has(['accessNotConfigured', 'SERVICE_DISABLED']) => DriveTrouble.setup,
      _ when has(['storageQuotaExceeded', 'quotaExceeded']) => DriveTrouble.full,
      _
          when has([
            'invalidSharingRequest', 'domainPolicy', 'publishOutNotPermitted', 'shareOutNotPermitted', //
            'insufficientFilePermissions',
          ]) =>
        DriveTrouble.sharing,
      _ => DriveTrouble.unreachable,
    };
    return DriveException(why, '$status ${reasons.join(' ')}'.trim());
  }

  static const _most = 256 * 1024;

  /// One request with its whole answer. A connection that was kept open may
  /// be dead by now, so what can be repeated is tried twice.
  Future<_Answer> _send(String method, Uri url, {Map<String, String> headers = const {}, List<int>? body}) async {
    final asked = Stopwatch()..start();
    for (var again = method != 'POST'; ; again = false) {
      HttpClientRequest? req;
      try {
        return await () async {
          final q = req = await _http.openUrl(method, url);
          q.followRedirects = false;
          headers.forEach(q.headers.set);
          if (body != null) {
            q
              ..contentLength = body.length
              ..add(body);
          }
          final res = await q.close(), all = BytesBuilder(copy: false);
          await for (final part in res) {
            all.add(part);
            if (all.length > _most) throw const DriveException(DriveTrouble.unreachable, 'too much');
          }
          return _Answer(
            res.statusCode,
            all.takeBytes(),
            res.headers.contentType?.mimeType,
            res.isRedirect ? Uri.tryParse(res.headers.value('location') ?? '') : null,
          );
        }().timeout(const Duration(seconds: 20));
      } on TimeoutException {
        req?.abort();
        throw const DriveException(DriveTrouble.unreachable, 'no answer');
      } on IOException catch (e) {
        if (again && asked.elapsed < const Duration(seconds: 3)) continue;
        // Only the kind of error: its text can hold addresses.
        throw DriveException(DriveTrouble.unreachable, '${e.runtimeType}');
      }
    }
  }
}

class _Answer {
  final int status;
  final Uint8List body;
  final String? type;

  /// Where it sends me instead.
  final Uri? to;
  _Answer(this.status, this.body, this.type, this.to);
}
