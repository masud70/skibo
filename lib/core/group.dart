import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:skibo_link/core.dart';

import 'invite.dart';
import 'media.dart';
import 'models.dart' show Chat;

/// How many people a group can have, me included.
const kMaxGroup = 32;

/// How a group and I stand.
abstract final class Standing {
  /// Someone asked me to join. I see its name, and not yet who is in it.
  static const invited = 'invited';

  /// I said yes, and wait for the admin's phone or the admin.
  static const asked = 'asked';
  static const member = 'in';
  static const left = 'left', removed = 'removed', denied = 'denied';

  /// Someone wrote to it, and this phone does not know it: my backup is from
  /// before I joined. It is shown once its page is here again.
  static const lost = 'lost';
}

/// Someone in a group: the keys and the doorbell secret by which the others
/// reach their phone. They signed it themselves, for this group only, so an
/// admin cannot slip in keys of someone else's.
class GroupMember {
  final PeerCard card;

  /// When they said yes, by their clock. So each yes is another card, and an
  /// old one that arrives late cannot bring someone back.
  final int at;
  final String sig;

  /// When the admin let them in, by the admin's clock, and the start of the ID
  /// of who invited them.
  final int joined;
  final String by;
  GroupMember(this.card, this.at, this.sig, {this.joined = 0, this.by = ''});

  String get id => card.id;

  /// Tells one yes from another.
  String get tag => sig.substring(0, 16);

  static List<int> _claim(String gid, PeerCard c, int at) =>
      concat([utf8b('skibo/group-card/v1/$gid'), c.x, c.doorbell, u64be(c.bellAt), u64be(at), utf8b(c.name)]);

  static Future<GroupMember> sign(Uint8List edSeed, String gid, PeerCard card) async {
    final at = DateTime.now().millisecondsSinceEpoch;
    return GroupMember(card, at, b64(await Crypto.sign(edSeed, _claim(gid, card, at))));
  }

  Future<bool> genuine(String gid) async {
    try {
      return await Crypto.verify(card.ed, _claim(gid, card, at), unb64(sig));
    } catch (_) {
      return false;
    }
  }

  GroupMember admitted(int now, String by) =>
      GroupMember(card, at, sig, joined: now, by: by.length > 8 ? by.substring(0, 8) : by);

  List<Object> toJson() => [card.name, card.id, b64(card.x), b64(card.doorbell), card.bellAt, at, sig, joined, by];

  static GroupMember? tryParse(Object? j) {
    if (j case [String name, String ed, String x, String bell, int bellAt, int at, String sig, int joined, String by]
        when name.trim().isNotEmpty && name.length <= 60 && bellAt >= 0 && at >= 0 && joined >= 0 && sig.length == 86) {
      try {
        final card = PeerCard(name, unb64(ed), unb64(x), unb64(bell), const [], bellAt: bellAt);
        if (card.ed.length != 32 || card.x.length != 32 || card.doorbell.length != 32 || card.id != ed) return null;
        return GroupMember(card, at, sig, joined: joined, by: by);
      } catch (_) {}
    }
    return null;
  }

  bool same(GroupMember o) =>
      sig == o.sig &&
      at == o.at &&
      card.name == o.card.name &&
      card.bellAt == o.card.bellAt &&
      card.id == o.card.id &&
      bytesEqual(card.x, o.card.x) &&
      bytesEqual(card.doorbell, o.card.doorbell);
}

/// The admin handed the group to [to] in version [version].
class Handover {
  final Uint8List to;
  final int version;
  final String sig;
  const Handover(this.to, this.version, this.sig);

  static List<int> _claim(String gid, int turn, Uint8List to, int version) =>
      concat([utf8b('skibo/group-admin/v1/$gid'), u64be(turn), u64be(version), to]);

  static Future<Handover> sign(Uint8List edSeed, String gid, int turn, Uint8List to, int version) async =>
      Handover(to, version, b64(await Crypto.sign(edSeed, _claim(gid, turn, to, version))));

  Future<bool> genuine(Uint8List admin, String gid, int turn) =>
      Crypto.verify(admin, _claim(gid, turn, to, version), unb64(sig));

  List<Object> toJson() => [b64(to), version, sig];
  bool same(Handover o) => version == o.version && sig == o.sig && bytesEqual(to, o.to);
}

/// Word from the admin that someone is out. Any member can pass it on to that
/// person, who can check it.
class Notice {
  /// The start of their ID; the signature is about all of it.
  final String who;
  final int version;

