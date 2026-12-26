part of 'node.dart';

/// A letter this phone knows. [letter] is null for one that it does not pass
/// on: it came from someone I blocked, or after they were taken out.
class _Kept {
  final String id, author;
  final int ts;
  final bool gone;
  final Map<String, dynamic>? letter;
  const _Kept(this.id, this.author, this.ts, {this.gone = false, this.letter});

  /// How it goes into a list: eight letters of its ID, and whether it was
  /// deleted since.
  String get mark => '${id.substring(0, 8)}${gone ? '-' : '+'}';

  Map<String, dynamic> toJson() => {'i': id, 'a': author, 't': ts, if (gone) 'x': true, 'l': ?letter};
  static _Kept fromJson(Map j) => _Kept(
    j['i'],
    j['a'],
    j['t'],
    gone: j['x'] == true,
    letter: j['l'] is Map ? Map<String, dynamic>.from(j['l'] as Map) : null,
  );
}

/// What someone missed in a group, they get from any member who has it: the
/// author's phone may be off for days.
///
/// Each phone keeps the letters of the last two weeks, signed as they came.
/// When two members are linked, both say how new their page is, and a short
/// sum of the letters they have ("groups"). Mostly that is the same, and that
/// is all. If not, they list what they have ("group-ids"), and hand each other
/// what is missing ("group-pass"). A deletion is a letter like any other.
///
/// All of it goes over a link the two phones have anyway. It is never a reason
/// for mail, and nobody is told who has read what.
extension Passing on SkiboNode {
  static const _keepDays = 14, _maxKept = 1000, _maxList = 500, _summed = 300, _maxPart = 40 * 1024;

  String _keptLog(String gid) => 'gl-${hex(Crypto.sha256(utf8b(gid)).sublist(0, 8))}';

  /// The oldest that still counts, at the start of a day: so two phones come to
  /// the same, unless it is just midnight.
  static int get _oldest => (Groups._ms ~/ SkiboNode._day - _keepDays) * SkiboNode._day;

  /// By ID and author: nobody takes the place of what someone else wrote.
  Future<Map<(String, String), _Kept>> _keptOf(String gid) => _kept[gid] ??= () async {
    final all = <(String, String), _Kept>{}, log = await store.readLog(_keptLog(gid));
    for (final j in log) {
      final k = _Kept.fromJson(j);
      all[(k.id, k.author)] = k;
    }
    all.removeWhere((_, k) => k.ts < _oldest);
    if (log.length > all.length + 200) await _writeKept(gid, all);
    return all;
  }();

  Future<void> _writeKept(String gid, Map<(String, String), _Kept> all) =>
      store.writeLog(_keptLog(gid), [for (final k in all.values) k.toJson()]);

  Future<void> _remember(Group g, GroupLetter l, String author, {bool pass = true}) async {
    if (l.ts < _oldest || l.ts > Groups._ms + SkiboNode._day) return;
    final all = await _keptOf(g.id);
    final k = all[(l.id, author)] = _Kept(l.id, author, l.ts, gone: l.isGone, letter: pass ? l.toJson() : null);
    if (all.length > _maxKept + 100) {
      final newest = (all.values.toList()..sort((a, b) => b.ts - a.ts)).take(_maxKept).toSet();
      all.removeWhere((_, k) => !newest.contains(k));
      await _writeKept(g.id, all);
    } else if (l.isGone) {
      // Its words leave the phone as well.
      await _writeKept(g.id, all);
    } else {
      await store.append(_keptLog(g.id), k.toJson());
    }
    _greetSoon(g);
  }

  /// What I have of this from [author].
  Future<_Kept?> _known(Group g, String id, String author) async => (await _keptOf(g.id))[(id, author)];

  /// What both of us should have, newest first: written after the later one of
  /// us came in. New members get nothing from before.
  Future<List<_Kept>> _between(Group g, String cid) async {
    final a = g.state!.member(me!.id)!.joined, b = g.state!.member(cid)?.joined;
    if (b == null) return const [];
    final from = max(_oldest, max(a, b));
    return [
      for (final k in (await _keptOf(g.id)).values)
        if (k.ts > from) k,
    ]..sort((x, y) => x.ts != y.ts ? y.ts - x.ts : y.id.compareTo(x.id));
  }

  static String _sum(List<_Kept> all) =>
      b64(Crypto.sha256(utf8b([for (final k in all.take(_summed)) k.mark].join())).sublist(0, 9));

  // ----------------------------------------------------------------- meeting

  bool _inIt(Group g, String cid) => g.active && g.has(cid) && !g.gone.contains(cid);

