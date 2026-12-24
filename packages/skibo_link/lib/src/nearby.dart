import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'bytes.dart';
import 'crypto.dart';
import 'door.dart';
import 'doorbell.dart';
import 'host.dart';
import 'times.dart';

/// Contacts on the same Wi-Fi, found even without any internet.
///
/// Each phone calls out to all others on its network now and then. The call
/// holds a mark made from its doorbell secret, which changes every ten
/// minutes: contacts know who it is, everyone else sees a random number.
class Nearby {
  static const group = '239.255.77.77', port = 47777;
  final LinkHost host;
  final Door door;
  final LinkTimes t;
  RawDatagramSocket? _sock;
  Timer? _tick;
  int _joins = 0, _heard = 0, _skip = 0;
  bool _stopped = true;

  /// A contact called; this is where they are.
  void Function(String id, InternetAddress ip, int port)? onContact;
  void Function(String msg)? log;

  Nearby(this.host, this.door, this.t);

  Future<void> start() async {
    _stopped = false;
    _tick = Timer.periodic(t.s(60), (_) => _sock == null ? unawaited(join()) : _callAgain());
    await join();
  }

  void stop() {
    _stopped = true;
    _tick?.cancel();
    _sock?.close();
    _sock = null;
  }

  /// Listens on the network the phone is on now, and calls out. To be done
  /// again after every change: the system ties it to one network.
  Future<void> join() async {
    if (_stopped) return;
    final turn = ++_joins;
    _sock?.close();
    _sock = null;
    RawDatagramSocket? s;
    try {
      s = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        port,
        reuseAddress: true,
        reusePort: !Platform.isAndroid,
      );
      if (_stopped || turn != _joins) return s.close();
      s
        ..multicastLoopback = true
        ..joinMulticast(InternetAddress(group))
        ..listen(
          (e) {
            if (e != RawSocketEvent.read) return;
            for (var d = _sock?.receive(); d != null; d = _sock?.receive()) {
              hear(d.data, d.address);
            }
          },
          onError: (Object e) {
            log?.call('the local network is gone: $e');
            s?.close();
          },
          onDone: () {
            if (_sock == s) _sock = null;
          },
        );
      _sock = s;
      _call();
    } catch (e) {
      s?.close();
      log?.call('cannot listen on the local network: $e');
    }
  }

  static String _mark(Uint8List bell, int epoch) =>
      b64(Crypto.sha256(concat([utf8b('skibo/lan/v2'), bell, u64be(epoch)])).sublist(0, 12));

  /// My call.
  Uint8List get packet =>
      utf8b(jsonEncode({'skibo': 2, 'b': _mark(host.identity.bell, doorbellEpoch()), 'port': door.port}));

  void _call() {
    try {
      _sock?.send(packet, InternetAddress(group), port);
    } catch (_) {}
  }

  /// In a crowd (an office, a stadium) everyone calls less often, so that
  /// the network stays quiet.
  void _callAgain() {
    if (_skip-- > 0) return;
    _skip = _heard ~/ 10;
    _heard = 0;
    _call();
  }

  Map<String, String> _names = const {};
  int? _for;

  void hear(Uint8List data, InternetAddress from) {
    final Object? m;
    try {
      m = jsonDecode(utf8.decode(data));
    } catch (_) {
      return;
    }
    if (m is! Map || m['skibo'] != 2) return;
    _heard++;
    final e = doorbellEpoch(),
        peers = [
          for (final p in host.peers)
            if (!p.blocked) p,
        ];
    final now = Object.hash(e, Object.hashAll([for (final p in peers) identityHashCode(p.bell)]));
    if (_for != now) {
      _for = now;
      _names = {
        for (final p in peers)
          for (final x in [e - 1, e, e + 1]) _mark(p.bell, x): p.id,
      };
    }
    final id = _names[m['b']], at = m['port'];
    if (id != null && at is int && at > 1023 && at < 65536) onContact?.call(id, from, at);
  }
}
