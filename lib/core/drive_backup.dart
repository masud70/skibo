import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:skibo_link/core.dart';

/// Files here live only in Google's private appDataFolder. There is no
/// sharing operation or mailbox reference in this client.
class DriveSnapshot {
  final String id, name, version;
  final int size;
  final DateTime modified;

  /// Whose backup it is and how many contacts are in it, to show before it is
  /// downloaded. Null for one that Skibo 1.3.3 wrote.
  final String? owner;
  final int? contacts;

  /// It opens without a password.
  final bool open;
  DriveSnapshot.fromJson(Map j)
    : id = j['id'],
      name = j['name'],
      version = j['version'],
      size = int.parse(j['size']),
      modified = DateTime.parse(j['modifiedTime']).toLocal(),
      owner = (j['appProperties'] as Map?)?['owner'] as String?,
      contacts = int.tryParse('${(j['appProperties'] as Map?)?['contacts']}'),
      open = (j['appProperties'] as Map?)?['open'] == '1' {
    if (!RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(id) || size <= 0) throw const FormatException();
  }
}

class DriveBackupError implements Exception {
  final String reason;
  const DriveBackupError(this.reason);
  @override
  String toString() => 'DriveBackupError($reason)';
}

class DriveBackup {
  final Future<String> Function(String? rejected) authorize;
  final HttpClient _http = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  final Uri _api;
  String? _token;
  static const _prefix = 'skibo-backup-v1-';
  static const _timeout = Duration(minutes: 2);
  static const _fields = 'id,name,version,size,modifiedTime,appProperties';

  DriveBackup(this.authorize, {Uri? api}) : _api = api ?? Uri.https('www.googleapis.com');

  void close() => _http.close(force: true);

  // Several Skibo identities can share one Google account.
  static String nameFor(String identity) => '$_prefix${hex(Crypto.sha256(utf8b('skibo/backup/$identity')))}';

  /// What the file says about itself, for [DriveSnapshot]. Google takes up to
  /// 124 bytes for each.
  static Map<String, String> aboutFile(String owner, int contacts) {
    var name = owner;
    while (utf8.encode(name).length > 100) {
      name = String.fromCharCodes(name.runes.take(name.runes.length - 1));
    }
    return {'owner': name, 'contacts': '$contacts', 'open': '1'};
  }

  Uri _uri(String path, Map<String, String> query) => _api.replace(path: path, queryParameters: query);

  Future<HttpClientResponse> _request(
    String method,
    Uri uri, {
    List<int>? data,
    String? range,
    int? uploadLength,
    Future<bool> Function()? allowed,
  }) async {
    if (uri.origin != _api.origin) throw const DriveBackupError('invalid-session');
    for (var attempt = 0; ; attempt++) {
      final token = _token ??= await authorize(null);
      if (allowed != null && !await allowed()) throw const DriveBackupError('paused');
      final req = await _http.openUrl(method, uri).timeout(_timeout);
      req.followRedirects = false;
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      if (uploadLength != null) {
        req.headers.set('X-Upload-Content-Type', 'application/octet-stream');
        req.headers.set('X-Upload-Content-Length', uploadLength);
      }
      if (range != null) req.headers.set(HttpHeaders.contentRangeHeader, range);
      if (data != null) {
        req.headers.contentType = range == null ? ContentType.json : ContentType.binary;
        req.contentLength = data.length;
        req.add(data);
      }
      final res = await req.close().timeout(_timeout);
      if (res.statusCode == 401 && attempt == 0) {
        await res.drain<void>().timeout(_timeout);
        _token = await authorize(token);
        continue;
      }
      if (res.statusCode == 308 && range != null || res.statusCode ~/ 100 == 2) return res;
      await res.drain<void>().timeout(_timeout);
      throw DriveBackupError(switch (res.statusCode) {
        401 => 'ask',
        404 => 'missing-file',
        403 => 'denied',
        507 => 'full',
        _ => 'failed',
      });
    }
  }

  Future<Map> _json(HttpClientResponse res) async =>
      jsonDecode(await utf8.decoder.bind(res).join().timeout(_timeout)) as Map;

  Future<String> account() async {
    final r = await _json(await _request('GET', _uri('/drive/v3/about', {'fields': 'user(emailAddress)'})));
    final email = r['user']?['emailAddress'];
    if (email is! String || email.trim().isEmpty) throw const DriveBackupError('ask');
    return email.trim();
  }

