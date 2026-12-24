import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:isolate';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:skibo_link/core.dart';

/// A Skibo backup file: a first line saying what it is, a second line saying
/// how its key comes from the backup password (Argon2id), then the archive
/// ([SkiboNode.exportArchive]) compressed and sealed with that key. Without
/// the password the file says nothing about its owner or contents.
///
/// The copy in the user's own Google Drive has no password: its key is in the
/// second line ([BackupKey.open]), so the Google account is what protects it.
const kBackupMagic = 'SKIBO-BACKUP-1';

/// The key that seals backups, made from the backup password. Kept on the
/// phone (in the vault) so that the daily backup needs no password.
class BackupKey {
  final Uint8List key, salt;
  final int memory, iterations;
  const BackupKey(this.key, this.salt, this.memory, this.iterations);

  /// For a file that opens without a password. Sealing it still shows whether
  /// it arrived whole.
  BackupKey.open() : this(randomBytes(32), Uint8List(0), 0, 0);
  bool get isOpen => memory == 0;

  Map<String, dynamic> toJson() => {'k': b64(key), 's': b64(salt), 'm': memory, 't': iterations};
  static BackupKey fromJson(Map j) =>
      BackupKey(unb64(j['k'] as String), unb64(j['s'] as String), j['m'] as int, j['t'] as int);

  /// [memory] in KiB. 64 MiB and two passes make guessing passwords slow and
  /// costly. Worked out on another isolate, so the screen keeps moving.
  static Future<BackupKey> fromPassword(
    String password, {
    Uint8List? salt,
    int memory = 65536,
    int iterations = 2,
  }) async {
    final s = salt ?? randomBytes(16);
    final key = await Isolate.run(() async {
      final k = await Argon2id(
        parallelism: 1,
        memory: memory,
        iterations: iterations,
        hashLength: 32,
      ).deriveKey(secretKey: SecretKey(utf8.encode(password)), nonce: s);
      return Uint8List.fromList(await k.extractBytes());
    });
    return BackupKey(key, s, memory, iterations);
  }
}

/// Why a backup could not be opened.
class BackupError implements Exception {
  /// [notBackup] or [wrongPassword].
  final String reason;
  const BackupError(this.reason);
  static const notBackup = 'not-backup', wrongPassword = 'wrong-password';
  @override
  String toString() => 'BackupError($reason)';
}

Future<Uint8List> sealBackup(Map<String, dynamic> archive, BackupKey k) async {
  final header =
      '$kBackupMagic\n${jsonEncode(k.isOpen ? {'kdf': 'none', 'k': b64(k.key)} : {'kdf': 'argon2id', 'm': k.memory, 't': k.iterations, 's': b64(k.salt)})}';
  final body = await Crypto.seal(k.key, gzip.encode(utf8.encode(jsonEncode(archive))), ad: utf8.encode(header));
  return Uint8List.fromList([...utf8.encode('$header\n'), ...body]);
}

/// The archive in [file], opened with [password]. Throws [BackupError].
Future<Map<String, dynamic>> openBackup(Uint8List file, String password) async {
  return openBackupWithKeys(file, [await backupKeyForFile(file, password)]);
}

/// Whether [file] is sealed with a password. The one in Google Drive is not,
/// unless Skibo 1.3.3 wrote it.
bool backupNeedsPassword(Uint8List file) => _openKey(_split(file).$2) == null;

BackupKey? _openKey(Map<String, dynamic> params) =>
    params['kdf'] == 'none' ? BackupKey(unb64(params['k'] as String), Uint8List(0), 0, 0) : null;

Future<BackupKey> backupKeyForFile(Uint8List file, String password) async {
  final (_, params, _) = _split(file);
  if (_openKey(params) case final k?) return k;
  return BackupKey.fromPassword(
    password,
    salt: unb64(params['s'] as String),
    memory: params['m'] as int,
    iterations: params['t'] as int,
  );
}

/// Scheduled sync uses the key in the vault. During password rotation some
/// destinations may still be sealed with their previous key.
Future<Map<String, dynamic>> openBackupWithKeys(Uint8List file, Iterable<BackupKey> keys) async {
  final (header, params, body) = _split(file);
  final k =
      _openKey(params) ??
      keys
          .where((key) => b64(key.salt) == params['s'] && key.memory == params['m'] && key.iterations == params['t'])
          .firstOrNull;
  if (k == null) throw const BackupError(BackupError.wrongPassword);
  final List<int> plain;
  try {
    plain = await Crypto.open(k.key, body, ad: utf8.encode(header));
  } catch (_) {
    throw const BackupError(BackupError.wrongPassword);
  }
  try {
    return jsonDecode(utf8.decode(gzip.decode(plain))) as Map<String, dynamic>;
  } catch (_) {
    throw const BackupError(BackupError.notBackup);
  }
}

/// True if [file] starts like a Skibo backup (it may still need its password).
bool isBackup(Uint8List file) {
  try {
    _split(file);
    return true;
  } on BackupError {
    return false;
  }
}

(String, Map<String, dynamic>, Uint8List) _split(Uint8List file) {
  final first = file.indexOf(10);
  final second = first < 0 ? -1 : file.indexOf(10, first + 1);
  if (second < 0 || second > 600) throw const BackupError(BackupError.notBackup);
  try {
    final header = utf8.decode(file.sublist(0, second));
    final lines = header.split('\n');
    final params = jsonDecode(lines[1]) as Map<String, dynamic>;
    if (lines[0] != kBackupMagic) throw const FormatException();
    if (params['kdf'] == 'none') {
      if (unb64(params['k'] as String).length != 32) throw const FormatException();
      return (header, params, file.sublist(second + 1));
    }
    if (params['kdf'] != 'argon2id') throw const FormatException();
    final m = params['m'], t = params['t'];
    // Refuse settings that would take the phone down instead of opening a file.
    if (m is! int || t is! int || m < 8192 || m > 1 << 20 || t < 1 || t > 10) throw const FormatException();
    return (header, params, file.sublist(second + 1));
  } catch (_) {
    throw const BackupError(BackupError.notBackup);
  }
}
