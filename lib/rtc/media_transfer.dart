import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:skibo_link/skibo_link.dart';

import '../core/node.dart';

class _Download {
  Msg? message;
  int next = 0, end = 0, timeouts = 0;
  bool writing = false;
  Timer? timer;
  final parts = <int, Uint8List>{};
}

/// Pull a small window at a time so a video cannot fill the WebRTC send
/// buffer or starve ordinary messages. Only a receiving phone with the
/// ratcheted description can start a download. Never ask a helper to carry it.
class MediaTransfer extends ChangeNotifier {
  static const _window = 6;
  final SkiboNode node;
  final _downloads = <String, _Download>{};
  final _serving = <String>{};
  final _progress = <Msg, double>{};
  bool _disposed = false;

  MediaTransfer(this.node);

  double? progress(Msg m) => _progress[m];

  bool direct(String cid) {
    final s = node.link.status(cid);
    return s.phase == LinkPhase.active && s.kind != null && s.kind != PathKind.contact;
  }

  bool _allowed(String cid) {
    final c = node.contacts[cid];
    return !_disposed && c != null && c.known && !c.blocked && direct(cid);
  }

  bool _active(String cid, _Download d) =>
      _downloads[cid] == d && _allowed(cid) && (d.message == null || node.mayReceive(d.message!));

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
    for (final d in _downloads.values) {
      d.timer?.cancel();
    }
    _downloads.clear();
    super.dispose();
  }

  void linksChanged() {
    for (final cid in {..._downloads.keys, ...node.link.links.online}) {
      refresh(cid);
    }
  }

  void refresh(String cid) {
    final current = _downloads[cid]?.message;
    if (node.contacts[cid]?.waitingMedia != true || !_allowed(cid) || (current != null && !node.mayReceive(current))) {
      final d = _downloads.remove(cid);
      d?.timer?.cancel();
      if (d?.message case final m?) _update(m, null);
      if (current == null || !_allowed(cid) || node.contacts[cid]?.waitingMedia != true) return;
    }
    if (_downloads.containsKey(cid)) return;
    final d = _downloads[cid] = _Download();
    unawaited(_start(cid, d));
  }

  Future<void> _start(String cid, _Download d) async {
    try {
      final all = await node.messages(cid);
      final m = d.message = all.where((m) => !m.out && m.media != null && node.mayReceive(m)).firstOrNull;
      if (!_active(cid, d)) return refresh(cid);
      if (m == null) {
        _downloads.remove(cid);
        return;
      }
      d.next = await node.mediaFiles.next(cid, m.id, m.media!);
      if (!_active(cid, d)) return refresh(cid);
      await _request(cid, d);
    } catch (_) {
      await _finish(cid, d, failed: true);
    }
  }

  Future<void> _finish(String cid, _Download d, {bool failed = false}) async {
    d.timer?.cancel();
    final m = d.message;
    if (!_active(cid, d) || m == null) return;
    try {
      await node.finishMedia(cid, m, failed: failed);
    } catch (_) {
      // Leave the durable request for the next connection if storage failed.
    } finally {
      if (_downloads[cid] == d) {
        _downloads.remove(cid);
        _update(m, null);
        if (m.st != 'waiting') refresh(cid);
      }
    }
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
        unawaited(_finish(cid, d, failed: true));
      } else {
        unawaited(_request(cid, d));
      }
    });
    node.link.sendData(cid, {'k': 'media-get', 'id': m.id, 'i': d.next});
  }

  Future<void> handle(String cid, Map<String, dynamic> data) async {
    final id = data['id'], index = data['i'];
    if (id is! String || id.length != 16 || !_allowed(cid)) return;
    if (data['k'] == 'media-get' && index is int) return _serve(cid, id, index);
    final d = _downloads[cid];
    if (d == null || d.message?.id != id) return;
    if (data['k'] == 'media-missing') return _finish(cid, d, failed: true);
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
        await node.appendMedia(cid, d.message!, d.next, d.parts[d.next]!);
        d.parts.remove(d.next++);
        d.timeouts = 0;
      }
      d.writing = false;
      if (_active(cid, d) && d.next == d.end) await _request(cid, d);
    } catch (_) {
      await _finish(cid, d, failed: true);
    }
  }

  Future<void> _serve(String cid, String id, int start) async {
    if (!_serving.add(cid)) return;
    try {
      final m = await node.outgoingFile(cid, id);
      final a = m?.media;
      if (!_allowed(cid)) return;
      if (m == null ||
          a == null ||
          m.st == 'unavailable' ||
          m.st == 'cancelled' ||
          m.st == 'deleted' ||
          node.inGallery(m)) {
        node.link.sendData(cid, {'k': 'media-missing', 'id': id});
        return;
      }
      if (start < 0 || start >= a.count) return;
      final end = min(start + _window, a.count);
      final bytes = await node.mediaFiles.window(cid, id, a, start, end);
      for (var i = start; i < end; i++) {
        if (!_allowed(cid) || m.st == 'cancelled' || m.st == 'deleted') return;
        final offset = a.offset(i) - a.offset(start);
        final part = Uint8List.sublistView(bytes, offset, offset + a.partSize(i));
        if (!node.link.sendData(cid, {'k': 'media-part', 'id': id, 'i': i, 'd': b64(part)})) return;
      }
      if (m.st == 'pending' || m.st == 'sent') _update(m, end / a.count);
    } catch (_) {
      if (_allowed(cid)) node.link.sendData(cid, {'k': 'media-missing', 'id': id});
    } finally {
      _serving.remove(cid);
    }
  }

  void statusChanged(String cid) {
    _progress.removeWhere((m, _) => m.out && m.st != 'pending' && m.st != 'sent');
    refresh(cid);
  }
}