  Future<List<Object>?> _greeting(Group g, String cid) async {
    if (!_inIt(g, cid)) return null;
    final (turn, version) = g.state!.age;
    return [g.id, turn, version, _sum(await _between(g, cid))];
  }

  /// A link to someone came up: how far this phone is in the groups we share.
  Future<void> _greetIn(String cid) async {
    final all = [for (final g in groups.values.toList()) ?await _inTurn(g.id, () => _greeting(g, cid))];
    if (all.isNotEmpty) link.sendData(cid, {'k': 'groups', 'l': all});
  }

  /// Something new is in this group. In a moment the members this phone is
  /// linked to hear of it, unless they have it as well by then.
  void _greetSoon(Group g) {
    if (!link.running || _greetTimers.containsKey(g.id)) return;
    _greetTimers[g.id] = Timer(link.t.s(8 + Random().nextInt(12)), () async {
      _greetTimers.remove(g.id);
      for (final cid in [...link.links.online]) {
        await _inTurn(g.id, () async {
          final hi = await _greeting(g, cid);
          if (hi == null || _agreed['$cid ${g.id}'] == '$hi') return;
          link.sendData(cid, {
            'k': 'groups',
            'l': [hi],
          });
        });
      }
    });
  }

  /// Data from a member's phone about groups. Everything in it is checked: a
  /// letter by its author's signature, a picture by what the page says.
  Future<void> onGroupData(String cid, Map<String, dynamic> m) async {
    final c = contacts[cid];
    if (c == null || c.blocked) return;
    if (m['k'] == 'groups') {
      for (final e in (m['l'] as List? ?? const []).take(100)) {
        if (e case [String gid, int turn, int version, String sum] when GroupState.isId(gid)) {
          await _inTurn(gid, () => _onGreeting(c, gid, (turn, version), sum, '$e'));
        }
      }
      return;
    }
    final gid = m['g'];
    final g = groups[gid];
    if (g == null) return;
    switch (m) {
      case {'k': 'group-ids', 'f': int from, 'i': String ids}:
        await _inTurn(g.id, () => _onIds(g, c, from, ids));
      case {'k': 'group-pass', 'l': List all}:
        await _onPassed(g, c, all);
      case {'k': 'group-photo-get', 'p': String p}:
        await _inTurn(g.id, () async {
          final photo = photos[g.id];
          if (_inIt(g, cid) && photo != null && g.photoV == p) {
            link.sendData(cid, {'k': 'group-photo', 'g': g.id, 'p': p, 'd': b64(photo)});
          }
        });
      case {'k': 'group-photo', 'd': String d} when d.length < 400 * 1024:
        try {
          final image = unb64(d);
          await _inTurn(g.id, () => _onGroupPhoto(g, image));
        } on FormatException {
          return;
        }
    }
  }

  Future<void> _onGreeting(Contact c, String gid, (int, int) age, String sum, String all) async {
    final g = groups[gid] ?? _lost(gid, c);
    if (g == null) return;
    // They have me on their page.
    if (!g.active) {
      if (g.standing == Standing.left && g.state != null) return _sayLeft(g, c.id);
      final newer = g.state == null || GroupState.compare(age, g.state!.age) > 0;
      if (newer && g.standing != Standing.invited) await _ask(g, c.id, quiet: true);
      return;
    }
    final newer = GroupState.compare(age, g.state!.age);
    if (newer > 0) return _ask(g, c.id, quiet: true);
    if (!_inIt(g, c.id)) return _passNotice(g, c.id);
    _met[gid] = DateTime.now();
    if (g.stale) await _caughtUp(g);
    if (newer < 0) await _passState(g, c.id, quiet: true);
    _askPhoto(g, c.id);
    final mine = await _between(g, c.id);
    _agreed['${c.id} $gid'] = all;
    if (_sum(mine) != sum) _sendIds(g, c.id, mine);
  }

  void _sendIds(Group g, String cid, List<_Kept> mine) {
    final key = '$cid ${g.id}';
    if (link.t.within(_listed[key], 5)) return;
    _listed[key] = DateTime.now();
    link.sendData(cid, {
      'k': 'group-ids',
      'g': g.id,
      // Cut short: about anything older it says nothing.
      'f': mine.length > _maxList ? mine[_maxList - 1].ts : 0,
      'i': [for (final k in mine.take(_maxList)) k.mark].join(),
    });
  }

