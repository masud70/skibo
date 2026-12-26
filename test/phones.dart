// Whole phones for tests: Skibo's engine, its links and what it does with
// them, on the pretend internet of packages/skibo_link. Only the screen, the
// packets' journey and WebRTC are missing.
import 'dart:io';

import 'package:skibo/core/node.dart';
import 'package:skibo/core/store.dart';
import 'package:skibo/rtc/rtc.dart';
import 'package:skibo_link/skibo_link.dart';

import '../packages/skibo_link/test/fake_rtc.dart';
import '../packages/skibo_link/test/sim.dart';
import '../packages/skibo_link/test/support.dart';

export '../packages/skibo_link/test/sim.dart' show Host, Net, V4, V6, kPort;
export '../packages/skibo_link/test/support.dart' show crowd, ms, until;

class Phones {
  /// Ten times as fast as the real clock. All phones share one processor here,
  /// so many of them need more time than that.
  final double scale;
  final Sim sim;
  final Directory dir;
  final all = <Phone>[];
  Phones._(this.dir, int members, this.scale) : sim = Sim(LinkTimes(scale))..members(members);

  static Future<Phones> create({int members = 60, double scale = 0.1}) async =>
      Phones._(await Directory.systemTemp.createTemp('skibo-phones'), members, scale);

  /// A new phone of [name], set up and on this network.
  Future<Phone> phone(String name, Net net, {bool wifi = true}) async {
    final p = Phone(this, name, Host(name, 5 + all.length, net), wifi: wifi);
    all.add(p);
    await p.on();
    return p;
  }

  /// [b] adds [a] from the invite [a] made, and [a] accepts.
  Future<void> meet(Phone a, Phone b) async {
    await b.node.addFromInvite(await a.node.inviteLink());
    await until(() => a.knows(b) && !b.node.isUnconfirmed(a.id), what: '${a.name} and ${b.name} to meet', ms: 8000);
    await a.node.accept(b.id);
  }

  Future<void> close() async {
    for (final p in all) {
      if (p.isOn) await p.off();
    }
    // Something that was under way when they were turned off may still write.
    await ms(200);
    for (final p in all) {
      await p.node.store.settle();
    }
    await dir.delete(recursive: true);
  }

  /// What the phones logged, in order: for a test that failed.
  String get log => ([
    for (final p in all) ...p.log,
  ]..sort((a, b) => int.parse(a.split(' ').first) - int.parse(b.split(' ').first))).join('\n');
}

class Phone {
  final Phones w;
  final String name;
  final Host at;
  bool wifi;
  Vault vault = MemoryVault();
  late SkiboNode node;
  late Rtc rtc;
  bool isOn = false;
  final log = <String>[], events = <String>[];
  static final _clock = Stopwatch()..start();
  Phone(this.w, this.name, this.at, {this.wifi = true});

  String get id => node.me!.id;
  bool knows(Phone o) => node.contacts.containsKey(o.id);
  LinkStatus status(Phone o) => rtc.status(o.id);
  bool linkedTo(Phone o) => status(o).phase == LinkPhase.active;

  /// Turns the phone on; what it kept is still there. [archive]: it is a new
  /// phone, set up from this backup.
  Future<void> on({Map<String, dynamic>? archive}) async {
    if (archive != null) {
      vault = MemoryVault();
      _folder++;
    }
    node = SkiboNode(
      Store(Directory('${w.dir.path}/$name-$_folder')),
      vault,
      port: 0,
      lan: false,
      scale: w.scale,
      members: w.sim.starters,
      createPeer: (config) async => FakePeer(at, w.sim.t, config),
    )..log = (m) => log.add('${_clock.elapsedMilliseconds} $name: $m');
    node.receiveRule = ReceiveRule.small; // Simulate allowing attachments below 5 MB.
    node.link.helpContacts = true; // Simulate consenting helpers.
    w.sim.hosts.remove(at);
    w.sim.add(at, node.link.door);
    await node.load();
    if (archive != null) await node.importArchive(archive);
    if (!node.hasIdentity) await node.createIdentity(name);
    node.events.listen((e) => events.add(e.type));
    await node.link.setNetwork(LinkNetwork(wifi: wifi));
    await node.start();
    rtc = Rtc(node)..start();
    isOn = true;
  }

  var _folder = 0;

  Future<void> off() async {
    isOn = false;
    rtc.dispose();
    await node.stop();
  }

  /// Goes to another network.
  Future<void> move(Net to, {bool wifi = true}) async {
    this.wifi = wifi;
    w.sim.move(at, to);
    await node.link.setNetwork(LinkNetwork(wifi: wifi), changed: true);
  }

  /// What the chat with someone shows: whose it is, the words, and how far it got.
  Future<List<String>> chat(Phone o) async => [
    for (final m in await node.messages(o.id)) '${m.out ? 'me' : 'they'}: ${m.text}${m.out ? ' (${m.st})' : ''}',
  ];

  Future<void> state(Phone to, Msg m, String st, {int ms = 6000}) async {
    try {
      await until(() => m.st == st, ms: ms);
    } catch (_) {
      throw StateError('"${m.text}" from $name to ${to.name} is ${m.st}, not $st');
    }
  }
}
