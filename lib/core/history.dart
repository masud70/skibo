part of 'node.dart';

/// This record outlives the chat entry and any number of stale backups.
/// No message, quote, attachment key, name, or path is kept here.
class _Deletion {
  final String id;
  final bool out, everyone;
  final int sent, at;
  bool received, acknowledged;
  bool cleaning = false;

  _Deletion(this.id, this.out, this.sent, this.at, this.everyone, {this.received = true, this.acknowledged = false});

  factory _Deletion.fromJson(Map j) => _Deletion(
    j['id'],
    j['out'],
    j['sent'],
    j['at'],
    j['everyone'],
    received: j['received'] != false,
    acknowledged: j['ack'] == true,
  )..cleaning = j['cleaning'] == true;

  Map<String, dynamic> get request => {'id': id, 'sent': sent, 'at': at};
  Map<String, dynamic> toJson() => {
    ...request,
    'out': out,
    'everyone': everyone,
    if (!received) 'received': false,
    if (acknowledged) 'ack': true,
    if (cleaning) 'cleaning': true,
  };

  bool get pending => out && everyone && !acknowledged;
  String get receipt => 'delete:$id';
}

extension MessageDeletion on SkiboNode {
  Future<void> _loadDeletions() async {
    _deletions.clear();
    _deliveryOnly.clear();
    final saved = await store.readDoc('deletions') as Map? ?? const {};
    for (final entry in saved.entries) {
      final items = _deletions[entry.key as String] = {};
      for (final j in entry.value as List) {
        final d = _Deletion.fromJson(j);
        items[(d.out, d.id)] = d;
      }
    }
    final transfers = await store.readDoc('delivery-only') as Map? ?? const {};
    for (final entry in transfers.entries) {
      final cid = entry.key as String;
      for (final e in (entry.value as Map).entries) {
        final id = e.key as String, v = e.value;
        v is Map ? (_deliveryOnly[cid] ??= {})[id] = Msg.fromJson(v) : _keepDelivery(cid, id, v as int);
      }
    }
    // Recover a crash between committing the decision and saving the outbox.
    for (final cid in _deletions.keys.where((id) => chat(id) != null)) {
      if (contacts.containsKey(cid)) await _queueDeletions(cid);
      final pending = _deletions[cid]!.values.where((d) => d.cleaning).toList();
      if (pending.isEmpty) continue;
      final all = _decodeMessages(await store.readLog(_logName(cid)), cancelled: _withdrawn[cid] ??= {});
      for (final d in pending) {
        final original = all.where((m) => m.out == d.out && m.id == d.id && m.ts == d.sent).firstOrNull;
        await _erase(chat(cid)!, all, d, original);
      }
    }
    for (final Chat c in [...contacts.values, ...groups.values]) {
      if (c.clearing) await _clear(c, c.clearedAt);
    }
  }

  Future<void> _saveDeletions() => store.writeDoc(
    'deletions',
    () => {
      for (final e in _deletions.entries) e.key: [for (final d in e.value.values) d.toJson()],
    },
  );

  Future<void> _queueDeletions(String cid) async {
    var changed = false;
    for (final d in _deletions[cid]?.values ?? const <_Deletion>[]) {
      if (!d.pending) continue;
      final out = _outbox[cid] ??= [];
      out.removeWhere((e) => e['id'] == d.id);
      if (out.any((e) => e['id'] == d.receipt)) continue;
      out.add({'id': d.receipt, 'r': 'delete-message', 'b': d.request});
      changed = true;
    }
    if (changed) await _saveOutbox();
  }

  bool _isDeleted(String cid, Msg m) => m.kind != 'call' && _deletions[cid]?[(m.out, m.id)]?.sent == m.ts;

  bool _cleanReply(String cid, Msg m) {
    final r = m.reply;
    if (r == null || _deletions[cid]?[(r.mine, r.id)] == null) return false;
    m.reply = null;
    return true;
  }

