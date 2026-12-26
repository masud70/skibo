import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../core/node.dart';
import '../core/search.dart';
import 'chat.dart';
import 'photos.dart';
import 'widgets.dart';

void _say(BuildContext context, String text) => ScaffoldMessenger.of(context)
  ..hideCurrentSnackBar()
  ..showSnackBar(SnackBar(content: Text(text)));

/// Does [what], and says why when it can't be done. True if it was.
Future<bool> groupDo(BuildContext context, Future<void> Function() what) async {
  try {
    await what();
    return true;
  } on GroupProblem catch (e) {
    if (context.mounted) _say(context, e.text);
    return false;
  }
}

String membersText(int n) => n == 1 ? '1 member' : '$n members';

/// Contacts to tick. Those whose Skibo is too old for groups are grey.
class _People extends StatefulWidget {
  final AppState app;
  final Set<String> picked;

  /// In the group already.
  final Set<String> without;

  /// How many more fit.
  final int room;
  final VoidCallback onChanged;

  /// Above the names, and scrolling with them.
  final List<Widget> top;
  const _People({
    required this.app,
    required this.picked,
    required this.room,
    required this.onChanged,
    this.without = const {},
    this.top = const [],
  });

  @override
  State<_People> createState() => _PeopleState();
}

class _PeopleState extends State<_People> {
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.app, widget.app.changes, widget.app.rtc]),
    builder: (context, _) {
      final node = widget.app.node, cs = Theme.of(context).colorScheme;
      final all = [
        for (final c in node.people)
          if (!c.blocked && !widget.without.contains(c.id)) c,
      ]..sort((a, b) => a.groups != b.groups ? (a.groups ? -1 : 1) : fold(a.name).compareTo(fold(b.name)));
      final query = _search.text.trim();
      final shown = [
        for (final c in all)
          if (query.isEmpty || namesMatch(query, [c.name, c.card.name])) c,
      ];
      return ListView(
        padding: const EdgeInsets.only(bottom: 24),
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        children: [
          ...widget.top,
          if (all.length > 8)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: TextField(
                controller: _search,
                onChanged: (_) => setState(() {}),
                textInputAction: TextInputAction.search,
                decoration: const InputDecoration(
                  isDense: true,
                  hintText: 'Search contacts',
                  prefixIcon: Icon(Icons.search),
                ),
              ),
            ),
          if (all.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 16),
              child: Text(
                widget.without.isEmpty
                    ? 'You have no contacts yet. You can invite people to the group later.'
                    : 'All your contacts are in this group already.',
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
            ),
          for (final c in shown)
            CheckboxListTile(
              key: ValueKey(c.id),
              value: widget.picked.contains(c.id),
              onChanged: !c.groups || (widget.picked.length >= widget.room && !widget.picked.contains(c.id))
                  ? null
                  : (on) {
                      setState(() => on! ? widget.picked.add(c.id) : widget.picked.remove(c.id));
                      widget.onChanged();
                    },
              secondary: Opacity(
                opacity: c.groups ? 1 : .5,
                child: Avatar(name: c.name, seed: c.id, photo: node.photos[c.id], size: 44),
              ),
              title: Text(c.name, maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: c.groups ? null : const Text('Needs the newest Skibo. Ready once they’ve been online with it.'),
            ),
        ],
      );
    },
  );
}

/// The button under a list of people.
class _Bottom extends StatelessWidget {
  final String label;
  final VoidCallback? onPressed;
  const _Bottom({required this.label, required this.onPressed});

  @override
  Widget build(BuildContext context) => SafeArea(
    top: false,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: SizedBox(
        width: double.infinity,
        child: FilledButton(onPressed: onPressed, child: Text(label)),
      ),
    ),
  );
}

/// A name, whom to invite, and whether the admin approves new members.
class NewGroupScreen extends StatefulWidget {
  final AppState app;
  const NewGroupScreen({super.key, required this.app});

  @override
  State<NewGroupScreen> createState() => _NewGroupScreenState();
}

