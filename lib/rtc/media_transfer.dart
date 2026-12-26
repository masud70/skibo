import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:skibo_link/skibo_link.dart';

import '../core/node.dart';

class _Download {
  /// The chat it is in: the contact's own, or a group's.
  String chat;
  Msg? message;
  int next = 0, end = 0, timeouts = 0;
  bool writing = false;
  Timer? timer;
  final parts = <int, Uint8List>{};
  _Download(this.chat);
}

/// Pull a small window at a time so a video cannot fill the WebRTC send
/// buffer or starve ordinary messages. Only a receiving phone with the
/// ratcheted description can start a download. Never ask a helper to carry it.
///
/// A file in a group comes from any member who has it: from its author, or
/// from someone who got it already. It is sealed the same way everywhere, so a
/// download that one phone began can go on with another.
class MediaTransfer extends ChangeNotifier {
  static const _window = 6;

  /// How many members of groups fetch files here at the same time. More would
  /// share one connection until each of them gives up.
  static const maxServed = 4;
  final SkiboNode node;

  /// One at a time from each contact.
  final _downloads = <String, _Download>{};
  final _serving = <String>{};
  final _progress = <Msg, double>{};

  /// Members who just fetched part of a group's file here.
  final _served = <String, DateTime>{};

  /// Whom not to ask for a file of a group, and until when: [gone] if they do
  /// not have it, and not just no time for me.
  final _lacks = <(String, String), ({DateTime until, bool gone})>{};

  /// Files their authors have no more.
  final _orphans = <String>{};
  Timer? _again;
  bool _disposed = false;

  MediaTransfer(this.node);

  double? progress(Msg m) => _progress[m];

  bool direct(String cid) {
    final s = node.link.status(cid);
    return s.phase == LinkPhase.active && s.kind != null && s.kind != PathKind.contact;
  }

  bool _isGroup(String chat) => node.groups.containsKey(chat);

  bool _allowed(String cid, [String? chat]) {
    final c = node.contacts[cid];
    if (_disposed || c == null || c.blocked || !direct(cid)) return false;
    if (chat == null || chat == cid) return c.known;
    final g = node.groups[chat];
    return g != null && g.active && g.has(cid);
  }

  bool _active(String cid, _Download d) =>
      _downloads[cid] == d &&
      (d.message == null ? !_disposed && direct(cid) : _allowed(cid, d.chat) && node.mayReceive(d.message!));

