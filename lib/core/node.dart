import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'bytes.dart';
import 'crypto.dart';
import 'dht.dart';
import 'doorbell.dart';
import 'invite.dart';
import 'ratchet.dart';
import 'store.dart';

class Identity {
  String name;
  final Uint8List edSeed, xSeed, ed, x, doorbell;

  /// Proves an invite came from me. A new one turns old invite links off.
  String token;

  Identity(this.name, this.edSeed, this.xSeed, this.ed, this.x, this.doorbell, this.token);

  static Future<Identity> create(String name) async {
    final es = randomBytes(32), xs = randomBytes(32);
    return Identity(name, es, xs, await Crypto.edPub(es), await Crypto.xPub(xs),
        randomBytes(32), newId(9));
  }

  String get id => b64(ed);

  Map<String, dynamic> toJson() => {
        'n': name, 'es': b64(edSeed), 'xs': b64(xSeed), 'e': b64(ed), //
        'x': b64(x), 'd': b64(doorbell), 't': token,
      };

  static Identity fromJson(Map j) => Identity(j['n'], unb64(j['es']), unb64(j['xs']),
      unb64(j['e']), unb64(j['x']), unb64(j['d']), j['t']);
}

class Contact {
  PeerCard card;
  List<String> addrs;
  int added;
  bool verified;
  String? lastText;
  int lastTs;
  int unread;

  /// The invite token we used to add them, kept until they answer. While it is
  /// set, every ring to them carries it, so an invite still lands if their
  /// phone was off when we added them.
  String? tok;

  /// Someone I chose: I added them, accepted them or wrote to them. A person
  /// who added me with my invite is not known until then, and the privacy
  /// settings can hold their messages and calls back.
  bool known;

  /// Nothing from them is answered, read or rung: no knock, link, message,
  /// call or strand. They are not told.
  bool blocked;

  /// The last time they were blocked, and unblocked. Messages written in
  /// between wait on their phone; when they arrive, they are dropped.
  int blockedAt, unblockedAt;

  /// The version of their profile photo held on this phone ('' for none).
  String photoV;

  /// Which session we write in: 0 at first. When either phone restores a
  /// backup, both start over in a new session numbered by the time of the
  /// restore (see [SkiboNode.importArchive]).
  int epoch;

  Contact(this.card, this.addrs,
      {int? added, this.verified = false, this.lastText, this.lastTs = 0, this.unread = 0, this.tok,
      this.known = true, this.blocked = false, this.photoV = '', this.blockedAt = 0, this.unblockedAt = 0,
      this.epoch = 0})
      : added = added ?? DateTime.now().millisecondsSinceEpoch;

  String get id => card.id;
  String get name => card.name;

  Map<String, dynamic> toJson() => {
        'c': card.toJson(), 'a': addrs, 'ad': added, 'v': verified, //
        'lt': lastText, 'ls': lastTs, 'u': unread, if (tok != null) 'tk': tok,
        'k': known, 'b': blocked, 'pv': photoV,
        if (blockedAt > 0) ...{'ba': blockedAt, 'ua': unblockedAt},
        if (epoch > 0) 'ep': epoch,
      };

  static Contact fromJson(Map j) => Contact(
      PeerCard.fromJson(j['c']), List<String>.from(j['a'] ?? const []),
      added: j['ad'], verified: j['v'] ?? false, lastText: j['lt'],
      lastTs: j['ls'] ?? 0, unread: j['u'] ?? 0, tok: j['tk'],
      known: j['k'] ?? true, blocked: j['b'] ?? false, photoV: j['pv'] ?? '',
      blockedAt: j['ba'] ?? 0, unblockedAt: j['ua'] ?? 0, epoch: j['ep'] ?? 0);
}

/// How a call ended, from this phone's side.
abstract final class CallResult {
  static const ok = 'ok', // talked; [Msg.secs] says how long
      missed = 'missed', // rang here, nobody answered
      declined = 'declined', // turned down (here, or by them for my call)
      cancelled = 'cancelled', // I hung up before they answered
      noAnswer = 'noanswer', // I rang until it gave up
      busy = 'busy', // they were on another call
      failed = 'failed', // no direct path, or no microphone
      silenced = 'silenced'; // an unknown caller, held back by my settings
}

class Msg {
  final String id;

  /// Mine. For a call: I made it.
  final bool out;
  final int ts;
  final String text;
  final String kind; // text | call
  String st; // pending | sent | delivered | received

  /// Calls only: a video call, how it ended ([CallResult]) and for how long.
  final bool video;
  final String result;
  final int secs;

  Msg(this.id, this.out, this.ts, this.text, this.kind, this.st,
      {this.video = false, this.result = CallResult.ok, this.secs = 0});

  /// A call, written out for the chat list and notifications.
  static String callText({required bool out, required bool video, required String result, int secs = 0}) {
    final kind = video ? 'Video call' : 'Voice call', lower = video ? 'video call' : 'voice call';
    return switch (result) {
      CallResult.ok => secs > 0 ? '$kind · ${talkTime(secs)}' : kind,
      CallResult.missed => 'Missed $lower',
      CallResult.declined => out ? '$kind · Declined' : 'Declined $lower',
      CallResult.cancelled => '$kind · Cancelled',
      CallResult.noAnswer => '$kind · No answer',
      CallResult.busy => '$kind · Busy',
      CallResult.failed => '$kind · Couldn’t connect',
      CallResult.silenced => 'Silenced $lower',
      _ => kind,
    };
  }

  /// 45 sec, 2 min 16 sec, 1 hr 5 min.
  static String talkTime(int secs) {
    if (secs < 60) return '$secs sec';
    if (secs < 3600) return '${secs ~/ 60} min${secs % 60 == 0 ? '' : ' ${secs % 60} sec'}';
    return '${secs ~/ 3600} hr${secs % 3600 ~/ 60 == 0 ? '' : ' ${secs % 3600 ~/ 60} min'}';
  }

  /// The call didn't happen: missed, declined, failed or the like.
  bool get callBad => kind == 'call' && result != CallResult.ok;

  Map<String, dynamic> toJson() => {
        'id': id, 'o': out, 'ts': ts, 'x': text, 'k': kind, 'st': st,
        if (kind == 'call') ...{'v': video, 'r': result, 'd': secs},
      };

