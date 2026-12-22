import 'dart:convert';
import 'dart:typed_data';

import 'bytes.dart';
import 'crypto.dart';

/// A person's public card: everything a contact needs to reach them.
class PeerCard {
  final String name;
  final Uint8List ed; // Ed25519 identity key: the permanent ID
  final Uint8List x; // X25519 key for sealing and sessions
  final Uint8List doorbell; // secret that derives their rotating doorbell keys
  final List<String> addrs; // their device's current network addresses

  PeerCard(this.name, this.ed, this.x, this.doorbell, this.addrs);

  String get id => b64(ed);

  Map<String, dynamic> toJson() => {
        'n': name,
        'e': b64(ed),
        'x': b64(x),
        'd': b64(doorbell),
        'a': addrs,
      };

  static PeerCard fromJson(Map j) => PeerCard(
        (j['n'] as String? ?? '').trim().isEmpty ? 'Someone' : j['n'] as String,
        unb64(j['e']),
        unb64(j['x']),
        unb64(j['d']),
        List<String>.from(j['a'] ?? const []),
      );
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
/// out, and a few peers: the way into the network with no bootstrap server.
class Invite {
  final PeerCard card;
  final String token;
  final List<String> peers;

  Invite(this.card, this.token, this.peers);

  String toLink() {
    final j = {...card.toJson(), 'v': 1, 't': token, 'p': peers};
    return webLink('add', b64(deflate(utf8.encode(jsonEncode(j)))));
  }

  /// Accepts the bare link or any text that contains it.
  static Invite? parse(String text) {
    final code = linkCode('add', text);
    if (code == null) return null;
    try {
      final j = jsonDecode(utf8.decode(inflate(unb64(code)))) as Map;
      if (j['v'] != 1) return null;
      final c = PeerCard.fromJson(j);
      if (c.ed.length != 32 || c.x.length != 32 || c.doorbell.length != 32) {
        return null;
      }
      return Invite(c, j['t'] as String, List<String>.from(j['p'] ?? const []));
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
