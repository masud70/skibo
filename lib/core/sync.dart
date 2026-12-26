part of 'node.dart';

/// One authenticated snapshot, with readers for its optional encrypted files.
/// The readers are valid only while the staged backup is open for this sync.
class SyncArchive {
  final int made;
  final Map docs;
  final contacts = <String, Contact>{};
  final messages = <String, List<Msg>>{};
  final withdrawn = <String, Set<String>>{};
  final _deleted = <String, List<_Deletion>>{};
  final files = <(String, String), Future<File> Function(Msg)>{};

  SyncArchive._(this.made, this.docs);
}

extension HistorySync on SkiboNode {
  /// An existing identity may only sync its own backups. This is separate
  /// from first-run restore, which sets up an identity and resets sessions.
  SyncArchive checkSyncArchive(Map<String, dynamic> archive) {
    final identity = archive['identity'], docs = archive['docs'], logs = archive['logs'];
    if (archive['v'] != 1 ||
        identity is! String ||
        docs is! Map ||
        logs is! Map ||
        Identity.fromJson(jsonDecode(identity)).id != me?.id) {
      throw const FormatException('Expected a backup of this identity');
    }
    final data = SyncArchive._(archive['made'] as int, docs);
    for (final j in docs['contacts'] as List? ?? const []) {
      final c = Contact.fromJson(j);
      // Who is in my groups is on the admins' pages, not in old backups.
      if (!c.groupOnly) data.contacts[c.id] = c;
    }
    final deletions = docs['deletions'] as Map? ?? const {};
    for (final e in deletions.entries) {
      data._deleted[e.key as String] = [for (final j in e.value as List) _Deletion.fromJson(j)];
    }
    for (final cid in {...contacts.keys, ...data.contacts.keys}) {
      final rows = logs[_logName(cid)] as List?;
      if (rows == null) continue;
      final cancelled = data.withdrawn[cid] = {};
      data.messages[cid] = _decodeMessages(rows, cancelled: cancelled);
    }
    return data;
  }