  static Msg fromJson(Map j) {
    final text = j['x'] as String? ?? '', kind = j['k'] as String? ?? 'text';
    if (kind == 'call' && j['r'] is! String) {
      // Logged before calls kept their details: read them back from the words.
      final (out, video, result, secs) = _oldCall(text, j['o'] == true);
      return Msg(j['id'], out, j['ts'], text, kind, j['st'], video: video, result: result, secs: secs);
    }
    return Msg(j['id'], j['o'], j['ts'], text, kind, j['st'],
        video: j['v'] == true, result: j['r'] as String? ?? CallResult.ok, secs: j['d'] as int? ?? 0);
  }

  static (bool, bool, String, int) _oldCall(String text, bool out) {
    final t = text.toLowerCase(), video = t.contains('video');
    if (t.startsWith('missed')) return (false, video, CallResult.missed, 0);
    if (t.startsWith('declined')) return (false, video, CallResult.declined, 0);
    if (t.contains('declined')) return (true, video, CallResult.declined, 0);
    if (t.contains('cancelled')) return (true, video, CallResult.cancelled, 0);
    if (t.contains('no answer')) return (true, video, CallResult.noAnswer, 0);
    if (t.contains('busy')) return (true, video, CallResult.busy, 0);
    if (t.contains('failed')) return (true, video, CallResult.failed, 0);
    final d = RegExp(r'(\d+):(\d\d)$').firstMatch(t);
    final secs = d == null ? 0 : int.parse(d.group(1)!) * 60 + int.parse(d.group(2)!);
    return (out, video, CallResult.ok, secs);
  }
}

/// A photo or a few words shared with all my contacts for 24 hours.
class Strand {
  static const life = Duration(hours: 24);
  final String id;
  final int ts;
  final String kind; // text | photo
  final String text; // the words, or a photo's caption
  final int bg; // a text strand's colour, an index into the app's list

  Strand(this.id, this.ts, this.kind, this.text, this.bg);

  bool get live => DateTime.now().millisecondsSinceEpoch - ts < life.inMilliseconds;

  Map<String, dynamic> toJson() => {'id': id, 'ts': ts, 't': kind, 'x': text, 'bg': bg};

  /// Null for anything malformed: these come from other phones.
  static Strand? tryParse(Object? j) {
    if (j is! Map) return null;
    final id = j['id'], ts = j['ts'], kind = j['t'], text = j['x'] ?? '', bg = j['bg'] ?? 0;
    if (id is! String || !RegExp(r'^[A-Za-z0-9_-]{4,32}$').hasMatch(id)) return null;
    if (ts is! int || kind is! String || text is! String || bg is! int) return null;
    if ((kind != 'text' && kind != 'photo') || text.length > 700 || bg < 0 || bg > 15) return null;
    if (kind == 'text' && text.trim().isEmpty) return null;
    return Strand(id, ts, kind, text, bg);
  }
}

class KEvent {
  final String type;
  final String? cid;
  final Object? data;
  KEvent(this.type, [this.cid, this.data]);
}

const _rank = {'pending': 0, 'sent': 1, 'delivered': 2, 'received': 2};

/// The Skibo engine: identity, contacts, doorbell, encrypted messages.
/// It never talks to a server; the only network it uses is [dht], made of
/// other users' devices, plus direct links that the app layer opens.
class SkiboNode {
  final Store store;
  final Vault vault;
  final int port;
  final bool lan;
  Identity? me;
  final contacts = <String, Contact>{};
  final _sessions = <String, Ratchet>{};
  final _outbox = <String, List<Map<String, dynamic>>>{};
  final _msgs = <String, List<Msg>>{};
  List<String> _peerCache = [];
  List<String> _homes = [];
  Dht? _dht;
  RingAssembler? _asm;
  List<Uint8List> _listening = [];
  int _epoch = -1;
  Timer? _timer;
  final _events = StreamController<KEvent>.broadcast();
  final _knockKeys = <String, Uint8List>{};
  final _reached = <String, DateTime>{};
  final _receiving = <Future<void>>{};
  void Function(String)? log;

  /// My profile photo (a small JPEG) and its version, which contacts compare.
  Uint8List? myPhoto;
  String myPhotoV = '';

  /// Contacts' profile photos, by contact.
  final photos = <String, Uint8List>{};

  /// Live strands by owner ('' is me), oldest first.
  final _strands = <String, List<Strand>>{};

  /// Who has seen each of my strands, and which of theirs I have seen.
  final _views = <String, Set<String>>{};
  final _seen = <String>{};
  final _strandImages = <String, Uint8List>{};
  Timer? _strandTimer;

  /// Tests only: set up the DHT (e.g. a simulated network) before it starts.
  void Function(Dht)? debugConfigure;

  SkiboNode(this.store, this.vault, {this.port = 47801, this.lan = true});

  Stream<KEvent> get events => _events.stream;
  Dht get dht => _dht!;
  bool get started => _dht?.running ?? false;

  /// [start] ran: [dht] exists, though its socket may be reopening.
  bool get networkStarted => _dht != null;
  bool get hasIdentity => me != null;
  void _emit(String type, [String? cid, Object? data]) =>
      _events.add(KEvent(type, cid, data));

  // ---------------------------------------------------------------- lifecycle

  Future<void> load() async {
    await store.open(vault);
    final idj = await vault.read('identity');
    if (idj != null) me = Identity.fromJson(jsonDecode(idj));
    for (final j in (await store.readDoc('contacts') as List? ?? const [])) {
      final c = Contact.fromJson(j);
      contacts[c.id] = c;
    }
    final s = await store.readDoc('sessions') as Map? ?? const {};
    s.forEach((k, v) => _sessions[k] = Ratchet.fromJson(Map<String, dynamic>.from(v)));
    final o = await store.readDoc('outbox') as Map? ?? const {};
    o.forEach((k, v) => _outbox[k] = [for (final e in v) Map<String, dynamic>.from(e)]);
    _peerCache = List<String>.from(await store.readDoc('peers') ?? const []);
    _homes = List<String>.from(await store.readDoc('homes') ?? const []);
    final p = await store.readDoc('profile');
    if (p is Map && p['p'] is String) {
      myPhoto = unb64(p['p'] as String);
      myPhotoV = p['v'] as String? ?? '';
    }
    for (final c in contacts.values) {
      if (c.photoV.isEmpty) continue;
      final d = await store.readDoc(_photoDoc(c.id));
      if (d is String) photos[c.id] = unb64(d);
    }
    await _loadStrands();
  }