  /// They have these. What they lack goes to them.
  Future<void> _onIds(Group g, Contact c, int from, String ids) async {
    if (!_inIt(g, c.id) || ids.length > 9 * _maxList) return;
    final theirs = <String, bool>{
      for (var i = 0; i + 9 <= ids.length; i += 9) ids.substring(i, i + 8): ids[i + 8] == '-',
    };
    final mine = await _between(g, c.id), give = <_Kept>[];
    // On its way to them already.
    final mail = {for (final e in _outbox[c.id] ?? const <Map<String, dynamic>>[]) e['id']};
    for (final k in mine.reversed) {
      if (k.letter == null || k.ts < from || mail.contains(k.id)) continue;
      final gone = theirs[k.id.substring(0, 8)];
      if (gone == null || (k.gone && !gone)) give.add(k);
    }
    final have = {for (final k in mine) k.id.substring(0, 8): k.gone};
    if (theirs.entries.any((e) => have[e.key] == null || (e.value && have[e.key] == false))) _sendIds(g, c.id, mine);
    await _hand(g, c.id, give);
  }

  Future<void> _hand(Group g, String cid, List<_Kept> give) async {
    if (give.isEmpty) return;
    this.log?.call('${g.name}: ${give.length} for ${contacts[cid]?.name}');
    var part = <Map<String, dynamic>>[], size = 0;
    bool send() => link.sendData(cid, {'k': 'group-pass', 'g': g.id, 'l': part});
    for (final k in give) {
      final n = (k.letter!['d'] as String).length * 2 + 200;
      if (part.isNotEmpty && size + n > _maxPart) {
        if (!send()) return;
        part = [];
        size = 0;
        await Future<void>.delayed(link.t.s(.05));
      }
      part.add({...k.letter!, 'a': k.author});
      size += n;
    }
    send();
  }

  /// Letters of others, handed on by [c].
  Future<void> _onPassed(Group g, Contact c, List all) async {
    final good = <(GroupLetter, String)>[];
    for (final j in all.take(_maxList)) {
      final l = GroupLetter.tryParse(j), author = j is Map ? j['a'] : null;
      if (l == null || l.gid != g.id || author is! String || author.length != 43) continue;
      try {
        if (await l.genuine(unb64(author))) good.add((l, author));
      } on FormatException {
        continue;
      }
    }
    if (good.isEmpty) return;
    await _inTurn(g.id, () async {
      final got = <String, List<String>>{};
      for (final (l, author) in good) {
        if (!_inIt(g, c.id)) return;
        if (await _openPassed(g, l, author, c.id)) (got[author] ??= []).add(l.id);
      }
      // Their phone need not bring it any more.
      for (final MapEntry(key: author, value: ids) in got.entries) {
        if (!_inIt(g, author) || contacts[author]?.blocked != false) continue;
        for (final e in _withdraw(author, 'group-got', (b) => b['g'] == g.id)) {
          ids.addAll(((e['b'] as Map)['ids'] as List).cast<String>());
        }
        await _ring(author, 'group-got', {'g': g.id, 'ids': ids.take(SkiboNode._maxSeen).toList()}, quiet: true);
      }
    });
  }

  /// True if it is new here, and its author should hear that I have it.
  Future<bool> _openPassed(Group g, GroupLetter l, String author, String from) async {
    final had = await _known(g, l.id, author);
    if (had != null && (had.gone || !l.isGone)) return false;
    // From before I came in.
    if (l.ts <= g.state!.member(me!.id)!.joined) return false;
    if (author == me!.id) {
      // My own, from before this phone was set up from a backup.
      await _remember(g, l, author);
      return false;
    }
    final out = g.former[author];
    if (g.has(author) || (out != null && GroupState.compare(l.age, out) < 0)) return _keep(g, l, author);
    if (GroupState.compare(l.age, g.state!.age) > 0) {
      await _hold(g, l, author);
      await _ask(g, from, quiet: true);
    } else {
      await _remember(g, l, author, pass: false);
    }
    return false;
  }

  /// A member got these from someone else.
  Future<void> _onGroupGot(Group g, Contact c, Object? ids) async {
    if (ids is! List || !g.has(c.id)) return;
    final left = ids.whereType<String>().toSet(), place = g.place(c.id);
    final out = _outbox[c.id], n = out?.length;
    out?.removeWhere((e) => e['g'] == g.id && left.contains(e['id']));
    if (out?.length != n) await _saveOutbox();
    for (final id in left) {
      link.cancelMessage(c.id, id);
    }
    for (final m in [...await messages(g.id)]) {
      if (!m.out || !m.to.contains(place) || !left.contains(m.id)) continue;
      m.media == null ? await _got(g, m, place) : await _step(g, m, 'sent');
    }
  }

