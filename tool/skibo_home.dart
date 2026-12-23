// Skibo home device: an always-on Skibo device you run on your own computer.
//
//   dart run tool/skibo_home.dart [port] [-v]
//
// It holds no account and no messages. It keeps rings (sealed, a kilobyte or
// two) for two minutes, so that your phones find each other after a move even
// where the public phone book does not work, and tells them the address they
// are seen at. Add its address on each phone under Network → Home devices.
import 'dart:async';
import 'dart:io';

import 'package:skibo_link/core.dart';

Future<void> main(List<String> args) async {
  final door = Door(preferredPort: args.isNotEmpty && args.first != '-v' ? int.parse(args.first) : 47801);
  final wire = Wire(door, keeps: true)..verbose = args.contains('-v');
  door.log = wire.log = (m) => stdout.writeln('  $m');
  await door.open();
  wire.start();
  stdout.writeln('Skibo home device on UDP port ${door.port}');
  stdout.writeln('Add one of these in Skibo → Network → Home devices:');
  for (final a in await door.localAddrs()) {
    stdout.writeln('  $a');
  }
  stdout.writeln("From an Android emulator, use this computer's LAN address above, not 10.0.2.2.");
  var last = -1;
  Timer.periodic(const Duration(seconds: 10), (_) {
    final n = wire.phones;
    if (n != last) stdout.writeln('${DateTime.now().toIso8601String().substring(11, 19)}  $n phone(s)');
    last = n;
  });
  ProcessSignal.sigint.watch().listen((_) {
    wire.stop();
    door.close();
    exit(0);
  });
}