  Future<void> createIdentity(String name) async {
    me = await Identity.create(name.trim());
    await vault.write('identity', jsonEncode(me!.toJson()));
  }

  Future<void> rename(String name) async {
    me!.name = name.trim();
    await vault.write('identity', jsonEncode(me!.toJson()));
    _emit('me');
  }

  /// A new invite token: links handed out before stop working. People already
  /// in contacts, and invites I am still waiting on, are not affected.
  Future<void> resetInvite() async {
    me!.token = newId(9);
    await vault.write('identity', jsonEncode(me!.toJson()));
  }

  // ---------------------------------------------------------------- profile

  /// Sets (or with null removes) my profile photo. Contacts fetch it the next
  /// time they link to this phone; [Rtc] tells the ones linked now.
  Future<void> setPhoto(Uint8List? jpeg) async {
    myPhoto = jpeg;
    myPhotoV = jpeg == null ? '' : b64(Crypto.sha256(jpeg).sublist(0, 9));
    await (jpeg == null ? store.deleteDoc('profile') : store.writeDoc('profile', {'v': myPhotoV, 'p': b64(jpeg)}));
    _emit('me');
  }

  String _photoDoc(String cid) => 'ph-${hex(Crypto.sha256(utf8b(cid)).sublist(0, 8))}';

  /// A contact said who they are now. Returns true if their photo is new to me.
  Future<bool> onProfile(String cid, String name, String photoV) async {
    final c = contacts[cid];
    if (c == null || c.blocked) return false;
    final n = name.trim();
    if (n.isNotEmpty && n.length <= 60 && n != c.name) {
      c.card = PeerCard(n, c.card.ed, c.card.x, c.card.doorbell, c.card.addrs);
      await _saveContacts();
    }
    if (photoV == c.photoV) return false;
    if (photoV.isEmpty) await onPhoto(cid, '', null);
    return photoV.isNotEmpty;
  }

  /// A contact's photo arrived (null: they removed theirs).
  Future<void> onPhoto(String cid, String photoV, Uint8List? image) async {
    final c = contacts[cid];
    if (c == null || c.blocked) return;
    if (image != null && (image.length > 256 * 1024 || !isImage(image))) return;
    if (image == null) {
      photos.remove(cid);
      await store.deleteDoc(_photoDoc(cid));
    } else {
      photos[cid] = image;
      await store.writeDoc(_photoDoc(cid), b64(image));
    }
    c.photoV = image == null ? '' : photoV;
    await _saveContacts();
    _emit('photo', cid);
  }

  /// JPEG, PNG or WebP, by their first bytes.
  static bool isImage(Uint8List b) =>
      b.length > 12 &&
      ((b[0] == 0xFF && b[1] == 0xD8) ||
          (b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) ||
          (b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 && b[8] == 0x57 && b[9] == 0x45));

  // ---------------------------------------------------------------- strands

  Future<void> _loadStrands() async {
    final d = await store.readDoc('strands');
    if (d is Map) {
      (d['s'] as Map? ?? const {}).forEach((owner, list) {
        _strands['$owner'] = [for (final j in list as List) ?Strand.tryParse(j)];
      });
      (d['v'] as Map? ?? const {}).forEach((id, who) => _views['$id'] = {...(who as List).whereType<String>()});
      _seen.addAll((d['seen'] as List? ?? const []).whereType<String>());
    }
    await pruneStrands();
  }

  Future<void> _saveStrands() => store.writeDoc('strands', {
        's': {for (final e in _strands.entries) e.key: [for (final s in e.value) s.toJson()]},
        'v': {for (final e in _views.entries) e.key: e.value.toList()},
        'seen': _seen.toList(),
      });

  String _strandDoc(String owner, String id) =>
      'st-${hex(Crypto.sha256(utf8b('$owner/$id')).sublist(0, 10))}';

  /// The live strands of a contact, or mine with ''. Oldest first.
  List<Strand> strandsOf(String owner) => [...?_strands[owner]?.where((s) => s.live)];

  /// Contacts with live strands, newest first.
  List<String> get strandOwners {
    final owners = [
      for (final e in _strands.entries)
        if (e.key.isNotEmpty && contacts[e.key]?.blocked == false && e.value.any((s) => s.live)) e.key,
    ];
    owners.sort((a, b) => _strands[b]!.last.ts.compareTo(_strands[a]!.last.ts));
    return owners;
  }

  bool strandSeen(String owner, String id) => _seen.contains('$owner/$id');

  /// The contacts who have seen one of my strands.
  Set<String> viewersOf(String id) => {...?_views[id]}..removeWhere((c) => !contacts.containsKey(c));

  Future<Strand> postStrand({required String kind, String text = '', int bg = 0, Uint8List? image}) async {
    final s = Strand(newId(9), DateTime.now().millisecondsSinceEpoch, kind, text.trim(), bg);
    if (image != null) await store.writeDoc(_strandDoc('', s.id), b64(image));
    (_strands[''] ??= []).add(s);
    await _saveStrands();
    _emit('strands-mine');
    return s;
  }

  Future<void> deleteStrand(String id) async {
    _strands['']?.removeWhere((s) => s.id == id);
    _views.remove(id);
    await store.deleteDoc(_strandDoc('', id));
    _strandImages.remove('/$id');
    await _saveStrands();
    _emit('strands-mine');
  }

  /// A photo strand's picture, if it is on this phone yet.
  Future<Uint8List?> strandImage(String owner, String id) async {
    final key = '$owner/$id';
    final cached = _strandImages[key];
    if (cached != null) return cached;
    final d = await store.readDoc(_strandDoc(owner, id));
    if (d is! String) return null;
    if (_strandImages.length > 12) _strandImages.remove(_strandImages.keys.first);
    return _strandImages[key] = unb64(d);
  }

  /// What I share now, for a contact's phone to compare with what it holds.
  List<Map<String, dynamic>> strandList() => [for (final s in strandsOf('')) s.toJson()];

