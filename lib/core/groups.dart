part of 'node.dart';

/// Why something in a group can't be done, in words for the screen.
class GroupProblem implements Exception {
  final String text;
  const GroupProblem(this.text);
  @override
  String toString() => text;
}

/// Groups, without a server. A message goes to each member on its own, sealed
/// in the session our two phones have anyway. Who is a member is on a page the
/// admin signs ([GroupState]). Everything else are rings between two phones:
///
///   group-invite  come in: the name, how many are in it, who the admin is
///   group-join    yes, and my card; to whoever invited me
///   group-ask     someone I invited wants in; to the admin
///   group-denied  the admin said no; back the same way
///   group-no      no, thank you
///   group-state   the page
///   group-get     show me your page
///   group-out     you are out, signed by the admin
///   group-leave   I am leaving
///   group-seen    I read these messages of yours
///   group-got     I have these from someone else ([Passing])
///   group-ok      I have this file of yours
///   group-gone    I deleted this message of mine for everyone
///   group-rang    I called the group, and could not find your phone
///
/// Nobody sees who is in a group before the admin's page lets them in.
///
/// A ring can arrive again, hours later. So each one is either true for as long
/// as it exists, or says what it belongs to: an invite its time, a yes the tag
/// of its card ([GroupMember.tag]).
extension Groups on SkiboNode {
  static const _maxHeld = 200;

  String _stateDoc(String gid) => 'gs-${hex(Crypto.sha256(utf8b(gid)).sublist(0, 8))}';

  Future<void> _loadGroups() async {
    final d = await store.readDoc('groups') as Map? ?? const {};
    for (final j in d['g'] as List? ?? const []) {
      final id = j['id'] as String;
      final g = Group.fromJson(j as Map, GroupState.tryParse(await store.readDoc(_stateDoc(id))));
      if (g.standing == Standing.lost && _ms - g.added > 14 * SkiboNode._day) continue;
      groups[id] = g;
    }
    (d['x'] as Map? ?? const {}).forEach((gid, v) => _goneGroups['$gid'] = List<Object?>.from(v as List));
    (d['w'] as Map? ?? const {}).forEach((cid, all) {
      _earlyInvites['$cid'] = {
        for (final e in (all as Map).entries) '${e.key}': Map<String, Object?>.from(e.value as Map),
      };
    });
  }

  Future<void> _saveGroups() => store.writeDoc(
    'groups',
    () => {
      'g': [for (final g in groups.values) g.toJson()],
      if (_goneGroups.isNotEmpty) 'x': _goneGroups,
      if (_earlyInvites.isNotEmpty) 'w': _earlyInvites,
    },
  );
  Future<void> _saveState(Group g) => store.writeDoc(_stateDoc(g.id), g.state!.toJson());

  static int get _ms => DateTime.now().millisecondsSinceEpoch;

  /// How someone in a group is called here.
  String nameIn(Group g, String? id) => id == me?.id ? 'You' : contacts[id]?.name ?? g.names[id] ?? 'Someone';

  bool isAdmin(Group g) => g.active && g.admin == me?.id;

  /// Something that happened in a group, in words.
  String newsText(Group g, Msg m) {
    final n = m.news ?? const {}, t = n['t'] as String? ?? '';
    final a = nameIn(g, g.at(n['a'] as int?)), b = nameIn(g, g.at(n['b'] as int?));
    final them = b == 'You' ? 'you' : b;
    return switch (n['w']) {
      'created' => '$a created the group',
      'invite' => '$a invited you to join',
      'invited' => '$a invited $them',
      'declined' => '$a said no to the invitation',
      'asks' => '$b wants to join. ${a == 'You' ? 'You' : a} invited them.',
      'joined' => a == b ? '$b joined' : '$b joined, invited by ${a == 'You' ? 'you' : a}',
      'in' => 'You joined the group',
      'denied' => 'The admin didn’t let you in',
      'left' => a == 'You' ? 'You left the group' : '$a left',
      'removed' => '$a removed $them',
      'out' => '$a removed you from the group',
      'admin' => b == 'You' ? 'You are the admin now' : '$b is the admin now',
      'name' => '$a named the group “$t”',
      'photo' => t == 'off' ? '$a removed the group photo' : '$a changed the group photo',
      'approval' => t == 'on' ? 'New members now need the admin’s approval' : 'New members no longer need approval',
      _ => 'Something changed in the group',
    };
  }

  /// News I should hear about, also when Skibo is closed.
  static bool newsCounts(Msg m) => const {'invite', 'asks', 'in', 'denied', 'out'}.contains(m.news?['w']);

  Future<void> _tell(Group g, String what, {String? a, String? b, String? text}) async {
    int? place(String? id) {
      if (id == null) return null;
      g.names[id] ??= contacts[id]?.card.name ?? (id == me!.id ? me!.name : 'Someone');
      return g.place(id);
    }

    final m = Msg(
      newId(),
      false,
      _ms,
      '',
      'news',
      'received',
      news: {'w': what, 'a': ?place(a), 'b': ?place(b), 't': ?text},
    );
    if (newsCounts(m)) g.unread++;
    await _addMsg(g.id, m);
  }

  // ------------------------------------------------------------- what I do

  Future<GroupMember> _myCard(String gid) {
    final me = this.me!, name = me.name.trim().isEmpty ? 'Someone' : me.name.trim();
    return GroupMember.sign(
      me.edSeed,
      gid,
      PeerCard(name.length > 60 ? name.substring(0, 60) : name, me.ed, me.x, me.doorbell, const [], bellAt: me.bellAt),
    );
  }

  static String _groupName(String s) {
    final name = s.trim();
    if (name.isEmpty) throw const GroupProblem('Give the group a name.');
    if (name.length > 60) throw const GroupProblem('Use up to 60 characters for the name.');
    return name;
  }

