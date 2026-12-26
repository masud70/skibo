import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'backup.dart';
import 'node.dart';

/// The ordinary password-protected archive authenticates the list, order,
/// lengths, message IDs and keys of the subsequent encrypted frame streams.
/// Only the original metadata archive is ever held in memory.
final _magic = ascii.encode('SKIBO-MEDIA-2\n');
const _maxMetadata = 256 * 1024 * 1024;

Future<void> writeMediaBackup(SkiboNode node, BackupKey key, File target) async {
  final archive = await node.exportArchive();
  final items = <(String, Msg)>[];
  for (final cid in [...node.contacts.keys, ...node.groups.keys]) {
    for (final m in node.archivedMessages(archive, cid)) {
      if (m.media == null || (!m.complete && !m.canUnsend)) continue;
      if (await node.available(cid, m)) items.add((cid, m));
    }
  }
  archive['attachments'] = [
    for (final (cid, m) in items) [cid, m.id],
  ];
  final header = await sealBackup(archive, key);
  if (header.length > _maxMetadata) throw const FormatException();
  final file = await target.open(mode: FileMode.write);
  try {
    await file.writeFrom(_magic);
    await file.writeFrom((ByteData(4)..setUint32(0, header.length)).buffer.asUint8List());
    await file.writeFrom(header);
    for (final (cid, m) in items) {
      final a = m.media!;
      final parts = node.mediaFiles.sealStream(m.id, a, node.mediaStream(cid, m));
      await for (final part in parts) {
        await file.writeFrom(part);
      }
    }
    await file.flush();
  } finally {
    await file.close();
  }
}

class BackupSource {
  final Uint8List metadata;
  final File file;
  final int offset;
  BackupSource._(this.metadata, this.file, this.offset);

  static Future<BackupSource> read(File file) async {
    final reader = await file.open();
    try {
      final total = await reader.length();
      var offset = 0, length = total;
      if (ascii.decode(await reader.read(_magic.length), allowInvalid: true) == ascii.decode(_magic)) {
        final prefix = await reader.read(4);
        if (prefix.length != 4) throw const BackupError(BackupError.notBackup);
        length = ByteData.sublistView(prefix).getUint32(0);
        offset = _magic.length + 4;
      } else {
        await reader.setPosition(0);
      }
      if (length > _maxMetadata || length + offset > total) throw const BackupError(BackupError.notBackup);
      final data = await reader.read(length);
      if (!isBackup(data)) throw const BackupError(BackupError.notBackup);
      return BackupSource._(data, file, offset + length);
    } finally {
      await reader.close();
    }
  }

  /// Do not import the identity or publish anything to the gallery until
  /// every included attachment has authenticated, including the final byte.
  Future<Set<(String, String)>> extract(SkiboNode node, Map<String, dynamic> archive) => _walk(node, archive);

  /// Validate the whole file first. Keep only offsets into the encrypted
  /// staging file so sync needs no second copy of all the attachments.
  Future<SyncArchive> prepareSync(SkiboNode node, Map<String, dynamic> archive) async {
    final offsets = <(String, String), int>{};
    final data = node.checkSyncArchive(archive);
    await _walk(node, archive, offsets: offsets);
    for (final e in offsets.entries) {
      final (cid, id) = e.key;
      data.files[e.key] = (m) async {
        final input = await file.open();
        try {
          await input.setPosition(e.value);
          return await node.mediaFiles.stageRestore(input, cid, id, m.out, m.media!);
        } finally {
          await input.close();
        }
      };
    }
    return data;
  }

  Future<Set<(String, String)>> _walk(
    SkiboNode node,
    Map<String, dynamic> archive, {
    Map<(String, String), int>? offsets,
  }) async {
    final entries = archive['attachments'] as List? ?? const [];
    final seen = <(String, String)>{};
    final written = <(String, Msg)>[];
    final conversations = <String, Map<String, Msg>>{};
    final reader = await file.open();
    try {
      await reader.setPosition(offset);
      for (final pair in entries) {
        final cid = pair[0] as String, id = pair[1] as String;
        final messages = conversations[cid] ??= {for (final m in node.archivedMessages(archive, cid)) m.id: m};
        final m = messages[id];
        if (m == null || m.media == null || (!m.complete && !m.canUnsend) || !seen.add((cid, id))) {
          throw const FormatException();
        }
        if (offsets != null) {
          offsets[(cid, id)] = await reader.position();
          await node.mediaFiles.verify(reader, id, m.media!);
        } else {
          await node.mediaFiles.restore(reader, cid, id, m.out, m.media!);
          written.add((cid, m));
        }
      }
      if (await reader.position() != await reader.length()) throw const FormatException();
      return seen;
    } catch (_) {
      for (final (cid, m) in written) {
        await node.mediaFiles.remove(cid, m.id, m.out);
      }
      throw const BackupError(BackupError.notBackup);
    } finally {
      await reader.close();
    }
  }
}