  /// A contact's current strands. Returns the photos this phone still needs.
  Future<List<String>> onStrands(String cid, Object? list) async {
    final c = contacts[cid];
    if (c == null || c.blocked || !c.known || list is! List) return const [];
    final fresh = [
      for (final j in list.take(30))
        if (Strand.tryParse(j) case final s? when s.live) s,
    ];
    final old = _strands[cid] ?? const [];
    for (final s in old) {
      if (!fresh.any((f) => f.id == s.id)) await _dropStrand(cid, s);
    }
    _strands[cid] = fresh..sort((a, b) => a.ts.compareTo(b.ts));
    await _saveStrands();
    _emit('strands', cid);
    return [
      for (final s in fresh)
        if (s.kind == 'photo' && await store.readDoc(_strandDoc(cid, s.id)) == null) s.id,
    ];
  }

  Future<void> onStrandImage(String cid, String id, Uint8List image) async {
    if (!(_strands[cid]?.any((s) => s.id == id && s.kind == 'photo') ?? false)) return;
    if (image.length > 3 * 1024 * 1024 || !isImage(image)) return;
    await store.writeDoc(_strandDoc(cid, id), b64(image));
    _emit('strands', cid);
  }

  /// I looked at a contact's strand. True the first time.
  Future<bool> markStrandSeen(String owner, String id) async {
    if (!_seen.add('$owner/$id')) return false;
    await _saveStrands();
    _emit('strands', owner);
    return true;
  }

  /// A contact looked at one of my strands.
  Future<void> onStrandSeen(String cid, String id) async {
    if (!contacts.containsKey(cid) || !(_strands['']?.any((s) => s.id == id) ?? false)) return;
    if (!(_views[id] ??= {}).add(cid)) return;
    await _saveStrands();
    _emit('strands', '');
  }

  Future<void> _dropStrand(String owner, Strand s) async {
    _seen.remove('$owner/${s.id}');
    if (owner.isEmpty) _views.remove(s.id);
    _strandImages.remove('$owner/${s.id}');
    if (s.kind == 'photo') await store.deleteDoc(_strandDoc(owner, s.id));
  }

  /// Strands last a day; after that they leave this phone for good.
  Future<void> pruneStrands() async {
    var changed = false;
    for (final e in _strands.entries.toList()) {
      final gone = [...e.value.where((s) => !s.live)];
      if (e.key.isNotEmpty && !contacts.containsKey(e.key)) gone.addAll(e.value.where((s) => s.live));
      for (final s in gone) {
        await _dropStrand(e.key, s);
        e.value.remove(s);
        changed = true;
      }
      if (e.value.isEmpty) _strands.remove(e.key);
    }
    if (changed) {
      await _saveStrands();
      _emit('strands', '');
    }
  }

  Future<void> start() async {
    final d = _dht = Dht(preferredPort: port, lan: lan)..log = log;
    d.homes.addAll(_homes);
    d.onPeers = (p) {
      _peerCache = p;
      store.writeDoc('peers', p);
      _emit('net');
    };
    d.onKnock = _onKnock;
    debugConfigure?.call(d);
    await d.start();
    for (final cid in contacts.keys) {
      unawaited(_knockKey(cid));
    }
    _asm = RingAssembler(me!.xSeed, me!.x, me!.ed);
    _rollDoorbell();
    _timer = Timer.periodic(const Duration(seconds: 30), (_) => _rollDoorbell());
    _strandTimer = Timer.periodic(const Duration(minutes: 10), (_) => pruneStrands());
    unawaited(rejoin());
  }

  /// Joins the network through cached peers and contacts' last addresses.
  Future<void> rejoin({bool networkChanged = false}) async {
    dht.resetRoutes(networkChanged: networkChanged);
    await dht.bootstrap({..._homes, ..._peerCache, for (final c in contacts.values) ...c.addrs});
    _emit('net');
  }

  /// Always-on Skibo devices the user runs themselves (a home computer running
  /// `tool/skibo_home.dart`). They are just peers, but ones this phone always
  /// tries first, so it can join the network without any invite in hand.
  List<String> get homes => List.unmodifiable(_homes);

  /// Adds a home device by `host:port`. Returns false if it did not answer.
  Future<bool> addHome(String addr) async {
    final a = addr.trim();
    if (parseAddr(a) == null) throw const FormatException('Use the form 192.168.1.20:47801 or [2001:db8::1]:47801');
    final ok = await dht.bootstrap([a]) > 0;
    if (ok && !_homes.contains(a)) {
      _homes = [..._homes, a];
      dht.pinHome(a);
      await store.writeDoc('homes', _homes);
    }
    _emit('net');
    return ok;
  }

  Future<void> removeHome(String addr) async {
    _homes = [for (final h in _homes) if (h != addr) h];
    dht.homes.remove(addr);
    await store.writeDoc('homes', _homes);
    _emit('net');
  }

  Future<void> stop() async {
    _timer?.cancel();
    _strandTimer?.cancel();
    await _dht?.stop();
    await Future.wait(_receiving.toList());
  }

  void _track(Future<void> work) {
    _receiving.add(work);
    work.whenComplete(() => _receiving.remove(work));
  }

  void _rollDoorbell() {
    final e = doorbellEpoch();
    if (e == _epoch) return;
    _epoch = e;
    final keys = listenKeys(me!.doorbell);
    for (final k in _listening) {
      if (!keys.any((n) => bytesEqual(n, k))) dht.unlisten(k);
    }
    for (final k in keys) {
      dht.listen(k, (vid, data) => _track(_onChunk(data)));
    }
    _listening = keys;
  }

  // ------------------------------------------------------------------ rings

  Future<void> _onChunk(Uint8List data) async {
    final r = await _asm!.add(data);
    if (r != null) await _onRing(r);
  }

  Future<void> _onRing(Ring r) async {
    final cid = b64(r.from);
    final m = r.msg;
    log?.call('ring ${r.type} from ${contacts[cid]?.name ?? cid.substring(0, 6)}');
    final na = List<String>.from(m['na'] as List? ?? const []);
    // Any ring holding my invite token introduces its sender, whatever else it
    // carries: a hello that missed me while my phone was off rides along on
    // their later offers.
    if (contacts[cid]?.blocked ?? false) return;
    if (m['tok'] != null) {
      // Someone new must hold my current invite. A contact may still send an
      // older token: my welcome, which stops that, has not reached them yet.
      final isNew = !contacts.containsKey(cid);
      if (m['card'] is! Map || (isNew && m['tok'] != me!.token)) return;
      final card = PeerCard.fromJson(m['card'] as Map);
      if (card.id != cid) return;
      await _upsert(card, na, known: false);
      unawaited(sendRing(cid, 'welcome', {'card': (await myCard()).toJson()}));
      if (isNew) _emit('contact-added', cid);
      if (r.type == 'hello') return;
    }
    final c = contacts[cid];
    if (c == null) return; // a stranger without my invite
    if (c.tok != null) {
      c.tok = null; // they rang me, so they know me
      await _saveContacts();
    }
    switch (r.type) {
      case 'welcome':
        final card = PeerCard.fromJson(m['card'] as Map);
        if (card.id != cid) return;
        await _upsert(card, na);
      case 'offer' || 'answer' || 'note':
        final changed = await rememberAddresses(cid, na);
        if (r.type == 'note') {
          await _onNote(cid, m);
        } else {
          // The offer can be the first news of a contact's new IP. Punch
          // towards it now, while the other router still expects replies.
          if (changed) unawaited(knock(cid));
          if (m['sid'] is String && m['sdp'] is String) {
            _emit(r.type, cid, {'sid': m['sid'], 'sdp': m['sdp']});
          }
        }
    }
  }

