import 'dart:async';
import 'dart:typed_data';

import 'bytes.dart';
import 'doorbell.dart';
import 'host.dart';
import 'times.dart';
import 'wire.dart';

/// Rings: short messages, signed and sealed to one contact. They go straight
/// to that phone when a way to it is open. This is how two phones agree on a
/// link; an offer or an answer of WebRTC's is about one kilobyte.
class Rings {
  final LinkHost host;
  final Wire wire;
  final LinkTimes t;

  /// A ring arrived, opened and checked: who sent it, what kind, what it says.
  Future<void> Function(String from, String type, Map<String, dynamic> m)? onRing;
  void Function(String msg)? log;

  late final _open = RingAssembler(host.identity.xSeed, host.identity.x, host.identity.ed);
  List<Uint8List> _listening = const [];
  final _work = <Future<void>>{};

  Rings(this.host, this.wire, this.t);

  /// Listens at my doorbells: they change every ten minutes. Earlier ones
  /// (from before I blocked someone) are heard as well, for contacts who do
  /// not have the new one yet.
  void roll() {
    final me = host.identity;
    final keys = [for (final bell in [me.bell, ...me.oldBells]) ...listenKeys(bell)];
    for (final k in _listening) {
      if (!keys.any((n) => bytesEqual(n, k))) wire.unlisten(k);
    }
    for (final k in keys) {
      wire.listen(k, (data) => _track(_onChunk(data)));
    }
    _listening = keys;
  }

  /// Rings being opened when the app stops still finish.
  Future<void> settle() => Future.wait(_work.toList());

  void _track(Future<void> work) {
    _work.add(work);
    work.whenComplete(() => _work.remove(work));
  }

  /// Opens a ring that came another way, in one go.
  Future<Ring?> open(List<Uint8List> chunks) async {
    if (chunks.length > 16) return null;
    final me = host.identity, all = RingAssembler(me.xSeed, me.x, me.ed);
    Ring? r;
    for (final c in chunks) {
      r = await all.add(c) ?? r;
    }
    return r;
  }

  Future<void> _onChunk(Uint8List data) async {
    final r = await _open.add(data);
    if (r == null) return;
    final from = b64(r.from);
    log?.call('ring ${r.type} from ${host.peer(from)?.name ?? from.substring(0, 6)}');
    try {
      await onRing?.call(from, r.type, r.msg);
    } catch (e) {
      log?.call('ring not understood: $e');
    }
  }

  Future<List<(String, Uint8List)>> build(LinkPeer c, String type, Map<String, dynamic> body) async {
    final me = host.identity;
    return buildRing(
      myEdSeed: me.edSeed,
      myEd: me.ed,
      toEd: c.ed,
      toX: c.x,
      msg: {
        't': type,
        if (c.token != null) ...await host.greeting(c.id),
        ...body,
      },
    );
  }

  /// Rings at every address known for a contact and at my home devices. True
  /// if any device took it.
  Future<bool> send(String id, String type, Map<String, dynamic> body) async {
    final c = host.peer(id);
    if (c == null) return false;
    final chunks = await build(c, type, body), key = doorbellKey(c.bell, doorbellEpoch());
    var ok = false;
    await Future.wait([
      for (final (vid, data) in chunks)
        Future.wait([
          for (final a in c.addrs) wire.put(a, key, vid, data),
          wire.leave(key, vid, data),
        ]).then((took) => ok |= took.contains(true)),
    ]);
    return ok;
  }

  /// Rings at one address where they answered a knock. Repeated twice within
  /// a second, unless they say they have it: one lost packet must not cost
  /// the whole attempt.
  Future<bool> sendTo(String id, String addr, String type, Map<String, dynamic> body) async {
    final c = host.peer(id);
    if (c == null) return false;
    final chunks = await build(c, type, body), key = doorbellKey(c.bell, doorbellEpoch());
    Future<bool> one(String vid, Uint8List data) async {
      final done = Completer<bool>();
      var left = 3;
      for (final wait in const [0, 0.35, 0.9]) {
        Timer(t.s(wait), () {
          if (done.isCompleted) return;
          wire.put(addr, key, vid, data).then((took) {
            left--;
            if (!done.isCompleted && (took || left == 0)) done.complete(took);
          });
        });
      }
      return done.future;
    }

    return (await Future.wait([for (final (vid, data) in chunks) one(vid, data)])).every((x) => x);
  }
}
