import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:skibo_link/core.dart';

enum MediaKind {
  photo('Photo'),
  video('Video'),
  audio('Audio'),
  voice('Voice note'),
  file('File');

  bool get gallery => this != file;

  final String label;
  const MediaKind(this.label);
}

/// Independent choices for the two size ranges. The wire size is in bytes.
enum ReceiveRule {
  ask,
  small,
  large,
  all;

  static const threshold = 5000000;
  bool allows(int size) => this == all || this == (size < threshold ? small : large);
  static ReceiveRule parse(Object? value) => values.where((r) => r.name == value).firstOrNull ?? ask;
}

enum MediaBackup { off, wifi, any }

/// Just the description and decryption key travel inside the ratcheted
/// message. File names are labels only. Storage paths are always local.
class Attachment {
  static const maxCaption = 1000;
  static const chunk = 36 * 1024; // 48 KiB base64, below the data channel limit
  static const _overhead = 40; // Crypto.seal nonce and tag
  final MediaKind kind;
  final int size;
  final Uint8List _key;

  final String name, mime;

  /// How long a voice note, audio or video plays, in ms; 0 when not known.
  /// Sent along so the receiver shows it before downloading. Older versions
  /// pass over it.
  final int ms;
  String get label => name.isEmpty ? kind.label : name;
  Attachment._(this.kind, this.size, this._key, this.name, this.mime, int ms) : ms = _length(kind, ms);

  factory Attachment.describe(MediaKind kind, int size, {String name = '', String mime = '', int ms = 0}) {
    if (!_validSize(size)) throw const FormatException('Invalid attachment size');
    return Attachment._(kind, size, randomBytes(32), kind == MediaKind.file ? _name(name) : '', _mime(mime), ms);
  }

  static const maxLength = 24 * 3600 * 1000;
  static int _length(MediaKind kind, Object? ms) =>
      ms is int && ms > 0 && ms < maxLength && kind != MediaKind.photo && kind != MediaKind.file ? ms : 0;

  // Only sizes whose sealed offsets fit a signed file offset can be represented.
  static bool _validSize(int n) => n > 0 && (n - 1) ~/ chunk + 1 <= (0x7fffffffffffffff - n) ~/ _overhead;
  static String _name(String s) {
    final v = s.replaceAll(RegExp(r'[\\/\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]'), '_').trim();
    return v == '.' || v == '..' ? '' : String.fromCharCodes(v.runes.take(120));
  }

  static String _mime(String s) => RegExp(r'^[a-z]+/[a-z0-9.+_-]{1,64}$').hasMatch(s) ? s : '';

  factory Attachment.create(MediaKind kind, Uint8List bytes) {
    if (bytes.isEmpty || (kind == MediaKind.photo && !isImage(bytes))) {
      throw const FormatException('Invalid attachment');
    }
    return Attachment.describe(kind, bytes.length);
  }

  static bool isImage(Uint8List b) =>
      b.length > 12 &&
      ((b[0] == 0xFF && b[1] == 0xD8) ||
          (b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) ||
          (b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 && b[8] == 0x57 && b[9] == 0x45));

  Map<String, dynamic> toJson() => {
    'kind': kind.name,
    'size': size,
    'key': b64(_key),
    if (name.isNotEmpty) 'name': name,
    if (mime.isNotEmpty) 'mime': mime,
    if (ms > 0) 'ms': ms,
  };