  /// [known]: for someone new, whether I chose them (see [Contact.known]).
  Future<void> _upsert(PeerCard card, List<String> addrs, {bool known = true}) async {
    final c = contacts[card.id];
    final a = addrs.isNotEmpty ? addrs : card.addrs;
    if (c == null) {
      contacts[card.id] = Contact(card, a, known: known);
    } else {
      c.card = card;
      if (a.isNotEmpty) c.addrs = _merge(a, c.addrs);
    }
    await _knockKey(card.id); // ready before their first knock
    await _saveContacts();
    unawaited(dht.bootstrap(a));
  }

  /// Newest first. Older addresses stay for a while: the one that reaches a
  /// phone on mobile data was learned while it was still on Wi-Fi.
  static List<String> _merge(List<String> fresh, List<String> old) =>
      {...fresh, ...old}.take(12).toList();

  /// Only accept endpoint updates from an authenticated ring or data channel.
  /// Keep earlier interfaces too, so a Wi-Fi session can teach a phone where
  /// to reach its contact on cellular before the Wi-Fi disappears.
  Future<bool> rememberAddresses(String cid, Iterable<String> addresses) async {
    final c = contacts[cid];
    if (c == null) return false;
    final fresh = addresses.take(12).where((a) {
      final dst = parseAddr(a);
      return dst != null && dst.$2 > 0 && dst.$2 <= 65535 &&
          !dst.$1.isLoopback && Dht.sendable(dst.$1);
    }).toList();
    final merged = _merge(fresh, c.addrs);
    if (merged.join(' ') == c.addrs.join(' ')) return false;
    c.addrs = merged;
    await _saveContacts();
    return true;
  }

  // ----------------------------------------------------------------- knocks

  /// A key only this contact and I can compute, so each of us recognises the
  /// other's knocks and nobody else learns anything from them.
  Future<Uint8List?> _knockKey(String cid) async {
    final k = _knockKeys[cid];
    if (k != null) return k;
    final c = contacts[cid];
    if (c == null || me == null) return null;
    final dh = await Crypto.dh(me!.xSeed, c.card.x);
    return _knockKeys[cid] = Crypto.sha256(concat([utf8b('skibo/knock/v1'), dh]));
  }

  /// Changes every doorbell epoch and says who sent it.
  static String _tag(Uint8List key, int epoch, Uint8List fromEd) =>
      b64(Crypto.sha256(concat([key, u64be(epoch), fromEd])).sublist(0, 12));

  String? _onKnock(String tag, InternetAddress ip, int port) {
    final e = doorbellEpoch();
    for (final c in contacts.values) {
      if (c.blocked) continue; // no answer, as if this phone were not there
      final key = _knockKeys[c.id];
      if (key == null) {
        unawaited(_knockKey(c.id));
        continue;
      }
      for (final d in [e, e - 1, e + 1]) {
        if (_tag(key, d, c.card.ed) == tag) {
          _track(_heardFrom(c.id, fmtAddr(ip, port)));
          return _tag(key, d, me!.ed);
        }
      }
    }
    return null;
  }

  /// Knocks on every address we know for a contact; true if they answered.
  ///
  /// This is how a phone at home reaches one on mobile data with no server:
  /// home routers drop packets nobody asked for, but many mobile networks
  /// let IPv6 in. So the phone at home knocks, the knock gets through, and
  /// the router now lets the answer back in, along with the rings that
  /// follow from the same address. Repeated while the two are not linked,
  /// it also keeps that opening alive.
  Future<bool> knock(String cid) async {
    final key = await _knockKey(cid);
    final c = contacts[cid];
    if (c == null || c.blocked || key == null || !started) return false;
    final e = doorbellEpoch();
    final mine = _tag(key, e, me!.ed);
    final theirs = {for (final d in [e - 1, e, e + 1]) _tag(key, d, c.card.ed)};
    // A single working path is enough. Stale addresses time out independently.
    final first = Completer<String?>();
    final addresses = c.addrs.toList();
    var left = addresses.length;
    if (left == 0) return false;
    for (final addr in addresses) {
      dht.knock(addr, mine).then((r) {
        if (first.isCompleted) return;
        if (r != null && theirs.contains(r['kn'])) {
          first.complete(addr);
        } else if (--left == 0) {
          first.complete(null);
        }
      });
    }
    final heard = await first.future;
    if (heard == null || !started) return false;
    final work = _heardFrom(cid, heard);
    _track(work);
    await work;
    return true;
  }

  /// A contact just proved they are at [addr]. Remember it (it may be an
  /// address they never told us, such as the one their router shows) and
  /// tell the link layer, at most every 10 s, that a path is open.
  Future<void> _heardFrom(String cid, String addr) async {
    final c = contacts[cid];
    if (c == null) return;
    if (!c.addrs.contains(addr)) {
      c.addrs = _merge([addr], c.addrs);
      await _saveContacts();
    }
    final now = DateTime.now();
    final last = _reached[cid];
    if (last != null && now.difference(last) < const Duration(seconds: 10)) return;
    _reached[cid] = now;
    log?.call('reached ${c.name} at $addr');
    _emit('reach', cid);
  }