  /// A new group with me as its admin. [invite]: contacts asked to join.
  Future<Group> createGroup(String name, {Iterable<String> invite = const [], bool approval = false}) async {
    final me = this.me!, nonce = newId(16), gid = GroupState.idFor(me.ed, nonce);
    final mine = await _myCard(gid);
    final state = await GroupState.sign(
      me.edSeed,
      nonce: nonce,
      creator: me.ed,
      version: 1,
      name: _groupName(name),
      approval: approval,
      members: [mine.admitted(_ms, me.id)],
    );
    final g = groups[gid] = Group(gid, Standing.member, state: state, tag: mine.tag);
    await _saveState(g);
    await _tell(g, 'created', a: me.id);
    for (final cid in invite) {
      await inviteToGroup(gid, cid);
    }
    return g;
  }

  Group _active(String gid) {
    final g = groups[gid];
    if (g == null || !g.active) throw const GroupProblem('You are not in this group any more.');
    return g;
  }

  /// Asks a contact of mine to join. Any member can.
  Future<void> inviteToGroup(String gid, String cid) => _inTurn(gid, () async {
    final g = _active(gid), c = contacts[cid];
    if (c == null || c.groupOnly || c.blocked) throw const GroupProblem('You can invite your contacts only.');
    if (!c.groups) throw GroupProblem('${c.name} needs the newest Skibo to join groups.');
    if (g.has(cid)) return;
    if (g.members.length >= kMaxGroup) throw const GroupProblem('This group is full. $kMaxGroup people fit in.');
    final at = g.invited[cid] = max(_ms, (g.invited[cid] ?? 0) + 1);
    _withdraw(cid, 'group-invite', (b) => b['g'] == gid);
    final s = g.state!;
    await _ring(cid, 'group-invite', {
      'g': gid,
      'n': s.name,
      'c': s.members.length,
      'an': s.member(s.admin)!.card.name,
      'aa': s.approval && !isAdmin(g),
      'at': at,
    });
    await _tell(g, 'invited', a: me!.id, b: cid);
  });

  /// Yes to an invitation, or once more after the admin said no.
  Future<void> joinGroup(String gid) => _inTurn(gid, () async {
    final g = groups[gid];
    if (g == null || (g.standing != Standing.invited && g.standing != Standing.denied)) return;
    if (contacts[g.by]?.blocked ?? true) {
      throw const GroupProblem('Whoever invited you is no longer in your contacts. Ask for a new invitation.');
    }
    final card = await _myCard(gid);
    g
      ..standing = Standing.asked
      ..tag = card.tag;
    await _saveGroups();
    _emit('groups', gid);
    _withdraw(g.by, 'group-join', (b) => b['g'] == gid);
    await _ring(g.by, 'group-join', {'g': gid, 'm': card.toJson()});
  });

  /// No to an invitation.
  Future<void> declineGroup(String gid) async {
    final g = groups[gid];
    if (g == null || g.active) return;
    if (g.standing == Standing.invited && contacts[g.by]?.blocked == false) {
      await _ring(g.by, 'group-no', {'g': gid, 'at': g.invitedAt});
    }
    await deleteGroup(gid);
  }

  Future<void> renameGroup(String gid, String name) =>
      _inTurn(gid, () => _change(_active(gid), name: _groupName(name)));

  /// Whether the admin has to say yes to each new member.
  Future<void> setApproval(String gid, bool on) => _inTurn(gid, () => _change(_active(gid), approval: on));

  Future<void> removeFromGroup(String gid, String id) => _inTurn(gid, () async {
    final g = _active(gid);
    if (id == me!.id || !g.has(id)) return;
    await _change(g, remove: id);
  });

  /// Hands the group over: from now on, only [id] can change it.
  Future<void> makeAdmin(String gid, String id) => _inTurn(gid, () async {
    final g = _active(gid);
    if (id == me!.id || !g.has(id) || g.gone.contains(id)) return;
    await _change(g, admin: id);
    for (final r in g.requests.values) {
      await _ring(id, 'group-ask', {'g': gid, 'm': r.member.toJson(), 'by': r.by});
    }
    g.requests.clear();
    await _saveGroups();
  });

  Future<void> approveMember(String gid, String id) => _inTurn(gid, () async {
    final g = _active(gid), r = g.requests[id];
    if (r != null) await _admit(g, r);
  });

  Future<void> denyMember(String gid, String id) => _inTurn(gid, () async {
    final g = _active(gid), r = g.requests.remove(id);
    if (r == null) return;
    await _saveGroups();
    _emit('groups', gid);
    await _refuse(g, r);
  });

  Future<void> leaveGroup(String gid) => _inTurn(gid, () async {
    final g = _active(gid), me = this.me!.id, others = g.others(me);
    if (g.admin == me && others.isNotEmpty) {
      throw const GroupProblem('Make someone else the admin first.');
    }
    for (final id in others) {
      await _sayLeft(g, id, quiet: false);
    }
    g.standing = Standing.left;
    await _close(g);
    await _tell(g, 'left', a: me);
    unawaited(_dropStrangers());
  });

  Future<void> _sayLeft(Group g, String cid, {bool quiet = true}) =>
      _ring(cid, 'group-leave', {'g': g.id, 'of': g.tag}, id: 'gl:${g.id.substring(2)}:${g.tag}', quiet: quiet);

  /// Takes a group I am not in (any more) off this phone.
  Future<void> deleteGroup(String gid) => _inTurn(gid, () async {
    final g = groups[gid];
    if (g == null) return;
    if (g.active) throw const GroupProblem('Leave the group first.');
    groups.remove(gid);
    _goneGroups[gid] = [g.invitedAt, g.by, g.tag];
    if (_goneGroups.length > 500) _goneGroups.remove(_goneGroups.keys.first);
    _logs.remove(gid);
    _kept.remove(gid);
    photos.remove(gid);
    if (_deliveryOnly.remove(gid) != null) await _saveDeliveries();
    if ((await calls()).any((e) => e.$1 == gid)) {
      (await calls()).removeWhere((e) => e.$1 == gid);
      await _saveCalls();
    }
    if (_deletions.remove(gid) != null) await _saveDeletions();
    await _saveGroups();
    await store.deleteLog(_logName(gid));
    await store.deleteLog(_keptLog(gid));
    await store.deleteDoc(_stateDoc(gid));
    if (g.photoV.isNotEmpty) await store.deleteDoc(_photoDoc(gid));
    await mediaFiles.deleteChat(gid);
    _emit('groups', gid);
  });

