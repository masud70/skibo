import 'dart:math';
import 'dart:typed_data';

import 'package:skibo_link/skibo_link.dart';

import 'invite.dart';
import 'media.dart';

export 'group.dart';
export 'media.dart' show Attachment, MediaKind, ReceiveRule, MediaBackup;

export 'package:skibo_link/skibo_link.dart' show CallResult;

/// A doorbell secret I had before (see [Identity.doorbell]).
class OldBell {
  final Uint8List secret;

  /// When it was made, and until when this phone listens there at least.
  final int at, until;
  const OldBell(this.secret, this.at, this.until);
}

class Identity {
  String name;
  final Uint8List edSeed, xSeed, ed, x;

  /// My contacts have this secret, and with it they find this phone. When I
  /// block someone I make a new one, which they do not get.
  Uint8List doorbell;

  /// When it was made, in ms: the newer of two counts. 1 for an identity from
  /// before it could change.
  int bellAt;
  List<OldBell> oldBells;

  /// Proves an invite came from me. A new one turns old invite links off.
  String token;

  Identity(
    this.name,
    this.edSeed,
    this.xSeed,
    this.ed,
    this.x,
    this.doorbell,
    this.token, {
    this.bellAt = 1,
    List<OldBell>? oldBells,
  }) : oldBells = oldBells ?? [];

  static Future<Identity> create(String name) async {
    final es = randomBytes(32), xs = randomBytes(32);
    return Identity(name, es, xs, await Crypto.edPub(es), await Crypto.xPub(xs), randomBytes(32), newId(9));
  }

  String get id => b64(ed);

  Map<String, dynamic> toJson() => {
    'n': name, 'es': b64(edSeed), 'xs': b64(xSeed), 'e': b64(ed), //
    'x': b64(x), 'd': b64(doorbell), 't': token, 'da': bellAt,
    if (oldBells.isNotEmpty)
      'od': [
        for (final o in oldBells) [b64(o.secret), o.at, o.until],
      ],
  };

  static Identity fromJson(Map j) => Identity(
    j['n'],
    unb64(j['es']),
    unb64(j['xs']),
    unb64(j['e']),
    unb64(j['x']),
    unb64(j['d']),
    j['t'], //
    bellAt: j['da'] ?? 1,
    oldBells: [for (final o in j['od'] as List? ?? const []) OldBell(unb64(o[0]), o[1], o[2])],
  );
}

/// A conversation in the list of chats: with one contact, or in a group.
abstract interface class Chat {
  String get id;
  abstract String? lastText;
  abstract int lastTs, unread;

  /// Something in it is not downloaded yet: only then its messages are looked
  /// through when a link comes up.
  abstract bool waitingMedia;

  /// Up to when I cleared this conversation, in ms; 0 for never. What a backup
  /// from before that has of it does not come back.
  abstract int clearedAt;

  /// That is under way. If Skibo is closed meanwhile, it is finished later.
  abstract bool clearing;
}

class Contact implements LinkPeer, Chat {
  PeerCard card;
  @override
  List<String> addrs;
  int added;
  bool verified;
  @override
  String? lastText;
  @override
  int lastTs, unread;
  @override
  bool waitingMedia;
  @override
  int clearedAt;
  @override
  bool clearing;

  /// The invite token we used to add them, kept until they answer. While it is
  /// set, every ring to them carries it, so an invite still lands if their
  /// phone was off when we added them.
  String? tok;

  /// When I used that invite, in ms. For someone who used mine: what their
  /// phone says about that. It tells an old hello from a new one.
  int tokAt, askedAt;

  /// Someone I chose: I added them, accepted them or wrote to them. A person
  /// who added me with my invite is not known until then, and the privacy
  /// settings can hold their messages and calls back.
  @override
  bool known;

  /// Nothing from them is answered, read or rung: no knock, link, message,
  /// call or strand. They are not told.
  @override
  bool blocked;