  /// Rings a contact's doorbell: straight to their last known addresses and
  /// through the DHT. Returns true if any device accepted it.
  Future<bool> sendRing(String cid, String type, Map<String, dynamic> body) async {
    final c = contacts[cid];
    if (c == null) return false;
    final intro = c.tok != null && type != 'welcome'
        ? {'tok': c.tok, 'card': (await myCard()).toJson()}
        : const <String, dynamic>{};
    final chunks = await buildRing(
      myEdSeed: me!.edSeed, myEd: me!.ed, toEd: c.card.ed, toX: c.card.x,
      msg: {'t': type, ...intro, ...body, 'na': await dht.advertised()},
    );
    final key = doorbellKey(c.card.doorbell, doorbellEpoch());
    var ok = false;
    await Future.wait(chunks.map((ch) async {
      final (vid, data) = ch;
      final res = await Future.wait([
        for (final a in c.addrs) dht.putDirect(a, key, data, vid: vid),
        dht.put(key, data, vid: vid).then((n) => n > 0),
      ]);
      if (res.contains(true)) ok = true;
    }));
    return ok;
  }

  // --------------------------------------------------------------- contacts

  Future<PeerCard> myCard() async =>
      PeerCard(me!.name, me!.ed, me!.x, me!.doorbell, await dht.advertised());

  Future<String> inviteLink() async {
    final mine = await dht.advertised();
    final peers = [for (final p in dht.peers) p.addr].where((a) => !mine.contains(a)).take(4);
    return Invite(await myCard(), me!.token, peers.toList()).toLink();
  }

  static const connectScheme = 'skibo://connect/';

  /// A manual rendezvous when neither phone knows the other's new address.
  /// Reuse the same signed, recipient-sealed wire format and age check as
  /// automatic signaling. Never share our own invitation token here.
  Future<String> connectionLink(String cid) async {
    final c = contacts[cid]!;
    final chunks = await buildRing(
      myEdSeed: me!.edSeed, myEd: me!.ed, toEd: c.card.ed, toX: c.card.x,
      msg: {
        't': 'connect',
        'na': await dht.advertised(),
        if (c.tok != null) ...{'tok': c.tok, 'card': (await myCard()).toJson()},
      },
    );
    return connectScheme + chunks.map((ch) => b64(ch.$2)).join('.');
  }

  Future<Contact> applyConnectionLink(String text) async {
    const invalid = FormatException('This connection link is invalid, expired or meant for someone else.');
    final i = text.indexOf(connectScheme);
    if (i < 0) throw invalid;
    final code = text.substring(i + connectScheme.length).split(RegExp(r'\s')).first;
    if (code.isEmpty || code.length > 16000) throw invalid;
    final asm = RingAssembler(me!.xSeed, me!.x, me!.ed);
    Ring? ring;
    final chunks = code.split('.');
    if (chunks.length > 16) throw invalid;
    for (final part in chunks) {
      if (part.length > 960 || ring != null) throw invalid;
      ring = await asm.add(unb64(part));
    }
    if (ring == null || ring.type != 'connect') throw invalid;
    final cid = b64(ring.from);
    final m = ring.msg;
    if (m['na'] is! List) throw invalid;
    final addrs = (m['na'] as List).whereType<String>().take(12).toList();
    if (!contacts.containsKey(cid)) {
      // A return link can finish an invitation from behind a different router.
      if (m['tok'] != me!.token || m['card'] is! Map) throw invalid;
      final card = PeerCard.fromJson(m['card'] as Map);
      if (card.id != cid || card.id == me!.id || card.x.length != 32 ||
          card.doorbell.length != 32) {
        throw invalid;
      }
      await _upsert(card, addrs, known: false);
    } else {
      if (contacts[cid]!.blocked) throw invalid;
      await rememberAddresses(cid, addrs);
    }
    unawaited(knock(cid));
    if (m['tok'] == me!.token) {
      unawaited(sendRing(cid, 'welcome', {'card': (await myCard()).toJson()}));
    }
    _emit('reconnect', cid);
    return contacts[cid]!;
  }

  /// Adds the person behind an invite link and rings them with our card.
  Future<Contact> addFromInvite(String text) async {
    final inv = Invite.parse(text);
    if (inv == null) throw const FormatException('That is not a Skibo invite link.');
    if (bytesEqual(inv.card.ed, me!.ed)) {
      throw const FormatException('That is your own invite link.');
    }
    await dht.bootstrap([...inv.card.addrs, ...inv.peers]);
    await _upsert(inv.card, inv.card.addrs);
    final c = contacts[inv.card.id]!;
    c.tok = inv.token; // kept until they answer; see Contact.tok
    c.known = true;
    c.blocked = false; // adding someone again unblocks them
    await _saveContacts();
    await sendRing(inv.card.id, 'hello', {});
    _emit('contact-added', inv.card.id);
    return contacts[inv.card.id]!;
  }

  /// True until a contact we added from their invite has answered us.
  bool isUnconfirmed(String cid) => contacts[cid]?.tok != null;

  Future<void> setVerified(String cid, bool v) async {
    contacts[cid]?.verified = v;
    await _saveContacts();
  }

  Future<void> deleteContact(String cid) async {
    final hadPhoto = contacts.remove(cid)?.photoV.isNotEmpty ?? false;
    _knockKeys.remove(cid);
    _sessions.remove(cid);
    _outbox.remove(cid);
    _msgs.remove(cid);
    photos.remove(cid);
    await store.deleteLog(_logName(cid));
    if (hadPhoto) await store.deleteDoc(_photoDoc(cid));
    await Future.wait([_saveContacts(), _saveSessions(), _saveOutbox()]);
    await pruneStrands();
  }

  /// Blocked: see [Contact.blocked]. Their strands leave this phone at once.
  Future<void> setBlocked(String cid, bool blocked) async {
    final c = contacts[cid];
    if (c == null) return;
    c.blocked = blocked;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (blocked) {
      c.blockedAt = now;
    } else {
      c.unblockedAt = now;
    }
    if (blocked) {
      c.unread = 0;
      for (final s in _strands.remove(cid) ?? const <Strand>[]) {
        await _dropStrand(cid, s);
      }
      await _saveStrands();
    }
    await _saveContacts();
    _emit(blocked ? 'blocked' : 'unblocked', cid);
  }

  /// Someone who added me becomes a contact I chose (see [Contact.known]).
  Future<void> accept(String cid) async {
    final c = contacts[cid];
    if (c == null || c.known) return;
    c.known = true;
    await _saveContacts();
    _emit('accepted', cid);
  }

  String safetyNumberWith(String cid) => safetyNumber(me!.ed, contacts[cid]!.card.ed);