  // -------------------------------------------------------- the admin's page

  /// Makes a new page, and gives it to everyone.
  Future<void> _change(
    Group g, {
    String? name,
    bool? approval,
    GroupMember? add,
    String? remove,
    String? without,
    String? admin,
    String? photo,
  }) async {
    final me = this.me!, s = g.state!;
    if (!isAdmin(g)) throw const GroupProblem('Only the admin can do that.');
    if (g.stale) {
      throw const GroupProblem(
        'Your backup may be older than the group. Skibo first checks with another member. '
        'Try again once one of them has been online.',
      );
    }
    final v = s.version + 1;
    final members = [
      for (final m in s.members)
        if (m.id != remove && m.id != without) m,
      ?add,
    ];
    final gone = remove ?? without;
    final out = [
      for (final n in s.out)
        if (!(gone != null && n.about(gone)) && !(add != null && n.about(add.id))) n,
      if (gone != null) await Notice.sign(me.edSeed, g.id, gone, v, left: remove == null),
    ];
    final next = await GroupState.sign(
      me.edSeed,
      nonce: s.nonce,
      creator: s.creator,
      version: v,
      name: name ?? s.name,
      approval: approval ?? s.approval,
      members: members,
      handed: [...s.handed, if (admin != null) await Handover.sign(me.edSeed, g.id, s.handed.length, unb64(admin), v)],
      out: out.skip(max(0, out.length - GroupState.maxOut)).toList(),
      photo: photo ?? s.photo,
    );
    await _apply(g, next);
    for (final id in g.others(me.id)) {
      await _passState(g, id);
    }
    if (remove != null) await _passNotice(g, remove);
  }

  Future<void> _passState(Group g, String cid, {bool quiet = false}) async {
    final c = contacts[cid], s = g.state;
    if (c == null || c.blocked || s == null) return;
    _withdraw(cid, 'group-state', (b) => b['g'] == g.id);
    final (turn, version) = s.age;
    await _ring(
      cid,
      'group-state',
      {'g': g.id, ...s.toJson()},
      id: 'gs:${g.id.substring(2)}:$turn.$version',
      quiet: quiet,
    );
  }

  Future<void> _passNotice(Group g, String cid) async {
    final c = contacts[cid], notice = g.state?.noticeFor(cid);
    if (c == null || c.blocked || notice == null) return;
    _withdraw(cid, 'group-out', (b) => b['g'] == g.id);
    await _ring(cid, 'group-out', notice, id: 'go:${g.id.substring(2)}:${notice['v']}');
  }

  /// Those I invited hear from me that they are in: they know nobody else.
  Future<void> _passOn(Group g) async {
    for (final id in g.invited.keys.toList()) {
      if (!g.has(id)) continue;
      g.invited.remove(id);
      await _passState(g, id);
    }
  }

  /// A newer page, already checked, with me on it.
  Future<void> _apply(Group g, GroupState next) async {
    final me = this.me!, old = g.active ? g.state : null;
    g.state = next;
    for (final m in next.members) {
      g.names[m.id] = m.card.name;
      g.place(m.id);
    }
    g
      ..standing = Standing.member
      ..tag = next.member(me.id)!.tag
      ..former.removeWhere((id, _) => next.member(id) != null);
    for (final m in old?.members ?? const <GroupMember>[]) {
      if (next.member(m.id) == null) g.former[m.id] = next.age;
    }
    if (next.photo.isEmpty) await _dropGroupPhoto(g);
    g.requests.removeWhere((id, _) => next.member(id) != null);
    await _saveState(g);
    await _saveGroups();

    // Phones that must find each other from now on.
    final mine = next.member(me.id)!;
    var met = false, any = false, parted = false;
    for (final m in next.members) {
      if (m.id != me.id && (old?.member(m.id) == null || !contacts.containsKey(m.id))) {
        any = true;
        met = await _meet(m, mine) || met;
      }
    }
    if (any) await _saveContacts();
    if (met && link.running) unawaited(link.contactsChanged());

    if (old == null) {
      g
        ..gone.clear()
        ..stale = false;
      await _tell(g, 'in');
    } else {
      final by = old.admin;
      for (final m in old.members) {
        if (next.member(m.id) != null) continue;
        parted = true;
        await _withdrawLetters(m.id, g.id);
        // If they left, they said so themselves, or the page is the first word of it.
        if (next.out.any((n) => n.about(m.id) && !n.left)) {
          g.gone.remove(m.id);
          await _tell(g, 'removed', a: by, b: m.id);
        } else if (!g.gone.remove(m.id)) {
          await _tell(g, 'left', a: m.id);
        }
      }
      for (final m in next.members) {
        if (old.member(m.id) != null) continue;
        final by = m.by.isEmpty ? null : next.members.where((o) => o.id.startsWith(m.by)).firstOrNull;
        await _tell(g, 'joined', a: by?.id ?? m.id, b: m.id);
      }
      if (next.name != old.name) await _tell(g, 'name', a: by, text: next.name);
      if (next.photo != old.photo) await _tell(g, 'photo', a: by, text: next.photo.isEmpty ? 'off' : null);
      if (next.approval != old.approval) await _tell(g, 'approval', text: next.approval ? 'on' : 'off');
      if (next.admin != old.admin) await _tell(g, 'admin', b: next.admin);
    }
    await _passOn(g);
    await _openHeld(g);
    await _recount(g);
    await _saveGroups();
    _emit('groups', g.id);
    g.others(me.id).where(link.links.isOnline).take(3).forEach((id) => _askPhoto(g, id));
    _greetSoon(g);
    if (parted) unawaited(_dropStrangers());
  }

