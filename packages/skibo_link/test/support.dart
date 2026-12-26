import 'dart:io';
import 'dart:typed_data';

import 'package:skibo_link/core.dart';
import 'package:skibo_link/src/host.dart';

/// A person for tests: keys, contacts and what the protocol stored.
class TestPeer implements LinkPeer {
  @override
  final String name;
  @override
  final Uint8List ed, x;
  @override
  Uint8List bell;
  @override
  List<String> addrs;
  @override
  String? token;
  @override
  bool blocked = false, known = true, proven = true;
  @override
  bool get helped => known;
  @override
  int lastActive = 0;
  TestPeer(this.name, this.ed, this.x, this.bell, {this.addrs = const []});
  @override
  String get id => b64(ed);
}

class TestHost implements LinkHost {
  final String name;
  LinkIdentity me;
  final people = <String, TestPeer>{};
  final docs = <String, Object?>{};
  TestHost(this.name, this.me);

  static Future<TestHost> create(String name) async {
    final es = randomBytes(32), xs = randomBytes(32);
    return TestHost(
      name,
      LinkIdentity(edSeed: es, ed: await Crypto.edPub(es), xSeed: xs, x: await Crypto.xPub(xs), bell: randomBytes(32)),
    );
  }

  String get id => b64(me.ed);

  /// Adds the other one as a contact, as an invite would.
  TestPeer meet(TestHost o, {List<String> addrs = const []}) =>
      people[o.id] = TestPeer(o.name, o.me.ed, o.me.x, o.me.bell, addrs: addrs);

  @override
  LinkIdentity get identity => me;
  @override
  Iterable<LinkPeer> get peers => people.values;
  @override
  LinkPeer? peer(String id) => people[id];

  @override
  Future<void> learned(String id, List<String> addrs) async {
    final p = people[id];
    if (p != null) p.addrs = {...addrs, ...p.addrs}.take(12).toList();
  }

  @override
  Future<Map<String, dynamic>> greeting(String id) async => {'tok': ?people[id]?.token};

  @override
  Future<Object?> loadDoc(String name) async => docs[name];
  @override
  Future<void> saveDoc(String name, Object? json) async => docs[name] = json;
}

/// The clock for tests with ten phones or so. They share one processor, and the
/// one that tests a release is slow: there it runs as fast as a real one.
final double crowd = Platform.environment.containsKey('CI') ? 1 : 0.4;

Future<void> until(bool Function() ok, {int ms = 5000, String? what}) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) throw StateError('timed out waiting for ${what ?? 'it'}');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> ms(int n) => Future<void>.delayed(Duration(milliseconds: n));
