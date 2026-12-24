import 'dart:convert';
import 'dart:math' show max;
import 'dart:typed_data';

import 'package:skibo_link/core.dart';

/// Double Ratchet (Signal's design) with one Skibo-specific change: a
/// "dual start", so either side can send first with no key server.
///
/// Both sides derive the same starting secret from their static X25519 keys.
/// The side with the smaller Ed25519 key is the initiator and ratchets
/// immediately. The responder starts with a symmetric chain that the initiator
/// can read, so its first messages go out before any reply. After the first
/// round trip, every message gets forward secrecy like Signal's.
class Ratchet {
  Uint8List rk;
  Uint8List dhsSeed;
  Uint8List dhsPub;
  Uint8List? dhr;
  Uint8List? cks;
  Uint8List? ckr;
  int ns = 0, nr = 0, pn = 0;
  Map<String, String> skipped = {};

  /// Messages opened in this session but kept in no chat. A key opens only
  /// once, so a second copy that comes another way is known by its ID.
  final unkept = <String>{};

  static const maxSkip = 500, _maxUnkept = 500;

  Ratchet._(this.rk, this.dhsSeed, this.dhsPub);

  static Uint8List sharedSecret(Uint8List dhOut, Uint8List edA, Uint8List edB) {
    final lo = compareBytes(edA, edB) < 0 ? edA : edB;
    final hi = identical(lo, edA) ? edB : edA;
    return Crypto.hkdf(dhOut, concat([lo, hi]), 'skibo/session/v1');
  }

  static Future<Ratchet> start({
    required bool initiator,
    required Uint8List sk,
    required Uint8List myStaticSeed,
    required Uint8List myStaticPub,
    required Uint8List theirStaticPub,
  }) async {
    final initChain = Crypto.hkdf(sk, const [], 'skibo/init-chain');
    if (initiator) {
      final (seed, pub) = await Crypto.newX();
      final r = Ratchet._(sk, seed, pub)..dhr = theirStaticPub;
      final (rk, ck) = _kdfRk(sk, await Crypto.dh(seed, theirStaticPub));
      return r
        ..rk = rk
        ..cks = ck
        ..ckr = initChain;
    }
    return Ratchet._(sk, myStaticSeed, myStaticPub)..cks = initChain;
  }

  static (Uint8List, Uint8List) _kdfRk(Uint8List rk, Uint8List dhOut) {
    final o = Crypto.hkdf(dhOut, rk, 'skibo/rk', 64);
    return (o.sublist(0, 32), o.sublist(32));
  }

  static (Uint8List, Uint8List) _kdfCk(Uint8List ck) =>
      (Crypto.hmac(ck, const [2]), Crypto.hmac(ck, const [1]));

  /// Returns {h: header, c: ciphertext} ready to send.
  Future<Map<String, dynamic>> encrypt(List<int> plain, List<int> ad) async {
    final (ck, mk) = _kdfCk(cks!);
    cks = ck;
    final h = {'dh': b64(dhsPub), 'pn': pn, 'n': ns++};
    final c = await Crypto.seal(mk, plain, ad: [...utf8.encode(jsonEncode(h)), ...ad]);
    return {'h': h, 'c': b64(c)};
  }

  /// Decrypts a message. State changes only if decryption succeeds.
  Future<Uint8List> decrypt(Map<String, dynamic> msg, List<int> ad) async {
    final saved = toJson();
    try {
      return await _decrypt(msg, ad);
    } catch (_) {
      _load(saved);
      rethrow;
    }
  }

  Future<Uint8List> _decrypt(Map<String, dynamic> msg, List<int> ad) async {
    final h = Map<String, dynamic>.from(msg['h'] as Map);
    final fullAd = [...utf8.encode(jsonEncode(h)), ...ad];
    final c = unb64(msg['c'] as String);
    final dh = h['dh'] as String;
    final n = h['n'] as int;
    final skey = '$dh:$n';
    if (skipped.containsKey(skey)) {
      final mk = unb64(skipped.remove(skey)!);
      return Crypto.open(mk, c, ad: fullAd);
    }
    if (dhr == null || b64(dhr!) != dh) {
      _skip(h['pn'] as int);
      await _dhRatchet(unb64(dh));
    }
    _skip(n);
    final (ck, mk) = _kdfCk(ckr!);
    ckr = ck;
    nr++;
    return Crypto.open(mk, c, ad: fullAd);
  }

  void _skip(int until) {
    if (ckr == null) return;
    if (until - nr > maxSkip) throw StateError('too many skipped messages');
    while (nr < until) {
      final (ck, mk) = _kdfCk(ckr!);
      ckr = ck;
      skipped['${b64(dhr!)}:$nr'] = b64(mk);
      nr++;
    }
    while (skipped.length > maxSkip) {
      skipped.remove(skipped.keys.first);
    }
  }

  Future<void> _dhRatchet(Uint8List theirPub) async {
    pn = ns;
    ns = 0;
    nr = 0;
    dhr = theirPub;
    var (r, c) = _kdfRk(rk, await Crypto.dh(dhsSeed, theirPub));
    rk = r;
    ckr = c;
    final (seed, pub) = await Crypto.newX();
    dhsSeed = seed;
    dhsPub = pub;
    (r, c) = _kdfRk(rk, await Crypto.dh(dhsSeed, theirPub));
    rk = r;
    cks = c;
  }

  Map<String, dynamic> toJson() => {
        'rk': b64(rk),
        'ds': b64(dhsSeed),
        'dp': b64(dhsPub),
        if (dhr != null) 'dr': b64(dhr!),
        if (cks != null) 'cs': b64(cks!),
        if (ckr != null) 'cr': b64(ckr!),
        'ns': ns,
        'nr': nr,
        'pn': pn,
        'sk': Map<String, String>.from(skipped),
        if (unkept.isNotEmpty) 'uk': unkept.skip(max(0, unkept.length - _maxUnkept)).toList(),
      };

  void _load(Map<String, dynamic> j) {
    rk = unb64(j['rk']);
    dhsSeed = unb64(j['ds']);
    dhsPub = unb64(j['dp']);
    dhr = j['dr'] == null ? null : unb64(j['dr']);
    cks = j['cs'] == null ? null : unb64(j['cs']);
    ckr = j['cr'] == null ? null : unb64(j['cr']);
    ns = j['ns'];
    nr = j['nr'];
    pn = j['pn'];
    skipped = Map<String, String>.from(j['sk'] as Map);
  }

  static Ratchet fromJson(Map<String, dynamic> j) =>
      Ratchet._(unb64(j['rk']), unb64(j['ds']), unb64(j['dp']))
        .._load(j)
        ..unkept.addAll((j['uk'] as List? ?? const []).cast<String>());
}
