// Skibo home device: an always-on Skibo node you run on your own computer.
//
//   dart run tool/skibo_home.dart [port] [-v]
//
// It holds no account and no messages. It joins the Skibo network as one more
// peer: it stores rings for a couple of minutes, answers STUN so phones can
// learn their public address, and gives your phones a peer that is always
// there. Add its address in Skibo under Network → Your devices.
import 'dart:async';
import 'dart:io';

import 'package:skibo/core/dht.dart';

Future<void> main(List<String> args) async {
  final port = args.isNotEmpty && args.first != '-v' ? int.parse(args.first) : 47801;
  final dht = Dht(preferredPort: port)
    ..log = ((m) => stdout.writeln('  $m'))
    ..verbose = args.contains('-v');
  await dht.start();
  final addrs = await dht.localAddrs();
  stdout.writeln('Skibo home device on UDP port ${dht.port}');
  stdout.writeln('Add one of these in Skibo → Network → Your devices:');
  for (final a in addrs) {
    stdout.writeln('  $a');
  }
  stdout.writeln("From an Android emulator, use this computer's LAN address above, not 10.0.2.2.");
  var last = -1;
  Timer.periodic(const Duration(seconds: 10), (_) {
    final n = dht.peers.length;
    if (n != last) stdout.writeln('${DateTime.now().toIso8601String().substring(11, 19)}  $n peer(s)');
    last = n;
  });
  ProcessSignal.sigint.watch().listen((_) async {
    await dht.stop();
    exit(0);
  });
}