  // ---------------------------------------------------------------- deleting

  /// Deletes a message of a group here or, with [everyone], on all phones.
  Future<bool> _deleteInGroup(Group g, Msg m, int now, {required bool everyone}) => _inTurn(g.id, () async {
    final all = await messages(g.id);
    if (!all.contains(m) || (everyone && !g.active)) return false;
    final d = _Deletion(m.id, m.out, m.ts, now, everyone);
    if (everyone) {
      final l = await GroupLetter.sign(me!.edSeed, gid: g.id, id: m.id, ts: m.ts, goneAt: now, age: g.state!.age);
      await _remember(g, l, me!.id);
      for (final id in contacts.keys.toList()) {
        final n = _outbox[id]?.length;
        _outbox[id]?.removeWhere((e) => e['g'] == g.id && e['id'] == m.id);
        if (n != _outbox[id]?.length) link.cancelMessage(id, m.id);
      }
      await _saveOutbox();
      for (final id in g.others(me!.id)) {
        if (contacts[id]?.blocked != false || !m.to.contains(g.place(id))) continue;
        await _ring(id, 'group-gone', {'g': g.id, ...l.toJson()}, id: 'gx:${m.id}');
      }
    }
    await _delete(g, d, m, local: true);
    return true;
  });

  /// [author] deleted a message for everyone. True if that is news.
  Future<bool> _takeBack(Group g, GroupLetter l, String author) async {
    if ((await _known(g, l.id, author))?.gone ?? false) return false;
    if (l.at - l.ts > Msg.deleteWindow.inMilliseconds) return false;
    final m = (await messages(g.id)).where((x) => x.id == l.id).firstOrNull;
    if (m != null && (m.out || g.at(m.by) != author || m.ts != l.ts)) return false;
    await _remember(g, l, author);
    // It can be here before the message is: then that does not show up.
    if (m != null) await _delete(g, _Deletion(l.id, false, l.ts, l.at, true), m);
    return true;
  }

  // ------------------------------------------------------------- the picture

  Future<void> setGroupPhoto(String gid, Uint8List? jpeg) => _inTurn(gid, () async {
    final g = _active(gid), id = jpeg == null ? '' : GroupState.photoId(jpeg);
    if (!isAdmin(g)) throw const GroupProblem('Only the admin can do that.');
    if (id == g.state!.photo) return;
    if (jpeg != null && (jpeg.length > 256 * 1024 || !SkiboNode.isImage(jpeg))) {
      throw const GroupProblem('This picture can’t be used. Choose another one.');
    }
    await _change(g, photo: id);
    if (jpeg != null) await _onGroupPhoto(g, jpeg);
  });

  Future<void> _onGroupPhoto(Group g, Uint8List jpeg) async {
    final id = GroupState.photoId(jpeg);
    if (!g.active || g.state!.photo != id || g.photoV == id) return;
    if (jpeg.length > 256 * 1024 || !SkiboNode.isImage(jpeg)) return;
    photos[g.id] = jpeg;
    await store.writeDoc(_photoDoc(g.id), b64(jpeg));
    g.photoV = id;
    await _saveGroups();
    _emit('groups', g.id);
  }

  Future<void> _dropGroupPhoto(Group g) async {
    if (g.photoV.isEmpty) return;
    g.photoV = '';
    photos.remove(g.id);
    await store.deleteDoc(_photoDoc(g.id));
  }

  void _askPhoto(Group g, String cid) {
    // Not again while it may still be on its way. Whoever did not have it yet
    // themselves is asked once more when they say hello: see [_greetSoon].
    final p = g.state!.photo, key = '$cid ${g.id} photo $p';
    if (p.isEmpty || p == g.photoV || link.t.within(_listed[key], 7)) return;
    if (link.sendData(cid, {'k': 'group-photo-get', 'g': g.id, 'p': p})) _listed[key] = DateTime.now();
  }

  // ------------------------------------------------------------------- files

  /// How long another member can get a file here that is in this phone's
  /// gallery already, so that not everyone needs the author's phone.
  static const _shareDays = 3, _maxShared = 100 * 1000 * 1000, _maxSharedAll = 500 * 1000 * 1000;