  /// The last time they were blocked, and unblocked. Messages written in
  /// between wait on their phone; when they arrive, they are dropped.
  int blockedAt, unblockedAt;

  /// Not a contact, but in a group with me: our phones reach each other for
  /// what is written there. They are in no list of mine, cannot call me or
  /// write to me alone, and see no strands. Never [known].
  bool groupOnly;

  /// Their Skibo knows groups, as it said when we were last connected.
  bool groups;

  /// Shares no group with me any more: kept this long at most, until they
  /// have heard that.
  int partedAt;

  /// The version of their profile photo held on this phone ('' for none).
  String photoV;

  /// Which session we write in: 0 at first. When either phone restores a
  /// backup, both start over in a new session numbered by the time of the
  /// restore (see [SkiboNode.importArchive]).
  int epoch;

  /// Their card came signed with the key that is their identity.
  @override
  bool proven;

  /// Which of my doorbell secrets they surely have ([Identity.bellAt]).
  int bellAt;

  /// What I call them, instead of the name they chose. It is never sent to
  /// anyone: only this phone and my own backups have it.
  String? alias;

  Contact(
    this.card,
    this.addrs, {
    int? added,
    this.verified = false,
    this.lastText,
    this.lastTs = 0,
    this.unread = 0,
    this.waitingMedia = false,
    this.tok,
    this.tokAt = 0,
    this.askedAt = 0,
    this.known = true,
    this.blocked = false,
    this.photoV = '',
    this.blockedAt = 0,
    this.unblockedAt = 0,
    this.epoch = 0,
    this.proven = true,
    this.bellAt = 0,
    this.alias,
    this.groupOnly = false,
    this.groups = false,
    this.partedAt = 0,
    this.clearedAt = 0,
    this.clearing = false,
  }) : added = added ?? DateTime.now().millisecondsSinceEpoch;

  @override
  String get id => card.id;

  /// How they are called on this phone: my alias for them, or else their name.
  @override
  String get name => alias ?? card.name;

  /// The name they chose themselves, when it isn't [name].
  String? get ownName => alias == null ? null : card.name;
  @override
  Uint8List get ed => card.ed;
  @override
  Uint8List get x => card.x;
  @override
  Uint8List get bell => card.doorbell;
  @override
  String? get token => tok;
  @override
  int get lastActive => groupOnly ? lastTs : max(lastTs, added);
  @override
  bool get helped => known || groupOnly;

  Map<String, dynamic> toJson() => {
    'c': card.toJson(), 'a': addrs, 'ad': added, 'v': verified, //
    'lt': lastText, 'ls': lastTs, 'u': unread,
    if (waitingMedia) 'wm': true,
    if (tok != null) ...{'tk': tok, 'ta': tokAt},
    if (askedAt > 0) 'aa': askedAt,
    'k': known, 'b': blocked, 'pv': photoV, 'pr': proven, 'mb': bellAt,
    if (blockedAt > 0) ...{'ba': blockedAt, 'ua': unblockedAt},
    if (epoch > 0) 'ep': epoch,
    if (alias != null) 'al': alias,
    if (groupOnly) 'go': true,
    if (groups) 'gr': true,
    if (partedAt > 0) 'pa': partedAt,
    if (clearedAt > 0) 'ca': clearedAt,
    if (clearing) 'cg': true,
  };

