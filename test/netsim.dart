// A pretend internet for tests. Skibo's real DHT and node code runs on top;
// only the packets' journey is simulated, with the filtering that real home
// routers and mobile networks do.
import 'dart:async';
import 'dart:io';

import 'package:skibo/core/dht.dart';

const kPort = 47801;

enum V6 { none, open, replies } // no IPv6 / lets anything in / lets in replies only
enum V4 { none, public, nat, carrierNat }

class SimNetwork {
  final String name;
  final String? v6Prefix; // e.g. '2001:db8:1::'
  final V6 v6;
  final V4 v4;
  final String? v4Prefix; // private (or, for public, real) prefix, e.g. '10.1.0.'
  final String? v4Public; // the router's public address (nat, carrierNat)

  SimNetwork(this.name, {this.v6Prefix, this.v6 = V6.none, this.v4 = V4.none, this.v4Prefix, this.v4Public});

  /// A home router: IPv6 replies only, IPv4 NAT that keeps one public port
  /// per phone (endpoint-independent), and lets in only replies.
  factory SimNetwork.home(String name, int n, {bool ipv6 = true}) => SimNetwork(name,
      v6Prefix: ipv6 ? '2001:db8:$n::' : null, v6: ipv6 ? V6.replies : V6.none,
      v4: V4.nat, v4Prefix: '10.$n.0.', v4Public: '203.0.113.$n');

  /// A mobile network. [ipv6] says whether it lets incoming IPv6 in. Its
  /// IPv4 is carrier NAT that picks a new public port per destination.
  factory SimNetwork.mobile(String name, int n, {V6 ipv6 = V6.open}) => SimNetwork(name,
      v6Prefix: ipv6 == V6.none ? null : '2001:db8:${100 + n}::', v6: ipv6,
      v4: V4.carrierNat, v4Prefix: '100.64.$n.', v4Public: '198.51.100.$n');

  /// A device anyone can reach (e.g. a computer with its port opened).
  factory SimNetwork.public(String name, int n) => SimNetwork(name,
      v6Prefix: '2001:db8:${200 + n}::', v6: V6.open, v4: V4.public, v4Prefix: '192.0.2.');

  // --- state of the router or firewall
  final _flows = <String, DateTime>{}; // IPv6 'inside|outside' -> last packet out
  final _maps = <String, int>{}; // NAT: inside (and, for carrier NAT, destination) -> public port
  final _rev = <int, String>{}; // public port -> inside ip
  final _filter = <String, DateTime>{}; // 'publicPort|remote' -> last packet out
  var _nextPort = 40000;

  static const idle = Duration(seconds: 120);
  bool _fresh(DateTime? t) => t != null && DateTime.now().difference(t) < idle;

  void _out6(String inside, String outside) => _flows['$inside|$outside'] = DateTime.now();
  bool _in6(String inside, String outside) => v6 == V6.open || _fresh(_flows['$inside|$outside']);

  int _out4(String insideIp, String remote) {
    final key = v4 == V4.carrierNat ? '$insideIp|$remote' : insideIp;
    final port = _maps[key] ??= (v4 == V4.nat && !_rev.containsKey(kPort)) ? kPort : _nextPort++;
    _rev[port] = insideIp;
    _filter['$port|$remote'] = DateTime.now();
    return port;
  }

  String? _in4(int port, String remote) => _fresh(_filter['$port|$remote']) ? _rev[port] : null;
}

class SimHost {
  final String name;
  final int n; // the host part of every address it gets
  SimNetwork net; // where it is now (Wi-Fi, or mobile data)
  SimNetwork? mobile; // its mobile data, kept up in the background
  Dht? dht;
  SimHost(this.name, this.n, this.net, {this.mobile});

  String? v6On(SimNetwork x) => x.v6Prefix == null ? null : '${x.v6Prefix}$n';
  String? v4On(SimNetwork x) => x.v4Prefix == null ? null : '${x.v4Prefix}$n';

  /// What the phone sees as its own addresses, as Skibo lists them.
  Map<String, List<String>> interfaces() {
    String v6(String a) => '[${InternetAddress(a).address}]:$kPort';
    final now = [if (v6On(net) != null) v6(v6On(net)!), if (v4On(net) != null) '${v4On(net)}:$kPort'];
    final m = mobile;
    return {
      net == m ? 'rmnet0' : 'wlan0': now,
      if (m != null && m != net && v6On(m) != null) 'rmnet0': [v6(v6On(m)!)],
    };
  }
}

class SimNet {
  final hosts = <SimHost>[];
  final networks = <SimNetwork>[];
  int delivered = 0, dropped = 0;

  void add(SimHost h, Dht d) {
    hosts.add(h);
    for (final x in [h.net, h.mobile]) {
      if (x != null && !networks.contains(x)) networks.add(x);
    }
    h.dht = d;
    d.debugInterfaces = h.interfaces();
    d.debugSend = (ip, port, data) => _route(h, ip, port, data);
  }

  /// The host moves to another network (leaves the Wi-Fi, say).
  void move(SimHost h, SimNetwork to) {
    if (!networks.contains(to)) networks.add(to);
    h.net = to;
    h.dht?.debugInterfaces = h.interfaces();
  }

  void _deliver(SimHost to, String ip, int port, List<int> data) {
    delivered++;
    Timer.run(() => to.dht?.debugReceive(InternetAddress(ip), port, data));
  }

  void _route(SimHost h, InternetAddress dst, int dport, List<int> data) {
    final from = h.net;
    final d = dst.address;
    if (dst.type == InternetAddressType.IPv6) {
      final src = h.v6On(from);
      if (src == null) return _drop(); // no IPv6 here
      final s = InternetAddress(src).address;
      for (final t in hosts) {
        // Only on its current network: a phone on Wi-Fi lists its mobile
        // address too, but nothing sent there reaches it (seen on a real
        // phone), and it may not keep that address once it leaves the Wi-Fi.
        final tn = t.net;
        if (t.v6On(tn) == null || InternetAddress(t.v6On(tn)!).address != d) continue;
        if (tn == from) return _deliver(t, s, kPort, data); // same network
        if (from.v6 == V6.replies) from._out6('$s:$kPort', '$d:$dport');
        if (tn.v6 == V6.none || !tn._in6('$d:$dport', '$s:$kPort')) return _drop();
        return _deliver(t, s, kPort, data);
      }
      return _drop();
    }
    final priv = h.v4On(from);
    if (priv == null) return _drop();
    // Same private network?
    if (from.v4 != V4.public) {
      for (final t in hosts) {
        if (t.net == from && t.v4On(from) == d) return _deliver(t, priv, kPort, data);
      }
    }
    // Out through the router.
    final String sip;
    final int sport;
    if (from.v4 == V4.public) {
      sip = priv;
      sport = kPort;
    } else {
      sip = from.v4Public!;
      sport = from._out4(priv, '$d:$dport');
    }
    for (final tn in networks) {
      if (tn.v4 == V4.public) {
        for (final t in hosts) {
          if (t.net == tn && t.v4On(tn) == d && dport == kPort) return _deliver(t, sip, sport, data);
        }
      } else if (tn.v4Public == d) {
        final inside = tn._in4(dport, '$sip:$sport');
        if (inside == null) return _drop();
        for (final t in hosts) {
          if (t.net == tn && t.v4On(tn) == inside) return _deliver(t, sip, sport, data);
        }
      }
    }
    _drop();
  }

  void _drop() => dropped++;
}
