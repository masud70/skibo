import 'dart:typed_data';

/// This phone's owner, as far as the connection protocol must know them.
class LinkIdentity {
  /// Ed25519 (who I am) and X25519 (for sealing to me), as seed and public key.
  final Uint8List edSeed, ed, xSeed, x;

  /// My doorbell secret: contacts have it, and with it they find my note in
  /// the phone book and ring me.
  final Uint8List bell;

  /// Secrets from before a change (see SkiboLink.bellChanged). Contacts
  /// who do not have the new one yet can still ring there.
  final List<Uint8List> oldBells;

  LinkIdentity({
    required this.edSeed,
    required this.ed,
    required this.xSeed,
    required this.x,
    required this.bell,
    this.oldBells = const [],
  });
}

/// Someone this phone may connect to.
abstract interface class LinkPeer {
  /// Their Ed25519 key in base64: the ID used everywhere.
  String get id;
  String get name;
  Uint8List get ed;
  Uint8List get x;
  Uint8List get bell;

  /// Where their phone was last, newest first: "1.2.3.4:47801", "[2001:db8::1]:47801".
  List<String> get addrs;

  /// The secret out of their invite, until they know me: my first ring
  /// brings it, with my keys.
  String? get token;

  /// Nothing from them is answered, and nothing is sent to them.
  bool get blocked;

  /// Someone I chose (they are told what I have read, and my Drive may hold
  /// mail for them).
  bool get known;

  /// Whether our phones help each other to reach others: someone I chose, or
  /// someone in a group with me.
  bool get helped;

  /// Whether [x] is surely theirs: it came signed with [ed], in an invite or
  /// in a ring. Mail is sealed with it, so none is left for them before that.
  bool get proven;

  /// When we last wrote or called, in ms: who comes first when many wait.
  int get lastActive;
}

/// What the protocol needs from the app around it: who I am, who my contacts
/// are, and a place to keep a few things.
abstract interface class LinkHost {
  LinkIdentity get identity;
  Iterable<LinkPeer> get peers;
  LinkPeer? peer(String id);

  /// A contact proved to be at these addresses, newest first.
  Future<void> learned(String id, List<String> addrs);

  /// What my rings to a contact carry besides: my card and the secret out of
  /// their invite, as long as they do not know me.
  Future<Map<String, dynamic>> greeting(String id);

  /// Small documents of the protocol's own.
  Future<Object?> loadDoc(String name);
  Future<void> saveDoc(String name, Object? json);
}