  /// They left on their own. They only need to hear it if they forgot: their
  /// phone was set up from an older backup.
  final bool left;
  final String sig;
  const Notice(this.who, this.version, this.left, this.sig);

  static List<int> _claim(String gid, String who, int version, bool left) =>
      concat([utf8b('skibo/group-${left ? 'left' : 'out'}/v1/$gid'), u64be(version), unb64(who)]);

  static Future<Notice> sign(Uint8List edSeed, String gid, String who, int version, {required bool left}) async =>
      Notice(who.substring(0, 12), version, left, b64(await Crypto.sign(edSeed, _claim(gid, who, version, left))));

  bool about(String id) => id.startsWith(who);

  Future<bool> genuine(Uint8List admin, String gid, String id) =>
      Crypto.verify(admin, _claim(gid, id, version, left), unb64(sig));

  List<Object> toJson() => [who, version, left, sig];
}

/// Who is in a group and what it is called: one signed page that only the
/// admin can replace by a newer one. Each phone keeps the newest, and gives it
/// to a member who has an older one, so all of them end up with the same.
///
/// There is no server to ask who the admin is. The group's ID is made from the
/// key of the one who created it, and each admin signs who comes next, so the
/// page itself shows it.
class GroupState {
  /// The page as it was signed, and the signature. It is packed: that way one
  /// with 32 members still fits into the phone book.
  final String raw, sig;
  final String id, nonce, name;
  final Uint8List creator;
  final List<Handover> handed;
  final int version, at;

  /// The admin has to say yes to each new member.
  final bool approval;
  final List<GroupMember> members;
  final List<Notice> out;
  static const maxOut = 6;

  /// Which picture it has ([photoId]), or '' for none. Any member who has it
  /// can hand it on, and nobody can hand on another one.
  final String photo;
  static String photoId(Uint8List jpeg) => b64(Crypto.sha256(jpeg).sublist(0, 12));

  GroupState._(
    this.raw,
    this.sig, {
    required this.id,
    required this.nonce,
    required this.name,
    required this.creator,
    required this.handed,
    required this.version,
    required this.at,
    required this.approval,
    required this.members,
    required this.out,
    required this.photo,
  });

  static String idFor(Uint8List creator, String nonce) =>
      'g:${b64(Crypto.sha256(concat([utf8b('skibo/group/v1'), creator, utf8b(nonce)])).sublist(0, 18))}';

  static bool isId(Object? s) => s is String && RegExp(r'^g:[A-Za-z0-9_-]{24}$').hasMatch(s);

  static List<int> _claim(String raw) => utf8b('skibo/group-state/v1/$raw');

  Uint8List get _admin => handed.isEmpty ? creator : handed.last.to;
  String get admin => b64(_admin);

  GroupMember? member(String id) => members.where((m) => m.id == id).firstOrNull;

  /// How new it is: a page from after a handover counts more than any before.
  (int, int) get age => (handed.length, version);
  static int compare((int, int) a, (int, int) b) => a.$1 != b.$1 ? a.$1 - b.$1 : a.$2 - b.$2;

  /// It goes on from [o]: the same admins up to there. Someone who once was
  /// admin cannot start another line.
  bool follows(GroupState o) =>
      handed.length >= o.handed.length && [for (final (i, h) in o.handed.indexed) h.same(handed[i])].every((x) => x);

  static Future<GroupState> sign(
    Uint8List edSeed, {
    required String nonce,
    required Uint8List creator,
    required int version,
    required String name,
    required bool approval,
    required List<GroupMember> members,
    List<Handover> handed = const [],
    List<Notice> out = const [],
    String photo = '',
  }) async {
    final raw = b64(
      pack({
        'z': nonce,
        'c': b64(creator),
        'v': version,
        'at': DateTime.now().millisecondsSinceEpoch,
        'n': name,
        'ap': approval,
        'm': [for (final m in members) m.toJson()],
        if (handed.isNotEmpty) 'h': [for (final h in handed) h.toJson()],
        if (out.isNotEmpty) 'o': [for (final n in out) n.toJson()],
        if (photo.isNotEmpty) 'p': photo,
      }),
    );
    return tryParse({'d': raw, 's': b64(await Crypto.sign(edSeed, _claim(raw)))})!;
  }

  Map<String, dynamic> toJson() => {'d': raw, 's': sig};

