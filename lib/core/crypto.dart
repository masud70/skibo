import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hc;
import 'package:cryptography/cryptography.dart';

import 'bytes.dart';

/// All cryptography used by Skibo, in one place.
///
/// Identity: Ed25519 (signing) + X25519 (key agreement), both from 32-byte seeds.
/// Symmetric: XChaCha20-Poly1305 with random 24-byte nonces.
/// KDF: HKDF-SHA256. Hash: SHA-256.
class Crypto {
  static final _ed = Ed25519();
  static final _x = X25519();
  static final _aead = Xchacha20.poly1305Aead();
  static final _edCache = <String, SimpleKeyPair>{};
  static final _xCache = <String, SimpleKeyPair>{};

  static Uint8List sha256(List<int> d) =>
      Uint8List.fromList(hc.sha256.convert(d).bytes);

  static Uint8List hmac(List<int> key, List<int> data) =>
      Uint8List.fromList(hc.Hmac(hc.sha256, key).convert(data).bytes);

  /// RFC 5869 HKDF with SHA-256.
  static Uint8List hkdf(List<int> ikm, List<int> salt, String info,
      [int len = 32]) {
    final prk = hmac(salt.isEmpty ? Uint8List(32) : salt, ikm);
    final out = BytesBuilder();
    var t = <int>[];
    var i = 1;
    final inf = utf8.encode(info);
    while (out.length < len) {
      t = hmac(prk, [...t, ...inf, i++]);
      out.add(t);
    }
    return Uint8List.fromList(out.toBytes().sublist(0, len));
  }

  static Future<SimpleKeyPair> _edKp(List<int> seed) async =>
      _edCache[hex(seed)] ??= await _ed.newKeyPairFromSeed(seed);

  static Future<SimpleKeyPair> _xKp(List<int> seed) async =>
      _xCache[hex(seed)] ??= await _x.newKeyPairFromSeed(seed);

  static Future<Uint8List> edPub(List<int> seed) async =>
      Uint8List.fromList((await (await _edKp(seed)).extractPublicKey()).bytes);

  static Future<Uint8List> xPub(List<int> seed) async =>
      Uint8List.fromList((await (await _xKp(seed)).extractPublicKey()).bytes);

  static Future<Uint8List> sign(List<int> seed, List<int> msg) async {
    final s = await _ed.sign(msg, keyPair: await _edKp(seed));
    return Uint8List.fromList(s.bytes);
  }

  static Future<bool> verify(List<int> pub, List<int> msg, List<int> sig) async {
    if (pub.length != 32 || sig.length != 64) return false;
    return _ed.verify(msg,
        signature: Signature(sig,
            publicKey: SimplePublicKey(pub, type: KeyPairType.ed25519)));
  }

  static Future<Uint8List> dh(List<int> seed, List<int> pub) async {
    final s = await _x.sharedSecretKey(
        keyPair: await _xKp(seed),
        remotePublicKey: SimplePublicKey(pub, type: KeyPairType.x25519));
    return Uint8List.fromList(await s.extractBytes());
  }

  /// Fresh X25519 key pair as (seed, public key).
  static Future<(Uint8List, Uint8List)> newX() async {
    final seed = randomBytes(32);
    return (seed, await xPub(seed));
  }

  /// nonce(24) || ciphertext || tag(16)
  static Future<Uint8List> seal(List<int> key, List<int> plain,
      {List<int> ad = const []}) async {
    final nonce = randomBytes(24);
    final box = await _aead.encrypt(plain,
        secretKey: SecretKey(key), nonce: nonce, aad: ad);
    return concat([nonce, box.cipherText, box.mac.bytes]);
  }

  /// Throws if the data was tampered with or the key is wrong.
  static Future<Uint8List> open(List<int> key, List<int> data,
      {List<int> ad = const []}) async {
    if (data.length < 40) throw const FormatException('ciphertext too short');
    final box = SecretBox(data.sublist(24, data.length - 16),
        nonce: data.sublist(0, 24), mac: Mac(data.sublist(data.length - 16)));
    return Uint8List.fromList(
        await _aead.decrypt(box, secretKey: SecretKey(key), aad: ad));
  }

  /// Anonymous sealed box: only the holder of [toPub] can open it,
  /// and the sealed bytes reveal nothing about who made them.
  static Future<Uint8List> sealTo(
      List<int> toPub, List<int> plain, String ctx) async {
    final (eSeed, ePub) = await newX();
    final key = hkdf(await dh(eSeed, toPub), concat([ePub, toPub]),
        'skibo/seal/v1/$ctx');
    return concat([ePub, await seal(key, plain, ad: ePub)]);
  }

  static Future<Uint8List> openSealed(
      List<int> mySeed, List<int> myPub, List<int> data, String ctx) async {
    final ePub = data.sublist(0, 32);
    final key = hkdf(
        await dh(mySeed, ePub), concat([ePub, myPub]), 'skibo/seal/v1/$ctx');
    return open(key, data.sublist(32), ad: ePub);
  }
}
