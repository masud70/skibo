import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:skibo_link/skibo_link.dart';

import 'invite.dart';
import 'models.dart';
import 'ratchet.dart';
import 'store.dart';

export 'models.dart';

/// The Skibo engine: who I am, my contacts, and what we write to each other,
/// kept encrypted on this phone. Getting it to the other phone is [link]'s
/// part. Routes include a direct link, a willing mutual contact, the
/// public directory and an optional Drive mailbox.
class SkiboNode implements LinkHost {
  final Store store;
  final Vault vault;

  /// Links to my contacts' phones (packages/skibo_link).
  late final SkiboLink link;
  Identity? me;
  final contacts = <String, Contact>{};
  final _sessions = <String, Ratchet>{};

  /// What a contact's phone does not have yet, oldest first: sealed messages,
  /// and rings (see [_ring]).
  final _outbox = <String, List<Map<String, dynamic>>>{};
  final _logs = <String, Future<List<Msg>>>{};
  final _turns = <String, Future<void>>{};
  List<String> _homes = [];

  /// People I deleted, and when they last used my invite (by their clock).
  /// Their hello of that time lies in the phone book for hours, and must not
  /// bring them back. If they use an invite again, they may ask again.
  final _deleted = <String, int>{};
  static String _deletedKey(String cid) => b64(Crypto.sha256(utf8b('skibo/deleted/$cid')).sublist(0, 9));
  final _events = StreamController<KEvent>.broadcast();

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
  Timer? _strandTimer, _bellTimer, _saveTimer;

  /// [createPeer], [scale] and [members] are for tests: another WebRTC, a
  /// faster clock, a phone book of their own.
  SkiboNode(
    this.store,
    this.vault, {
    int port = 47801,
    bool lan = true,
    PeerMaker? createPeer,
    double scale = 1,
    Iterable<Member> members = const [],
  }) {
    link = SkiboLink(this, port: port, lan: lan, createPeer: createPeer, scale: scale, members: members)
      ..onMessage = ((from, _, body) async => await receive(from, body) != null)
      ..onSent = markSent
      ..onDelivered = ack
      ..onRing = _onRing
      ..onInvite = ((token) => token == me?.token)
      ..onConnected = _onConnected;
  }

  set log(void Function(String)? f) => link.log = f;
  void Function(String)? get log => link.log;

  Stream<KEvent> get events => _events.stream;
  bool get hasIdentity => me != null;
  void _emit(String type, [String? cid, Object? data]) => _events.add(KEvent(type, cid, data));

  // ---------------------------------------------------------------- lifecycle

  Future<void> load() async {
    await store.open(vault);
    final idj = await vault.read('identity');
    if (idj != null) me = Identity.fromJson(jsonDecode(idj));
    _identity = null;
    for (final j in (await store.readDoc('contacts') as List? ?? const [])) {
      final c = Contact.fromJson(j);
      contacts[c.id] = c;
    }
    final s = await store.readDoc('sessions') as Map? ?? const {};
    s.forEach((k, v) => _sessions[k] = Ratchet.fromJson(Map<String, dynamic>.from(v)));
    final o = await store.readDoc('outbox') as Map? ?? const {};
    o.forEach((k, v) => _outbox[k] = [for (final e in v) Map<String, dynamic>.from(e)]);
    await store.deleteDoc('peers'); // 1.0.1 kept other phones' addresses there
    _homes = List<String>.from(await store.readDoc('homes') ?? const []);
    _deleted.addAll(Map<String, int>.from(await store.readDoc('deleted') as Map? ?? const {}));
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
    await _saveIdentity();
  }

  Future<void> rename(String name) async {
    me!.name = name.trim();
    await _saveIdentity();
    _emit('me');
  }

  Future<void> _saveIdentity() {
    _identity = null;
    return vault.write('identity', jsonEncode(me!.toJson()));
  }

  /// A new invite: links handed out before stop working, and whoever has one
  /// can no longer look up where this phone is. People already in contacts,
  /// and invites I am still waiting on, are not affected.
  Future<void> resetInvite() async {
    me!.token = newId(9);
    await _newBell();
  }