  Future<List<DriveSnapshot>> list({String? identity}) async {
    final result = <DriveSnapshot>[];
    String? page;
    do {
      final name = identity == null ? "name contains '$_prefix'" : "name = '${nameFor(identity)}'";
      final r = await _json(
        await _request(
          'GET',
          _uri('/drive/v3/files', {
            'spaces': 'appDataFolder',
            'q': "trashed = false and $name",
            'fields': 'nextPageToken,incompleteSearch,files($_fields)',
            'pageSize': '100',
            'pageToken': ?page,
          }),
        ),
      );
      if (r['incompleteSearch'] == true) throw const DriveBackupError('failed');
      for (final item in r['files'] as List) {
        final file = DriveSnapshot.fromJson(item);
        if (file.name.startsWith(_prefix) && (identity == null || file.name == nameFor(identity))) {
          result.add(file);
        }
      }
      page = r['nextPageToken'] as String?;
    } while (page != null);
    return result..sort((a, b) => b.modified.compareTo(a.modified));
  }

  Future<DriveSnapshot?> find(String identity) async {
    final items = await list(identity: identity);
    if (items.length > 1) throw const DriveBackupError('duplicates');
    return items.firstOrNull;
  }

  Future<void> download(DriveSnapshot file, File to) async {
    final r = await _request('GET', _uri('/drive/v3/files/${file.id}', {'alt': 'media'}));
    await r.timeout(_timeout).pipe(to.openWrite());
    if (await to.length() != file.size) throw const DriveBackupError('incomplete');
  }

  /// The encrypted archive has already been read, authenticated and merged.
  /// Stop if Drive changed since that read. A resumed upload publishes only
  /// the complete revision and keeps the memory used for file data bounded.
  Future<void> save(
    String identity,
    DriveSnapshot? before,
    File encrypted, {
    Map<String, String> about = const {},
    Future<bool> Function()? canUpload,
  }) async {
    final current = await find(identity);
    if (current?.id != before?.id || current?.version != before?.version) {
      throw const DriveBackupError('changed');
    }
    final length = await encrypted.length();
    if (length == 0) throw const DriveBackupError('empty');
    final path = '/upload/drive/v3/files${before == null ? '' : '/${before.id}'}';
    final metadata = before == null
        ? {
            'name': nameFor(identity),
            'parents': ['appDataFolder'],
            'mimeType': 'application/octet-stream',
            if (about.isNotEmpty) 'appProperties': about,
          }
        : {if (about.isNotEmpty) 'appProperties': about};
    final init = await _request(
      before == null ? 'POST' : 'PATCH',
      _uri(path, {'uploadType': 'resumable', 'fields': _fields}),
      data: utf8.encode(jsonEncode(metadata)),
      uploadLength: length,
    );
    final location = init.headers.value(HttpHeaders.locationHeader);
    await init.drain<void>().timeout(_timeout);
    if (location == null) throw const DriveBackupError('invalid-session');
    final session = Uri.parse(location);
    final reader = await encrypted.open();
    try {
      var start = 0;
      while (start < length) {
        final chunk = await reader.read(4 * 1024 * 1024);
        if (chunk.isEmpty) throw const DriveBackupError('incomplete');
        final end = start + chunk.length;
        // A long upload can cross a network change or a deletion. Leave
        // the old revision in place if it is no longer safe to continue.
        final r = await _request(
          'PUT',
          session,
          data: chunk,
          range: 'bytes $start-${end - 1}/$length',
          allowed: canUpload,
        );
        if (r.statusCode != 308) {
          final stored = DriveSnapshot.fromJson(await _json(r));
          if (end != length ||
              stored.size != length ||
              stored.name != nameFor(identity) ||
              (before != null && before.id != stored.id)) {
            throw const DriveBackupError('incomplete');
          }
          return;
        }
        final range = r.headers.value(HttpHeaders.rangeHeader);
        await r.drain<void>().timeout(_timeout);
        if (range != 'bytes=0-${end - 1}') throw const DriveBackupError('incomplete');
        start = end;
      }
      throw const DriveBackupError('incomplete');
    } finally {
      await reader.close();
    }
  }

  Future<void> delete(DriveSnapshot file) async {
    try {
      final response = await _request('DELETE', _uri('/drive/v3/files/${file.id}', {}));
      await response.drain<void>().timeout(_timeout);
    } on DriveBackupError catch (e) {
      if (e.reason != 'missing-file') rethrow; // gone already: a second try
    }
  }
}
