import 'dart:async';
import 'dart:typed_data';

import 'package:skibo_link/skibo_link.dart';

import 'fake_rtc.dart';
import 'sim.dart';
import 'support.dart';

/// Phones with the whole protocol, on a pretend internet.
class World {
  final Sim sim;
  final phones = <Phone>[];
  final double scale;
  World({this.scale = 0.1, int members = 60}) : sim = Sim(LinkTimes(scale))..members(members);

  Future<Phone> phone(String name, Net net) async {
    final p = Phone(this, await TestHost.create(name), Host(name, 5 + phones.length, net));
    phones.add(p);
    sim.add(p.at, p.link.door);
    return p;
  }

  /// All of them have each other as contacts.
  void friends(List<Phone> all) {
    for (final a in all) {
      for (final b in all) {
        if (a != b) a.host.meet(b.host);
      }
    }
  }

  Future<void> close() async {
    for (final p in phones) {
      await p.link.stop();
    }
  }
}

/// Google Drive: files by ID, reachable from everywhere.
class FakeDrive implements LinkDrive {
  static final files = <String, Uint8List>{};
  bool down = false;
  int writes = 0, reads = 0;

  @override
  Future<String> create(String name, Uint8List data) async {
    if (down) throw StateError('no way to Drive');
    final id = 'file_${newId(18)}';
    files[id] = data;
    return id;
  }

  @override
  Future<bool> update(String id, Uint8List data) async {
    if (down) throw StateError('no way to Drive');
    if (!files.containsKey(id)) return false;
    writes++;
    files[id] = data;
    return true;
  }

  @override
  Future<Uint8List?> read(String id) async {
    if (down) throw StateError('no way to Drive');
    reads++;
    return files[id];
  }

  @override
  Future<void> remove(String id) async {
    if (down) throw StateError('no way to Drive');
    files.remove(id);
  }
}

class Phone {
  final World w;
  final TestHost host;
  final Host at;
  late final SkiboLink link = SkiboLink(
    host,
    port: 0,
    lan: false,
    scale: w.scale,
    members: w.sim.starters,
    createPeer: (config) async => FakePeer(at, w.sim.t, config),
  );
  final got = <(String, String, Map<String, dynamic>)>[], sent = <String>[], delivered = <String>[];
  final data = <Map<String, dynamic>>[], log = <String>[];

  /// Rings of the app's own that arrived.
  final rung = <(String, Map<String, dynamic>)>[];

  /// Calls that are over: with whom, whether they were mine, and the result.
  final called = <(String, bool, String)>[];

  /// The same for calls of a whole group.
  final ended = <RoomEnd>[];
  static final _clock = Stopwatch()..start();
  Phone(this.w, this.host, this.at) {
    link
      ..helpContacts = true // These test identities chose to help.
      ..log = ((m) => log.add('${_clock.elapsedMilliseconds} ${host.name}: $m'))
      ..onMessage = ((from, id, body) async {
        if (!got.any((g) => g.$2 == id)) got.add((from, id, body));
        return true;
      })
      ..onSent = ((_, id) => sent.add(id))
      ..onDelivered = ((_, id) => delivered.add(id))
      ..onData = ((_, m) => data.add(m))
      ..onInvite = ((token) => token == invite)
      ..onCallEnd = ((id, {required out, required video, required result, required secs}) =>
          called.add((host.people[id]!.name, out, result)))
      ..onRing = _ring;
  }

  /// Everyone I know is in one group, unless [group] says who.
  List<Phone>? group;
  void inGroup() {
    link.rooms
      ..members = ((room) => room == 'group' ? [for (final p in group ?? w.phones) if (p != this) p.id] : const [])
      ..onEnd = ((_, end) => ended.add(end));
  }

  /// The secret in my invite.
  final invite = newId(9);
  final drive = FakeDrive();

  /// Another doorbell secret, as after blocking someone.
  Future<void> changeBell() async {
    final me = host.me;
    host.me = LinkIdentity(
      edSeed: me.edSeed, ed: me.ed, xSeed: me.xSeed, x: me.x, //
      bell: randomBytes(32), oldBells: [me.bell, ...me.oldBells],
    );
    await link.bellChanged();
  }

  /// What an app does with a "hello" (someone has my invite) and a "welcome".
  Future<bool> _ring(String from, String type, Map<String, dynamic> m) async {
    final o = w.phones.firstWhere((p) => p.id == from);
    if (m['tok'] == invite && !host.people.containsKey(from)) {
      host.meet(o.host);
      await link.contactsChanged(from);
      await link.sendRing(from, 'welcome', {});
    }
    if (type == 'welcome') host.people[from]!.token = null;
    if (!host.people.containsKey(from)) return false;
    rung.add((type, m));
    return true;
  }

  /// Adds someone from their invite.
  Future<void> add(Phone o) async {
    host.meet(o.host).token = o.invite;
    await link.contactsChanged(o.id);
    await link.sendRing(o.id, 'hello', {'tok': o.invite, 'by': host.name});
  }

  String get id => host.id;

  Future<void> on({bool wifi = true}) async {
    await link.setNetwork(LinkNetwork(wifi: wifi));
    await link.start();
    await link.startLinks();
  }

  /// Goes to another network.
  Future<void> move(Net to, {bool wifi = true}) async {
    w.sim.move(at, to);
    await link.setNetwork(LinkNetwork(wifi: wifi), changed: true);
  }

  LinkStatus status(Phone o) => link.status(o.id);
  bool linkedTo(Phone o) => status(o).phase == LinkPhase.active;

  Future<String> send(Phone to, String text) async {
    final id = newId();
    await link.sendMessage(to.id, id, {'id': id, 'x': text});
    return id;
  }
}