  /// Someone in a group with me: from now on our phones know each other. True
  /// if they did not before.
  Future<bool> _meet(GroupMember m, GroupMember mine) async {
    final had = contacts[m.id];
    if (had != null) {
      had
        ..partedAt = 0
        ..groups = true;
      if (m.card.bellAt > had.card.bellAt) {
        had.card = had.card.copyWith(doorbell: m.card.doorbell, bellAt: m.card.bellAt);
      }
    } else {
      contacts[m.id] = Contact(
        m.card,
        const [],
        known: false,
        groupOnly: true,
        groups: true,
        // Both phones take the same number, so they start in the same session.
        epoch: max(m.joined, mine.joined) ~/ 1000,
        bellAt: mine.card.bellAt,
      );
      if (link.running) await link.pairs.of(m.id);
    }
    // The page shows my doorbell of the day I came in.
    if (me!.bellAt > mine.card.bellAt) await _sendCard(m.id);
    return had == null;
  }

  bool _sharesGroup(String cid) => groups.values.any((g) => g.active && g.has(cid));

  /// People I only knew through a group, once there is none left: this phone
  /// forgets them, and they cannot find it any more. First they hear that I
  /// left, or from me as the admin that they are out; and what is on its way
  /// right now gets a moment more.
  Future<void> _dropStrangers() async {
    final grace = link.t.s(20).inMilliseconds;
    var any = false, soon = false;
    for (final c in contacts.values.toList()) {
      if (!c.groupOnly || c.blocked || _sharesGroup(c.id)) continue;
      if (c.partedAt == 0) c.partedAt = _ms;
      if (_ms - c.partedAt < grace) {
        soon = true;
        continue;
      }
      final tell = (_outbox[c.id] ?? const []).any(
        (e) => e['r'] == 'group-leave' || (e['r'] == 'group-out' && groups[(e['b'] as Map)['g']]?.admin == me!.id),
      );
      if (tell && _ms - c.partedAt < 30 * SkiboNode._day) continue;
      await _inTurn(c.id, () async {
        if (contacts[c.id] != c || !c.groupOnly || _sharesGroup(c.id)) return;
        any = true;
        for (final g in groups.values) {
          if (g.names.containsKey(c.id)) g.names[c.id] = c.card.name;
        }
        contacts.remove(c.id);
        link.forget(c.id);
        _sessions.remove(c.id);
        _outbox.remove(c.id);
        photos.remove(c.id);
        if (c.photoV.isNotEmpty) await store.deleteDoc(_photoDoc(c.id));
      });
    }
    if (soon && link.running) {
      _partTimer?.cancel();
      _partTimer = Timer(link.t.s(21), () => unawaited(_dropStrangers()));
    }
    await _saveContacts();
    if (!any) return;
    await Future.wait([_saveGroups(), _saveSessions(), _saveOutbox()]);
    await _newBell();
  }

  // -------------------------------------------------------- rings of others

  /// True: it is dealt with, and need not come again. What makes no sense is
  /// dealt with, too: it would not make more sense the next time.
  Future<bool> _onGroupRing(Contact c, String type, Map<String, dynamic> m) async {
    final gid = m['g'];
    if (!GroupState.isId(gid)) return false;
    await _inTurn(gid as String, () async {
      try {
        if (type == 'group-invite') return await _onInvited(c, gid, m);
        final g = groups[gid] ?? (type == 'group-state' ? _lost(gid, c) : null);
        if (g == null) return;
        switch (type) {
          case 'group-no' when g.active && m['at'] == g.invited[c.id]:
            g.invited.remove(c.id);
            await _tell(g, 'declined', a: c.id);
          case 'group-join':
            await _onJoin(g, c, m);
          case 'group-ask':
            await _onAsk(g, c, m);
          case 'group-denied':
            await _onDenied(g, c, m);
          case 'group-state':
            await _onState(g, c, m);
          case 'group-get':
            await _onGet(g, c, m);
          case 'group-out' when g.active && await g.state!.tellsOut(me!.id, m):
            await _outOf(g, left: m['l'] == true);
          case 'group-leave':
            await _onLeave(g, c, m['of']);
          case 'group-seen':
            await _onGroupSeen(g, c, m['ids']);
          case 'group-got':
            await _onGroupGot(g, c, m['ids']);
          case 'group-ok':
            await _onGroupFile(g, c, m['id']);
          case 'group-rang' when g.active && g.has(c.id):
            await _onRang(g, c, m);
          case 'group-gone' when g.active && g.has(c.id):
            final l = GroupLetter.tryParse(m);
            if (l != null && l.isGone && l.gid == gid && await l.genuine(c.ed)) await _takeBack(g, l, c.id);
        }
        if (!g.shown && g.held.isEmpty) groups.remove(gid);
      } on GroupProblem catch (e) {
        this.log?.call('group ring $type from ${c.name}: $e');
      }
    });
    return true;
  }

  /// A group I am in, as they say, and this phone does not know it.
  Group? _lost(String gid, Contact c) {
    if (groups.values.where((g) => !g.shown).length >= 20) return null;
    final gone = _goneGroups[gid];
    // Deleted here, and still in it for them: then I left, and they missed it.
    // Unless I said yes again since, before this phone was set up anew.
    return groups[gid] = Group(gid, gone == null ? Standing.lost : Standing.left, by: c.id)..tag = '${gone?[2] ?? ''}';
  }

