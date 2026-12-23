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
  final _all = <(InternetAddress ip, int port, String by, DateTime at)>[];
  SeenAs(this.t);

  void add(InternetAddress by, InternetAddress ip, int port) {
    if (ip.type != InternetAddressType.IPv4 || isPrivateAddress(ip) || !Door.sendable(ip)) return;
    _all.add((ip, port, by.address, DateTime.now()));
    if (_all.length > 60) _all.removeRange(0, 20);
  }

  /// A new network: nothing seen before counts.
  void clear() => _all.clear();

  Iterable<(InternetAddress, int, String, DateTime)> _recent(num seconds) =>
      _all.where((o) => t.within(o.$4, seconds));

  /// The public IPv4 address, or null if nobody has told us.
  InternetAddress? get ip {
    final n = <InternetAddress, int>{};
    for (final o in _recent(180)) {
      n[o.$1] = (n[o.$1] ?? 0) + 1;
    }
    return n.isEmpty ? null : n.entries.reduce((a, b) => b.value > a.value ? b : a).key;
  }

  /// Several observers at about the same time saw different ports.
  bool get strict {
    final by = <String, int>{};
    DateTime? last;
    for (final o in _all.reversed) {
      last ??= o.$4;
      if (last.difference(o.$4) > t.s(12)) break;
      by.putIfAbsent(o.$3, () => o.$2);
    }
    return by.values.toSet().length > 1;
  }

  /// The port, or on a strict network the last few, oldest first.
  List<int> get ports {
    final a = ip;
    if (a == null) return const [];
    final mine = [for (final o in _recent(180)) if (o.$1 == a) o.$2];
    if (!strict) return mine.isEmpty ? const [] : [mine.last];
    final last = <int>{...mine.reversed.take(8)};
    return last.toList().reversed.toList();
  }

  /// Which ports it was given since [at].
  List<int> since(DateTime at) => [for (final o in _all) if (!o.$4.isBefore(at)) o.$2];
}