  /// Reads a page. Whether it is genuine is another question.
  static GroupState? tryParse(Object? j) {
    if (j is! Map) return null;
    final raw = j['d'], sig = j['s'];
    if (raw is! String || sig is! String || raw.length > 128 * 1024) return null;
    try {
      final p = unpack(unb64(raw)) as Map;
      final nonce = p['z'] as String, creator = unb64(p['c'] as String), name = p['n'] as String;
      final members = [for (final m in p['m'] as List) GroupMember.tryParse(m)!];
      final handed = [
        for (final h in p['h'] as List? ?? const []) Handover(unb64(h[0] as String), h[1] as int, h[2] as String),
      ];
      final out = [
        for (final n in p['o'] as List? ?? const []) Notice(n[0] as String, n[1] as int, n[2] as bool, n[3] as String),
      ];
      final photo = p['p'] ?? '';
      if (creator.length != 32 ||
          photo is! String ||
          photo.length > 24 ||
          nonce.length > 64 ||
          name.trim().isEmpty ||
          name.length > 60 ||
          members.isEmpty ||
          members.length > 64 ||
          handed.length > 256 ||
          handed.any((h) => h.to.length != 32) ||
          {for (final m in members) m.id}.length != members.length) {
        return null;
      }
      return GroupState._(
        raw,
        sig,
        id: idFor(creator, nonce),
        nonce: nonce,
        name: name,
        creator: creator,
        handed: handed,
        version: p['v'] as int,
        at: p['at'] as int,
        approval: p['ap'] == true,
        members: members,
        out: out,
        photo: photo,
      );
    } catch (_) {
      return null;
    }
  }

  /// Follows the line of admins. Null if a link in it is not right.
  static Future<Uint8List?> _line(String gid, Uint8List creator, List<Handover> handed) async {
    var admin = creator, version = 0;
    for (final (i, h) in handed.indexed) {
      if (h.version <= version || !await h.genuine(admin, gid, i)) return null;
      admin = h.to;
      version = h.version;
    }
    return admin;
  }

