import 'dart:convert';
import 'dart:typed_data';

import 'package:skibo_link/skibo_link.dart';

/// A person's public card: everything a contact needs to reach them.
class PeerCard {
  final String name;
  final Uint8List ed; // Ed25519 identity key: the permanent ID
  final Uint8List x; // X25519 key for sealing and sessions
  final Uint8List doorbell; // secret by which their contacts find and ring them
  final List<String> addrs; // where their device was when they made the card

  /// When [doorbell] was made, in ms. Of two cards, the newer one counts.
  final int bellAt;

  PeerCard(this.name, this.ed, this.x, this.doorbell, this.addrs, {this.bellAt = 0});

  String get id => b64(ed);

  PeerCard copyWith({String? name, Uint8List? doorbell, int? bellAt}) =>
      PeerCard(name ?? this.name, ed, x, doorbell ?? this.doorbell, addrs, bellAt: bellAt ?? this.bellAt);

  Map<String, dynamic> toJson() => {
    'n': name,
    'e': b64(ed),
    'x': b64(x),
    'd': b64(doorbell),
    if (addrs.isNotEmpty) 'a': addrs,
    if (bellAt > 0) 'da': bellAt,
  };

  static PeerCard fromJson(Map j) {
    final name = (j['n'] as String? ?? '').trim();
    return PeerCard(
      name.isEmpty ? 'Someone' : (name.length > 60 ? name.substring(0, 60) : name),
      unb64(j['e']),
      unb64(j['x']),
      unb64(j['d']),
      List<String>.from(j['a'] ?? const []),
      bellAt: j['da'] ?? 0,
    );
  }

  /// A card that came from outside. Null if anything about it is wrong.
  static PeerCard? tryParse(Object? j) {
    if (j is! Map) return null;
    try {
      final c = fromJson(j);
      if (c.ed.length != 32 || c.x.length != 32 || c.doorbell.length != 32) return null;
      if (c.addrs.length > 16 || c.addrs.any((a) => parseAddr(a) == null)) return null;
      return c.bellAt < 0 ? null : c;
    } catch (_) {
      return null;
    }
  }
}

/// Skibo's website. Links people send each other are addresses on it, as
/// messaging apps only make web addresses tappable: [webLink] puts the code
/// after "#", which browsers keep on the phone and never send to the site.
/// The page there opens Skibo with the link, or offers to download it.
const kSiteHost = 'masud70.github.io/skibo/';
const kSite = 'https://$kSiteHost';

/// A link of [kind] ('add' for invites, 'connect') carrying [code].
String webLink(String kind, String code) => '$kSite$kind/#$code';

/// The code in the first link of [kind] in [text]: a web address (with or
/// without "https://"), or the skibo:// links of version 1.0.0.
String? linkCode(String kind, String text) {
  for (final prefix in ['$kSiteHost$kind/#', '$kSiteHost$kind#', 'skibo://$kind/']) {
    final i = text.indexOf(prefix);
    if (i >= 0) return text.substring(i + prefix.length).split(RegExp(r'\s')).first;
  }
  return null;
}

/// [text] holds an invite or a connection link.
bool hasSkiboLink(String text) => linkCode('add', text) != null || linkCode('connect', text) != null;

/// An invite link carries the inviter's card, a token proving they handed it
/// out, and a way into the public phone book: a few of its members.
class Invite {
  final PeerCard card;
  final String token;

  /// Members of the public phone book, packed (see SkiboLink.membersForInvite).
  final String members;

  /// The inviter's signature: without it, someone who passes the link on could
  /// put a key of their own in it and read what is written to the inviter.
  /// Null: made by Skibo 1.0, which did not sign.
  final Uint8List? sig;

  Invite(this.card, this.token, {this.members = '', this.sig});

  static Uint8List _signed(PeerCard c, String token) =>
      concat([utf8b('skibo/invite/v2'), c.x, c.doorbell, u64be(c.bellAt), utf8b(token)]);

  static Future<Invite> make(Uint8List edSeed, PeerCard card, String token, {String members = ''}) async =>
      Invite(card, token, members: members, sig: await Crypto.sign(edSeed, _signed(card, token)));

  /// Whether everything in it is from the person it names.
  Future<bool> genuine() async => sig != null && await Crypto.verify(card.ed, _signed(card, token), sig!);

  String toLink() {
    final j = {
      ...card.toJson(), 'v': 2, 't': token, //
      if (members.isNotEmpty) 'm': members,
      if (sig != null) 'sg': b64(sig!),
    };
    return webLink('add', b64(deflate(utf8.encode(jsonEncode(j)))));
  }

  /// Accepts the bare link or any text that contains it.
  static Invite? parse(String text) {
    final code = linkCode('add', text);
    if (code == null || code.length > 8000) return null;
    try {
      final j = jsonDecode(utf8.decode(inflate(unb64(code)))) as Map;
      if (j['v'] != 1 && j['v'] != 2) return null;
      final c = PeerCard.tryParse(j);
      if (c == null) return null;
      return Invite(
        c,
        j['t'] as String,
        members: j['m'] as String? ?? '',
        sig: j['sg'] == null ? null : unb64(j['sg'] as String),
      );
    } catch (_) {
      return null;
    }
  }
}

/// Twelve groups of five digits, the same on both phones. If they match when
/// compared in person, nobody swapped the keys in between.
String safetyNumber(Uint8List edA, Uint8List edB) {
  final lo = compareBytes(edA, edB) < 0 ? edA : edB;
  final hi = identical(lo, edA) ? edB : edA;
  final h = Crypto.sha256(concat([utf8b('skibo/safety/v1'), lo, hi]));
  final groups = <String>[];
  for (var i = 0; i < 12; i++) {
    final v = ((h[i * 2] << 16) | (h[i * 2 + 1] << 8) | h[(i + 12) % 32]) % 100000;
    groups.add(v.toString().padLeft(5, '0'));
  }
  return groups.join(' ');
}
