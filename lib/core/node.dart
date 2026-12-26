import 'dart:async';
import 'dart:convert';
import 'dart:io' show File, FileSystemException;
import 'dart:math';
import 'dart:typed_data';

import 'package:skibo_link/skibo_link.dart';

import 'invite.dart';
import 'media.dart';
import 'models.dart';
import 'ratchet.dart';
import 'store.dart';

export 'models.dart';

part 'groups.dart';
part 'history.dart';
part 'passing.dart';
part 'sync.dart';

/// The Skibo engine: who I am, my contacts, and what we write to each other,
/// kept encrypted on this phone. Getting it to the other phone is [link]'s
/// part. Routes include a direct link, a willing mutual contact, the
/// public directory and an optional Drive mailbox.
class SkiboNode implements LinkHost {
  final Store store;
  late final mediaFiles = MediaFiles(store.dir);
  final Vault vault;
  ReceiveRule receiveRule = ReceiveRule.ask;
  Future<String> Function(Attachment, Stream<Uint8List>)? publishGallery;
  Future<bool> Function(String, int)? validGallery;
  Future<bool> Function(String, int)? deleteGallery;
  final _deletions = <String, Map<(bool, String), _Deletion>>{};

  /// Mine that are in no chat here any more, but not with the other side yet:
  /// just the size of a file I deleted, or all of a message in a chat I
  /// cleared (see [MessageDeletion.clearChat]).
  final _deliveryOnly = <String, Map<String, Msg>>{};
  int _historyRevision = 0;
  int get historyRevision => _historyRevision;
  Stream<Uint8List> Function(String)? readGallery;
  final _publishing = <Msg, Future<void>>{};
  final _preparing = <String, List<Msg>>{};
  List<Msg> preparing(String cid) => _preparing[cid] ?? const [];
  final _withdrawn = <String, Set<String>>{};
  bool mayReceive(Msg m) => m.st == 'waiting' && (m.approved || receiveRule.allows(m.media!.size));

  /// Links to my contacts' phones (packages/skibo_link).
  late final SkiboLink link;
  Identity? me;

  /// Everyone our phones reach: my contacts, and those I only share a group
  /// with ([Contact.groupOnly]).
  final contacts = <String, Contact>{};

  /// My contacts, for lists and counts.
  Iterable<Contact> get people => contacts.values.where((c) => !c.groupOnly);
  final groups = <String, Group>{};

  /// Groups I deleted from this phone: the last invite (its time, and from
  /// whom) and the tag of my card, so that nothing old brings them back.
  final _goneGroups = <String, List<Object?>>{};

  /// Invitations to groups from people I have not accepted yet: person ->
  /// group -> what it says. They wait as those people's messages do.
  final _earlyInvites = <String, Map<String, Map<String, Object?>>>{};

  // Handing on what others missed: see [Passing].
  final _kept = <String, Future<Map<(String, String), _Kept>>>{};
  final _greetTimers = <String, Timer>{};

  /// What a member last said about a group, when I lacked nothing they have.
  final _agreed = <String, String>{};

  /// When I sent someone my list; when a group last met another member, when I
  /// went to look for one, and when I went to someone for a file.
  final _listed = <String, DateTime>{}, _met = <String, DateTime>{};
  final _asked = <String, DateTime>{}, _sought = <String, DateTime>{};

  /// A contact or a group, by its ID.
  Chat? chat(String id) => contacts[id] ?? groups[id];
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
  Timer? _strandTimer, _bellTimer, _saveTimer, _partTimer, _groupTimer;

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
    await _loadGroups();
    await _loadDeletions();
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
    for (final g in groups.values) {
      if (g.photoV.isEmpty) continue;
      final d = await store.readDoc(_photoDoc(g.id));
      d is String ? photos[g.id] = unb64(d) : g.photoV = '';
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
    var minutes = 0;
    void look(Timer? _) {
      catchUp();
      unawaited(_seekFiles());
      if (minutes++ % 360 == 1) unawaited(tidyShared());
    }

    // Links to contacts come first.
    _groupTimer = Timer(link.t.s(12), () {
      look(null);
      _groupTimer = Timer.periodic(link.t.s(60), look);
    });
    _bellTimer = Timer.periodic(link.t.s(60), (_) => unawaited(_spreadBell()));
    if (contacts.values.any((c) => c.groupOnly)) unawaited(_dropStrangers());
  }

  Future<void> stop() async {
    _strandTimer?.cancel();
    _bellTimer?.cancel();
    _partTimer?.cancel();
    _groupTimer?.cancel();
    for (final t in _greetTimers.values) {
      t.cancel();
    }
    _greetTimers.clear();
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
    _homes = [
      for (final h in _homes)
        if (h != addr) h,
    ];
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
    if (n.isNotEmpty && n.length <= 60 && n != c.card.name) {
      c.card = c.card.copyWith(name: n);
      await _saveContacts();
    }
    if (photoV == c.photoV) return false;
    if (photoV.isEmpty) await onPhoto(cid, '', null);
    return photoV.isNotEmpty;
  }