  /// Read the clock at confirmation, even if the dialog was open for minutes.
  Future<bool> deleteMessage(String cid, Msg m, {required bool everyone}) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!m.canDeleteAt(now) || (everyone && !m.out)) return Future.value(false);
    if (groups[cid] case final g?) return _deleteInGroup(g, m, now, everyone: everyone);
    return _inTurn(cid, () async {
      final c = contacts[cid];
      if (c == null || !(await messages(cid)).contains(m)) return false;
      await _delete(c, _Deletion(m.id, m.out, m.ts, now, everyone), m, local: true);
      return true;
    });
  }

  /// Sent via authenticated, retryable mail. Validate against the original
  /// sender's timestamps, since delivery may take days. Never trust a peer
  /// to identify itself as the author of one of our outgoing messages.
  Future<bool> _receiveDeletion(Contact c, Map<String, dynamic> body) async {
    final id = body['id'], sent = body['sent'], at = body['at'];
    if (id is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{16}$').hasMatch(id) ||
        sent is! int ||
        at is! int ||
        sent <= 0 ||
        at < sent ||
        at - sent > Msg.deleteWindow.inMilliseconds) {
      return false;
    }
    final old = _deletions[c.id]?[(false, id)];
    if (old != null) return old.sent == sent;
    final target = (await messages(c.id)).where((x) => x.id == id).firstOrNull;
    if (target != null && (target.out || target.kind == 'call' || target.ts != sent)) return false;
    await _delete(c, _Deletion(id, false, sent, at, true, received: target != null), target);
    return true;
  }

  Future<void> _delete(Chat c, _Deletion d, Msg? target, {bool local = false}) async {
    final cid = c.id, all = await messages(c.id);
    if (local && !d.everyone && target?.canUnsend == true) {
      // The recipient can still complete this transfer. Keep only sealed
      // chunks and a byte count, never a second copy of the attachment key.
      _keepDelivery(cid, d.id, target!.media!.size);
      await _saveDeliveries();
    }
    (_deletions[cid] ??= {})[(d.out, d.id)] = d;
    d.cleaning = true;
    _historyRevision++;
    await _saveDeletions();
    if (c is Contact && d.out && d.everyone) {
      link.cancelMessage(cid, d.id);
      _outbox[cid]?.removeWhere((e) => e['id'] == d.id);
      if (_deliveryOnly[cid]?.containsKey(d.id) == true) await _finishDelivery(cid, d.id);
      await _queueDeletions(cid);
      await _saveOutbox();
    }
    await _erase(c, all, d, target);
    if (c is Contact && d.pending && !c.blocked) {
      final item = _outbox[cid]?.where((e) => e['id'] == d.receipt).firstOrNull;
      if (item != null) await _offer(cid, item);
    }
  }

  Future<void> _erase(Chat c, List<Msg> all, _Deletion d, Msg? target) async {
    final cid = c.id;
    var changed = false;
    if (target != null) {
      final incoming = all.reversed.where((m) => !m.out && (m.kind != 'news' || Groups.newsCounts(m)));
      if (!target.out && incoming.take(c.unread).contains(target)) c.unread--;
      target.st = 'deleted';
      all.remove(target);
      changed = true;
    }
    for (final m in all) {
      if (_cleanReply(cid, m)) changed = true;
    }
    if (changed) _emit('deleted', cid, d.id);
    // Keep the original path in the old encrypted log until the attempt has
    // finished. After a crash, cleaning is retried before chats are opened.
    if (target?.media != null) {
      if (!d.out || _deliveryOnly[cid]?[d.id] == null) {
        await _removeAttachment(cid, target!);
      } else if (inGallery(target!)) {
        await _removeGallery(target.location, target.media!.size);
      }
    }
    if (changed || c.lastTs == d.sent) await _rewriteChat(c, all);
    d.cleaning = false;
    await _saveDeletions();
  }

  Future<void> _rewriteChat(Chat c, List<Msg> all) async {
    _showLast(c, all.lastOrNull);
    c.waitingMedia = all.any((m) => !m.out && (m.st == 'waiting' || m.st == 'offered'));
    await store.writeLog(_logName(c.id), [
      for (final id in _withdrawn[c.id] ?? const <String>{}) {'cancel': id},
      for (final m in all) m.toJson(),
    ]);
    await _saveChat(c);
  }

  Future<void> _removeAttachment(String cid, Msg m) async {
    try {
      await mediaFiles.remove(cid, m.id, m.out);
    } on FileSystemException {
      this.log?.call('Could not remove a private attachment');
    }
    if (inGallery(m)) await _removeGallery(m.location, m.media!.size);
  }

  Future<void> _removeGallery(String location, int size) async {
    try {
      await deleteGallery?.call(location, size);
    } catch (_) {
      this.log?.call('Could not remove the original gallery item');
    }
  }

  void _keepDelivery(String cid, String id, int size) {
    // Only the frame offsets are needed to forward the already sealed data.
    (_deliveryOnly[cid] ??= {})[id] = Msg(
      id,
      true,
      0,
      '',
      'media',
      'sent',
      media: Attachment.describe(MediaKind.file, size),
    );
  }

  Future<void> _saveDeliveries() => store.writeDoc(
    'delivery-only',
    () => {
      for (final e in _deliveryOnly.entries)
        e.key: {for (final m in e.value.values) m.id: m.ts == 0 ? m.media!.size : m.toJson()},
    },
  );

  Future<Msg?> outgoingFile(String cid, String id) async =>
      (await messages(cid)).where((m) => m.out && m.id == id).firstOrNull ?? _deliveryOnly[cid]?[id];

  Future<void> _finishDelivery(String cid, String id) async {
    final m = _deliveryOnly[cid]?.remove(id);
    if (m == null) return;
    m.st = 'deleted';
    await _saveDeliveries();
    await _removeAttachment(cid, m);
  }

  // ---------------------------------------------------------------- clearing

  /// Empties a conversation on this phone, and only here: nobody is told. What
  /// did not arrive yet is still delivered, and what is written from now on
  /// shows up as always. The list of calls stays, and so does what is in the
  /// phone's own folders.
  Future<void> clearChat(String cid) async {
    if (chat(cid) == null) return;
    // A photo on its way to the gallery gets there first.
    await Future.wait([for (final m in await messages(cid)) ?_publishing[m]]);
    await _inTurn(cid, () async {
      final c = chat(cid);
      if (c == null || (c is Contact && c.groupOnly)) return;
      // The clock of another phone may be ahead of mine.
      final now = max(DateTime.now().millisecondsSinceEpoch, c.clearedAt + 1);
      await _clear(c, (await messages(cid)).fold(now, (t, m) => max(t, m.ts)));
    });
  }

  Future<void> _clear(Chat c, int until) async {
    final cid = c.id, all = await messages(cid);
    c
      ..clearedAt = until
      ..clearing = true;
    _historyRevision++;
    await _saveChat(c);
    final gone = {
      for (final m in all)
        if (m.ts <= until) m,
    };
    for (final m in gone) {
      final waits = m.out && !m.historyOnly && (m.st == 'pending' || m.st == 'sent');
      if (!waits || (m.kind != 'text' && m.media == null)) continue;
      // In a group others can hand it on, and only the file is needed here.
      // For a contact it may have to be sealed again: see [_sealAgain].
      if (c is Contact) {
        (_deliveryOnly[cid] ??= {})[m.id] = Msg.fromJson(m.toJson())..location = '';
      } else if (m.media != null) {
        _keepDelivery(cid, m.id, m.media!.size);
      }
    }
    await _saveDeliveries();
    if (_sessions[cid] case final session?) {
      // The same message can still come once more, by another way.
      final theirs = [
        for (final m in gone)
          if (!m.out && m.kind != 'call') m.id,
      ];
      session.unkept.addAll(theirs.skip(max(0, theirs.length - Ratchet.maxUnkept)));
      await _saveSessions();
    }
    if (gone.any((m) => m.kind == 'call')) await _saveCalls(); // it may have been read from here so far
    for (final m in gone) {
      m.st = 'deleted';
    }
    all.removeWhere(gone.contains);
    c.unread = min(c.unread, all.where((m) => !m.out && (m.kind != 'news' || Groups.newsCounts(m))).length);
    _showLast(c, all.lastOrNull);
    _emit('cleared', cid);
    // The log goes last: until then it says which files are left to remove.
    for (final m in gone) {
      if (m.media == null || (m.out && _deliveryOnly[cid]?[m.id] != null)) continue;
      try {
        await mediaFiles.remove(cid, m.id, m.out);
      } on FileSystemException {
        this.log?.call('Could not remove a private attachment');
      }
    }
    await _rewriteChat(c, all);
    c.clearing = false;
    await _saveChat(c);
  }
}