  void _update(Msg m, double? value) {
    if (_disposed || _progress[m] == value) return;
    if (value == null) {
      _progress.remove(m);
    } else {
      _progress[m] = value;
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _again?.cancel();
    for (final d in _downloads.values) {
      d.timer?.cancel();
    }
    _downloads.clear();
    super.dispose();
  }

  void linksChanged() {
    if (_disposed) return;
    for (final cid in {..._downloads.keys, ...node.link.links.online}) {
      refresh(cid);
    }
  }

  /// Whether something may be waiting for a download from here.
  bool _wants(String cid) =>
      (node.contacts[cid]?.waitingMedia == true && _allowed(cid)) ||
      node.groups.values.any((g) => g.waitingMedia && _allowed(cid, g.id));

  void _drop(String cid, _Download d) {
    d.timer?.cancel();
    if (_downloads[cid] == d) _downloads.remove(cid);
    if (d.message case final m?) _update(m, null);
  }

  void refresh(String cid) {
    if (_downloads[cid] case final d? when !_active(cid, d)) _drop(cid, d);
    if (_downloads.containsKey(cid) || !_wants(cid)) return;
    final d = _downloads[cid] = _Download(cid);
    unawaited(_start(cid, d));
  }

  bool _lacking(String cid, Msg m, {bool gone = false}) => switch (_lacks[(cid, m.id)]) {
    final l? => l.until.isAfter(DateTime.now()) && (l.gone || !gone),
    null => false,
  };

  /// Asks again when the first of them may have it.
  void _askAgain() {
    final now = DateTime.now();
    _lacks.removeWhere((_, l) => !l.until.isAfter(now));
    _again?.cancel();
    if (_lacks.isEmpty) return;
    final next = _lacks.values.map((l) => l.until).reduce((a, b) => a.isBefore(b) ? a : b);
    _again = Timer(next.difference(now) + node.link.t.s(.1), () {
      _askAgain();
      linksChanged();
    });
  }

  /// The next file to fetch from [cid]: of our own chat, or else of a group.
  Future<(String, Msg)?> _pick(String cid) async {
    if (_allowed(cid)) {
      final own = (await node.messages(cid)).where((m) => !m.out && m.media != null && node.mayReceive(m)).firstOrNull;
      if (own != null) return (cid, own);
    }
    final all = await node.wantedFrom(cid);
    bool free((String, Msg) w) =>
        _allowed(cid, w.$1) && !_lacking(cid, w.$2) && !_downloads.values.any((d) => d.message == w.$2);
    // What they sent themselves, they have.
    return all.where((w) => free(w) && node.authorOf(w.$1, w.$2) == cid).firstOrNull ?? all.where(free).firstOrNull;
  }

  Future<void> _start(String cid, _Download d) async {
    try {
      final pick = await _pick(cid);
      if (_downloads[cid] != d) return;
      if (pick == null) return _drop(cid, d);
      final m = pick.$2;
      d
        ..chat = pick.$1
        ..message = m;
      if (!_active(cid, d)) return refresh(cid);
      d.next = await node.mediaFiles.next(d.chat, m.id, m.media!);
      if (!_active(cid, d)) return refresh(cid);
      await _request(cid, d);
    } catch (_) {
      await _finish(cid, d, failed: true);
    }
  }

  Future<void> _finish(String cid, _Download d, {bool failed = false}) async {
    d.timer?.cancel();
    final m = d.message;
    if (m == null) return _drop(cid, d);
    if (!_active(cid, d)) return;
    try {
      await node.finishMedia(d.chat, m, failed: failed);
    } catch (_) {
      // Leave the durable request for the next connection if storage failed.
    } finally {
      if (_downloads[cid] == d) {
        _drop(cid, d);
        if (m.st != 'waiting') {
          _orphans.remove(m.id);
          refresh(cid);
        }
      }
    }
  }

  /// [cid] cannot help with this file for [secs]. In a group someone else may.
  Future<void> _pass(String cid, _Download d, num secs, {bool gone = false}) async {
    if (!_active(cid, d)) return;
    final m = d.message!, chat = d.chat;
    if (!_isGroup(chat)) return _finish(cid, d, failed: true);
    if (_lacks.length > 1000) _lacks.clear();
    _lacks[(cid, m.id)] = (until: DateTime.now().add(node.link.t.s(secs)), gone: gone);
    _askAgain();
    if (gone && node.authorOf(chat, m) == cid) _orphans.add(m.id);
    // Nobody left to ask right now.
    if (_orphans.contains(m.id) &&
        !node.link.links.online.any((o) => _allowed(o, chat) && !_lacking(o, m, gone: true))) {
      return _finish(cid, d, failed: true);
    }
    _drop(cid, d);
    linksChanged();
  }

  Future<void> _request(String cid, _Download d) async {
    if (!_active(cid, d)) return refresh(cid);
    final m = d.message!, count = m.media!.count;
    if (d.next == count) return _finish(cid, d);
    _update(m, d.next / count);
    d.end = min(count, d.next + _window);
    d.timer?.cancel();
    d.timer = Timer(const Duration(seconds: 15), () {
      if (!_active(cid, d)) return refresh(cid);
      if (++d.timeouts >= 3) {
        unawaited(_pass(cid, d, 120));
      } else {
        unawaited(_request(cid, d));
      }
    });
    node.link.sendData(cid, {'k': 'media-get', 'id': m.id, 'i': d.next, if (_isGroup(d.chat)) 'g': d.chat});
  }

  Future<void> handle(String cid, Map<String, dynamic> data) async {
    final id = data['id'], index = data['i'], gid = data['g'];
    if (id is! String || id.length != 16) return;
    if (data['k'] == 'media-get' && index is int) {
      final chat = gid is String ? gid : cid;
      return _allowed(cid, chat) ? _serve(cid, chat, id, index) : null;
    }
    final d = _downloads[cid];
    if (d == null || d.message?.id != id || !_active(cid, d)) return;
    if (data['k'] == 'media-missing') return _pass(cid, d, 60, gone: true);
    if (data['k'] == 'media-busy') return _pass(cid, d, 20);
    final a = d.message!.media!, text = data['d'];
    if (index is! int ||
        index < d.next ||
        index >= d.end ||
        d.parts.containsKey(index) ||
        text is! String ||
        text.length != (a.partSize(index) * 4 + 2) ~/ 3) {
      return;
    }
    try {
      d.parts[index] = unb64(text);
      if (d.writing) return;
      d.writing = true;
      while (_active(cid, d) && d.parts.containsKey(d.next)) {
        await node.appendMedia(d.chat, d.message!, d.next, d.parts[d.next]!);
        d.parts.remove(d.next++);
        d.timeouts = 0;
      }
      d.writing = false;
      if (_active(cid, d) && d.next == d.end) await _request(cid, d);
    } on FileSystemException {
      // No room here: nobody else can help with that.
      await _finish(cid, d, failed: true);
    } catch (_) {
      // Not what was sent. In a group the next one may have it right.
      await _pass(cid, d, 3600, gone: true);
    }
  }

  /// Whether [cid] can fetch from a group's file now.
  bool _turnFor(String cid) {
    _served.removeWhere((_, at) => !node.link.t.within(at, 20));
    if (_served.length >= maxServed && !_served.containsKey(cid)) return false;
    _served[cid] = DateTime.now();
    return true;
  }

  Future<void> _serve(String cid, String chat, String id, int start) async {
    if (!_serving.add(cid)) return;
    final group = _isGroup(chat);
    void say(String what) => node.link.sendData(cid, {'k': what, 'id': id});
    try {
      final m = group ? await node.groupFile(chat, id, cid) : await node.outgoingFile(cid, id);
      final a = m?.media;
      if (!_allowed(cid, chat)) return;
      if (m == null ||
          a == null ||
          m.st == 'unavailable' ||
          m.st == 'cancelled' ||
          m.st == 'deleted' ||
          (!group && node.inGallery(m))) {
        return say('media-missing');
      }
      if (start < 0 || start >= a.count) return;
      // What someone else sent does not use up much of my mobile data.
      final dear = group && !m.out && !node.link.links.onWifi && a.size >= ReceiveRule.threshold;
      if (dear || (group && !_turnFor(cid))) return say('media-busy');
      final end = min(start + _window, a.count);
      final bytes = await node.mediaFiles.window(chat, id, a, start, end, out: m.out);
      for (var i = start; i < end; i++) {
        if (!_allowed(cid, chat) || m.st == 'cancelled' || m.st == 'deleted') return;
        final offset = a.offset(i) - a.offset(start);
        final part = Uint8List.sublistView(bytes, offset, offset + a.partSize(i));
        if (!node.link.sendData(cid, {'k': 'media-part', 'id': id, 'i': i, 'd': b64(part)})) return;
      }
      if (group && end == a.count) _served.remove(cid);
      if (!group && (m.st == 'pending' || m.st == 'sent')) _update(m, end / a.count);
    } catch (_) {
      if (_allowed(cid, chat)) say('media-missing');
    } finally {
      _serving.remove(cid);
    }
  }

  /// Something changed in this chat.
  void statusChanged(String chat) {
    _progress.removeWhere((m, _) => m.out && m.st != 'pending' && m.st != 'sent');
    if (!_isGroup(chat)) return refresh(chat);
    if (node.groups[chat]!.waitingMedia || _downloads.values.any((d) => d.chat == chat)) linksChanged();
  }

  /// Tapped again: whoever could not help before is asked once more.
  void retry(Msg m) {
    _lacks.removeWhere((k, _) => k.$2 == m.id);
    _orphans.remove(m.id);
    linksChanged();
  }
}