  Future<void> _onInvited(Contact c, String gid, Map<String, dynamic> m) async {
    if (c.groupOnly) return;
    if (m case {'n': String name, 'c': int size, 'an': String admin, 'at': int at}
        when name.trim().isNotEmpty && name.length <= 60) {
      // Only from contacts I chose, like everything that asks for my attention.
      // From someone I have yet to accept it waits, but not without end.
      if (!c.known) {
        final all = _earlyInvites[c.id] ??= {};
        if (all[gid]?['at'] case final int had when had >= at) return;
        all
          ..remove(gid)
          ..[gid] = {'n': name, 'c': size, 'an': admin, 'aa': m['aa'] == true, 'at': at};
        if (all.length > 8) all.remove(all.keys.first);
        return _saveGroups();
      }
      final had = groups[gid], gone = _goneGroups[gid];
      if (had != null && had.active) return had.has(c.id) ? _passState(had, c.id) : null;
      if (had?.standing == Standing.asked) return;
      // Answered before.
      final (lastAt, lastBy) = had == null ? (gone?[0], gone?[1]) : (had.invitedAt, had.by);
      if (lastBy == c.id && lastAt is int && at <= lastAt) return;
      final g = groups[gid] = had ?? Group(gid, Standing.invited, tag: '${gone?[2] ?? ''}');
      _goneGroups.remove(gid);
      g
        ..standing = Standing.invited
        ..invitedAt = at
        ..by = c.id
        ..name = name
        ..size = size
        ..adminName = admin.length > 60 ? admin.substring(0, 60) : admin
        ..asksAdmin = m['aa'] == true;
      await _tell(g, 'invite', a: c.id);
      _emit('groups', gid);
    }
  }

  /// I chose this person now: what they invited me to before counts.
  Future<void> _invitedEarly(Contact c) async {
    final all = _earlyInvites.remove(c.id);
    if (all == null) return;
    for (final MapEntry(key: gid, value: m) in all.entries) {
      await _inTurn(gid, () => _onInvited(c, gid, m));
    }
    await _saveGroups();
  }

  Future<void> _forgetEarlyInvites(String cid) async {
    if (_earlyInvites.remove(cid) != null) await _saveGroups();
  }

  /// Someone I invited says yes.
  Future<void> _onJoin(Group g, Contact c, Map<String, dynamic> m) async {
    if (!g.active) return;
    if (g.has(c.id)) return _passState(g, c.id);
    final member = GroupMember.tryParse(m['m']);
    if (!g.invited.containsKey(c.id) || member?.id != c.id || !await member!.genuine(g.id)) return;
    if (!isAdmin(g)) {
      return _ring(g.admin!, 'group-ask', {'g': g.id, 'm': member.toJson(), 'by': me!.id});
    }
    // Whom the admin invited needs no other yes from them.
    await _letIn(g, JoinRequest(member, me!.id, _ms), ask: false);
  }

  /// A member's invitation was accepted. I am the admin.
  Future<void> _onAsk(Group g, Contact c, Map<String, dynamic> m) async {
    if (!g.has(c.id)) return;
    // The group was handed on while this was on its way.
    if (g.active && !isAdmin(g)) return _ring(g.admin!, 'group-ask', m);
    final member = GroupMember.tryParse(m['m']), by = m['by'];
    if (!g.active || member == null || by is! String || !g.has(by)) return;
    if (g.has(member.id)) return _passState(g, by);
    if (!await member.genuine(g.id)) return;
    await _letIn(g, JoinRequest(member, by, _ms), ask: g.state!.approval);
  }

  Future<void> _letIn(Group g, JoinRequest r, {required bool ask}) async {
    // After a restore the page may be out of date: then it waits as well.
    if (g.answered.contains(r.member.tag)) return;
    if (!ask && !g.stale) return _admit(g, r);
    final had = g.requests.containsKey(r.member.id);
    g.requests[r.member.id] = r;
    g.names[r.member.id] = r.member.card.name;
    if (!had) await _tell(g, 'asks', a: r.by, b: r.member.id);
    await _saveGroups();
    _emit('groups', g.id);
  }

  Future<void> _admit(Group g, JoinRequest r) async {
    if (g.has(r.member.id)) return;
    _answer(g, r);
    if (g.members.length >= kMaxGroup) {
      g.requests.remove(r.member.id);
      await _saveGroups();
      _emit('groups', g.id);
      await _refuse(g, r);
      throw const GroupProblem('This group is full. $kMaxGroup people fit in.');
    }
    await _change(g, add: r.member.admitted(_ms, r.by));
  }

  void _answer(Group g, JoinRequest r) {
    g.answered.add(r.member.tag);
    if (g.answered.length > 200) g.answered.removeAt(0);
  }

  Future<void> _refuse(Group g, JoinRequest r) async {
    final mine = r.by == me!.id;
    _answer(g, r);
    if (mine) g.invited.remove(r.member.id);
    await _saveGroups();
    await _ring(mine ? r.member.id : r.by, 'group-denied', {
      'g': g.id,
      'of': r.member.tag,
      if (!mine) 'who': r.member.id,
    });
  }

  Future<void> _onDenied(Group g, Contact c, Map<String, dynamic> m) async {
    final who = m['who'];
    if (who is String && g.active) {
      if (!g.has(c.id) || g.has(who) || g.invited.remove(who) == null) return;
      await _saveGroups();
      if (contacts[who]?.blocked == false) await _ring(who, 'group-denied', {'g': g.id, 'of': m['of']});
    } else if (g.standing == Standing.asked && c.id == g.by && m['of'] == g.tag) {
      g.standing = Standing.denied;
      await _tell(g, 'denied');
      _emit('groups', g.id);
    }
  }

  Future<void> _onState(Group g, Contact c, Map<String, dynamic> m) async {
    final s = GroupState.tryParse(m), mine = g.state;
    if (s == null || s.id != g.id) return;
    if (!g.active) {
      final card = s.member(me!.id);
      if (card == null || (mine != null && !s.follows(mine)) || !await s.genuine(mine)) return;
      if (card.tag == g.tag) {
        // They have not heard that I left.
        if (g.standing == Standing.left) {
          await _sayLeft(g, c.id);
          return;
        }
        if (g.standing == Standing.removed) return;
      }
      return _apply(g, s);
    }
    if (mine == null) return;
    final newer = GroupState.compare(s.age, mine.age);
    if (newer < 0) return g.has(c.id) ? _passState(g, c.id, quiet: true) : _passNotice(g, c.id);
    if (newer > 0) {
      if (!s.follows(mine) || !await s.genuine(mine)) return;
      await (s.member(me!.id) == null ? _outOf(g, page: s) : _apply(g, s));
    } else {
      await _passOn(g);
    }
    if (g.stale && g.has(c.id)) await _caughtUp(g);
  }