  /// Finds a way to my contacts from now on. Links themselves need WebRTC:
  /// see [SkiboLink.startLinks].
  Future<void> start() async {
    _homes.forEach(link.wire.addHome);
    for (final cid in _outbox.keys.toList()) {
      await _offerAll(cid);
    }
    await link.start();
    _strandTimer = Timer.periodic(const Duration(minutes: 10), (_) => pruneStrands());
    _bellTimer = Timer.periodic(link.t.s(60), (_) => unawaited(_spreadBell()));
  }

  Future<void> stop() async {
    _strandTimer?.cancel();
    _bellTimer?.cancel();
    await link.stop();
    if (_saveTimer?.isActive ?? false) await _saveContacts();
    await Future.wait(_turns.values.toList());
    await store.settle();
  }

  /// Always-on Skibo devices the user runs themselves (a home computer running
  /// `tool/skibo_home.dart`): one more way for rings, on networks where the
  /// public phone book does not work.
  List<String> get homes => List.unmodifiable(_homes);

  /// Adds a home device by `host:port`. Returns false if it did not answer.
  Future<bool> addHome(String addr) async {
    final a = addr.trim();
    if (parseAddr(a) == null) throw const FormatException('Use the form 192.168.1.20:47801 or [2001:db8::1]:47801');
    final ok = await link.wire.ping(a);
    if (ok && !_homes.contains(a)) {
      _homes = [..._homes, a];
      link.wire.addHome(a);
      await store.writeDoc('homes', _homes);
    }
    return ok;
  }

  Future<void> removeHome(String addr) async {
    _homes = [for (final h in _homes) if (h != addr) h];
    link.wire.removeHome(addr);
    await store.writeDoc('homes', _homes);
  }

  // ---------------------------------------------------------------- profile

  /// Sets (or with null removes) my profile photo. Contacts fetch it the next
  /// time they link to this phone; Rtc tells the ones linked now.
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
      c.card = c.card.copyWith(name: n);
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