  // --------------------------------------------------------------- messages

  Future<Ratchet> _session(String cid) async =>
      _sessions[cid] ??= await _newSession(cid, contacts[cid]!.epoch);

  /// A session as it starts, in [epoch]: from our two identities alone, so
  /// both phones arrive at the same one.
  Future<Ratchet> _newSession(String cid, int epoch) async {
    final c = contacts[cid]!;
    var sk = Ratchet.sharedSecret(await Crypto.dh(me!.xSeed, c.card.x), me!.ed, c.card.ed);
    if (epoch > 0) sk = Crypto.hkdf(sk, u64be(epoch), 'skibo/epoch/v1');
    return Ratchet.start(
        initiator: compareBytes(me!.ed, c.card.ed) < 0,
        sk: sk, myStaticSeed: me!.xSeed, myStaticPub: me!.x, theirStaticPub: c.card.x);
  }

  /// Encrypts [payload] for [cid] in our current session.
  Future<Map<String, dynamic>> _seal(String cid, String id, Map<String, Object?> payload) async {
    final c = contacts[cid]!;
    final env = await (await _session(cid)).encrypt(utf8.encode(jsonEncode(payload)), concat([me!.ed, c.card.ed]));
    env['id'] = id;
    if (c.epoch > 0) env['e'] = c.epoch;
    return env;
  }

  /// After one of us started over: messages to [cid] that were not delivered
  /// yet are sealed again in the new session and sent. With [sync] and
  /// nothing to send, a "sync" tells them to start over too.
  Future<void> _requeue(String cid, {bool sync = false}) async {
    final out = <Map<String, dynamic>>[];
    for (final m in await messages(cid)) {
      if (!m.out || m.kind != 'text' || (m.st != 'pending' && m.st != 'sent')) continue;
      out.add(await _seal(cid, m.id, {'id': m.id, 'ts': m.ts, 'k': 'text', 'x': m.text}));
    }
    if (out.isEmpty && sync) out.add(await _seal(cid, newId(), {'k': 'sync'}));
    _outbox[cid] = out;
    await _saveSessions();
    await _saveOutbox();
    for (final env in out) {
      _emit('deliver', cid, env);
    }
  }

  /// They wrote in a session I left (I restored a backup): ask them to start over.
  Future<void> _askToStartOver(String cid) async {
    final c = contacts[cid]!;
    if ((_outbox[cid] ?? const []).any((e) => e['e'] == c.epoch)) return; // already on its way
    await _requeue(cid, sync: true);
  }

  Future<Msg> sendText(String cid, String text) async {
    // Writing to someone who added me is choosing them.
    if (contacts[cid]?.known == false) await accept(cid);
    final m = Msg(newId(), true, DateTime.now().millisecondsSinceEpoch, text, 'text', 'pending');
    await _addMsg(cid, m);
    final env = await _seal(cid, m.id, {'id': m.id, 'ts': m.ts, 'k': 'text', 'x': text});
    await _saveSessions();
    (_outbox[cid] ??= []).add(env);
    await _saveOutbox();
    _emit('deliver', cid, env);
    return m;
  }

  /// Handles an envelope from a contact. Returns the id to acknowledge,
  /// or null if it could not be read.
  Future<String?> receive(String cid, Map<String, dynamic> env) async {
    final id = env['id'];
    final c = contacts[cid];
    if (id is! String || c == null || c.blocked) return null;
    if ((await messages(cid)).any((m) => m.id == id && !m.out)) return id;
    final epoch = env['e'] is int ? env['e'] as int : 0;
    if (epoch < c.epoch) {
      await _askToStartOver(cid);
      return null;
    }
    final Map p;
    try {
      // A later session: they restored a backup and started over. It counts
      // once the message opens in it.
      final r = epoch > c.epoch ? await _newSession(cid, epoch) : await _session(cid);
      p = jsonDecode(utf8.decode(await r.decrypt(env, concat([c.card.ed, me!.ed])))) as Map;
      if (epoch > c.epoch) {
        c.epoch = epoch;
        _sessions[cid] = r;
        await _saveContacts();
        await _requeue(cid);
      }
    } catch (e) {
      log?.call('could not decrypt message from ${c.name}: $e');
      return null;
    }
    await _saveSessions();
    if (p['k'] == 'sync') return id;
    final ts = p['ts'] as int? ?? DateTime.now().millisecondsSinceEpoch;
    // Written while I had them blocked: taken off their phone, never shown.
    if (c.blockedAt > 0 && ts >= c.blockedAt && ts <= c.unblockedAt) return id;
    // Count it before announcing it: listeners of 'message' read [Contact.unread].
    c.unread++;
    await _addMsg(cid, Msg(id, false, ts, p['x'] as String? ?? '', p['k'] as String? ?? 'text', 'received'));
    return id;
  }

  Future<void> markSent(String cid, String id) => _setStatus(cid, id, 'sent');

  Future<void> ack(String cid, String id) async {
    _outbox[cid]?.removeWhere((e) => e['id'] == id);
    await _saveOutbox();
    await _setStatus(cid, id, 'delivered');
  }

  List<Map<String, dynamic>> pending(String cid) => List.of(_outbox[cid] ?? const []);

  bool hasPending(String cid) => (_outbox[cid] ?? const []).isNotEmpty;

  Future<void> markRead(String cid) async {
    final c = contacts[cid];
    if (c == null || c.unread == 0) return;
    c.unread = 0;
    await _saveContacts();
  }

  /// Each side logs its own calls; nothing about a call is sent anywhere.
  /// [out]: this phone made the call.
  Future<void> logCall(String cid,
      {required bool out, required bool video, required String result, int secs = 0}) {
    final text = Msg.callText(out: out, video: video, result: result, secs: secs);
    return _addMsg(cid, Msg(newId(), out, DateTime.now().millisecondsSinceEpoch, text, 'call',
        out ? 'delivered' : 'received', video: video, result: result, secs: secs));
  }

  /// A sealed note through the doorbell: "I tried to call you", when the
  /// call itself could not get through.
  Future<bool> sendMissedNote(String cid, {required bool video}) =>
      sendRing(cid, 'note', {'x': Msg.callText(out: false, video: video, result: CallResult.missed), 'v': video});