  /// Another member showed their page: mine is up to date again.
  Future<void> _caughtUp(Group g) async {
    g.stale = false;
    await _saveGroups();
    if (!isAdmin(g)) return;
    for (final id in g.gone.toList()) {
      if (g.has(id)) await _change(g, without: id);
    }
  }

  Future<void> _onGet(Group g, Contact c, Map<String, dynamic> m) async {
    if (!g.active) return;
    if (!g.has(c.id)) return _passNotice(g, c.id);
    if (m case {'v': [int turn, int version]} when GroupState.compare((turn, version), g.state!.age) > 0) {
      return _ask(g, c.id);
    }
    await _passState(g, c.id);
  }

  /// Asks for someone's page: theirs is newer, or I have none.
  Future<void> _ask(Group g, String cid, {bool quiet = false}) async {
    final (turn, version) = g.state?.age ?? (0, 0);
    _withdraw(cid, 'group-get', (b) => b['g'] == g.id);
    await _ring(cid, 'group-get', {
      'g': g.id,
      'v': [turn, version],
    }, quiet: quiet);
  }

  Future<void> _onLeave(Group g, Contact c, Object? tag) async {
    if (!g.active || g.state!.member(c.id)?.tag != tag || c.id == g.admin || !g.gone.add(c.id)) return;
    await _withdrawLetters(c.id, g.id);
    await _tell(g, 'left', a: c.id);
    await _recount(g);
    if (isAdmin(g) && !g.stale) await _change(g, without: c.id);
    _emit('groups', g.id);
  }

  /// The admin took me out. What was written stays here, to read.
  Future<void> _outOf(Group g, {GroupState? page, bool left = false}) async {
    final by = page?.admin ?? g.admin;
    left |= page?.out.any((n) => n.about(me!.id) && n.left) ?? false;
    g.standing = left ? Standing.left : Standing.removed;
    for (final m in g.members) {
      await _withdrawLetters(m.id, g.id);
    }
    await _close(g);
    left ? await _tell(g, 'left', a: me!.id) : await _tell(g, 'out', a: by);
    _emit('groups', g.id);
    unawaited(_dropStrangers());
  }

  /// I am in it no more.
  Future<void> _close(Group g) async {
    g
      ..invited.clear()
      ..requests.clear()
      ..held.clear()
      ..gone.clear()
      ..stale = false;
    await _saveGroups();
  }

  // ------------------------------------------------------------------ calls

  /// Who can be in a call of this group with me. Empty if I am not in it.
  List<String> callable(String gid) {
    final g = groups[gid], me = this.me;
    if (g == null || me == null || !g.active) return const [];
    return [
      for (final id in g.others(me.id))
        if (contacts[id]?.blocked == false) id,
    ];
  }

  /// A call of the group is over for me. As with contacts, each phone keeps its
  /// own list; only those whose phone was off are told that I called.
  Future<void> logGroupCall(String gid, RoomEnd e) => _inTurn(gid, () async {
    final g = groups[gid];
    if (g == null || !g.shown) return;
    // I wanted to join one, and nothing came of it.
    if (!e.out && e.by == null && e.result != CallResult.ok) return;
    final at = _ms - e.secs * 1000;
    if (e.by != null && (await messages(gid)).any((m) => m.id == e.id)) return;
    await _addMsg(
      gid,
      _callMsg(g, e.by == null ? newId() : e.id, _ms, e.result, video: e.video, out: e.out, by: e.by, secs: e.secs),
    );
    for (final id in e.out && g.active ? e.unreached : const <String>[]) {
      if (contacts[id]?.blocked == false) {
        await _ring(id, 'group-rang', {'g': gid, 'id': e.id, 'at': at, if (e.video) 'v': true});
      }
    }
  });

  Msg _callMsg(
    Group g,
    String id,
    int at,
    String result, {
    required bool video,
    bool out = false,
    String? by,
    int secs = 0,
  }) => Msg(
    id,
    out,
    at,
    Msg.callText(out: out, video: video, result: result, secs: secs),
    'call',
    out ? 'delivered' : 'received',
    video: video,
    result: result,
    secs: secs,
    by: by == null ? null : g.place(by),
  );

  Future<void> _onRang(Group g, Contact c, Map<String, dynamic> m) async {
    if (m case {'id': String id, 'at': int at}
        when id.isNotEmpty && id.length <= 32 && !SkiboNode._whileBlocked(c, at)) {
      if (await _knowsCall(g.id, id)) return; // it did ring, or it came twice
      g.unread++;
      await _addMsg(g.id, _callMsg(g, id, min(at, _ms), CallResult.missed, video: m['v'] == true, by: c.id));
    }
  }

  // --------------------------------------------------------------- messages

  Future<GroupLetter> _letter(Group g, Msg m) => GroupLetter.sign(
    me!.edSeed,
    gid: g.id,
    id: m.id,
    ts: m.ts,
    words: m.text,
    file: m.media,
    age: g.state!.age,
    reply: m.reply == null
        ? null
        : {
            'id': m.reply!.id,
            'x': m.reply!.text,
            if (m.reply!.kind != null) 'kind': m.reply!.kind!.name,
            'by': m.reply!.mine ? me!.id : g.at(m.reply!.by) ?? '',
          },
  );

  /// The letter for one member. 'g' stays here: it says what the receipt is for.
  Future<Map<String, dynamic>> _sealLetter(Group g, GroupLetter l, String cid) async => {
    ...await _seal(cid, l.id, {'k': 'group', ...l.toJson()}),
    'g': g.id,
  };