  /// I looked at a contact's strand. The first time, its owner hears of it
  /// with the next link or mail between us.
  Future<void> markStrandSeen(String owner, String id) async {
    if (!_seen.add('$owner/$id')) return;
    await _saveStrands();
    _emit('strands', owner);
    if (contacts[owner]?.blocked ?? true) return;
    await _ring(owner, 'strand-seen', {'id': id}, id: 'strand:$id', quiet: true);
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

  // ---------------------------------------------- what the links need to know

  LinkIdentity? _identity;

  @override
  LinkIdentity get identity => _identity ??= LinkIdentity(
    edSeed: me!.edSeed,
    ed: me!.ed,
    xSeed: me!.xSeed,
    x: me!.x,
    bell: me!.doorbell,
    oldBells: [for (final o in me!.oldBells) o.secret],
  );

  @override
  Iterable<LinkPeer> get peers => contacts.values;
  @override
  LinkPeer? peer(String id) => contacts[id];

  @override
  Future<Map<String, dynamic>> greeting(String id) async {
    final c = contacts[id];
    return {
      if (c?.tok != null) ...{'tok': c!.tok, 'at': c.tokAt},
      'card': _card().toJson(),
    };
  }

  @override
  Future<void> learned(String id, List<String> addrs) async {
    final c = contacts[id];
    if (c == null) return;
    final all = _merge(addrs, c.addrs);
    if (all.join(' ') == c.addrs.join(' ')) return;
    c.addrs = all;
    // Nothing on the screen depends on these, and more may follow.
    if (!(_saveTimer?.isActive ?? false)) {
      _saveTimer = Timer(const Duration(seconds: 1), () => unawaited(_writeContacts()));
    }
  }

  /// Newest first. Older addresses stay for a while: a phone comes back to
  /// the same Wi-Fi.
  static List<String> _merge(List<String> fresh, List<String> old) => {
    for (final a in fresh.take(12))
      if (parseAddr(a) case (final ip, final port) when port > 0 && port < 65536 && !ip.isLoopback && Door.sendable(ip)) a,
    ...old,
  }.take(12).toList();

  @override
  Future<Object?> loadDoc(String name) => store.readDoc('net-$name');
  @override
  Future<void> saveDoc(String name, Object? json) => store.writeDoc('net-$name', json);

  /// A link to this contact just came up.
  void _onConnected(String cid) {
    final c = contacts[cid];
    if (c == null) return;
    if (c.tok != null) {
      c.tok = null; // they answered, so they know me
      unawaited(_saveContacts());
    }
    _emit('linked', cid);
  }

  // ------------------------------------------------------------------ rings

  /// A short message that is no part of the conversation. It waits in the
  /// outbox like one until it arrived. [quiet]: it goes along when there is a
  /// way, but is no reason to look for one.
  Future<void> _ring(String cid, String type, Map<String, dynamic> body, {String? id, bool quiet = false}) async {
    final e = {'id': id ?? newId(), 'r': type, 'b': body, if (quiet) 'q': true};
    (_outbox[cid] ??= [])
      ..removeWhere((o) => o['id'] == e['id'])
      ..add(e);
    await _saveOutbox();
    await _offer(cid, e);
  }

  /// Takes rings of this type back that did not arrive yet.
  List<Map<String, dynamic>> _withdraw(String cid, String type) {
    final had = [...?_outbox[cid]?.where((e) => e['r'] == type)];
    for (final e in had) {
      _outbox[cid]!.remove(e);
      link.cancelMessage(cid, e['id'] as String);
    }
    return had;
  }

  Future<void> _offer(String cid, Map<String, dynamic> e) {
    final id = e['id'] as String, quiet = e['q'] == true;
    return e['r'] is String
        ? link.sendRing(cid, e['r'] as String, Map<String, dynamic>.from(e['b'] as Map), id: id, quiet: quiet)
        : link.sendMessage(cid, id, {...e}..remove('q'), quiet: quiet);
  }

  Future<void> _offerAll(String cid) async {
    if (contacts[cid]?.blocked ?? true) return;
    for (final e in [...?_outbox[cid]]) {
      await _offer(cid, e);
    }
  }

  /// A ring arrived; its sender was checked. True if it was in order.
  Future<bool> _onRing(String cid, String type, Map<String, dynamic> m) async {
    if (contacts[cid]?.blocked ?? false) return false;
    final card = PeerCard.tryParse(m['card']);
    if (card != null && card.id != cid) return false;
    // Any ring holding my invite token introduces its sender, whatever else it
    // carries.
    if (m['tok'] != null) {
      // Someone new must hold my current invite. A contact may still send an
      // older token: my welcome, which stops that, has not reached them yet.
      final isNew = !contacts.containsKey(cid), at = m['at'] is int ? m['at'] as int : 0;
      if (card == null || (isNew && (m['tok'] != me!.token || at <= (_deleted[_deletedKey(cid)] ?? -1)))) return false;
      (await _upsert(card, known: false, askedAt: at)).bellAt = 0;
      unawaited(_sendCard(cid, quiet: !isNew));
      if (isNew) _emit('contact-added', cid);
    }
    final c = contacts[cid];
    if (c == null) return false; // a stranger without my invite
    if (c.tok != null) {
      c.tok = null; // they rang me, so they know me
      await _saveContacts();
    }
    switch (type) {
      case 'welcome':
        if (card == null) return false;
        await _upsert(card);
      case 'note':
        await _onNote(cid, m);
      case 'seen':
        await _onSeen(cid, m['ids']);
      case 'strand-seen' when m['id'] is String:
        await onStrandSeen(cid, m['id'] as String);
    }
    return true;
  }

  // --------------------------------------------------------------- contacts

  PeerCard _card([List<String> addrs = const []]) =>
      PeerCard(me!.name, me!.ed, me!.x, me!.doorbell, addrs, bellAt: me!.bellAt);

  /// Takes a card that came signed by the person it names. [known]: for
  /// someone new, whether I chose them (see [Contact.known]). [askedAt]: they
  /// used my invite.
  Future<Contact> _upsert(PeerCard card, {bool known = true, int askedAt = 0}) async {
    final had = contacts[card.id];
    final c = had ?? (contacts[card.id] = Contact(card, const [], known: known));
    c.askedAt = max(c.askedAt, askedAt);
    // An older card can come late: its doorbell secret is out of date.
    had
      ?..card = card.bellAt >= had.card.bellAt
          ? card
          : card.copyWith(doorbell: had.card.doorbell, bellAt: had.card.bellAt)
      ..proven = true;
    c.addrs = _merge(card.addrs, c.addrs);
    await _saveContacts();
    if (link.running) unawaited(link.contactsChanged(c.id));
    return c;
  }

  /// My card for a contact: they are new here, or my doorbell secret is.
  Future<void> _sendCard(String cid, {bool quiet = true}) async {
    if (contacts[cid]?.blocked ?? true) return;
    _withdraw(cid, 'welcome');
    await _ring(cid, 'welcome', {'card': _card().toJson()}, id: 'welcome:${me!.bellAt}', quiet: quiet);
  }

  Future<String> inviteLink() async =>
      (await Invite.make(me!.edSeed, _card(await link.addresses()), me!.token, members: link.membersForInvite())).toLink();

  /// Adds the person behind an invite link and rings them with my card.
  Future<Contact> addFromInvite(String text) async {
    final inv = Invite.parse(text);
    if (inv == null) throw const FormatException('That is not a Skibo invite link.');
    if (bytesEqual(inv.card.ed, me!.ed)) {
      throw const FormatException('That is your own invite link.');
    }
    if (inv.sig == null) throw const FormatException('This invite link is from an older Skibo. Ask for a new one.');
    if (!await inv.genuine()) throw const FormatException('This invite link is damaged. Ask for a new one.');
    link.learnMembers(inv.members);
    final c = await _upsert(inv.card);
    final wasBlocked = c.blocked;
    c
      ..tok = inv
          .token // kept until they answer; see Contact.tok
      ..tokAt = DateTime.now().millisecondsSinceEpoch
      ..known = true
      ..blocked = false; // adding someone again unblocks them
    await _saveContacts();
    _emit('contact-added', c.id);
    if (wasBlocked) await _offerAll(c.id);
    // Who I am, for whenever their phone is there.
    _withdraw(c.id, 'hello');
    await _ring(c.id, 'hello', await greeting(c.id), id: 'hello:${me!.bellAt}');
    if (link.running) unawaited(link.contactsChanged(c.id));
    return c;
  }

  /// A manual rendezvous when neither phone finds the other: a few sealed
  /// words for one contact, sent by hand with another app. Never holds my own
  /// invite token.
  Future<String> connectionLink(String cid) async => webLink('connect', (await link.introduction(cid))!);

  Future<Contact> applyConnectionLink(String text) async {
    const invalid = FormatException('This connection link is invalid, expired or meant for someone else.');
    final code = linkCode('connect', text);
    if (code == null || code.isEmpty || code.length > 16000) throw invalid;
    final ring = await link.readIntroduction(code);
    if (ring == null) throw invalid;
    final cid = b64(ring.from), m = ring.msg, had = contacts[cid];
    if (had?.blocked ?? false) throw invalid;
    if (m['tok'] == me!.token) {
      // A return link can finish an invitation from behind a different router.
      final card = PeerCard.tryParse(m['card']);
      if (card == null || card.id != cid || cid == me!.id) throw invalid;
      await _upsert(card, known: false, askedAt: m['at'] is int ? m['at'] as int : 0);
      unawaited(_sendCard(cid, quiet: false));
      if (had == null) _emit('contact-added', cid);
    } else if (had == null) {
      throw invalid;
    }
    link.introduced(ring);
    return contacts[cid]!;
  }

  /// True until a contact I added from their invite has answered.
  bool isUnconfirmed(String cid) => contacts[cid]?.tok != null;

  Future<void> setVerified(String cid, bool v) async {
    contacts[cid]?.verified = v;
    await _saveContacts();
  }

  Future<void> deleteContact(String cid) async {
    final c = contacts.remove(cid);
    if (c == null) return;
    _deleted[_deletedKey(cid)] = c.askedAt;
    while (_deleted.length > 500) {
      _deleted.remove(_deleted.keys.first);
    }
    link.forget(cid);
    // After whatever of theirs is just being read.
    await _inTurn(cid, () async {
      if (contacts.containsKey(cid)) return; // added again already
      _sessions.remove(cid);
      _outbox.remove(cid);
      _logs.remove(cid);
      photos.remove(cid);
      await store.deleteLog(_logName(cid));
      if (c.photoV.isNotEmpty) await store.deleteDoc(_photoDoc(cid));
      (await calls()).removeWhere((e) => e.$1 == cid);
      await Future.wait([_saveContacts(), _saveSessions(), _saveOutbox(), _saveCalls()]);
      await store.writeDoc('deleted', _deleted);
      await pruneStrands();
    });
    if (!c.blocked) await _newBell();
  }

  /// Blocked: see [Contact.blocked]. Their strands leave this phone at once,
  /// and they can no longer find out where this phone is.
  Future<void> setBlocked(String cid, bool blocked) async {
    final c = contacts[cid];
    if (c == null || c.blocked == blocked) return;
    c.blocked = blocked;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (blocked) {
      c
        ..blockedAt = now
        ..unread = 0;
      for (final s in _strands.remove(cid) ?? const <Strand>[]) {
        await _dropStrand(cid, s);
      }
      await _saveStrands();
      link.forget(cid);
    } else {
      c.unblockedAt = now;
    }
    await _saveContacts();
    _emit(blocked ? 'blocked' : 'unblocked', cid);
    if (blocked) return _newBell();
    await _offerAll(cid);
    await _sendCard(cid);
    if (link.running) unawaited(link.contactsChanged(cid));
  }

  /// Someone who added me becomes a contact I chose (see [Contact.known]).
  Future<void> accept(String cid) async {
    final c = contacts[cid];
    if (c == null || c.known) return;
    c.known = true;
    await _saveContacts();
    _emit('accepted', cid);
    if (c.unread == 0) await _tellSeen(c, _maxSeen);
    if (link.running) unawaited(link.contactsChanged(cid));
  }

  String safetyNumberWith(String cid) => safetyNumber(me!.ed, contacts[cid]!.card.ed);

  // --------------------------------------------------------- a new doorbell

  static const _day = 24 * 3600 * 1000;

  /// When someone must not find this phone any more. All other contacts get
  /// the new secret with my card. Until they have it they can still ring at
  /// the old place, but it no longer says where I am.
  Future<void> _newBell() async {
    final me = this.me;
    if (me == null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    me
      ..oldBells = [OldBell(me.doorbell, me.bellAt, now + 7 * _day), ...me.oldBells].take(4).toList()
      ..doorbell = randomBytes(32)
      ..bellAt = max(now, me.bellAt + 1);
    await _saveIdentity();
    await link.bellChanged();
    await Future.wait([for (final cid in contacts.keys.toList()) _sendCard(cid)]);
  }

  final _toldBell = <String, int>{};

  /// Contacts I rarely write with would go on looking for me at an old place.
  /// So as long as some do, I go and tell one of them a minute, each once a
  /// day. An old place is given up after a week, or a month if someone who
  /// could not be told still relies on it.
  Future<void> _spreadBell() async {
    final me = this.me;
    if (me == null || me.oldBells.isEmpty || !link.running) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final behind = [for (final c in contacts.values) if (!c.blocked && c.bellAt < me.bellAt) c];
    final keep = [
      for (final o in me.oldBells)
        if (now < o.until || (now < o.until + 23 * _day && behind.any((c) => c.bellAt <= o.at))) o,
    ];
    if (keep.length < me.oldBells.length) {
      me.oldBells = keep;
      await _saveIdentity();
    }
    for (final c in behind) {
      if (now - (_toldBell[c.id] ?? 0) < _day) continue;
      _toldBell[c.id] = now;
      return link.retry(c.id);
    }
  }

  // --------------------------------------------------------------- messages

  /// One after another for each contact: two messages must not change the
  /// same session at the same time.
  Future<T> _inTurn<T>(String cid, Future<T> Function() f) {
    final r = (_turns[cid] ?? Future.value()).then((_) => f());
    final done = r.then<void>((_) {}, onError: (_) {});
    _turns[cid] = done;
    done.whenComplete(() => identical(_turns[cid], done) ? _turns.remove(cid) : null);
    return r;
  }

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
    await _sealAgain(cid, sync: sync);
    await Future.wait([_saveSessions(), _saveOutbox()]);
    await _offerAll(cid);
  }

  Future<void> _sealAgain(String cid, {required bool sync, bool quiet = false}) async {
    final out = <Map<String, dynamic>>[];
    for (final m in await messages(cid)) {
      if (!m.out || m.kind != 'text' || (m.st != 'pending' && m.st != 'sent')) continue;
      out.add(await _seal(cid, m.id, {'id': m.id, 'ts': m.ts, 'k': 'text', 'x': m.text}));
    }
    if (out.isEmpty && sync) out.add({...await _seal(cid, newId(), {'k': 'sync'}), if (quiet) 'q': true});
    for (final e in _outbox[cid] ?? const <Map<String, dynamic>>[]) {
      e['r'] is String ? out.add(e) : link.cancelMessage(cid, e['id'] as String);
    }
    _outbox[cid] = out;
  }

  /// They wrote in a session I left (I restored a backup): ask them to start over.
  Future<void> _askToStartOver(String cid) async {
    final c = contacts[cid]!;
    // Already on its way, and not only when there happens to be one.
    if ((_outbox[cid] ?? const []).any((e) => e['e'] == c.epoch && e['q'] != true)) return;
    await _requeue(cid, sync: true);
  }

  Future<Msg> sendText(String cid, String text) async {
    // Writing to someone who added me is choosing them.
    if (contacts[cid]?.known == false) await accept(cid);
    final m = Msg(newId(), true, DateTime.now().millisecondsSinceEpoch, text, 'text', 'pending');
    await _addMsg(cid, m);
    await _inTurn(cid, () async {
      if (_outbox[cid]?.any((e) => e['id'] == m.id) ?? false) return; // by [_requeue]
      final env = await _seal(cid, m.id, {'id': m.id, 'ts': m.ts, 'k': 'text', 'x': text});
      await _saveSessions();
      (_outbox[cid] ??= []).add(env);
      await _saveOutbox();
      await _offer(cid, env);
    });
    return m;
  }

  /// Handles an envelope from a contact. Returns the id to acknowledge,
  /// or null if it could not be read.
  Future<String?> receive(String cid, Map<String, dynamic> env) => _inTurn(cid, () => _receive(cid, env));

  Future<String?> _receive(String cid, Map<String, dynamic> env) async {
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
    if (_whileBlocked(c, ts)) return id;
    // Count it before announcing it: listeners of 'message' read [Contact.unread].
    c.unread++;
    await _addMsg(cid, Msg(id, false, ts, p['x'] as String? ?? '', p['k'] as String? ?? 'text', 'received'));
    return id;
  }

  /// From the time I had them blocked: taken off their phone, never shown.
  static bool _whileBlocked(Contact c, int ts) => c.blockedAt > 0 && ts >= c.blockedAt && ts <= c.unblockedAt;

  Future<void> markSent(String cid, String id) => _setStatus(cid, id, 'sent');

  /// Their phone has it: a message, or a ring of mine.
  Future<void> ack(String cid, String id) async {
    final e = _outbox[cid]?.where((e) => e['id'] == id).firstOrNull;
    if (e != null) {
      _outbox[cid]!.remove(e);
      if (_outbox[cid]!.isEmpty) _outbox.remove(cid);
      await _saveOutbox();
    }
    final type = e?['r'];
    if (type is! String) return _setStatus(cid, id, 'delivered');
    final c = contacts[cid];
    if (c == null || (type != 'hello' && type != 'welcome')) return;
    // They know me, and my doorbell secret from the card that went along.
    c.bellAt = max(c.bellAt, int.tryParse(id.split(':').last) ?? 0);
    if (type == 'hello') c.tok = null;
    await _saveContacts();
  }

  /// Messages on their way to this contact, sealed.
  List<Map<String, dynamic>> pending(String cid) => [
    for (final e in _outbox[cid] ?? const <Map<String, dynamic>>[]) if (e['r'] is! String) e,
  ];

  Future<void> markRead(String cid) async {
    final c = contacts[cid];
    if (c == null || c.unread == 0) return;
    final n = c.unread;
    c.unread = 0;
    await _saveContacts();
    await _tellSeen(c, n);
  }

  static const _maxSeen = 300;

  /// Tells a contact that I read their last [n] messages. Someone I did not
  /// choose does not hear of it.
  Future<void> _tellSeen(Contact c, int n) async {
    if (!c.known || c.blocked) return;
    final ids = <String>{}, all = await messages(c.id);
    for (var i = all.length - 1; i >= 0 && ids.length < min(n, _maxSeen); i--) {
      if (!all[i].out && all[i].kind == 'text') ids.add(all[i].id);
    }
    if (ids.isEmpty) return;
    // Together with what they have not heard of yet.
    for (final e in _withdraw(c.id, 'seen')) {
      ids.addAll(((e['b'] as Map)['ids'] as List).cast<String>());
    }
    await _ring(c.id, 'seen', {'ids': ids.take(_maxSeen).toList()}, quiet: true);
  }

  /// A contact read these messages of mine.
  Future<void> _onSeen(String cid, Object? ids) async {
    if (ids is! List) return;
    final left = ids.whereType<String>().toSet(), now = <String>[];
    for (final m in (await messages(cid)).reversed) {
      if (left.isEmpty) break;
      if (!left.remove(m.id) || !m.out || m.kind != 'text' || !m.advances('seen')) continue;
      m.st = 'seen';
      now.add(m.id);
    }
    if (now.isEmpty) return;
    await store.append(_logName(cid), {'u': now, 'st': 'seen'});
    // Then they have them, even if that word got lost.
    final out = _outbox[cid], n = out?.length;
    out?.removeWhere((e) => now.contains(e['id']));
    if (out?.length != n) await _saveOutbox();
    for (final id in now) {
      link.cancelMessage(cid, id);
    }
    _emit('status', cid);
  }

  // ------------------------------------------------------------------ calls

  /// Each side logs its own calls; nothing about a call is sent anywhere.
  /// [out]: this phone made the call.
  Future<void> logCall(String cid,
      {required bool out, required bool video, required String result, int secs = 0}) {
    final text = Msg.callText(out: out, video: video, result: result, secs: secs);
    return _addMsg(cid, Msg(newId(), out, DateTime.now().millisecondsSinceEpoch, text, 'call',
        out ? 'delivered' : 'received', video: video, result: result, secs: secs));
  }

  /// "I tried to call you", when the call itself could not get through. It
  /// goes the way messages go.
  Future<void> sendMissedNote(String cid, {required bool video}) =>
      _ring(cid, 'note', {'id': newId(), 'at': DateTime.now().millisecondsSinceEpoch, 'video': video});

  Future<void> _onNote(String cid, Map<String, dynamic> m) async {
    final id = m['id'], at = m['at'], video = m['video'] == true, c = contacts[cid]!;
    if (id is! String || at is! int || _whileBlocked(c, at)) return;
    if ((await messages(cid)).any((x) => x.id == id)) return; // it came twice
    c.unread++;
    await _addMsg(cid, Msg(id, false, at,
        Msg.callText(out: false, video: video, result: CallResult.missed), 'call', 'received',
        video: video, result: CallResult.missed));
  }

  static const _maxCalls = 500;
  Future<List<(String, Msg)>>? _calls;

  /// The last calls with everyone, newest first. Kept apart from the
  /// conversations too, so that nobody has to read all of them for this.
  Future<List<(String, Msg)>> calls() => _calls ??= () async {
    final saved = await store.readDoc('calls');
    if (saved is List) return [for (final e in saved) (e[0] as String, Msg.fromJson(e[1] as Map))];
    final all = <(String, Msg)>[
      for (final cid in contacts.keys.toList())
        for (final m in await _readMessages(cid))
          if (m.kind == 'call') (cid, m),
    ]..sort((a, b) => b.$2.ts.compareTo(a.$2.ts));
    return all.take(_maxCalls).toList();
  }();

  Future<void> _saveCalls() async {
    final all = await calls();
    await store.writeDoc('calls', () => [for (final (cid, m) in all) [cid, m.toJson()]]);
  }

  // ----------------------------------------------------------------- backup

  /// Left out of backups: sessions start over after a restore, the outbox is
  /// sealed again, strands only last a day, and the way to other phones is
  /// found anew.
  static bool _inBackup(String doc) =>
      !const {'sessions', 'outbox', 'strands', 'net-link', 'net-helping'}.contains(doc) && !doc.startsWith('st-');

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
    _logs.clear();
    _calls = null;
    photos.clear();
    await load();
    // I may have made a new doorbell secret since: mine must be newer still.
    await _newBell();
    final epoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    for (final c in contacts.values) {
      c.epoch = epoch;
    }
    await _saveContacts();
    for (final cid in contacts.keys.toList()) {
      await _sealAgain(cid, sync: true, quiet: true);
      _logs.remove(cid); // read again when it is opened
    }
    await Future.wait([_saveSessions(), _saveOutbox()]);
  }