  /// Whether their Skibo knows groups.
  Future<void> setGroups(String cid, bool on) async {
    final c = contacts[cid];
    if (c == null || c.groups == on) return;
    c.groups = on;
    await _saveContacts();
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
  static bool isImage(Uint8List b) => Attachment.isImage(b);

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
    's': {
      for (final e in _strands.entries) e.key: [for (final s in e.value) s.toJson()],
    },
    'v': {for (final e in _views.entries) e.key: e.value.toList()},
    'seen': _seen.toList(),
  });

  String _strandDoc(String owner, String id) => 'st-${hex(Crypto.sha256(utf8b('$owner/$id')).sublist(0, 10))}';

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
      if (parseAddr(a) case (final ip, final port) when port > 0 && port < 65536 && !ip.isLoopback && Door.sendable(ip))
        a,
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
    if (groups.isNotEmpty) unawaited(_greetIn(cid));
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

  /// Takes rings of this type back that did not arrive yet; with [which], only
  /// those whose body fits.
  List<Map<String, dynamic>> _withdraw(String cid, String type, [bool Function(Map body)? which]) {
    final had = [...?_outbox[cid]?.where((e) => e['r'] == type && (which?.call(e['b'] as Map) ?? true))];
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
        : link.sendMessage(
            cid,
            id,
            {...e}
              ..remove('q')
              ..remove('g'),
            quiet: quiet,
          );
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
      final isNew = contacts[cid]?.groupOnly ?? true, at = m['at'] is int ? m['at'] as int : 0;
      if (card == null || (isNew && (m['tok'] != me!.token || at <= (_deleted[_deletedKey(cid)] ?? -1)))) return false;
      _becomeContact(await _upsert(card, known: false, askedAt: at)).bellAt = 0;
      unawaited(_sendCard(cid, quiet: !isNew));
      if (isNew) _emit('contact-added', cid);
    }
    final c = contacts[cid];
    if (c == null) return false; // a stranger without my invite
    if (c.tok != null) {
      c.tok = null; // they rang me, so they know me
      await _saveContacts();
    }
    if (type.startsWith('group-')) return _onGroupRing(c, type, m);
    // From someone who is no contact, only what groups need.
    if (c.groupOnly && type != 'welcome') return true;
    switch (type) {
      case 'welcome':
        if (card == null) return false;
        await _upsert(card);
      case 'note':
        await _onNote(cid, m);
      case 'seen':
        await _onSeen(cid, m['ids']);
      case 'media-permission' when m['id'] is String && m['rev'] is int && m['ask'] is bool:
        await _inTurn(cid, () async {
          final item = (await messages(cid)).where((x) => x.canUnsend && x.id == m['id']).firstOrNull;
          final revision = m['rev'] as int;
          if (item == null || revision <= item.permissionRevision) return;
          item.permissionRevision = revision;
          item.awaitingPermission = m['ask'] == true;
          await store.append(_logName(cid), {'u': item.id, 'revision': revision, 'ask': item.awaitingPermission});
          _emit('status', cid, item);
        });
      case 'delete-message':
        return _inTurn(cid, () => _receiveDeletion(c, m));
      case 'media-cancel' when m['id'] is String:
        final id = m['id'] as String;
        if (!RegExp(r'^[A-Za-z0-9_-]{16}$').hasMatch(id)) return false;
        await _inTurn(cid, () async {
          final target = (await messages(cid)).where((x) => !x.out && x.id == id).firstOrNull;
          if (target == null) {
            // A cancellation can arrive by a faster path than the offer.
            if ((_withdrawn[cid] ??= {}).add(id)) await store.append(_logName(cid), {'cancel': id});
          } else if (target.media != null && !target.complete) {
            await _cancel(c, target);
          }
        });
      case 'media-ok' when m['id'] is String:
        await _setStatus(cid, m['id'] as String, 'delivered', mediaOnly: true);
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

  /// Someone from a group added me, or I them.
  Contact _becomeContact(Contact c) {
    if (c.groupOnly) {
      c
        ..groupOnly = false
        ..partedAt = 0
        ..added = DateTime.now().millisecondsSinceEpoch;
    }
    return c;
  }

  /// My card for a contact: they are new here, or my doorbell secret is.
  Future<void> _sendCard(String cid, {bool quiet = true}) async {
    if (contacts[cid]?.blocked ?? true) return;
    _withdraw(cid, 'welcome');
    await _ring(cid, 'welcome', {'card': _card().toJson()}, id: 'welcome:${me!.bellAt}', quiet: quiet);
  }

  Future<String> inviteLink() async => (await Invite.make(
    me!.edSeed,
    _card(await link.addresses()),
    me!.token,
    members: link.membersForInvite(),
  )).toLink();

  /// Adds the person behind an invite link and rings them with my card. Someone
  /// I blocked is only added again with [unblock]: I was asked, and said yes.
  Future<Contact> addFromInvite(String text, {bool unblock = false}) async {
    final inv = Invite.parse(text);
    if (inv == null) throw const FormatException('That is not a Skibo invite link.');
    if (bytesEqual(inv.card.ed, me!.ed)) {
      throw const FormatException('That is your own invite link.');
    }
    if (inv.sig == null) throw const FormatException('This invite link is from an older Skibo. Ask for a new one.');
    if (!await inv.genuine()) throw const FormatException('This invite link is damaged. Ask for a new one.');
    final had = contacts[inv.card.id], wasBlocked = had?.blocked ?? false, now = DateTime.now().millisecondsSinceEpoch;
    if (wasBlocked && !unblock) throw FormatException('You blocked ${had!.name}.');
    link.learnMembers(inv.members);
    final c = _becomeContact(await _upsert(inv.card));
    if (wasBlocked) c.unblockedAt = now; // what they wrote until now stays away
    c
      ..tok = inv
          .token // kept until they answer; see Contact.tok
      ..tokAt = now
      ..known = true
      ..blocked = false;
    await _saveContacts();
    _emit('contact-added', c.id);
    if (wasBlocked) await _offerAll(c.id);
    await _invitedEarly(c);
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
      final isNew = had?.groupOnly ?? true;
      _becomeContact(await _upsert(card, known: false, askedAt: m['at'] is int ? m['at'] as int : 0));
      unawaited(_sendCard(cid, quiet: false));
      if (isNew) _emit('contact-added', cid);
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

  /// Sets [Contact.alias], or takes it away when it is empty or says the same
  /// as their name.
  Future<void> setAlias(String cid, String alias) async {
    final c = contacts[cid];
    if (c == null) return;
    final a = alias.trim();
    c.alias = a.isEmpty || a == c.card.name ? null : a;
    await _saveContacts();
  }

  Future<void> deleteContact(String cid) async {
    final c = contacts[cid];
    if (c == null || c.groupOnly) return;
    await _forgetEarlyInvites(cid);
    // Someone I share a group with stays reachable for that, and only that.
    final shared = _sharesGroup(cid);
    if (shared) {
      c
        ..groupOnly = true
        ..known = false
        ..verified = false
        ..waitingMedia = false
        ..alias = null
        ..tok = null
        ..lastText = null
        ..lastTs = 0
        ..unread = 0
        ..clearedAt = 0;
      for (final s in _strands.remove(cid) ?? const <Strand>[]) {
        await _dropStrand(cid, s);
      }
    } else {
      contacts.remove(cid);
    }
    _historyRevision++;
    _deleted[_deletedKey(cid)] = c.askedAt;
    while (_deleted.length > 500) {
      _deleted.remove(_deleted.keys.first);
    }
    if (!shared) link.forget(cid);
    for (final m in preparing(cid)) {
      m.st = 'cancelled';
    }
    // After whatever of theirs is just being read.
    await _inTurn(cid, () async {
      if (contacts.containsKey(cid) != shared || contacts[cid]?.groupOnly == false) return; // added again already
      if (shared) {
        for (final e in [...?_outbox[cid]]) {
          final type = e['r'];
          if (e['g'] is String || (type is String && (type == 'welcome' || type.startsWith('group-')))) continue;
          _outbox[cid]!.remove(e);
          link.cancelMessage(cid, e['id'] as String);
        }
      } else {
        _sessions.remove(cid);
        _outbox.remove(cid);
        photos.remove(cid);
        if (c.photoV.isNotEmpty) await store.deleteDoc(_photoDoc(cid));
      }
      _logs.remove(cid);
      _withdrawn.remove(cid);
      if (_deliveryOnly.remove(cid) != null) await _saveDeliveries();
      await store.deleteLog(_logName(cid));
      await mediaFiles.deleteChat(cid);
      (await calls()).removeWhere((e) => e.$1 == cid);
      await Future.wait([_saveContacts(), _saveSessions(), _saveOutbox(), _saveCalls()]);
      await store.writeDoc('deleted', _deleted);
      await pruneStrands();
    });
    if (!c.blocked && !shared) await _newBell();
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
      await _forgetEarlyInvites(cid);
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
    await _invitedEarly(c);
    if (c.waitingMedia) {
      for (final m in await messages(cid)) {
        if (!m.out && m.st == 'offered') await _permission(c, m);
      }
    }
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
    final behind = [
      for (final c in contacts.values)
        if (!c.blocked && c.bellAt < me.bellAt) c,
    ];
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

  Future<Ratchet> _session(String cid) async => _sessions[cid] ??= await _newSession(cid, contacts[cid]!.epoch);

  /// A session as it starts, in [epoch]: from our two identities alone, so
  /// both phones arrive at the same one.
  Future<Ratchet> _newSession(String cid, int epoch) async {
    final c = contacts[cid]!;
    var sk = Ratchet.sharedSecret(await Crypto.dh(me!.xSeed, c.card.x), me!.ed, c.card.ed);
    if (epoch > 0) sk = Crypto.hkdf(sk, u64be(epoch), 'skibo/epoch/v1');
    return Ratchet.start(
      initiator: compareBytes(me!.ed, c.card.ed) < 0,
      sk: sk,
      myStaticSeed: me!.xSeed,
      myStaticPub: me!.x,
      theirStaticPub: c.card.x,
    );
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
    for (final m in [...?_deliveryOnly[cid]?.values, ...await messages(cid)]) {
      if (m.ts == 0) continue; // a file I deleted: what is on its way is all there is
      if (!m.out || m.historyOnly || (m.kind != 'text' && m.media == null) || (m.st != 'pending' && m.st != 'sent')) {
        continue;
      }
      out.add(await _seal(cid, m.id, _payload(m)));
    }
    out.addAll(await _lettersAgain(cid));
    if (out.isEmpty && sync) {
      out.add({
        ...await _seal(cid, newId(), {'k': 'sync'}),
        if (quiet) 'q': true,
      });
    }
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

  Map<String, Object?> _payload(Msg m) => {
    'id': m.id,
    'ts': m.ts,
    'k': m.kind,
    if (m.reply != null) 're': m.reply!.toJson(),
    if (m.media == null)
      'x': m.text
    else ...{
      'a': m.media!.toJson(), 'caption': m.text,
      // A 1.1 phone understands only the text field.
      'x': '${m.media!.kind.label} · Update Skibo and ask for this attachment again.',
    },
  };

  /// With [reply], it answers that message.
  Future<Msg> sendText(String cid, String text, {ReplyRef? reply}) =>
      groups.containsKey(cid) ? _sendToGroup(cid, text, reply) : _send(cid, text, reply: reply);

  Future<Msg> sendMedia(String cid, MediaKind kind, Uint8List bytes, {String caption = '', ReplyRef? reply}) {
    if (caption.length > Attachment.maxCaption) throw const FormatException('Caption too long');
    final media = Attachment.create(kind, bytes);
    return groups.containsKey(cid)
        ? _sendToGroup(cid, caption.trim(), reply, media: media, input: Stream.value(bytes))
        : _send(cid, caption.trim(), media: media, bytes: bytes, reply: reply);
  }

  Future<Msg> sendFile(String cid, Attachment media, Stream<Uint8List> input, {String caption = '', ReplyRef? reply}) {
    if (caption.length > Attachment.maxCaption) throw const FormatException('Caption too long');
    return groups.containsKey(cid)
        ? _sendToGroup(cid, caption.trim(), reply, media: media, input: input)
        : _send(cid, caption.trim(), media: media, input: input, reply: reply);
  }

  Future<Msg> _send(
    String cid,
    String text, {
    Attachment? media,
    Uint8List? bytes,
    Stream<Uint8List>? input,
    ReplyRef? reply,
  }) async {
    final c = contacts[cid];
    if (c == null || c.blocked || c.groupOnly) throw StateError('Contact unavailable');
    if (!c.known) await accept(cid);
    // Preparing a big local file must never hold the contact's message lock.
    final id = newId();
    final m = Msg(
      id,
      true,
      DateTime.now().millisecondsSinceEpoch,
      text,
      media == null ? 'text' : 'media',
      media == null ? 'pending' : 'preparing',
      media: media,
      reply: reply,
      location: media == null ? '' : privateLocation(cid, id, true),
    );
    if (media != null) {
      final ready = await _prepare(cid, m, input ?? Stream.value(bytes!), () => !c.blocked && contacts[cid] == c);
      if (!ready) return m;
    }
    return _inTurn(cid, () async {
      if (contacts[cid] != c || c.blocked || m.st == 'cancelled') {
        if (media != null) await mediaFiles.remove(cid, id, true);
        if (m.st == 'cancelled') return m;
        throw StateError('Contact unavailable');
      }
      m.st = 'pending';
      await messages(cid);
      _cleanReply(cid, m);
      final env = await _seal(cid, m.id, _payload(m));
      await _addMsg(cid, m);
      await _saveSessions();
      (_outbox[cid] ??= []).add(env);
      await _saveOutbox();
      if (contacts[cid]?.blocked == false) await _offer(cid, env);
      return m;
    });
  }

  /// Seals the file of [m] on this phone, for as long as the chat is [open].
  /// False if it was cancelled meanwhile.
  Future<bool> _prepare(String chat, Msg m, Stream<Uint8List> input, bool Function() open) async {
    final media = m.media!, queue = _preparing[chat] ??= [];
    queue.add(m);
    _emit('preparing', chat);
    var read = 0;
    try {
      final source = input.map((part) {
        if (m.st == 'cancelled' || !open()) throw StateError('Cancelled');
        read += part.length;
        if (read / media.size - m.prepared >= .01) {
          m.prepared = min(1.0, read / media.size);
          _emit('preparing', chat);
        }
        return part;
      });
      await mediaFiles.saveStream(chat, m.id, media, source);
      if (m.st != 'cancelled') return true;
      await mediaFiles.remove(chat, m.id, true);
      return false;
    } catch (_) {
      if (m.st == 'cancelled') return false;
      rethrow;
    } finally {
      queue.remove(m);
      if (queue.isEmpty) _preparing.remove(chat);
      _emit('preparing', chat);
    }
  }

  String privateLocation(String cid, String id, bool out) {
    final path = mediaFiles.sealedFile(cid, id, out).path;
    return 'private:${path.substring(store.dir.path.length + 1)}';
  }

  bool inGallery(Msg m) => m.location.isNotEmpty && !m.location.startsWith('private:');

  Future<bool> available(String cid, Msg m) async {
    if (m.st == 'cancelled' || m.media == null) return false;
    if (inGallery(m)) return await validGallery?.call(m.location, m.media!.size) ?? false;
    final f = mediaFiles.sealedFile(cid, m.id, m.out);
    try {
      return await f.exists() && await f.length() == m.media!.sealedSize;
    } on FileSystemException {
      return false;
    }
  }

  Stream<Uint8List> mediaStream(String cid, Msg m) =>
      inGallery(m) ? readGallery!(m.location) : mediaFiles.clearStream(cid, m.id, m.out, m.media!);

  Future<Uint8List> mediaBytes(String cid, Msg m) async {
    final bytes = BytesBuilder(copy: false);
    await for (final part in mediaStream(cid, m)) {
      bytes.add(part);
    }
    return bytes.takeBytes();
  }

  /// Saves a complete transfer in the phone's own folders: photos, videos and
  /// audio of both sides, and the files I receive. Whoever sends a file has it
  /// already. A failed write leaves the encrypted original intact, so a
  /// storage error can be retried without a download.
  Future<void> publish(String cid, Msg m) {
    final put = publishGallery;
    // In a group mine is saved at once: some may get it only weeks later.
    final ready = m.complete || (m.out && groups.containsKey(cid) && const {'pending', 'sent'}.contains(m.st));
    if (put == null || !ready || inGallery(m) || (m.out && !m.media!.kind.gallery)) return Future.value();
    return _publishing[m] ??= _publish(put, cid, m).whenComplete(() {
      _publishing.remove(m);
    });
  }

  Future<void> _publish(Future<String> Function(Attachment, Stream<Uint8List>) put, String cid, Msg m) async {
    try {
      final location = await put(m.media!, mediaStream(cid, m));
      if (location.isEmpty || chat(cid) == null) return;
      if (m.st == 'deleted') {
        await _removeGallery(location, m.media!.size);
        return;
      }
      await store.append(_logName(cid), {'u': m.id, 'loc': location});
      if (m.st == 'deleted') {
        await _removeGallery(location, m.media!.size);
        return;
      }
      m.location = location;
      _emit('status', cid, m);
      // In a group it stays for a while, for members who do not have it yet.
      if (!groups.containsKey(cid)) await mediaFiles.remove(cid, m.id, m.out);
    } catch (_) {
      log?.call('Could not save attachment');
    }
  }

  Future<void> unsend(String cid, Msg m) => _inTurn(cid, () async {
    final c = contacts[cid];
    if (m.st == 'preparing' && preparing(cid).contains(m)) {
      m.st = 'cancelled';
      _emit('preparing', cid);
      return;
    }
    if (c == null || !m.canUnsend || !(await messages(cid)).contains(m)) return;
    _outbox[cid]?.removeWhere((e) => e['id'] == m.id);
    link.cancelMessage(cid, m.id);
    await _cancel(c, m);
    await _ring(cid, 'media-cancel', {'id': m.id}, id: 'cancel:${m.id}');
  });

  Future<void> _cancel(Contact c, Msg m) async {
    if (m.st == 'cancelled' || m.complete) return;
    m.st = 'cancelled';
    if (c.lastTs == m.ts) c.lastText = m.preview;
    await _downloadState(c, m, 'cancelled');
    await mediaFiles.remove(c.id, m.id, m.out);
  }

  /// Re-check unapproved transfers when the receiver's network changes.
  /// A single explicit Allow applies to that file across reconnections.
  Future<void> applyRule(ReceiveRule rule, {bool initial = false}) async {
    if (!initial && receiveRule == rule) return;
    receiveRule = rule;
    for (final Chat c in [...contacts.values, ...groups.values]) {
      if (!c.waitingMedia && !(initial && c is Contact)) continue;
      await _inTurn(c.id, () async {
        if (chat(c.id) != c) return;
        for (final m in await messages(c.id)) {
          if (m.out || m.media == null || m.approved || !{'waiting', 'offered'}.contains(m.st)) continue;
          final next = receiveRule.allows(m.media!.size) ? 'waiting' : 'offered';
          if (next != m.st) await _downloadState(c, m, next);
        }
      });
    }
  }

  Future<void> requestMedia(String cid, Msg m) => _inTurn(cid, () async {
    if (groups[cid] case final g?) {
      if (!g.active || m.out || m.media == null || !{'offered', 'failed'}.contains(m.st)) return;
      final anyone = m.st == 'failed';
      m.approved = true;
      await _downloadState(g, m, 'waiting');
      return seekFile(cid, m, now: true, anyone: anyone);
    }
    final c = contacts[cid];
    if (c == null || !c.known || c.blocked || m.out || m.media == null || !{'offered', 'failed'}.contains(m.st)) return;
    m.approved = true;
    await _downloadState(c, m, 'waiting');
    if (link.running && !link.links.isOnline(cid)) link.retry(cid);
  });

  // Changes of policy and manual approval may take different paths to the
  // sender. Ignore older decisions that arrive after a more recent one.
  Future<void> _permission(Contact c, Msg m) async {
    if (!c.known || c.blocked) return;
    final revision = ++m.permissionRevision;
    await store.append(_logName(c.id), {'u': m.id, 'revision': revision});
    await _ring(
      c.id,
      'media-permission',
      {'id': m.id, 'rev': revision, 'ask': m.st == 'offered'},
      id: 'permit:${m.id}:$revision',
      quiet: true,
    );
  }

  Future<void> _downloadState(Chat c, Msg m, String state) async {
    await store.append(_logName(c.id), {
      'u': m.id,
      'st': state,
      if (m.approved) 'allow': true,
      if (m.location.isNotEmpty) 'loc': m.location,
    });
    m.st = state;
    c.waitingMedia = (await messages(c.id)).any((x) => !x.out && (x.st == 'waiting' || x.st == 'offered'));
    await _saveChat(c);
    _emit(state == 'received' ? 'media-ready' : 'status', c.id, m);
    if (c is Contact && (state == 'offered' || state == 'waiting')) await _permission(c, m);
  }

  Future<void> _saveChat(Chat c) => c is Group ? _saveGroups() : _saveContacts();

  /// Only a fully authenticated, durably stored file earns a delivery receipt.
  Future<void> finishMedia(String cid, Msg m, {bool failed = false}) => _inTurn(cid, () async {
    final c = _receiving(cid);
    if (c == null || m.out || m.media == null || !mayReceive(m)) return;
    if (failed) return _downloadState(c, m, 'failed');
    if (await mediaFiles.next(cid, m.id, m.media!) != m.media!.count) return;
    m.location = privateLocation(cid, m.id, false);
    await _downloadState(c, m, 'received');
    unawaited(publish(cid, m));
    if (c is! Group) return _ring(cid, 'media-ok', {'id': m.id}, id: 'media:${m.id}', quiet: true);
    final author = authorOf(cid, m);
    if (author == null || !_inIt(c, author) || contacts[author]?.blocked != false) return;
    await _ring(author, 'group-ok', {'g': cid, 'id': m.id}, id: 'media:${m.id}', quiet: true);
  });

  /// The chat [id], if files in it may come in now.
  Chat? _receiving(String id) => switch (chat(id)) {
    final Contact c when c.known && !c.blocked => c,
    final Group g when g.active => g,
    _ => null,
  };

  Future<void> appendMedia(String cid, Msg m, int index, Uint8List part) => _inTurn(cid, () async {
    if (_receiving(cid) == null || m.out || !mayReceive(m)) return;
    await mediaFiles.append(cid, m.id, m.media!, index, part);
  });

  /// Handles an envelope from a contact. Returns the id to acknowledge,
  /// or null if it could not be read.
  Future<String?> receive(String cid, Map<String, dynamic> env) => _inTurn(cid, () => _receive(cid, env));

  Future<String?> _receive(String cid, Map<String, dynamic> env) async {
    final id = env['id'];
    final c = contacts[cid];
    if (id is! String || c == null || c.blocked) return null;
    if ((await messages(cid)).any((m) => m.id == id && !m.out)) return id;
    // A deletion may have beaten the envelope here. Acknowledge retries
    // without showing it, even after the session has moved on.
    final deletion = _deletions[cid]?[(false, id)];
    if (deletion != null && deletion.received) return id;
    final epoch = env['e'] is int ? env['e'] as int : 0;
    if (epoch < c.epoch) {
      await _askToStartOver(cid);
      return null;
    }
    if (epoch == c.epoch && _sessions[cid]?.unkept.contains(id) == true) return id;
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
    if (p['k'] == 'group') return _receiveLetter(c, id, p);
    if (c.groupOnly && p['k'] != 'sync') {
      // Not a contact: nothing outside the group. They get no receipt.
      await _saveSessions();
      return null;
    }
    final ts = p['ts'] as int? ?? DateTime.now().millisecondsSinceEpoch;
    if (p['k'] == 'sync' || _whileBlocked(c, ts)) _sessions[cid]?.unkept.add(id);
    await _saveSessions();
    if (p['k'] == 'sync') return id;
    if (deletion != null && deletion.sent == ts) {
      deletion.received = true;
      await _saveDeletions();
      return id;
    }
    if (_whileBlocked(c, ts)) return id;
    if (contacts[cid] != c || c.blocked) return null;
    final Msg message;
    // Said from their side: "mine" there is "theirs" here.
    final reply = ReplyRef.tryParse(p['re'], theirs: true);
    if (p['k'] == 'media') {
      final a = Attachment.tryParse(p['a']), caption = p['caption'];
      if (a == null ||
          caption is! String ||
          caption.length > Attachment.maxCaption ||
          p['id'] != id ||
          !RegExp(r'^[A-Za-z0-9_-]{16}$').hasMatch(id) ||
          (await messages(cid)).any((m) => m.id == id)) {
        return null;
      }
      if (_withdrawn[cid]?.contains(id) == true) return id;
      final auto = receiveRule.allows(a.size);
      c.waitingMedia = true;
      message = Msg(id, false, ts, caption, 'media', auto ? 'waiting' : 'offered', media: a, reply: reply);
    } else {
      if (p['k'] != 'text' || p['x'] is! String) return null;
      message = Msg(id, false, ts, p['x'] as String, 'text', 'received', reply: reply);
    }
    // Count it before announcing it: listeners of 'message' read [Contact.unread].
    _cleanReply(cid, message);
    c.unread++;
    await _addMsg(cid, message);
    if (message.st == 'offered') await _permission(c, message);
    return id;
  }

  /// From the time I had them blocked: taken off their phone, never shown.
  static bool _whileBlocked(Contact c, int ts) => c.blockedAt > 0 && ts >= c.blockedAt && ts <= c.unblockedAt;

  Future<void> markSent(String cid, String id) {
    final gid = _outbox[cid]?.where((e) => e['id'] == id).firstOrNull?['g'];
    return gid is String ? _letterSent(gid, id) : _setStatus(cid, id, 'sent');
  }

  /// Their phone has it: a message, or a ring of mine.
  Future<void> ack(String cid, String id) async {
    final e = _outbox[cid]?.where((e) => e['id'] == id).firstOrNull;
    if (e != null) {
      _outbox[cid]!.remove(e);
      if (_outbox[cid]!.isEmpty) _outbox.remove(cid);
      await _saveOutbox();
    }
    if (e?['g'] case final String gid) return _letterGot(gid, id, cid);
    final type = e?['r'];
    if (type is String && type.startsWith('group-')) {
      if ((contacts[cid]?.partedAt ?? 0) > 0) await _dropStrangers();
      return;
    }
    if (type == 'delete-message') {
      final d = _deletions[cid]?[(true, (e!['b'] as Map)['id'] as String)];
      if (d != null) {
        d.acknowledged = true;
        await _saveDeletions();
      }
      return;
    }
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
    for (final e in _outbox[cid] ?? const <Map<String, dynamic>>[])
      if (e['r'] is! String) e,
  ];

  Future<void> markRead(String cid) async {
    if (groups.containsKey(cid)) return _readGroup(cid);
    final c = contacts[cid];
    if (c == null) return;
    final n = c.unread;
    if (n > 0) {
      c.unread = 0;
      await _saveContacts();
    }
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
    // A file can finish after its caption has already been read.
    final opened = <String>[];
    for (final m in all.reversed) {
      if (ids.length >= _maxSeen) break;
      if (!m.out && m.media != null && m.st == 'received') {
        ids.add(m.id);
        opened.add(m.id);
        m.st = 'opened';
      }
    }
    if (ids.isEmpty) return;
    // Together with what they have not heard of yet.
    for (final e in _withdraw(c.id, 'seen')) {
      ids.addAll(((e['b'] as Map)['ids'] as List).cast<String>());
    }
    await _ring(c.id, 'seen', {'ids': ids.take(_maxSeen).toList()}, quiet: true);
    if (opened.isNotEmpty) await store.append(_logName(c.id), {'u': opened, 'st': 'opened'});
  }

  /// A contact read these messages of mine.
  Future<void> _onSeen(String cid, Object? ids) async {
    if (ids is! List) return;
    final left = ids.whereType<String>().toSet(), now = <String>[];
    for (final id in _deliveryOnly[cid]?.keys.toList() ?? const <String>[]) {
      if (left.contains(id)) await _finishDelivery(cid, id);
    }
    for (final m in (await messages(cid)).reversed) {
      if (left.isEmpty) break;
      if (!left.remove(m.id) ||
          !m.out ||
          m.st == 'unavailable' ||
          m.st == 'cancelled' ||
          (m.kind != 'text' && m.media == null) ||
          !m.advances('seen')) {
        continue;
      }
      m.st = 'seen';
      if (m.media != null) unawaited(publish(cid, m));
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
  Future<void> logCall(
    String cid, {
    required bool out,
    required bool video,
    required String result,
    int secs = 0,
  }) async {
    if (contacts[cid]?.groupOnly ?? false) return; // it never rang
    final text = Msg.callText(out: out, video: video, result: result, secs: secs);
    return _addMsg(
      cid,
      Msg(
        newId(),
        out,
        DateTime.now().millisecondsSinceEpoch,
        text,
        'call',
        out ? 'delivered' : 'received',
        video: video,
        result: result,
        secs: secs,
      ),
    );
  }

  /// "I tried to call you", when the call itself could not get through. It
  /// goes the way messages go.
  Future<void> sendMissedNote(String cid, {required bool video}) =>
      _ring(cid, 'note', {'id': newId(), 'at': DateTime.now().millisecondsSinceEpoch, 'video': video});

  Future<void> _onNote(String cid, Map<String, dynamic> m) async {
    final id = m['id'], at = m['at'], video = m['video'] == true, c = contacts[cid]!;
    if (id is! String || at is! int || _whileBlocked(c, at)) return;
    if (await _knowsCall(cid, id)) return; // it came twice
    c.unread++;
    await _addMsg(
      cid,
      Msg(
        id,
        false,
        at,
        Msg.callText(out: false, video: video, result: CallResult.missed),
        'call',
        'received',
        video: video,
        result: CallResult.missed,
      ),
    );
  }

  /// It is written down already, or was until I cleared the chat.
  Future<bool> _knowsCall(String cid, String id) async =>
      (await messages(cid)).any((m) => m.id == id) || (await calls()).any((e) => e.$1 == cid && e.$2.id == id);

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
    await store.writeDoc(
      'calls',
      () => [
        for (final (cid, m) in all) [cid, m.toJson()],
      ],
    );
  }

  // ----------------------------------------------------------------- backup

  /// Left out of backups: sessions start over after a restore, the outbox is
  /// sealed again, strands only last a day, and the way to other phones is
  /// found anew.
  static bool _inBackup(String doc) =>
      !const {'sessions', 'outbox', 'delivery-only', 'strands', 'net-link', 'net-helping', 'net-drive'}.contains(doc) &&
      !doc.startsWith('st-');

  /// Always retain captions and local references. An optional media backup
  /// adds the encrypted files outside this in-memory archive.
  Future<Map<String, dynamic>> exportArchive() async {
    await Future.wait(_turns.values.toList());
    await store.settle();
    final (docs, logs) = await store.names();
    // Serialize the current state of loaded conversations. A missing or
    // truncated log must not make the next backup drop the live copy.
    final live = <String, List<Map<String, dynamic>>>{};
    for (final cid in _logs.keys.toList()) {
      final all = await _logs[cid];
      if (all == null || !(contacts.containsKey(cid) || groups.containsKey(cid))) continue;
      live[_logName(cid)] = [
        for (final id in _withdrawn[cid] ?? const <String>{}) {'cancel': id},
        for (final m in all)
          if (!_isDeleted(cid, m)) m.toJson(),
      ];
    }
    return {
      'v': 1,
      'made': DateTime.now().millisecondsSinceEpoch,
      'identity': await vault.read('identity'),
      'docs': {
        for (final d in docs)
          if (_inBackup(d) && d != 'contacts') d: await store.readDoc(d),
        'contacts': [for (final c in contacts.values) c.toJson()],
      },
      'logs': {
        for (final l in logs)
          if (!live.containsKey(l)) l: await store.readLog(l),
        ...live,
      },
    };
  }

  /// Puts a backup on this phone (before it has an identity) and loads it.
  /// Every conversation starts over in a new session: contacts follow as soon
  /// as they hear from this phone, and what was not delivered goes again.
  Future<void> importArchive(Map<String, dynamic> a, {Set<(String, String)> restored = const {}}) async {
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
    groups.clear();
    _goneGroups.clear();
    _earlyInvites.clear();
    _kept.clear();
    _agreed.clear();
    _sessions.clear();
    _outbox.clear();
    _logs.clear();
    _withdrawn.clear();
    _calls = null;
    photos.clear();
    await load();
    // I may have made a new doorbell secret since: mine must be newer still.
    await _newBell();
    final epoch = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    for (final c in contacts.values) {
      c.waitingMedia = false;
      c.epoch = epoch;
    }
    for (final cid in [...contacts.keys, ...groups.keys]) {
      final c = chat(cid)!..waitingMedia = false;
      for (final m in await messages(cid)) {
        if (m.media == null || m.st == 'cancelled') continue;
        final local = inGallery(m) && await available(cid, m);
        if (restored.contains((cid, m.id))) {
          if (!local) {
            m.location = privateLocation(cid, m.id, m.out);
            await store.append(_logName(cid), {'u': m.id, 'loc': m.location});
            if (m.complete) await publish(cid, m);
          } else {
            await mediaFiles.remove(cid, m.id, m.out);
          }
        } else if (!local) {
          // A locations-only backup may still refer to an existing gallery
          // item on this phone. Do not re-send missing or cancelled files.
          if (!m.out && {'offered', 'waiting', 'failed'}.contains(m.st)) {
            m.st = 'offered';
            m.approved = false;
            c.waitingMedia = true;
          } else {
            m.st = inGallery(m) || m.out ? 'unavailable' : 'offered';
          }
          await store.append(_logName(cid), {'u': m.id, 'st': m.st, 'allow': false});
        }
      }
      if (c is Group) continue;
      await _queueDeletions(cid);
      await _sealAgain(cid, sync: true, quiet: true);
      _logs.remove(cid); // read again when it is opened
    }
    // The groups may have changed since the backup.
    for (final g in groups.values.where((g) => g.active)) {
      final others = g.others(me!.id);
      g.stale = others.isNotEmpty;
      for (final id in others) {
        await _ask(g, id, quiet: true);
      }
    }
    await Future.wait([_saveContacts(), _saveSessions(), _saveOutbox(), _saveGroups()]);
  }

  String _logName(String cid) => 'm-${hex(Crypto.sha256(utf8b(cid)).sublist(0, 8))}';

  Future<List<Msg>> messages(String cid) => _logs[cid] ??= _readMessages(cid);

  Future<List<Msg>> _readMessages(String cid) async {
    final list = _decodeMessages(await store.readLog(_logName(cid)), cancelled: _withdrawn[cid] ??= {});
    list.removeWhere((m) => _isDeleted(cid, m));
    for (final m in list) {
      _cleanReply(cid, m);
    }
    return list;
  }

  // Backups enumerate the immutable log snapshot, never a later live list.
  List<Msg> archivedMessages(Map<String, dynamic> archive, String cid) =>
      _decodeMessages((archive['logs'] as Map)[_logName(cid)] as List? ?? const []);

  List<Msg> _decodeMessages(List records, {Set<String>? cancelled}) {
    final list = <Msg>[];
    final byId = <String, Msg>{};
    for (final r in records) {
      if (r['cancel'] is String) {
        cancelled?.add(r['cancel'] as String);
        continue;
      }
      final u = r['u'];
      if (u != null) {
        for (final id in u is List ? u : [u]) {
          final m = byId[id];
          if (m == null) continue;
          if (r['st'] is String) m.st = r['st'] as String;
          if (r['revision'] is int) m.permissionRevision = r['revision'] as int;
          if (r['ask'] is bool) m.awaitingPermission = r['ask'] == true;
          if (r['loc'] is String) m.location = r['loc'] as String;
          if (r['allow'] is bool) m.approved = r['allow'] == true;
          if (r['got'] is int) m.got.add(r['got'] as int);
          if (r['saw'] is int) {
            m.got.add(r['saw'] as int);
            m.saw.add(r['saw'] as int);
          }
        }
      } else {
        final m = Msg.fromJson(r);
        final next = byId[m.before];
        next == null ? list.add(m) : list.insert(list.lastIndexOf(next), m);
        byId[m.id] = m;
      }
    }
    return list;
  }

  /// Where a message that comes late belongs: by its time among those I have
  /// not read yet, and never above one that I have.
  static int _slot(List<Msg> all, Msg m, int unread) {
    var i = all.length;
    for (; i > 0 && unread > 0; i--) {
      final o = all[i - 1];
      if (o.out || o.kind == 'news' || o.ts <= m.ts) break;
      unread--;
    }
    return i;
  }

  Future<void> _addMsg(String cid, Msg m) async {
    final list = await messages(cid), g = groups[cid];
    // It is counted already.
    final at = g == null || m.out || m.kind == 'news' ? list.length : _slot(list, m, g.unread - 1);
    if (at < list.length) m.before = list[at].id;
    list.insert(at, m);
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
      c.lastText = m.preview;
      c.lastTs = m.ts;
      await _saveContacts();
    }
    if (g != null) {
      if (identical(list.lastOrNull, m)) _showLast(g, m);
      await _saveGroups();
    }
    _emit('message', cid, m);
  }

  /// The last message of a chat, for the list of chats. One that I cleared
  /// keeps its place there.
  void _showLast(Chat c, Msg? m) {
    c
      ..lastText = m?.preview
      ..lastTs = m?.ts ?? (c.clearedAt > 0 ? c.lastTs : 0);
    if (c is! Group) return;
    c.lastBy = m?.by;
    if (m != null) c.lastText = m.kind == 'news' ? newsText(c, m) : '${m.out ? 'You: ' : ''}${m.preview}';
  }

  Future<void> _setStatus(String cid, String id, String st, {bool mediaOnly = false}) async {
    final kept = _deliveryOnly[cid]?[id];
    // For a file, that the message about it arrived is not enough.
    if (kept != null && (mediaOnly || (kept.media == null && st == 'delivered'))) return _finishDelivery(cid, id);
    final m = (await messages(cid)).where((m) => m.out && m.id == id).lastOrNull;
    if (m == null || m.st == 'unavailable' || m.st == 'cancelled' || (mediaOnly && m.media == null)) return;
    // Mail acknowledges the small description. The file gets its own receipt.
    if (m.media != null && !mediaOnly && st == 'delivered') st = 'sent';
    if (!m.advances(st)) return;
    m.st = st;
    await store.append(_logName(cid), {'u': id, 'st': st});
    _emit('status', cid, m);
    if (m.media != null && m.complete) unawaited(publish(cid, m));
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
