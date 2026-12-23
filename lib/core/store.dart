import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:skibo_link/core.dart';

/// Where secrets live: Android Keystore in the app, memory in tests.
abstract class Vault {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
}

class MemoryVault implements Vault {
  final _m = <String, String>{};
  @override
  Future<String?> read(String key) async => _m[key];
  @override
  Future<void> write(String key, String value) async => _m[key] = value;
}

/// A document waiting for its turn to be written.
class _Write {
  Object? json;
  late final Future<void> done;
  _Write(this.json);
}

/// Everything on disk is encrypted with a random key kept in the [Vault].
class Store {
  final Directory dir;
  late Uint8List _key;
  final _chains = <String, Future<void>>{};
  final _waiting = <String, _Write>{};

  Store(this.dir);

  Future<void> open(Vault vault) async {
    await dir.create(recursive: true);
    var k = await vault.read('storage_key');
    if (k == null) {
      k = b64(randomBytes(32));
      await vault.write('storage_key', k);
    }
    _key = unb64(k);
  }

  File _f(String name) => File('${dir.path}/$name');

  Future<dynamic> readDoc(String name) async {
    final f = _f('$name.enc');
    if (!await f.exists()) return null;
    try {
      return jsonDecode(utf8.decode(
          await Crypto.open(_key, await f.readAsBytes(), ad: utf8b(name))));
    } catch (_) {
      return null;
    }
  }

  /// Writes are serialized per document and replace the file atomically.
  ///
  /// Of several writes that wait behind the same one, only the last is done:
  /// fifty messages arriving at once do not write the contacts fifty times.
  /// [json] can be a function that makes it when it is written.
  Future<void> writeDoc(String name, Object? json) {
    final before = _waiting[name];
    if (before != null) {
      before.json = json;
      return before.done;
    }
    final w = _waiting[name] = _Write(json);
    final next = w.done = (_chains[name] ?? Future.value()).then((_) async {
      if (_waiting[name] == w) _waiting.remove(name);
      final json = w.json, now = json is Object? Function() ? json() : json;
      final data = await Crypto.seal(_key, utf8.encode(jsonEncode(now)), ad: utf8b(name));
      final tmp = _f('$name.enc.tmp');
      await tmp.writeAsBytes(data, flush: true);
      await tmp.rename(_f('$name.enc').path);
    });
    _chains[name] = next.catchError((_) {});
    return next;
  }

  /// Removes a document, after any write to it still under way.
  Future<void> deleteDoc(String name) {
    _waiting.remove(name); // what is written from now on comes after this
    final prev = _chains[name] ?? Future.value();
    final next = prev.then((_) async {
      final f = _f('$name.enc');
      if (await f.exists()) await f.delete();
    });
    _chains[name] = next.catchError((_) {});
    return next;
  }

  Future<void> append(String log, Map<String, dynamic> json) {
    final prev = _chains['log:$log'] ?? Future.value();
    final next = prev.then((_) async {
      final line = b64(await Crypto.seal(_key, utf8.encode(jsonEncode(json)), ad: utf8b(log)));
      await _f('$log.log').writeAsString('$line\n', mode: FileMode.append, flush: true);
    });
    _chains['log:$log'] = next.catchError((_) {});
    return next;
  }

  Future<List<Map<String, dynamic>>> readLog(String log) async {
    final f = _f('$log.log');
    if (!await f.exists()) return [];
    final out = <Map<String, dynamic>>[];
    for (final line in await f.readAsLines()) {
      if (line.isEmpty) continue;
      try {
        out.add(jsonDecode(utf8.decode(
            await Crypto.open(_key, unb64(line), ad: utf8b(log)))) as Map<String, dynamic>);
      } catch (_) {}
    }
    return out;
  }

  /// Returns once everything that was to be written is on disk.
  Future<void> settle() async {
    final done = <Future<void>>{};
    for (;;) {
      final open = _chains.values.toSet().difference(done);
      if (open.isEmpty) return;
      done.addAll(open);
      await Future.wait(open);
    }
  }

  /// The documents and logs on disk, by name: what a backup holds.
  Future<(List<String> docs, List<String> logs)> names() async {
    final docs = <String>[], logs = <String>[];
    if (!await dir.exists()) return (docs, logs);
    await for (final e in dir.list()) {
      final n = e.uri.pathSegments.last;
      if (n.endsWith('.enc')) docs.add(n.substring(0, n.length - 4));
      if (n.endsWith('.log')) logs.add(n.substring(0, n.length - 4));
    }
    return (docs..sort(), logs..sort());
  }

  /// Replaces a whole log at once (restoring a backup).
  Future<void> writeLog(String log, List<Map<String, dynamic>> entries) {
    final prev = _chains['log:$log'] ?? Future.value();
    final next = prev.then((_) async {
      final lines = StringBuffer();
      for (final e in entries) {
        lines.writeln(b64(await Crypto.seal(_key, utf8.encode(jsonEncode(e)), ad: utf8b(log))));
      }
      final tmp = _f('$log.log.tmp');
      await tmp.writeAsString(lines.toString(), flush: true);
      await tmp.rename(_f('$log.log').path);
    });
    _chains['log:$log'] = next.catchError((_) {});
    return next;
  }

  /// Bytes everything stored here takes on the phone.
  Future<int> size() async {
    var n = 0;
    if (!await dir.exists()) return 0;
    await for (final f in dir.list(recursive: true)) {
      if (f is File) n += await f.length();
    }
    return n;
  }

  Future<void> deleteLog(String log) async {
    final f = _f('$log.log');
    if (await f.exists()) await f.delete();
  }
}