  Future<Msg> _sendToGroup(
    String gid,
    String text,
    ReplyRef? reply, {
    Attachment? media,
    Stream<Uint8List>? input,
  }) async {
    final id = newId();
    Msg message(int ts, String st, [List<int> to = const []]) => Msg(
      id,
      true,
      ts,
      text,
      media == null ? 'text' : 'media',
      st,
      media: media,
      reply: reply,
      to: to,
      location: media == null ? '' : privateLocation(gid, id, true),
    );
    if (media != null) {
      final g = _active(gid), draft = message(_ms, 'preparing');
      if (!await _prepare(gid, draft, input!, () => g.active)) return draft;
    }
    final (m, done) = await _inTurn(gid, () async {
      final Group g;
      try {
        g = _active(gid);
      } on GroupProblem {
        if (media != null) await mediaFiles.remove(gid, id, true);
        rethrow;
      }
      final to = [
        for (final id in g.others(me!.id))
          if (contacts[id]?.blocked == false) id,
      ];
      final m = message(_ms, to.isEmpty ? 'sent' : 'pending', [for (final id in to) g.place(id)]);
      await messages(gid);
      _cleanReply(gid, m);
      final letter = await _letter(g, m);
      await _addMsg(gid, m);
      await _remember(g, letter, me!.id);
      // In line for each member now, so two messages arrive in the order they
      // were written. Not waited for here: a member's turn may need the group's.
      final sealed = [
        for (final id in to)
          _inTurn(id, () async {
            if (contacts[id] == null || !g.active || !g.has(id)) return null;
            if (_outbox[id]?.any((e) => e['id'] == m.id) ?? false) return null; // see [_lettersAgain]
            final env = await _sealLetter(g, letter, id);
            (_outbox[id] ??= []).add(env);
            return (id, env);
          }),
      ];
      return (m, sealed);
    });
    if (media != null) unawaited(publish(gid, m));
    final sealed = (await Future.wait(done)).nonNulls.toList();
    if (sealed.isEmpty) return m;
    // One write for all of them, before the first one leaves.
    await Future.wait([_saveSessions(), _saveOutbox()]);
    for (final (id, env) in sealed) {
      if (contacts[id]?.blocked == false) await _offer(id, env);
    }
    return m;
  }

  /// My messages to a group that [cid] does not have yet, sealed once more.
  Future<List<Map<String, dynamic>>> _lettersAgain(String cid) async {
    final all = <Map<String, dynamic>>[];
    for (final g in groups.values.toList()) {
      if (!g.active || !g.has(cid) || g.gone.contains(cid)) continue;
      final place = g.roster.indexOf(cid);
      for (final m in [...await messages(g.id)]) {
        if (!m.out || m.historyOnly || m.kind == 'news' || !m.to.contains(place) || m.got.contains(place)) continue;
        if (m.st == 'unavailable') continue;
        all.add(await _sealLetter(g, await _letter(g, m), cid));
      }
    }
    return all;
  }

  Future<void> _withdrawLetters(String cid, String gid) async {
    final had = [...?_outbox[cid]?.where((e) => e['g'] == gid && e['r'] is! String)];
    if (had.isEmpty) return;
    for (final e in had) {
      _outbox[cid]!.remove(e);
      link.cancelMessage(cid, e['id'] as String);
    }
    await _saveOutbox();
  }

  /// A letter out of our session. In [_receive]'s turn for its author.
  Future<String> _receiveLetter(Contact c, String id, Map p) async {
    final l = GroupLetter.tryParse(p);
    if (l != null && l.id == id && !l.isGone && await l.genuine(c.ed)) await _inTurn(l.gid, () => _open(l, c.id));
    // Its key is used up: a second copy is known by its ID.
    _sessions[c.id]?.unkept.add(id);
    await _saveSessions();
    return id;
  }

  Future<void> _open(GroupLetter l, String author) async {
    final g = groups[l.gid] ?? _lost(l.gid, contacts[author]!);
    if (g == null) return;
    if (g.standing == Standing.left) return g.state == null ? _ask(g, author) : _sayLeft(g, author);
    final mine = g.active ? g.state : null;
    final newer = mine == null ? 1 : GroupState.compare(l.age, mine.age);
    if (g.active && g.has(author)) {
      await _keep(g, l, author);
      if (newer > 0) await _ask(g, author);
      if (newer < 0) await _passState(g, author, quiet: true);
    } else if (newer > 0 && (g.active || g.standing == Standing.asked || !g.shown)) {
      // They came in after my page was made, or the page that lets me in is
      // still on its way. The message waits for it.
      await _hold(g, l, author);
      if (g.standing != Standing.asked) await _ask(g, author);
    } else if (g.active) {
      // Taken out, and not aware of it yet: nothing of theirs is shown.
      await _passNotice(g, author);
    }
  }

  Future<void> _hold(Group g, GroupLetter l, String author) async {
    if (g.held.length >= _maxHeld || g.held.any((h) => h['s'] == l.sig)) return;
    g.held.add({...l.toJson(), 'a': author});
    await _saveGroups();
  }

  /// Something a member wrote. True if it is new here.
  Future<bool> _keep(Group g, GroupLetter l, String author) async {
    if (l.isGone) return _takeBack(g, l, author);
    final c = contacts[author], hidden = c != null && (c.blocked || SkiboNode._whileBlocked(c, l.ts));
    // The deletion was quicker.
    final had = await _known(g, l.id, author);
    if (had?.gone ?? false) return false;
    if (had == null) await _remember(g, l, author, pass: !hidden);
    if (hidden || _deletions[g.id]?[(false, l.id)] != null) return false;
    if ((await messages(g.id)).any((m) => m.id == l.id)) return false;
    final r = l.reply, by = r?['by'], file = l.file;
    final place = by is String && g.roster.contains(by) ? g.roster.indexOf(by) : null;
    g.unread++;
    final m = Msg(
      l.id,
      false,
      l.ts,
      l.words,
      file == null ? 'text' : 'media',
      file == null ? 'received' : (receiveRule.allows(file.size) ? 'waiting' : 'offered'),
      media: file,
      by: g.place(author),
      reply: r == null ? null : ReplyRef.tryParse({...r, 'mine': by == me!.id, 'by': place}),
    );
    _cleanReply(g.id, m);
    if (file != null) g.waitingMedia = true;
    await _addMsg(g.id, m);
    if (m.st == 'waiting') seekFile(g.id, m);
    return true;
  }