  /// Signed by who was admin, with members who signed for themselves. Those
  /// that [known] has as well were checked before.
  Future<bool> genuine([GroupState? known]) async {
    try {
      if (await _line(id, creator, handed) == null || member(admin) == null) return false;
      // The page with a handover is the last one of the admin before.
      final last = handed.lastOrNull;
      if (last != null && version < last.version) return false;
      final signer = last == null || version > last.version
          ? _admin
          : handed.length > 1
          ? handed[handed.length - 2].to
          : creator;
      if (!await Crypto.verify(signer, _claim(raw), unb64(sig))) return false;
      for (final m in members) {
        final had = known?.member(m.id);
        if (!(had != null && had.same(m)) && !await m.genuine(id)) return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Word for [who], who is not in it any more, or null.
  Map<String, dynamic>? noticeFor(String who) {
    final n = out.where((n) => n.about(who)).lastOrNull;
    return n == null
        ? null
        : {
            'g': id,
            'v': n.version,
            if (n.left) 'l': true,
            's': n.sig,
            if (handed.isNotEmpty) 'h': [for (final h in handed) h.toJson()],
          };
  }

  /// Whether [notice] says that [who] is out, after this page was made.
  Future<bool> tellsOut(String who, Map<String, dynamic> notice) async {
    try {
      final later = [
        for (final h in notice['h'] as List? ?? const []) Handover(unb64(h[0] as String), h[1] as int, h[2] as String),
      ];
      final version = notice['v'] as int;
      if (version <= this.version || later.length < handed.length) return false;
      for (final (i, h) in handed.indexed) {
        if (!h.same(later[i])) return false;
      }
      // Whoever was admin when that was signed.
      final then = later.where((h) => h.version < version).toList();
      final admin = await _line(id, creator, then);
      return admin != null &&
          await Notice(who, version, notice['l'] == true, notice['s'] as String).genuine(admin, id, who);
    } catch (_) {
      return false;
    }
  }
}

/// Someone who wants to join and waits for the admin.
class JoinRequest {
  final GroupMember member;

  /// Whose invite it was: word goes back through their phone.
  final String by;
  final int at;
  const JoinRequest(this.member, this.by, this.at);

  List<Object> toJson() => [member.toJson(), by, at];
  static JoinRequest? tryParse(Object? j) {
    if (j case [Object m, String by, int at]) {
      final member = GroupMember.tryParse(m);
      if (member != null) return JoinRequest(member, by, at);
    }
    return null;
  }
}

/// A group on this phone.
class Group implements Chat {
  @override
  final String id;
  String standing;
  GroupState? state;

  /// From the invite, until I am in: its name, how many are in it, who the
  /// admin is, and whether the admin has to say yes.
  String _name;
  int size;
  String adminName;
  bool asksAdmin;

  /// Who invited me, and when, by their clock.
  String by;
  int invitedAt;

  /// The [GroupMember.tag] of my last yes to this group.
  String tag;
  final int added;
  @override
  String? lastText;

  /// Who wrote that, by their place in [roster]; null for me and for news.
  int? lastBy;
  @override
  int lastTs, unread;
  @override
  bool waitingMedia;
  @override
  int clearedAt;
  @override
  bool clearing;

  /// Which picture of it this phone has. The page says which one it should be.
  String photoV;

  /// Everyone who ever was in it, in the order this phone met them, and what
  /// they were called. Messages name their author by the place in this list.
  final List<String> roster;
  final Map<String, String> names;

  /// Whom I invited, and when. The page goes to them from me once they are in.
  final Map<String, int> invited;

  /// They said they are leaving. The admin's page without them comes later.
  final Set<String> gone;
  final Map<String, JoinRequest> requests;

  /// As admin: the last cards I answered, by their tag. Each counts once.
  final List<String> answered;

  /// Who was in it before, and the page ([GroupState.age]) that is without
  /// them. What they wrote before that still counts.
  final Map<String, (int, int)> former;

  /// Messages from people my page does not have yet.
  final List<Map<String, dynamic>> held;

  /// Restored from a backup, which can be out of date. As admin I change
  /// nothing until another member's phone has shown its page.
  bool stale;

  Group(
    this.id,
    this.standing, {
    this.state,
    this._name = '',
    this.size = 0,
    this.adminName = '',
    this.asksAdmin = false,
    this.by = '',
    this.invitedAt = 0,
    this.tag = '',
    int? added,
    this.lastText,
    this.lastBy,
    this.lastTs = 0,
    this.unread = 0,
    this.waitingMedia = false,
    this.photoV = '',
    this.stale = false,
    this.clearedAt = 0,
    this.clearing = false,
    Map<String, (int, int)>? former,
    List<String>? roster,
    Map<String, String>? names,
    Map<String, int>? invited,
    Set<String>? gone,
    Map<String, JoinRequest>? requests,
    List<String>? answered,
    List<Map<String, dynamic>>? held,
  }) : added = added ?? DateTime.now().millisecondsSinceEpoch,
       roster = roster ?? [],
       names = names ?? {},
       invited = invited ?? {},
       gone = gone ?? {},
       former = former ?? {},
       requests = requests ?? {},
       answered = answered ?? [],
       held = held ?? [];

  bool get _outside => standing == Standing.invited || standing == Standing.asked || standing == Standing.denied;
  String get name => _outside ? _name : state?.name ?? _name;
  set name(String v) => _name = v;

  /// I am in it, and can write.
  bool get active => standing == Standing.member;
  String? get admin => state?.admin;
  List<GroupMember> get members => state?.members ?? const [];

  /// On screen, and in the list of chats.
  bool get shown => standing != Standing.lost && !(standing == Standing.left && state == null);
  bool has(String id) => state?.member(id) != null;

  /// Members who get what is written now.
  Iterable<String> others(String me) => [
    for (final m in members)
      if (m.id != me && !gone.contains(m.id)) m.id,
  ];

  int get activity => max(lastTs, added);

  /// The place of [id] in [roster].
  int place(String id) {
    final i = roster.indexOf(id);
    if (i >= 0) return i;
    roster.add(id);
    return roster.length - 1;
  }

  String? at(int? place) => place == null || place < 0 || place >= roster.length ? null : roster[place];

  Map<String, dynamic> toJson() => {
    'id': id, 'st': standing, 'n': name, 'c': size, 'an': adminName, 'aa': asksAdmin, 'by': by, 'ad': added, //
    'lt': lastText, 'lb': lastBy, 'ls': lastTs, 'u': unread, 'r': roster, 'rn': names,
    if (invitedAt > 0) 'ia': invitedAt,
    if (tag.isNotEmpty) 'tg': tag,
    if (invited.isNotEmpty) 'in': invited,
    if (gone.isNotEmpty) 'go': [...gone],
    if (former.isNotEmpty)
      'fm': {
        for (final e in former.entries) e.key: [e.value.$1, e.value.$2],
      },
    if (waitingMedia) 'wm': true,
    if (photoV.isNotEmpty) 'pv': photoV,
    if (requests.isNotEmpty) 'rq': [for (final r in requests.values) r.toJson()],
    if (answered.isNotEmpty) 'aw': answered,
    if (held.isNotEmpty) 'he': held,
    if (stale) 'sl': true,
    if (clearedAt > 0) 'ca': clearedAt,
    if (clearing) 'cg': true,
  };

  static Group fromJson(Map j, GroupState? state) => Group(
    j['id'],
    j['st'],
    state: state,
    name: j['n'] ?? '',
    size: j['c'] ?? 0,
    adminName: j['an'] ?? '',
    asksAdmin: j['aa'] == true,
    by: j['by'] ?? '',
    invitedAt: j['ia'] ?? 0,
    tag: j['tg'] ?? '',
    added: j['ad'],
    lastText: j['lt'],
    lastBy: j['lb'],
    lastTs: j['ls'] ?? 0,
    unread: j['u'] ?? 0,
    stale: j['sl'] == true,
    clearedAt: j['ca'] ?? 0,
    clearing: j['cg'] == true,
    roster: List<String>.from(j['r'] ?? const []),
    names: Map<String, String>.from(j['rn'] ?? const {}),
    invited: Map<String, int>.from(j['in'] ?? const {}),
    gone: Set<String>.from(j['go'] ?? const []),
    former: {for (final e in (j['fm'] as Map? ?? const {}).entries) '${e.key}': (e.value[0] as int, e.value[1] as int)},
    waitingMedia: j['wm'] == true,
    photoV: j['pv'] ?? '',
    requests: {for (final r in (j['rq'] as List? ?? const []).map(JoinRequest.tryParse).nonNulls) r.member.id: r},
    answered: List<String>.from(j['aw'] ?? const []),
    held: [for (final h in j['he'] as List? ?? const []) Map<String, dynamic>.from(h as Map)],
  );
}

/// What someone wrote in a group, signed by them: whoever has it can pass it
/// on, and nobody can change it on the way.
class GroupLetter {
  /// Words, a file, or word that an earlier message was deleted for everyone:
  /// then [id] and [ts] are those of that message, and [at] is when.
  static const text = 'text', media = 'media', gone = 'gone';
  final String raw, sig;
  final String gid, id, kind, words;
  final int ts, at;

  /// What a file is, and the key that opens it. [words] is its caption.
  final Attachment? file;

  /// The author's page of the group when they wrote it ([GroupState.age]).
  final (int, int) age;
  final Map? reply;
  const GroupLetter._(
    this.raw,
    this.sig, {
    required this.gid,
    required this.id,
    required this.kind,
    required this.ts,
    required this.at,
    required this.words,
    required this.file,
    required this.age,
    required this.reply,
  });

  bool get isGone => kind == gone;

  static List<int> _claim(String raw) => utf8b('skibo/group-msg/v1/$raw');

  static Future<GroupLetter> sign(
    Uint8List edSeed, {
    required String gid,
    required String id,
    required int ts,
    required (int, int) age,
    String words = '',
    Attachment? file,
    Map? reply,
    int? goneAt,
  }) async {
    final raw = jsonEncode({
      'g': gid,
      'id': id,
      'ts': ts,
      'k': goneAt != null ? gone : (file == null ? text : media),
      if (goneAt == null) 'x': words,
      'a': ?file?.toJson(),
      'at': ?goneAt,
      'v': [age.$1, age.$2],
      're': ?reply,
    });
    return tryParse({'d': raw, 's': b64(await Crypto.sign(edSeed, _claim(raw)))})!;
  }

  Map<String, dynamic> toJson() => {'d': raw, 's': sig};

  static GroupLetter? tryParse(Object? j) {
    if (j is! Map || j['d'] is! String || j['s'] is! String) return null;
    try {
      final raw = j['d'] as String, p = jsonDecode(raw) as Map, v = p['v'] as List;
      final kind = p['k'] as String, ts = p['ts'] as int, file = Attachment.tryParse(p['a']);
      final words = p['x'] as String? ?? '', at = p['at'] as int? ?? ts;
      final ok = switch (kind) {
        text => p['x'] is String,
        media => file != null && words.length <= Attachment.maxCaption,
        gone => at >= ts && ts > 0,
        _ => false,
      };
      if (!ok || !GroupState.isId(p['g']) || !RegExp(r'^[A-Za-z0-9_-]{16}$').hasMatch(p['id'] as String)) return null;
      return GroupLetter._(
        raw,
        j['s'] as String,
        gid: p['g'] as String,
        id: p['id'] as String,
        kind: kind,
        ts: ts,
        at: at,
        words: words,
        file: kind == media ? file : null,
        age: (v[0] as int, v[1] as int),
        reply: p['re'] as Map?,
      );
    } catch (_) {
      return null;
    }
  }

  Future<bool> genuine(Uint8List author) async {
    try {
      return await Crypto.verify(author, _claim(raw), unb64(sig));
    } catch (_) {
      return false;
    }
  }
}