  /// A file of a group that [cid] may have from here, or null.
  Future<Msg?> groupFile(String gid, String id, String cid) async {
    final g = groups[gid];
    if (g == null || !_inIt(g, cid)) return null;
    final m = (await messages(gid)).where((m) => m.id == id).firstOrNull ?? _deliveryOnly[gid]?[id];
    if (m == null || m.media == null || m.st == 'deleted' || !(m.out || m.complete)) return null;
    final f = mediaFiles.sealedFile(gid, id, m.out);
    try {
      return await f.length() == m.media!.sealedSize ? m : null;
    } on FileSystemException {
      return null;
    }
  }

  /// Files in groups this phone wants from [cid], who may have them.
  Future<List<(String, Msg)>> wantedFrom(String cid) async => [
    for (final g in groups.values.toList())
      if (g.waitingMedia && _inIt(g, cid))
        for (final m in await messages(g.id))
          if (!m.out && m.media != null && mayReceive(m)) (g.id, m),
  ];

  /// Who has a file for sure.
  String? authorOf(String gid, Msg m) => groups[gid]?.at(m.by);

  /// Files wait, and nobody who has them is linked: goes to their authors, or
  /// else to anyone in the group. Each is tried now and then only.
  Future<void> _seekFiles() async {
    for (final g in groups.values.toList()) {
      if (!g.active || !g.waitingMedia) continue;
      final m = (await messages(g.id)).where((m) => !m.out && m.media != null && mayReceive(m)).firstOrNull;
      if (m != null) seekFile(g.id, m);
    }
  }

  /// [now]: I tapped it. [anyone]: its author does not have it any more.
  void seekFile(String gid, Msg m, {bool now = false, bool anyone = false}) {
    final g = groups[gid], author = authorOf(gid, m);
    if (g == null || !g.active || !link.running) return;
    final others = [...g.others(me!.id)]
      ..remove(author)
      ..shuffle();
    for (final id in [if (author != null && _inIt(g, author)) author, ...others]) {
      if (contacts[id]?.blocked != false) continue;
      final linked = link.links.isOnline(id);
      if (id == author && linked && !anyone) return;
      if (id != author && others.any(link.links.isOnline)) return;
      if (linked) continue;
      if (!now && link.t.within(_sought[id], 300)) continue;
      _sought[id] = DateTime.now();
      return link.retry(id);
    }
  }

  /// Nobody from a group was linked for a long time, or not since the start:
  /// asks two of its members what is new. [now]: its chat was opened.
  void catchUp({String? gid}) {
    if (!link.running) return;
    var room = 4;
    for (final g in groups.values) {
      if (!g.active || room <= 0 || (gid != null && g.id != gid)) continue;
      final others = [
        for (final id in g.others(me!.id))
          if (contacts[id]?.blocked == false) id,
      ]..shuffle();
      if (others.isEmpty || others.any(link.links.isOnline)) continue;
      final quiet = Groups._ms - g.activity > 3 * SkiboNode._day;
      final every = gid != null ? 120 : (quiet ? 12 * 3600 : (link.finder.foreground ? 3600 : 4 * 3600));
      if (link.t.within(_met[g.id], every) || link.t.within(_asked[g.id], every)) continue;
      _asked[g.id] = DateTime.now();
      for (final id in others.take(2)) {
        room--;
        link.retry(id);
      }
    }
  }

  /// Takes sealed copies away that no other member needs any more. Only of what
  /// is in the phone's gallery as well: never the last one.
  Future<void> tidyShared({int? now}) async {
    final at = now ?? Groups._ms;
    for (final g in groups.values.toList()) {
      final files = {for (final f in await mediaFiles.filesOf(g.id)) f.path: f};
      if (files.isEmpty) continue;
      var room = _maxSharedAll;
      for (final m in [...await messages(g.id)].reversed) {
        if (m.media == null) continue;
        final path = mediaFiles.sealedFile(g.id, m.id, m.out).path;
        if (!files.containsKey(path) || !inGallery(m)) continue;
        final age = (at - m.ts) / SkiboNode._day, size = m.media!.size;
        final done = m.out
            ? age > _keepDays || _reached(g, m) == 'delivered' || _reached(g, m) == 'seen'
            : age > _shareDays || size > _maxShared || size > room;
        if (done || !g.active) {
          await mediaFiles.remove(g.id, m.id, m.out);
        } else if (!m.out) {
          room -= size;
        }
      }
      // Deleted here only, while others could still get them.
      for (final id in [...?_deliveryOnly[g.id]?.keys]) {
        final f = mediaFiles.sealedFile(g.id, id, true);
        final since = await f.exists() ? (await f.lastModified()).millisecondsSinceEpoch : null;
        if (since == null || at - since > _keepDays * SkiboNode._day) await _finishDelivery(g.id, id);
      }
    }
  }
}