  Future<void> _openHeld(Group g) async {
    final all = [...g.held];
    g.held.clear();
    for (final h in all) {
      final l = GroupLetter.tryParse(h), author = h['a'];
      if (l == null || author is! String) continue;
      if (g.has(author)) {
        await _keep(g, l, author);
      } else if (GroupState.compare(l.age, g.state!.age) > 0) {
        g.held.add(h);
      }
    }
  }

  // --------------------------------------------------------------- receipts

  /// How far my message got: as far as with the slowest of those it is for
  /// who are still in the group.
  String? _reached(Group g, Msg m) {
    final left = [
      for (final p in m.to)
        if (g.at(p) case final id? when g.has(id) && !g.gone.contains(id) && contacts[id]?.blocked != true) p,
    ];
    if (left.isEmpty) return m.got.isEmpty ? 'sent' : 'delivered';
    return left.every(m.saw.contains)
        ? 'seen'
        : left.every(m.got.contains)
        ? 'delivered'
        : null;
  }

  Future<void> _step(Group g, Msg m, String? st) async {
    if (st == null || !m.advances(st)) return;
    m.st = st;
    await store.append(_logName(g.id), {'u': m.id, 'st': st});
    _emit('status', g.id, m);
  }

  /// Who is in the group changed, so what "all of them" means.
  Future<void> _recount(Group g) async {
    var n = 0;
    for (final m in (await messages(g.id)).reversed) {
      if (!m.out || m.kind == 'news') continue;
      if (++n > 200) break;
      await _step(g, m, _reached(g, m));
    }
  }

  Future<void> _letterSent(String gid, String id) => _inTurn(gid, () async {
    final g = groups[gid], m = (await messages(gid)).where((m) => m.out && m.id == id).lastOrNull;
    if (g != null && m != null) await _step(g, m, 'sent');
  });

  Future<void> _letterGot(String gid, String id, String cid) => _inTurn(gid, () async {
    final g = groups[gid], m = (await messages(gid)).where((m) => m.out && m.id == id).lastOrNull;
    if (g == null || m == null) return;
    // They know of a file now. That they have it, they say themselves.
    m.media == null ? await _got(g, m, g.place(cid)) : await _step(g, m, 'sent');
  });

  Future<void> _got(Group g, Msg m, int place) async {
    if (!m.got.add(place)) return;
    await store.append(_logName(g.id), {'u': m.id, 'got': place});
    await _step(g, m, 'sent');
    await _step(g, m, _reached(g, m));
    _emit('status', g.id, m);
  }

  Future<void> _onGroupFile(Group g, Contact c, Object? id) async {
    final m = (await messages(g.id)).where((m) => m.out && m.id == id).lastOrNull, place = g.place(c.id);
    if (m != null && m.media != null && m.to.contains(place)) await _got(g, m, place);
  }

  Future<void> _onGroupSeen(Group g, Contact c, Object? ids) async {
    if (ids is! List || !g.has(c.id)) return;
    final left = ids.whereType<String>().toSet(), place = g.place(c.id), now = <Msg>[];
    for (final m in (await messages(g.id)).reversed) {
      if (left.isEmpty) break;
      if (!left.remove(m.id) || !m.out || !m.to.contains(place) || !m.saw.add(place)) continue;
      m.got.add(place);
      now.add(m);
    }
    if (now.isEmpty) return;
    final seen = {for (final m in now) m.id};
    await store.append(_logName(g.id), {
      'u': [...seen],
      'saw': place,
    });
    for (final m in now) {
      await _step(g, m, _reached(g, m));
    }
    // Then they have them, even if that word got lost.
    final out = _outbox[c.id], n = out?.length;
    out?.removeWhere((e) => e['g'] == g.id && seen.contains(e['id']));
    if (out?.length != n) await _saveOutbox();
    for (final id in seen) {
      link.cancelMessage(c.id, id);
    }
    _emit('status', g.id);
  }

  Future<void> _readGroup(String gid) => _inTurn(gid, () async {
    final g = groups[gid];
    if (g == null) return;
    if (g.unread > 0) {
      g.unread = 0;
      await _saveGroups();
      _emit('groups', gid);
    }
    if (!g.active) return;
    final read = <String>[], authors = <String, List<String>>{};
    var before = 0;
    for (final m in (await messages(gid)).reversed) {
      if (m.out || m.kind == 'news') continue;
      // A file can be complete long after what came later was read.
      if (m.st == 'opened' && ++before > 500 || read.length >= SkiboNode._maxSeen) break;
      if (m.st != 'received') continue;
      m.st = 'opened';
      read.add(m.id);
      if (g.at(m.by) case final id? when g.has(id)) (authors[id] ??= []).add(m.id);
    }
    if (read.isEmpty) return;
    await store.append(_logName(gid), {'u': read, 'st': 'opened'});
    for (final MapEntry(key: cid, value: ids) in authors.entries) {
      if (contacts[cid]?.blocked ?? true) continue;
      // Together with what they have not heard of yet.
      for (final e in _withdraw(cid, 'group-seen', (b) => b['g'] == gid)) {
        ids.addAll(((e['b'] as Map)['ids'] as List).cast<String>());
      }
      await _ring(cid, 'group-seen', {'g': gid, 'ids': ids.take(SkiboNode._maxSeen).toList()}, quiet: true);
    }
  });
}