  Future<void> _onNote(String cid, Map<String, dynamic> m) async {
    final video = m['v'] == true || (m['x'] as String? ?? '').contains('video');
    final c = contacts[cid]!;
    c.unread++;
    await _addMsg(cid, Msg(newId(), false, m['ts'] as int? ?? DateTime.now().millisecondsSinceEpoch,
        Msg.callText(out: false, video: video, result: CallResult.missed), 'call', 'received',
        video: video, result: CallResult.missed));
  }

  // ----------------------------------------------------------------- backup

  /// Left out of backups: sessions start over after a restore, the outbox is
  /// sealed again, and strands only last a day.
  static bool _inBackup(String doc) =>
      doc != 'sessions' && doc != 'outbox' && doc != 'strands' && !doc.startsWith('st-');

  /// What a backup keeps: who I am, contacts, messages, calls, photos and settings.
  Future<Map<String, dynamic>> exportArchive() async {
    final (docs, logs) = await store.names();
    return {
      'v': 1,
      'made': DateTime.now().millisecondsSinceEpoch,
      'identity': await vault.read('identity'),
      'docs': {for (final d in docs) if (_inBackup(d)) d: await store.readDoc(d)},
      'logs': {for (final l in logs) l: await store.readLog(l)},
    };
  }

  /// Puts a backup on this phone (before it has an identity) and loads it.
  /// Every conversation starts over in a new session: contacts follow as soon
  /// as they hear from this phone, and what was not delivered goes again.
  Future<void> importArchive(Map<String, dynamic> a) async {
    final identity = a['identity'];
    if (a['v'] != 1 || identity is! String || a['docs'] is! Map || a['logs'] is! Map) {
      throw const FormatException('not a Skibo backup');
    }
    await store.open(vault);
    for (final e in (a['docs'] as Map).entries) {
      if (_inBackup(e.key as String)) await store.writeDoc(e.key as String, e.value);
    }
    for (final e in (a['logs'] as Map).entries) {
      await store.writeLog(e.key as String, [for (final r in e.value as List) Map<String, dynamic>.from(r as Map)]);
    }
    await vault.write('identity', identity);
    contacts.clear();
    _sessions.clear();
    _outbox.clear();
    _msgs.clear();
    photos.clear();
    await load();
    final epoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    for (final c in contacts.values) {
      c.epoch = epoch;
    }
    await _saveContacts();
    for (final cid in contacts.keys.toList()) {
      await _requeue(cid, sync: true);
    }
  }

  String _logName(String cid) => 'm-${hex(Crypto.sha256(utf8b(cid)).sublist(0, 8))}';

  Future<List<Msg>> messages(String cid) async {
    final cached = _msgs[cid];
    if (cached != null) return cached;
    final list = <Msg>[];
    final byId = <String, Msg>{};
    for (final r in await store.readLog(_logName(cid))) {
      if (r.containsKey('u')) {
        byId[r['u']]?.st = r['st'] as String;
      } else {
        final m = Msg.fromJson(r);
        list.add(m);
        byId[m.id] = m;
      }
    }
    return _msgs[cid] = list;
  }

  Future<void> _addMsg(String cid, Msg m) async {
    (await messages(cid)).add(m);
    await store.append(_logName(cid), m.toJson());
    final c = contacts[cid];
    if (c != null) {
      c.lastText = m.text;
      c.lastTs = m.ts;
      await _saveContacts();
    }
    _emit('message', cid, m);
  }

  Future<void> _setStatus(String cid, String id, String st) async {
    for (final m in await messages(cid)) {
      if (m.id != id) continue;
      if ((_rank[st] ?? 0) <= (_rank[m.st] ?? 0)) return;
      m.st = st;
      await store.append(_logName(cid), {'u': id, 'st': st});
      _emit('status', cid, m);
      // Another message can arrive while the log write is pending.
      // The ID is unique, so never advance this iterator after awaiting.
      return;
    }
  }

  Future<void> _saveContacts() async {
    await store.writeDoc('contacts', [for (final c in contacts.values) c.toJson()]);
    _emit('contacts');
  }

  Future<void> _saveSessions() =>
      store.writeDoc('sessions', {for (final e in _sessions.entries) e.key: e.value.toJson()});

  Future<void> _saveOutbox() => store.writeDoc('outbox', _outbox);

  // ---------------------------------------------------------------- network

  /// A private or local address: on this network, not the internet.
  static bool isPrivate(InternetAddress a) => _private(a);

  static bool _private(InternetAddress a) {
    final r = a.rawAddress;
    if (a.type == InternetAddressType.IPv6) return (r[0] & 0xE0) != 0x20;
    return r[0] == 10 ||
        r[0] == 127 ||
        (r[0] == 172 && r[1] >= 16 && r[1] < 32) ||
        (r[0] == 192 && r[1] == 168) ||
        (r[0] == 100 && r[1] >= 64 && r[1] < 128);
  }

  /// Other users' devices that can tell us our public address (STUN).
  List<Map<String, dynamic>> iceServers() {
    final ps = dht.peers..sort((a, b) => b.seen.compareTo(a.seen));
    final public = ps.where((p) => !_private(p.ip)).take(4);
    final use = public.isNotEmpty ? public : ps.take(2);
    // A configured home device may not have rejoined the routing table yet.
    return [for (final addr in {..._homes, for (final p in use) p.addr}.take(6))
      {'urls': 'stun:$addr'}];
  }

  /// A plain-language read of how reachable this device is.
  Future<Map<String, Object>> networkInfo() async {
    final local = await dht.localAddrs();
    final v6 = local.any((a) => a.startsWith('['));
    final seen = <String, Set<int>>{};
    for (final o in dht.observed.values) {
      final pa = parseAddr(o);
      if (pa != null && pa.$1.type == InternetAddressType.IPv4) {
        (seen[pa.$1.address] ??= {}).add(pa.$2);
      }
    }
    String verdict;
    if (dht.observed.isEmpty) {
      verdict = 'unknown';
    } else if (seen.values.any((ports) => ports.length > 1)) {
      verdict = 'strict';
    } else if (dht.observed.values.any(local.contains)) {
      verdict = 'open';
    } else {
      verdict = 'friendly';
    }
    return {
      'peers': dht.peers.length,
      'port': dht.port,
      'local': local,
      'public': dht.observed.values.where((a) => !local.contains(a)).toSet().toList(),
      'ipv6': v6,
      'ipv6Out': v6 && !dht.noIpv6Route,
      'verdict': verdict,
    };
  }
}