  /// Read every participating destination before exporting anything. A
  /// deletion in a newer backup must win even if a stale copy was read first.
  Future<void> mergeHistory(List<SyncArchive> sources) async {
    if (sources.isEmpty) return;
    sources.sort((a, b) => b.made.compareTo(a.made));
    final ids = <String>{
      for (final s in sources) ...[...s.contacts.keys, ...s.messages.keys, ...s._deleted.keys],
    };
    var callsChanged = false;
    for (final cid in ids) {
      final media = <Msg, (Msg, Future<File> Function(Msg))>{};
      await _inTurn(cid, () async {
        var c = contacts[cid];
        if (c?.groupOnly ?? false) return; // there is no chat with them
        if (c == null) {
          final key = SkiboNode._deletedKey(cid);
          if (_deleted.containsKey(key)) return;
          final src = sources.where((s) => s.contacts.containsKey(cid)).firstOrNull;
          if (src == null) return;
          if (sources.any(
            (s) =>
                s.made > src.made &&
                (s.docs['deleted'] as Map?)?.containsKey(key) == true &&
                !s.contacts.containsKey(cid),
          )) {
            return;
          }
          c = contacts[cid] = src.contacts[cid]!;
          c.unread = 0;
          if (!_sessions.containsKey(cid)) c.epoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          final photo = src.docs[_photoDoc(cid)];
          if (photo is String) {
            photos[cid] = unb64(photo);
            await store.writeDoc(_photoDoc(cid), photo);
          }
          await _saveContacts();
          if (link.running && !c.blocked) unawaited(link.contactsChanged(cid));
        }
        final all = await messages(cid);
        if (contacts[cid] != c) return;
        // Re-adding a deleted contact starts a new chat. Older backups can
        // still contain the previous conversation with that same identity.
        final history = _deleted.containsKey(SkiboNode._deletedKey(cid))
            ? sources.where((s) => s.contacts[cid]?.added == c!.added)
            : sources;
        // I cleared this chat, here or on the phone a newer backup is from. A
        // copy from before that brings nothing back that was in it then.
        final marks = {for (final s in history) s: s.contacts[cid]?.clearedAt ?? 0};
        final until = marks.values.fold(c.clearedAt, max);
        if (until > c.clearedAt) await _clear(c, until);
        final byId = {for (final m in all) m.id: m};
        final withdrawn = _withdrawn[cid] ??= {};
        var changed = false;
        for (final src in history) {
          for (final d in src._deleted[cid] ?? const <_Deletion>[]) {
            final old = _deletions[cid]?[(d.out, d.id)];
            if (old != null && (old.everyone || !d.everyone)) continue;
            final target = byId[d.id];
            if (target != null && (target.out != d.out || target.ts != d.sent || target.kind == 'call')) continue;
            await _delete(c, d, target);
            byId.remove(d.id);
          }
          for (final id in src.withdrawn[cid] ?? const <String>{}) {
            if (withdrawn.add(id)) changed = true;
          }
        }
        for (final src in history) {
          for (final saved in src.messages[cid] ?? const <Msg>[]) {
            if (saved.ts <= until && marks[src]! < until) continue;
            if (_isDeleted(cid, saved) || (!saved.out && withdrawn.contains(saved.id))) continue;
            var m = byId[saved.id];
            if (m == null) {
              m = Msg.fromJson(saved.toJson());
              _cleanReply(cid, m);
              // Recovered history must never trigger new sends, approval or
              // unread notifications during a normal scheduled sync.
              if (m.out && (m.st == 'pending' || m.st == 'sent')) m.historyOnly = true;
              if (!m.out && m.media != null && !m.complete && m.st != 'cancelled') {
                m.st = 'offered';
                m.approved = false;
              }
              if (m.kind == 'call') callsChanged = true;
              all.add(m);
              byId[m.id] = m;
              changed = true;
            }
            if (m.media == null || m.st == 'cancelled' || m.out != saved.out || m.ts != saved.ts) continue;
            final restore = src.files[(cid, m.id)];
            if (restore != null && m.media!.matches(saved.media)) {
              media.putIfAbsent(m, () => (saved, restore));
            }
          }
        }
        if (changed) {
          // Stable order for messages sent in the same millisecond.
          final order = {for (var i = 0; i < all.length; i++) all[i]: i};
          all.sort((a, b) => a.ts == b.ts ? order[a]!.compareTo(order[b]!) : a.ts.compareTo(b.ts));
          if (contacts[cid] != c) return;
          await _rewriteChat(c, all);
          _emit('synced', cid);
        }
      });
      // Reading a large video must not lock the conversation. Check again
      // at commit in case it was deleted or finished downloading meanwhile.
      for (final e in media.entries) {
        final m = e.key;
        final (saved, stage) = e.value;
        if (m.st == 'deleted' || await available(cid, m)) continue;
        final tmp = await stage(m);
        try {
          await _inTurn(cid, () async {
            final c = contacts[cid];
            if (c == null ||
                m.st == 'deleted' ||
                m.st == 'cancelled' ||
                !(await messages(cid)).contains(m) ||
                await available(cid, m)) {
              return;
            }
            await tmp.rename(mediaFiles.sealedFile(cid, m.id, m.out).path);
            m.location = privateLocation(cid, m.id, m.out);
            if (!m.complete && saved.complete) m.st = saved.st;
            await _downloadState(c, m, m.st);
          });
        } finally {
          if (await tmp.exists()) await tmp.delete();
        }
        if (m.complete) await publish(cid, m);
      }
    }
    if (callsChanged) {
      final all = await calls();
      final ids = {for (final (cid, m) in all) (cid, m.id)};
      for (final cid in contacts.keys.toList()) {
        for (final m in await messages(cid)) {
          if (m.kind == 'call' && ids.add((cid, m.id))) all.add((cid, m));
        }
      }
      all.sort((a, b) => b.$2.ts.compareTo(a.$2.ts));
      if (all.length > SkiboNode._maxCalls) all.length = SkiboNode._maxCalls;
      await _saveCalls();
    }
  }
}