  String _logName(String cid) => 'm-${hex(Crypto.sha256(utf8b(cid)).sublist(0, 8))}';

  Future<List<Msg>> messages(String cid) => _logs[cid] ??= _readMessages(cid);

  Future<List<Msg>> _readMessages(String cid) async {
    final list = <Msg>[];
    final byId = <String, Msg>{};
    for (final r in await store.readLog(_logName(cid))) {
      final u = r['u'];
      if (u != null) {
        for (final id in u is List ? u : [u]) {
          byId[id]?.st = r['st'] as String;
        }
      } else {
        final m = Msg.fromJson(r);
        list.add(m);
        byId[m.id] = m;
      }
    }
    return list;
  }

  Future<void> _addMsg(String cid, Msg m) async {
    (await messages(cid)).add(m);
    await store.append(_logName(cid), m.toJson());
    if (m.kind == 'call') {
      final all = await calls();
      if (!all.any((e) => e.$2.id == m.id)) {
        final i = all.indexWhere((e) => e.$2.ts <= m.ts);
        all.insert(i < 0 ? all.length : i, (cid, m));
        if (all.length > _maxCalls) all.removeLast();
      }
      await _saveCalls();
    }
    final c = contacts[cid];
    if (c != null) {
      c.lastText = m.text;
      c.lastTs = m.ts;
      await _saveContacts();
    }
    _emit('message', cid, m);
  }

  Future<void> _setStatus(String cid, String id, String st) async {
    final m = (await messages(cid)).where((m) => m.id == id).lastOrNull;
    if (m == null || !m.advances(st)) return;
    m.st = st;
    await store.append(_logName(cid), {'u': id, 'st': st});
    _emit('status', cid, m);
  }

  Future<void> _saveContacts() async {
    await _writeContacts();
    _emit('contacts');
  }

  Future<void> _writeContacts() {
    _saveTimer?.cancel();
    return store.writeDoc('contacts', () => [for (final c in contacts.values) c.toJson()]);
  }

  Future<void> _saveSessions() =>
      store.writeDoc('sessions', () => {for (final e in _sessions.entries) e.key: e.value.toJson()});

  Future<void> _saveOutbox() => store.writeDoc('outbox', _outbox);
}