  static Contact fromJson(Map j) => Contact(
    PeerCard.fromJson(j['c']),
    List<String>.from(j['a'] ?? const []), //
    added: j['ad'],
    verified: j['v'] ?? false,
    lastText: j['lt'],
    lastTs: j['ls'] ?? 0,
    unread: j['u'] ?? 0,
    tok: j['tk'],
    tokAt: j['ta'] ?? 0,
    askedAt: j['aa'] ?? 0,
    waitingMedia: j['wm'] == true,
    known: j['k'] ?? true,
    blocked: j['b'] ?? false,
    photoV: j['pv'] ?? '',
    blockedAt: j['ba'] ?? 0,
    unblockedAt: j['ua'] ?? 0,
    epoch: j['ep'] ?? 0,
    // From 1.0.1, which did not keep these two: whoever answered knew my
    // doorbell, and could open what was sealed to the keys in their card.
    proven: j['pr'] ?? j['tk'] == null,
    bellAt: j['mb'] ?? (j['tk'] == null ? 1 : 0),
    alias: j['al'],
    groupOnly: j['go'] == true,
    groups: j['gr'] == true,
    partedAt: j['pa'] ?? 0,
    clearedAt: j['ca'] ?? 0,
    clearing: j['cg'] == true,
  );
}

/// The message a reply answers: enough to show it even when the original
/// is gone from this phone. [mine]: I wrote the original. On the wire it is
/// said from the sender's side, so the receiver turns it round.
class ReplyRef {
  static const maxSnippet = 120;
  final String id, text;
  final bool mine;

  /// What the original was, when it was media: its icon in the quote.
  final MediaKind? kind;

  /// In a group: who wrote the original, by their place in [Group.roster].
  final int? by;
  const ReplyRef(this.id, this.text, {required this.mine, this.kind, this.by});

  factory ReplyRef.to(Msg m) =>
      ReplyRef(m.id, snippet(m.media == null ? m.text : m.preview), mine: m.out, kind: m.media?.kind, by: m.by);

  static String snippet(String s) {
    final line = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    return line.runes.length <= maxSnippet ? line : '${String.fromCharCodes(line.runes.take(maxSnippet - 1))}…';
  }

  Map<String, dynamic> toJson() => {'id': id, 'x': text, 'mine': mine, if (kind != null) 'kind': kind!.name, 'by': ?by};

  /// From the log on this phone, or with [theirs] from a message that came
  /// in. Anything malformed is no reply at all, never a lost message.
  static ReplyRef? tryParse(Object? j, {bool theirs = false}) {
    if (j is! Map) return null;
    final id = j['id'], text = j['x'], mine = j['mine'];
    if (id is! String || !RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(id) || text is! String || mine is! bool) {
      return null;
    }
    if (text.length > 4 * maxSnippet) return null;
    final kind = MediaKind.values.where((k) => k.name == j['kind']).firstOrNull;
    return ReplyRef(
      id,
      snippet(text),
      mine: theirs ? !mine : mine,
      kind: kind,
      by: j['by'] is int ? j['by'] as int : null,
    );
  }
}

class Msg {
  final String id;

  /// Mine. For a call: I made it.
  final bool out;
  final int ts;
  final String text;
  final String kind; // text | media | call | news
  final Attachment? media;

  /// In a group: who wrote it, by their place in [Group.roster]. Null for mine.
  final int? by;

  /// In a group: whom I sent it to, who has it, and who read it.
  final List<int> to;
  final Set<int> got = {}, saw = {};

  /// Something that happened in a group (kind 'news'): what, and the people
  /// it is about, by their place in [Group.roster]. See [Groups.newsText].
  final Map<String, dynamic>? news;

  /// The message this one answers.
  ReplyRef? reply;

  /// In a group, when it came late: the message it was put in front of. In the
  /// log on this phone they are in the order they came.
  String? before;

  static const deleteWindow = Duration(minutes: 10);

  bool canDeleteAt(int now) =>
      (kind == 'text' || kind == 'media') &&
      st != 'preparing' &&
      st != 'deleted' &&
      now >= ts &&
      now - ts <= deleteWindow.inMilliseconds;
  bool get canDelete => canDeleteAt(DateTime.now().millisecondsSinceEpoch);