  static Attachment? tryParse(Object? json) {
    if (json is! Map) return null;
    final kind = MediaKind.values.where((k) => k.name == json['kind']).firstOrNull;
    final size = json['size'], key = json['key'];
    if (kind == null || size is! int || !_validSize(size) || key is! String || key.length != 43) return null;
    try {
      final bytes = unb64(key);
      if (bytes.length == 32 && b64(bytes) == key) {
        final name = json['name'] ?? '', mime = json['mime'] ?? '';
        if (name is! String || mime is! String || name.length > 240 || mime.length > 96) return null;
        // A length that makes no sense is left out, not the attachment.
        return Attachment._(
          kind,
          size,
          bytes,
          kind == MediaKind.file ? _name(name) : '',
          _mime(mime),
          _length(kind, json['ms']),
        );
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  bool matches(Attachment? other) =>
      other != null && kind == other.kind && size == other.size && compareBytes(_key, other._key) == 0;

  int get count => (size - 1) ~/ chunk + 1;
  int get sealedSize => size + count * _overhead;
  int offset(int index) => index >= count ? sealedSize : index * (chunk + _overhead);
  int partSize(int index) => offset(index + 1) - offset(index);

  Uint8List _ad(String id, int index) => utf8b('skibo/media/v1/$id/${kind.name}/$size/$index');

  Future<Uint8List> _open(String id, int index, Uint8List sealed) async {
    if (index < 0 || index >= count || sealed.length != partSize(index)) throw const FormatException();
    final bytes = await Crypto.open(_key, sealed, ad: _ad(id, index));
    if (index == 0 && kind == MediaKind.photo && !isImage(bytes)) throw const FormatException();
    return bytes;
  }
}

/// Files stay sealed, including partially downloaded ones. A window of parts
/// can be served without opening the whole video. The small chat log and
/// outbox never contain the actual bytes.
class MediaFiles {
  final Directory root;
  MediaFiles(this.root);

  Directory _dir(String cid) => Directory('${root.path}/media-${hex(Crypto.sha256(utf8b(cid)))}');
  File _file(String cid, String id, bool out) =>
      File('${_dir(cid).path}/${out ? 'out' : 'in'}-${hex(Crypto.sha256(utf8b(id)))}');

  Future<void> deleteChat(String cid) async {
    final dir = _dir(cid);
    if (await dir.exists()) await dir.delete(recursive: true);
  }

  Future<void> remove(String cid, String id, bool out) async {
    final f = _file(cid, id, out);
    if (await f.exists()) await f.delete();
  }

  File sealedFile(String cid, String id, bool out) => _file(cid, id, out);

  /// The sealed files of one chat.
  Future<List<File>> filesOf(String cid) async {
    final dir = _dir(cid);
    if (!await dir.exists()) return const [];
    return [
      await for (final e in dir.list())
        if (e is File) e,
    ];
  }

  Future<void> save(String cid, String id, Attachment a, Uint8List bytes) =>
      saveStream(cid, id, a, Stream.value(bytes));

  /// Reframe arbitrary provider reads into the fixed authenticated parts.
  Stream<Uint8List> sealStream(String id, Attachment a, Stream<Uint8List> input) async* {
    final block = Uint8List(Attachment.chunk);
    var n = 0, i = 0, total = 0;
    await for (final bytes in input) {
      if (bytes.length > a.size - total) throw const FormatException('File changed');
      total += bytes.length;
      for (var at = 0; at < bytes.length;) {
        final take = min(block.length - n, bytes.length - at);
        block.setRange(n, n + take, bytes, at);
        at += take;
        n += take;
        if (n == block.length || (total == a.size && at == bytes.length)) {
          final part = Uint8List.sublistView(block, 0, n);
          if (i == 0 && a.kind == MediaKind.photo && !Attachment.isImage(part)) throw const FormatException();
          yield await Crypto.seal(a._key, part, ad: a._ad(id, i++));
          n = 0;
        }
      }
    }
    if (total != a.size || i != a.count) throw const FormatException('File changed');
  }

  Future<void> saveStream(String cid, String id, Attachment a, Stream<Uint8List> input) async {
    await _dir(cid).create(recursive: true);
    final file = _file(cid, id, true);
    final tmp = File('${file.path}.tmp');
    try {
      final writer = await tmp.open(mode: FileMode.write);
      try {
        await for (final part in sealStream(id, a, input)) {
          await writer.writeFrom(part);
        }
        await writer.flush();
      } finally {
        await writer.close();
      }
      await tmp.rename(file.path);
    } finally {
      if (await tmp.exists()) await tmp.delete();
    }
  }

  Stream<Uint8List> clearStream(String cid, String id, bool out, Attachment a) async* {
    final file = await _file(cid, id, out).open();
    try {
      if (await file.length() != a.sealedSize) throw const FormatException();
      for (var i = 0; i < a.count; i++) {
        yield await a._open(id, i, await file.read(a.partSize(i)));
      }
    } finally {
      await file.close();
    }
  }

  Future<Uint8List> read(String cid, String id, bool out, Attachment a) async {
    final bytes = BytesBuilder(copy: false);
    await for (final part in clearStream(cid, id, out, a)) {
      bytes.add(part);
    }
    return bytes.takeBytes();
  }

  /// Check an encrypted backup in place without touching the live file.
  Future<void> verify(RandomAccessFile input, String id, Attachment a) async {
    for (var i = 0; i < a.count; i++) {
      await a._open(id, i, await input.read(a.partSize(i)));
    }
  }

  /// Authenticate every frame before a restored file becomes addressable.
  Future<void> restore(RandomAccessFile input, String cid, String id, bool out, Attachment a) async {
    final tmp = await stageRestore(input, cid, id, out, a);
    try {
      await tmp.rename(_file(cid, id, out).path);
    } finally {
      if (await tmp.exists()) await tmp.delete();
    }
  }

  Future<File> stageRestore(RandomAccessFile input, String cid, String id, bool out, Attachment a) async {
    await _dir(cid).create(recursive: true);
    final f = _file(cid, id, out);
    final tmp = File('${f.path}.restore');
    try {
      final writer = await tmp.open(mode: FileMode.write);
      try {
        for (var i = 0; i < a.count; i++) {
          final part = await input.read(a.partSize(i));
          await a._open(id, i, part);
          await writer.writeFrom(part);
        }
        await writer.flush();
      } finally {
        await writer.close();
      }
      return tmp;
    } catch (_) {
      if (await tmp.exists()) await tmp.delete();
      rethrow;
    }
  }

  /// Some parts of a sealed file, as they are sent. [out]: my own; or else one
  /// I got in a group, for another member.
  Future<Uint8List> window(String cid, String id, Attachment a, int start, int end, {bool out = true}) async {
    final file = await _file(cid, id, out).open();
    try {
      if (await file.length() != a.sealedSize) throw const FormatException();
      await file.setPosition(a.offset(start));
      return await file.read(a.offset(end) - a.offset(start));
    } finally {
      await file.close();
    }
  }

  /// Resume at a whole, previously authenticated part, even after a restart.
  Future<int> next(String cid, String id, Attachment a) async {
    final file = _file(cid, id, false);
    if (!await file.exists()) return 0;
    final size = await file.length();
    if (size == a.sealedSize) return a.count;
    final index = size > a.sealedSize ? 0 : size ~/ (Attachment.chunk + Attachment._overhead);
    if (size != a.offset(index)) {
      final f = await file.open(mode: FileMode.append);
      try {
        await f.truncate(a.offset(index));
      } finally {
        await f.close();
      }
    }
    return index;
  }

  Future<void> append(String cid, String id, Attachment a, int index, Uint8List part) async {
    await a._open(id, index, part);
    if (index == 0) await _dir(cid).create(recursive: true);
    final file = _file(cid, id, false);
    if (index != await next(cid, id, a)) throw const FormatException('Unexpected part');
    await file.writeAsBytes(part, mode: FileMode.append, flush: index + 1 == a.count);
  }
}
