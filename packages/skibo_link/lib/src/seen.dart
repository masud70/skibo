import 'dart:io';

import 'door.dart';
import 'times.dart';

/// How the internet sees this phone's door.
///
/// A phone does not know its public IPv4 address; others tell it, in every
/// answer. If several of them see the same port, contacts can use it too. If
/// each sees another port, the network is strict: it hands out a new one for
/// every destination, and only the neighbourhood of ports is known.
class SeenAs {
  final LinkTimes t;
  final _all = <String, (InternetAddress, int, DateTime)>{};
  SeenAs(this.t);
  (InternetAddress, bool, List<int>)? _confirmed;
  DateTime? _confirmedAt;

  void add(InternetAddress by, InternetAddress ip, int port) {
    if (ip.type != InternetAddressType.IPv4 || isPrivateAddress(ip) || !Door.sendable(ip)) return;
    if (port < 1024 || port > 65535) return;
    // One vote per observer, even if it answers much more often than others.
    _all.remove(by.address);
    _all[by.address] = (ip, port, DateTime.now());
    if (_all.length > 60) _all.remove(_all.keys.first);
  }

  /// A new network: nothing seen before counts.
  void clear() {
    _all.clear();
    _confirmed = null;
    _confirmedAt = null;
  }

  // Use the newest observations with a quorum. A single slow or faulty
  // observer must not make an ordinary mapping appear destination-dependent.
  (InternetAddress?, bool, List<int>) get mapping {
    final recent = _all.values.where((o) => t.within(o.$3, 180)).toList();
    // Idle phones may hear only a couple of observers in three minutes.
    // Do not reclassify a known strict mapping on a single answer.
    final confirmed = _confirmed;
    if (recent.length < 3 && confirmed != null && t.within(_confirmedAt, 600)) {
      return (confirmed.$1, confirmed.$2, confirmed.$2 ? const <int>[] : confirmed.$3);
    }
    if (recent.isEmpty) return (null, false, const []);
    final fresh = recent.where((o) => recent.last.$3.difference(o.$3) <= t.s(12)).toList();
    final voters = fresh.length >= 4 ? fresh : recent;
    final addresses = <InternetAddress, int>{};
    for (final o in voters) {
      addresses[o.$1] = (addresses[o.$1] ?? 0) + 1;
    }
    final winner = addresses.entries.reduce((a, b) => b.value > a.value ? b : a);
    if (winner.value * 2 <= voters.length) return (null, false, const []);
    final ports = <int, int>{};
    for (final o in voters) {
      if (o.$1 == winner.key) ports[o.$2] = (ports[o.$2] ?? 0) + 1;
    }
    final port = ports.entries.reduce((a, b) => b.value > a.value ? b : a);
    final strict = port.value * 2 <= winner.value;
    final last = <int>{
      for (final o in voters.reversed)
        if (o.$1 == winner.key) o.$2,
    };
    final result = (winner.key, strict, strict ? last.take(8).toList().reversed.toList() : [port.key]);
    if (winner.value >= 3) {
      _confirmed = result;
      _confirmedAt = recent.last.$3;
    }
    return result;
  }

  InternetAddress? get ip => mapping.$1;
  bool get strict => mapping.$2;
  List<int> get ports => mapping.$3;
}