  // Local fields only. Never send a receiver's approval or a phone's path.
  String location;
  bool approved;
  // An outgoing entry recovered during sync has no live delivery job.
  bool historyOnly = false;
  double prepared = 0;
  int permissionRevision;
  bool awaitingPermission;
  bool get canUnsend => !historyOnly && out && media != null && (st == 'pending' || st == 'sent');
  bool get complete => out
      ? st == 'delivered' || st == 'seen' || (historyOnly && media != null && (st == 'pending' || st == 'sent'))
      : st == 'received' || st == 'opened';
  String get preview {
    if (st == 'cancelled') return 'Attachment unsent';
    final label = media?.label;
    return label == null
        ? text
        : text.isEmpty
        ? label
        : '$label · $text';
  }

  /// Mine: pending (still on this phone), sent (on its way), delivered (their
  /// phone has it), seen (they opened it). Theirs: received. Media can
  /// also be offered, waiting, failed, opened or unavailable after a restore.
  String st;

  /// Calls only: a video call, how it ended ([CallResult]) and for how long.
  final bool video;
  final String result;
  final int secs;

  Msg(
    this.id,
    this.out,
    this.ts,
    this.text,
    this.kind,
    this.st, {
    this.media,
    this.reply,
    this.location = '',
    this.approved = false,
    this.permissionRevision = 0,
    this.awaitingPermission = false,
    this.video = false,
    this.result = CallResult.ok,
    this.secs = 0,
    this.by,
    this.to = const [],
    this.news,
  });

  static const _rank = {'pending': 0, 'sent': 1, 'delivered': 2, 'received': 2, 'seen': 3};

  /// Whether [st] is a step on from where this message is. Word of an earlier
  /// step can come later.
  bool advances(String st) => (_rank[st] ?? 0) > (_rank[this.st] ?? 0);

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
    'id': id, 'o': out, 'ts': ts, 'x': text, 'k': kind, 'st': st, //
    if (media != null) 'media': media!.toJson(),
    if (reply != null) 're': reply!.toJson(),
    if (location.isNotEmpty) 'loc': location,
    if (approved) 'allow': true,
    if (historyOnly) 'historyOnly': true,
    if (permissionRevision > 0) 'revision': permissionRevision,
    if (awaitingPermission) 'ask': true,
    if (kind == 'call') ...{'v': video, 'r': result, 'd': secs},
    'by': ?by,
    if (to.isNotEmpty) 'to': to,
    if (got.isNotEmpty) 'got': [...got],
    if (saw.isNotEmpty) 'saw': [...saw],
    'nw': ?news,
    'bf': ?before,
  };

  static Msg fromJson(Map j) {
    final text = j['x'] as String? ?? '', kind = j['k'] as String? ?? 'text';
    if (kind == 'call' && j['r'] is! String) {
      // Logged before calls kept their details: read them back from the words.
      final (out, video, result, secs) = _oldCall(text, j['o'] == true);
      return Msg(j['id'], out, j['ts'], text, kind, j['st'], video: video, result: result, secs: secs);
    }
    return Msg(
        j['id'],
        j['o'],
        j['ts'],
        text,
        kind,
        j['st'], //
        permissionRevision: j['revision'] as int? ?? 0,
        awaitingPermission: j['ask'] == true,
        location: j['loc'] as String? ?? '',
        approved: j['allow'] == true,
        media: kind == 'media' ? Attachment.tryParse(j['media']) : null,
        reply: ReplyRef.tryParse(j['re']),
        video: j['v'] == true,
        result: j['r'] as String? ?? CallResult.ok,
        secs: j['d'] as int? ?? 0,
        by: j['by'] as int?,
        to: List<int>.from(j['to'] as List? ?? const []),
        news: j['nw'] is Map ? Map<String, dynamic>.from(j['nw'] as Map) : null,
      )
      ..historyOnly = j['historyOnly'] == true
      ..before = j['bf'] as String?
      ..got.addAll(List<int>.from(j['got'] as List? ?? const []))
      ..saw.addAll(List<int>.from(j['saw'] as List? ?? const []));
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