class _NewGroupScreenState extends State<NewGroupScreen> {
  final _name = TextEditingController();
  final _picked = <String>{};
  bool _approval = false, _busy = false;

  @override
  void initState() {
    super.initState();
    _name.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _create() async {
    setState(() => _busy = true);
    final nav = Navigator.of(context);
    Group? g;
    await groupDo(
      context,
      () async => g = await widget.app.node.createGroup(_name.text, invite: _picked, approval: _approval),
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (g case final g?) {
      nav.pushReplacement(
        MaterialPageRoute(
          builder: (_) => ChatScreen(app: widget.app, cid: g.id),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('New group')),
      body: Column(
        children: [
          Expanded(
            child: _People(
              app: widget.app,
              picked: _picked,
              room: kMaxGroup - 1,
              onChanged: () => setState(() {}),
              top: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: TextField(
                    controller: _name,
                    maxLength: 60,
                    textCapitalization: TextCapitalization.sentences,
                    decoration: const InputDecoration(hintText: 'Group name', counterText: ''),
                  ),
                ),
                SwitchListTile(
                  title: const Text('Approve new members'),
                  subtitle: const Text('You decide about everyone other members invite'),
                  value: _approval,
                  onChanged: (v) => setState(() => _approval = v),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Invite',
                          style: TextStyle(fontWeight: FontWeight.w700, color: cs.primary),
                        ),
                      ),
                      Text(
                        '${_picked.length} of ${kMaxGroup - 1}',
                        style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          _Bottom(
            label: _busy ? 'Creating…' : 'Create group',
            onPressed: _busy || _name.text.trim().isEmpty ? null : _create,
          ),
        ],
      ),
    );
  }
}

/// Invites more contacts to a group.
class AddMembersScreen extends StatefulWidget {
  final AppState app;
  final String gid;
  const AddMembersScreen({super.key, required this.app, required this.gid});

  @override
  State<AddMembersScreen> createState() => _AddMembersScreenState();
}

class _AddMembersScreenState extends State<AddMembersScreen> {
  final _picked = <String>{};
  bool _busy = false;

  Future<void> _invite() async {
    setState(() => _busy = true);
    final ok = await groupDo(context, () async {
      for (final id in _picked.toList()) {
        await widget.app.node.inviteToGroup(widget.gid, id);
        _picked.remove(id);
      }
    });
    if (!mounted) return;
    setState(() => _busy = false);
    if (ok) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final g = widget.app.node.groups[widget.gid];
    if (g == null) return const Scaffold();
    return Scaffold(
      appBar: AppBar(title: const Text('Invite to group')),
      body: Column(
        children: [
          Expanded(
            child: _People(
              app: widget.app,
              picked: _picked,
              without: {for (final m in g.members) m.id},
              room: kMaxGroup - g.members.length,
              onChanged: () => setState(() {}),
            ),
          ),
          _Bottom(
            label: _picked.isEmpty ? 'Invite' : 'Invite ${_picked.length}',
            onPressed: _busy || _picked.isEmpty ? null : _invite,
          ),
        ],
      ),
    );
  }
}

/// Above the chat of a group I am not in yet: an invitation, or how far my
/// answer got.
class JoinCard extends StatelessWidget {
  final AppState app;
  final Group g;
  const JoinCard({super.key, required this.app, required this.g});

  Future<void> _away(BuildContext context) async {
    final nav = Navigator.of(context);
    if (await groupDo(context, () => app.node.declineGroup(g.id))) nav.pop();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme, node = app.node;
    final by = node.nameIn(g, g.by);
    final (title, text, yes, no) = switch (g.standing) {
      Standing.asked => (
        'Waiting to join',
        g.asksAdmin
            ? 'The admin, ${g.adminName}, has to let you in.'
            : 'This can take until $by or the admin is online.',
        null,
        'Cancel',
      ),
      Standing.denied => ('Not let in', 'The admin, ${g.adminName}, said no.', 'Ask again', 'Delete'),
      _ => (
        '$by invited you to “${g.name}”',
        '${membersText(g.size)}. Admin: ${g.adminName}. '
            'If you join, all members can see your name, photo and IP address, and you see theirs, '
            'even if you aren’t contacts. You won’t see older messages.'
            '${g.asksAdmin ? ' The admin has to let you in first.' : ''}',
        'Join',
        'Decline',
      ),
    };
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            Text(text, style: TextStyle(color: cs.onSurfaceVariant, height: 1.35)),
            const SizedBox(height: 6),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(onPressed: () => _away(context), child: Text(no)),
                if (yes != null) ...[
                  const SizedBox(width: 8),
                  FilledButton(onPressed: () => groupDo(context, () => node.joinGroup(g.id)), child: Text(yes)),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}

Future<bool> _sure(BuildContext context, String title, String text, String yes) async =>
    await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: Text(text),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(yes, style: TextStyle(color: Theme.of(ctx).colorScheme.error)),
          ),
        ],
      ),
    ) ??
    false;

/// Leaves a group, after asking. An admin first says who comes next.
Future<void> leaveGroup(BuildContext context, AppState app, String gid) async {
  final node = app.node, g = node.groups[gid];
  if (g == null || !g.active) return;
  if (node.isAdmin(g) && g.others(node.me!.id).isNotEmpty) {
    return _say(context, 'Make someone else the admin first. Tap their name in the group’s members.');
  }
  if (!await _sure(
    context,
    'Leave “${g.name}”?',
    'You get no more messages from it. What was written so far stays on this phone.',
    'Leave',
  )) {
    return;
  }
  if (context.mounted) await groupDo(context, () => node.leaveGroup(gid));
}

/// Takes a group I left off this phone. True if it is gone.
Future<bool> deleteGroup(BuildContext context, AppState app, String gid) async {
  final g = app.node.groups[gid];
  if (g == null) return true;
  final sure = await _sure(context, 'Delete “${g.name}”?', 'This removes its messages from this phone.', 'Delete');
  if (!sure || !context.mounted) return false;
  return groupDo(
    context,
    () => g.standing == Standing.invited ? app.node.declineGroup(gid) : app.node.deleteGroup(gid),
  );
}

/// Who is in it, and what its admin can change.
class GroupScreen extends StatelessWidget {
  final AppState app;
  final String gid;
  const GroupScreen({super.key, required this.app, required this.gid});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([app, app.changes, app.rtc]),
    builder: (context, _) {
      final g = app.node.groups[gid];
      return g == null ? const Scaffold() : _screen(context, g);
    },
  );

  Future<void> _rename(BuildContext context, Group g) async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _NameDialog(name: g.name),
    );
    if (name != null && name != g.name && context.mounted) {
      await groupDo(context, () => app.node.renameGroup(gid, name));
    }
  }

  Future<void> _photo(BuildContext context) async {
    final node = app.node;
    final from = await askPhotoSource(context, title: 'Group photo', canRemove: node.photos[gid] != null);
    if (from == null || !context.mounted) return;
    Uint8List? jpeg;
    if (from != PhotoChoice.remove) {
      final picked = await pickPhoto(context, from, maxSide: 1600, quality: 92);
      if (picked == null || !context.mounted) return;
      final png = await cropPhoto(context, picked);
      if (png == null) return;
      jpeg = await app.native.jpeg(png, quality: 82) ?? png;
    }
    if (context.mounted) await groupDo(context, () => node.setGroupPhoto(gid, jpeg));
  }

  Future<void> _member(BuildContext context, Group g, String id) async {
    final node = app.node, c = node.contacts[id], name = node.nameIn(g, id), admin = node.isAdmin(g);
    final pick = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (c != null && !c.groupOnly)
              ListTile(
                leading: const Icon(Icons.chat_bubble_outline),
                title: Text('Message $name'),
                onTap: () => Navigator.pop(ctx, 'chat'),
              ),
            if (admin) ...[
              ListTile(
                leading: const Icon(Icons.shield_outlined),
                title: const Text('Make admin'),
                subtitle: const Text('They take over from you. A group has one admin.'),
                onTap: () => Navigator.pop(ctx, 'admin'),
              ),
              ListTile(
                leading: Icon(Icons.person_remove_outlined, color: Theme.of(ctx).colorScheme.error),
                title: Text('Remove from group', style: TextStyle(color: Theme.of(ctx).colorScheme.error)),
                onTap: () => Navigator.pop(ctx, 'remove'),
              ),
            ],
          ],
        ),
      ),
    );
    if (pick == null || !context.mounted) return;
    switch (pick) {
      case 'chat':
        await Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => ChatScreen(app: app, cid: id),
          ),
        );
      case 'admin':
        if (await _sure(
              context,
              'Make $name the admin?',
              'Only $name can then approve and remove members, or make you admin again.',
              'Make admin',
            ) &&
            context.mounted) {
          await groupDo(context, () => node.makeAdmin(gid, id));
        }
      case 'remove':
        if (await _sure(
              context,
              'Remove $name?',
              '$name is told, and can no longer read or write here. What they already have stays on their phone.',
              'Remove',
            ) &&
            context.mounted) {
          await groupDo(context, () => node.removeFromGroup(gid, id));
        }
    }
  }

  Widget _screen(BuildContext context, Group g) {
    final node = app.node, me = node.me!.id, admin = node.isAdmin(g);
    final cs = Theme.of(context).colorScheme, t = Theme.of(context).textTheme;
    final members = [...g.members]
      ..sort((a, b) {
        int rank(String id) => id == me ? 0 : (id == g.admin ? 1 : 2);
        final d = rank(a.id) - rank(b.id);
        return d != 0 ? d : fold(node.nameIn(g, a.id)).compareTo(fold(node.nameIn(g, b.id)));
      });
    final waiting = [
      for (final id in g.invited.keys)
        if (!g.has(id) && node.contacts.containsKey(id)) id,
    ];
    Widget heading(String text) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
      child: Text(
        text,
        style: TextStyle(fontWeight: FontWeight.w700, color: cs.primary),
      ),
    );
    final state = switch (g.standing) {
      Standing.member => membersText(g.members.length),
      Standing.removed => 'You were removed from this group',
      Standing.left => 'You left this group',
      _ => 'You are not in this group yet',
    };
    return Scaffold(
      appBar: AppBar(
        actions: [
          if (admin)
            IconButton(
              tooltip: 'Rename group',
              icon: const Icon(Icons.edit_outlined),
              onPressed: () => _rename(context, g),
            ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 32),
        children: [
          Center(
            child: PhotoButton(
              label: 'Change group photo',
              onTap: admin ? () => _photo(context) : null,
              child: Avatar(name: g.name, seed: g.id, size: 112, group: true, photo: node.photos[gid]),
            ),
          ),
          const SizedBox(height: 14),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Text(
              g.name,
              textAlign: TextAlign.center,
              style: t.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          const SizedBox(height: 2),
          Text(
            state,
            textAlign: TextAlign.center,
            style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
          ),
          if (admin && g.stale)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
              child: Text(
                'This group came from a backup. You can change it once another member’s phone has shown what is new.',
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
            ),
          if (admin && g.requests.isNotEmpty) ...[
            heading('Want to join'),
            for (final r in g.requests.values.toList())
              ListTile(
                key: ValueKey('ask ${r.member.id}'),
                contentPadding: const EdgeInsets.fromLTRB(16, 2, 8, 2),
                leading: Avatar(name: r.member.card.name, seed: r.member.id, size: 44),
                title: Text(node.nameIn(g, r.member.id), maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text('Invited by ${node.nameIn(g, r.by)}', maxLines: 1, overflow: TextOverflow.ellipsis),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: 'Deny',
                      icon: Icon(Icons.close, color: cs.error),
                      onPressed: () => groupDo(context, () => node.denyMember(gid, r.member.id)),
                    ),
                    IconButton.filled(
                      tooltip: 'Approve',
                      icon: Icon(Icons.check, color: cs.onPrimary),
                      onPressed: () => groupDo(context, () => node.approveMember(gid, r.member.id)),
                    ),
                  ],
                ),
              ),
          ],
          const SizedBox(height: 12),
          if (admin)
            SwitchListTile(
              title: const Text('Approve new members'),
              subtitle: const Text('You decide about everyone other members invite'),
              value: g.state!.approval,
              onChanged: (v) => groupDo(context, () => node.setApproval(gid, v)),
            )
          else if (g.active && g.state!.approval)
            const ListTile(leading: Icon(Icons.verified_user_outlined), title: Text('The admin approves new members')),
          if (g.active)
            ListTile(
              leading: CircleAvatar(
                radius: 22,
                backgroundColor: cs.primaryContainer,
                child: Icon(Icons.person_add_alt_1, color: cs.onPrimaryContainer),
              ),
              title: const Text('Invite contacts'),
              enabled: g.members.length < kMaxGroup,
              subtitle: g.members.length < kMaxGroup ? null : const Text('The group is full'),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => AddMembersScreen(app: app, gid: gid),
                ),
              ),
            ),
          if (members.isNotEmpty) heading(g.active ? '${members.length} of $kMaxGroup members' : 'Members'),
          for (final m in members)
            Builder(
              key: ValueKey(m.id),
              builder: (context) {
                final c = node.contacts[m.id], mine = m.id == me;
                final about = [
                  if (g.gone.contains(m.id)) 'Leaving',
                  if (!mine && (c?.blocked ?? false)) 'Blocked',
                  if (!mine && (c?.groupOnly ?? true)) 'Not in your contacts',
                ];
                return ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
                  leading: Avatar(
                    name: mine ? node.me!.name : node.nameIn(g, m.id),
                    seed: m.id,
                    size: 44,
                    photo: mine ? node.myPhoto : node.photos[m.id],
                    online: !mine && g.active && (app.rtc?.isOnline(m.id) ?? false),
                  ),
                  title: Text(node.nameIn(g, m.id), maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: about.isEmpty ? null : Text(about.join(' · ')),
                  trailing: m.id != g.admin
                      ? null
                      : Text(
                          'Admin',
                          style: TextStyle(fontSize: 13, color: cs.primary, fontWeight: FontWeight.w600),
                        ),
                  onTap: mine || !(admin || !(c?.groupOnly ?? true)) ? null : () => _member(context, g, m.id),
                );
              },
            ),
          if (waiting.isNotEmpty) heading('Invited by you'),
          for (final id in waiting)
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
              leading: Opacity(
                opacity: .6,
                child: Avatar(name: node.nameIn(g, id), seed: id, size: 44, photo: node.photos[id]),
              ),
              title: Text(node.nameIn(g, id), maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: const Text('Not in the group yet'),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
            child: Text(
              'Messages are end-to-end encrypted. They go straight from phone to phone, so members can see each '
              'other’s IP address.',
              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant, height: 1.35),
            ),
          ),
          if (g.active)
            ListTile(
              leading: Icon(Icons.logout, color: cs.error),
              title: Text('Leave group', style: TextStyle(color: cs.error)),
              onTap: () => leaveGroup(context, app, gid),
            )
          else
            ListTile(
              leading: Icon(Icons.delete_outline, color: cs.error),
              title: Text('Delete group', style: TextStyle(color: cs.error)),
              subtitle: const Text('Removes its messages from this phone'),
              onTap: () async {
                if (await deleteGroup(context, app, gid) && context.mounted) {
                  Navigator.of(context).popUntil((r) => r.isFirst);
                }
              },
            ),
        ],
      ),
    );
  }
}

class _NameDialog extends StatefulWidget {
  final String name;
  const _NameDialog({required this.name});
  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final _name = TextEditingController(text: widget.name);

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _save() => _name.text.trim().isEmpty ? null : Navigator.pop(context, _name.text.trim());

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('Group name'),
    content: TextField(
      controller: _name,
      autofocus: true,
      maxLength: 60,
      textCapitalization: TextCapitalization.sentences,
      decoration: const InputDecoration(counterText: ''),
      onSubmitted: (_) => _save(),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      TextButton(onPressed: _save, child: const Text('Save')),
    ],
  );
}
