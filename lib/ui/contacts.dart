import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../app_state.dart';
import '../core/invite.dart';
import '../core/models.dart';
import 'chat.dart';
import 'invite_picture.dart';
import 'photos.dart';
import 'scan.dart';
import 'status.dart';
import 'widgets.dart';

class InviteScreen extends StatefulWidget {
  final AppState app;
  const InviteScreen({super.key, required this.app});
  @override
  State<InviteScreen> createState() => _InviteScreenState();
}

class _InviteScreenState extends State<InviteScreen> {
  AppState get app => widget.app;

  /// Made once: the code must not change while someone is scanning it.
  late final _link = app.node.inviteLink();

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('My invite code')),
      body: FutureBuilder<String>(
        future: _link,
        builder: (context, snap) {
          final link = snap.data;
          if (link == null) return const Center(child: CircularProgressIndicator());
          return ListView(padding: const EdgeInsets.all(24), children: [
            Center(
              child: Container(
                // As large as there is room for: easier to scan.
                constraints: const BoxConstraints(maxWidth: 380),
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(24),
                    border: Border.all(color: cs.outlineVariant)),
                child: InviteCode(link),
              ),
            ),
            const SizedBox(height: 20),
            Text(app.node.me!.name, textAlign: TextAlign.center,
                style: t.headlineSmall?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            Text('Let a friend scan this under Add contact in Skibo, or with their phone camera. '
                'You can also send them the link, or this code as a picture. '
                'Anyone who has one of them can add you, so share it only with people you trust.',
                textAlign: TextAlign.center, style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant)),
            const SizedBox(height: 24),
            FilledButton.icon(
              icon: const Icon(Icons.ios_share),
              label: const Text('Share invite link'),
              onPressed: () => app.native.share('Here’s my private invite to Skibo.\n$link'),
            ),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(minimumSize: const Size(64, 52)),
              icon: const Icon(Icons.qr_code_2),
              label: const Text('Share QR code'),
              onPressed: () async =>
                  app.native.sharePicture(await invitePicture(link, app.node.me!.name), 'Skibo invite.png'),
            ),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(minimumSize: const Size(64, 52)),
              icon: const Icon(Icons.copy),
              label: const Text('Copy link'),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: link));
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Invite link copied')));
              },
            ),
          ]);
        },
      ),
    );
  }
}

/// [link] as a QR code with the Skibo bird in the middle.
class InviteCode extends StatelessWidget {
  final String link;
  const InviteCode(this.link, {super.key});

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, box) {
        // The white square hides a part of the code. Readers fill in that much
        // by themselves, but not much more: keep it at a fifth of the width.
        final side = box.maxWidth / 5;
        return Stack(alignment: Alignment.center, children: [
          QrImageView(data: link, padding: EdgeInsets.zero, backgroundColor: Colors.white,
              errorCorrectionLevel: QrErrorCorrectLevel.M),
          Container(
            width: side,
            height: side,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(side * .2)),
            child: SkiboMark(size: side * .8, ink: kNavy),
          ),
        ]);
      });
}

class AddContactScreen extends StatefulWidget {
  final AppState app;
  final String? initial;
  const AddContactScreen({super.key, required this.app, this.initial});
  @override
  State<AddContactScreen> createState() => _AddContactScreenState();
}

class _AddContactScreenState extends State<AddContactScreen> {
  late final _text = TextEditingController(text: widget.initial ?? '');
  Invite? _inv;
  String? _err;
  bool _busy = false, _reading = false, _asking = false;
  bool get _connecting => linkCode('connect', _text.text) != null;

  @override
  void initState() {
    super.initState();
    _parse();
  }

  void _parse() {
    setState(() {
      _inv = Invite.parse(_text.text);
      _err = _text.text.trim().isNotEmpty && _inv == null && !_connecting
          ? 'That doesn’t look like a Skibo link.' : null;
    });
    // Not while this screen is still being built.
    if (_blocked != null) WidgetsBinding.instance.addPostFrameCallback((_) => _askUnblock());
  }

  /// The person behind the invite, if I blocked them.
  Contact? get _blocked => switch (widget.app.node.contacts[_inv?.card.id]) {
        final c? when c.blocked => c,
        _ => null,
      };

  /// Nobody I blocked comes back just because I scanned their code.
  Future<void> _askUnblock() async {
    final c = _blocked;
    if (c == null || _asking || _busy || !mounted) return;
    _asking = true;
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: Icon(Icons.block, color: Theme.of(ctx).colorScheme.error),
        title: Text('You blocked ${c.name}'),
        content: const Text('Unblock them? Then their messages, calls and strands can reach you again.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Unblock')),
        ],
      ),
    );
    _asking = false;
    if (!mounted) return;
    if (yes == true) return _add(unblock: true);
    _text.clear();
    _parse();
  }

  Future<void> _paste() async {
    final d = await Clipboard.getData(Clipboard.kTextPlain);
    if (d?.text != null) {
      _text.text = d!.text!;
      _parse();
    }
  }

  Future<void> _scan() async {
    if (widget.app.rtc?.call.value != null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('End your call before scanning.')));
      return;
    }
    final link = await Navigator.of(context)
        .push<String>(MaterialPageRoute(builder: (_) => ScanScreen(app: widget.app)));
    if (link == null || !mounted) return;
    _text.text = link;
    _parse();
  }

  /// Reads the code in a picture from the gallery, such as one a friend sent.
  Future<void> _upload() async {
    setState(() => _reading = true);
    final picture = await pickPhoto(context, PhotoChoice.gallery);
    final code = picture == null ? null : await widget.app.native.readCode(picture);
    if (!mounted) return;
    setState(() => _reading = false);
    if (picture == null) return;
    if (code != null && hasSkiboLink(code)) {
      _text.text = code;
      _parse();
    } else {
      setState(() => _err = code == null
          ? 'No QR code found in that picture. Choose one that shows the whole code, sharp and with white around it.'
          : 'The code in that picture isn’t a Skibo code.');
    }
  }

  Future<void> _add({bool unblock = false}) async {
    if (!unblock && _blocked != null) return _askUnblock(); // since the link was read
    setState(() => _busy = true);
    try {
      final c = _connecting
          ? await widget.app.node.applyConnectionLink(_text.text)
          : await widget.app.node.addFromInvite(_text.text, unblock: unblock);
      if (!mounted) return;
      Navigator.of(context).pushReplacement(
          MaterialPageRoute(builder: (_) => ChatScreen(app: widget.app, cid: c.id)));
    } on FormatException catch (e) {
      setState(() {
        _err = e.message;
        _busy = false;
      });
    } catch (e) {
      setState(() {
        _err = 'Could not add this contact: $e';
        _busy = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    final inv = _inv;
    return Scaffold(
      appBar: AppBar(title: Text(_connecting ? 'Reconnect' : 'Add a contact')),
      body: ListView(padding: const EdgeInsets.all(20), children: [
        Text(_connecting
            ? 'Use this encrypted link to update a contact’s address or finish an invitation you sent. '
              'Keep both phones in Skibo while they connect.'
            : inv != null
                ? 'Check that this is who you want to add.'
                : 'Scan the QR code on your friend’s phone. If they sent you the code as a picture, upload it here. '
                  'You can also paste their invite or connection link.',
            style: t.bodyLarge?.copyWith(color: cs.onSurfaceVariant)),
        const SizedBox(height: 16),
        if (inv == null && !_connecting) ...[
          FilledButton.icon(
            icon: const Icon(Icons.qr_code_scanner),
            label: const Text('Scan a QR code'),
            onPressed: _busy || _reading ? null : _scan,
          ),
          const SizedBox(height: 10),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(minimumSize: const Size(64, 52)),
            icon: const Icon(Icons.image_search),
            label: Text(_reading ? 'Reading…' : 'Upload QR code'),
            onPressed: _busy || _reading ? null : _upload,
          ),
          const SizedBox(height: 16),
        ],
        TextField(
          controller: _text,
          minLines: 3,
          maxLines: 6,
          onChanged: (_) => _parse(),
          decoration: InputDecoration(
            hintText: 'Paste the invite link',
            suffixIcon: IconButton(icon: const Icon(Icons.content_paste), tooltip: 'Paste', onPressed: _paste),
          ),
        ),
        if (_err != null) Padding(padding: const EdgeInsets.only(top: 10), child: Text(_err!, style: TextStyle(color: cs.error))),
        if (inv != null) ...[
          const SizedBox(height: 16),
          Card(
            child: ListTile(
              leading: Avatar(name: inv.card.name, seed: inv.card.id),
              title: Text(inv.card.name, style: const TextStyle(fontWeight: FontWeight.w700)),
              subtitle: const Text('Skibo invite'),
            ),
          ),
        ],
        const SizedBox(height: 16),
        FilledButton(
          onPressed: (inv == null && !_connecting) || _busy ? null : _add,
          child: Text(_busy ? 'Connecting…' : _connecting ? 'Reconnect' : inv == null ? 'Add' : 'Add ${inv.card.name}'),
        ),
        const SizedBox(height: 28),
        const Divider(),
        TextButton.icon(
          icon: const Icon(Icons.qr_code_2),
          label: const Text('Show my code instead'),
          onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => InviteScreen(app: widget.app))),
        ),
      ]),
    );
  }
}

class ContactScreen extends StatefulWidget {
  final AppState app;
  final String cid;
  const ContactScreen({super.key, required this.app, required this.cid});
  @override
  State<ContactScreen> createState() => _ContactScreenState();
}

class _ContactScreenState extends State<ContactScreen> {
  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([widget.app, widget.app.changes, widget.app.rtc]),
        builder: (context, _) => _build(context),
      );

  Widget _build(BuildContext context) {
    final app = widget.app;
    final node = app.node;
    final c = node.contacts[widget.cid];
    if (c == null) return const Scaffold();
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final groups = node.safetyNumberWith(widget.cid).split(' ');
    final since = day(c.added);
    final calls = app.rtc?.status(c.id).canCall ?? false;
    return Scaffold(
      appBar: AppBar(),
      body: ListView(padding: const EdgeInsets.fromLTRB(24, 0, 24, 32), children: [
        Center(child: Avatar(name: c.name, seed: c.id, size: 104, photo: node.photos[c.id])),
        const SizedBox(height: 14),
        Text(c.name, textAlign: TextAlign.center, style: t.headlineSmall?.copyWith(fontWeight: FontWeight.w700)),
        if (c.ownName case final own?) Text(own, textAlign: TextAlign.center, style: t.titleMedium),
        const SizedBox(height: 2),
        Text(
            c.blocked
                ? 'Blocked'
                : '${c.known ? 'Contact' : 'Added you'} since ${since == 'Today' || since == 'Yesterday' ? since.toLowerCase() : since}',
            textAlign: TextAlign.center,
            style: t.bodyMedium?.copyWith(color: c.blocked ? cs.error : cs.onSurfaceVariant)),
        if (!c.blocked) ...[
          const SizedBox(height: 6),
          Center(child: LinkLine(app: app, c: c)),
          const SizedBox(height: 18),
          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            _Action(icon: Icons.chat_bubble_outline, label: 'Message', onTap: () => Navigator.of(context).maybePop()),
            _Action(icon: Icons.call_outlined, label: 'Voice', onTap: calls ? () => _call(false) : null),
            _Action(icon: Icons.videocam_outlined, label: 'Video', onTap: calls ? () => _call(true) : null),
          ]),
        ],
        if (!c.known && !c.blocked) ...[
          const SizedBox(height: 20),
          RequestCard(app: app, cid: c.id),
        ],
        const SizedBox(height: 20),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.badge_outlined),
          title: const Text('Alias'),
          subtitle: Text(c.alias ?? 'Your own name for them. Only you see it.'),
          trailing: Icon(c.alias == null ? Icons.add : Icons.edit_outlined, color: cs.onSurfaceVariant),
          onTap: () => editAlias(context, app, c.id),
        ),
        const SizedBox(height: 16),
        Text('Safety number', style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
        const SizedBox(height: 6),
        Text('Compare these numbers with ${c.name} in person. If they match, nobody is in the middle of your conversation.',
            style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant)),
        const SizedBox(height: 14),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(color: cs.surfaceContainer, borderRadius: BorderRadius.circular(16)),
          child: GridView.count(
            crossAxisCount: 4,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            childAspectRatio: 2.2,
            children: [
              for (final g in groups)
                Center(child: Text(g, style: const TextStyle(fontFamily: 'monospace', fontSize: 17, letterSpacing: 1))),
            ],
          ),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Marked as verified'),
          subtitle: const Text('Turn on after you have compared the numbers'),
          value: c.verified,
          onChanged: (v) async {
            await node.setVerified(widget.cid, v);
            setState(() {});
          },
        ),
        const SizedBox(height: 12),
        const Divider(),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: Icon(Icons.block, color: c.blocked ? null : cs.error),
          title: Text(c.blocked ? 'Unblock ${c.name}' : 'Block ${c.name}',
              style: TextStyle(color: c.blocked ? null : cs.error)),
          subtitle: Text(c.blocked
              ? 'They can message and call you again'
              : 'No messages, calls or strands from them. They are not told.'),
          onTap: () => c.blocked ? app.setBlocked(c.id, false) : confirmBlock(context, app, c.id),
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: Icon(Icons.delete_outline, color: cs.error),
          title: Text('Delete contact', style: TextStyle(color: cs.error)),
          subtitle: const Text('Removes them and your conversation from this phone'),
          onTap: () async {
            if (await confirmDelete(context, app, c.id) && context.mounted) {
              Navigator.of(context).popUntil((r) => r.isFirst);
            }
          },
        ),
      ]),
    );
  }

  Future<void> _call(bool video) async {
    final err = await widget.app.rtc!.startCall(widget.cid, video: video);
    if (err != null && mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(err)));
  }
}

class _Action extends StatelessWidget {
  final IconData icon;
  final String label;

  /// Null: not possible right now, and grey.
  final VoidCallback? onTap;
  const _Action({required this.icon, required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final off = onTap == null ? cs.onSurface.withValues(alpha: 0.38) : null;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Material(
        color: cs.surfaceContainer,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: SizedBox(
            width: 92,
            height: 68,
            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              Icon(icon, color: off ?? cs.primary),
              const SizedBox(height: 6),
              Text(label, style: TextStyle(fontSize: 13, color: off ?? cs.onSurface)),
            ]),
          ),
        ),
      ),
    );
  }
}

/// For someone who added me with my invite: accept them, or block them.
class RequestCard extends StatelessWidget {
  final AppState app;
  final String cid;
  const RequestCard({super.key, required this.app, required this.cid});

  @override
  Widget build(BuildContext context) {
    final c = app.node.contacts[cid];
    if (c == null) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final held = app.prefs.messagesFrom == Prefs.known, quiet = app.prefs.callsFrom == Prefs.known;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
      decoration: BoxDecoration(color: cs.surfaceContainer, borderRadius: BorderRadius.circular(16)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(Icons.person_add_alt, size: 20, color: cs.primary),
          const SizedBox(width: 10),
          Expanded(
            child: Text('${c.name} added you with your invite link',
                style: const TextStyle(fontWeight: FontWeight.w600)),
          ),
        ]),
        const SizedBox(height: 6),
        Text(
            held || quiet
                ? 'Until you accept, ${[if (held) 'their messages don’t notify you', if (quiet) 'their calls don’t ring'].join(' and ')}, '
                    'and they don’t see your strands.'
                : 'Accept to share your strands with them. Replying accepts too.',
            style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13.5)),
        const SizedBox(height: 4),
        Row(mainAxisAlignment: MainAxisAlignment.end, children: [
          TextButton(
            style: TextButton.styleFrom(foregroundColor: cs.error),
            onPressed: () => confirmBlock(context, app, cid),
            child: const Text('Block'),
          ),
          const SizedBox(width: 4),
          FilledButton.tonal(
            style: FilledButton.styleFrom(minimumSize: const Size(64, 40)),
            onPressed: () => app.accept(cid),
            child: const Text('Accept'),
          ),
        ]),
      ]),
    );
  }
}

/// The long-press menu for a contact, wherever they are listed.
Future<void> contactActions(BuildContext context, AppState app, String cid) async {
  final c = app.node.contacts[cid];
  if (c == null) return;
  final pick = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(
          leading: Avatar(name: c.name, seed: c.id, photo: app.node.photos[c.id], size: 40),
          title: Text(c.name, style: const TextStyle(fontWeight: FontWeight.w700)),
          subtitle: c.ownName == null ? null : Text(c.ownName!),
        ),
        const Divider(),
        if (!c.known && !c.blocked)
          ListTile(leading: const Icon(Icons.check), title: const Text('Accept'), onTap: () => Navigator.pop(ctx, 'accept')),
        ListTile(
            leading: const Icon(Icons.person_outline), title: const Text('View contact'),
            onTap: () => Navigator.pop(ctx, 'view')),
        ListTile(
            leading: const Icon(Icons.badge_outlined), title: Text(c.alias == null ? 'Set alias' : 'Change alias'),
            onTap: () => Navigator.pop(ctx, 'alias')),
        ListTile(
          leading: const Icon(Icons.block),
          title: Text(c.blocked ? 'Unblock' : 'Block'),
          onTap: () => Navigator.pop(ctx, c.blocked ? 'unblock' : 'block'),
        ),
        ListTile(
          leading: Icon(Icons.delete_outline, color: Theme.of(ctx).colorScheme.error),
          title: Text('Delete', style: TextStyle(color: Theme.of(ctx).colorScheme.error)),
          onTap: () => Navigator.pop(ctx, 'delete'),
        ),
      ]),
    ),
  );
  if (!context.mounted) return;
  switch (pick) {
    case 'accept':
      await app.accept(cid);
    case 'view':
      await Navigator.of(context).push(MaterialPageRoute(builder: (_) => ContactScreen(app: app, cid: cid)));
    case 'alias':
      await editAlias(context, app, cid);
    case 'block':
      await confirmBlock(context, app, cid);
    case 'unblock':
      await app.setBlocked(cid, false);
    case 'delete':
      await confirmDelete(context, app, cid);
  }
}

/// Asks what I want to call this contact.
Future<void> editAlias(BuildContext context, AppState app, String cid) async {
  final c = app.node.contacts[cid];
  if (c == null) return;
  final alias = await showDialog<String>(context: context, builder: (_) => _AliasDialog(c: c));
  if (alias != null) await app.setAlias(cid, alias);
}

class _AliasDialog extends StatefulWidget {
  final Contact c;
  const _AliasDialog({required this.c});
  @override
  State<_AliasDialog> createState() => _AliasDialogState();
}

class _AliasDialogState extends State<_AliasDialog> {
  late final _text = TextEditingController(text: widget.c.alias);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text('Alias for ${widget.c.card.name}'),
        content: TextField(
          controller: _text,
          autofocus: true,
          maxLength: 40,
          textCapitalization: TextCapitalization.words,
          decoration: InputDecoration(
              hintText: widget.c.card.name, helperText: 'Only you see it. They are not told.', helperMaxLines: 2),
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
        actions: [
          if (widget.c.alias != null)
            TextButton(onPressed: () => Navigator.pop(context, ''), child: const Text('Remove')),
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(context, _text.text), child: const Text('Save')),
        ],
      );
}

Future<bool> confirmBlock(BuildContext context, AppState app, String cid) async {
  final c = app.node.contacts[cid];
  if (c == null) return false;
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('Block ${c.name}?'),
      content: Text('${c.name} can no longer reach this phone: no messages, calls or strands, and '
          'Skibo stops answering their phone. They are not told. You can unblock them in Settings.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        TextButton(
          style: TextButton.styleFrom(foregroundColor: Theme.of(ctx).colorScheme.error),
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('Block'),
        ),
      ],
    ),
  );
  if (ok != true) return false;
  await app.setBlocked(cid, true);
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('${c.name} is blocked')));
  }
  return true;
}

Future<bool> confirmDelete(BuildContext context, AppState app, String cid) async {
  final c = app.node.contacts[cid];
  if (c == null) return false;
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('Delete ${c.name}?'),
      content: Text('This removes ${c.name} and your whole conversation from this phone. It cannot be undone. '
          'If they still have your invite link, they can add you again: block them to stop that.'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        TextButton(
          style: TextButton.styleFrom(foregroundColor: Theme.of(ctx).colorScheme.error),
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('Delete'),
        ),
      ],
    ),
  );
  if (ok != true) return false;
  await app.deleteContact(cid);
  return true;
}

/// People who added me, waiting for an answer (with "only my contacts").
class RequestsScreen extends StatelessWidget {
  final AppState app;
  const RequestsScreen({super.key, required this.app});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([app, app.changes]),
        builder: (context, _) {
          final list = app.node.contacts.values.where(app.isRequest).toList()
            ..sort((a, b) => b.added.compareTo(a.added));
          final cs = Theme.of(context).colorScheme;
          return Scaffold(
            appBar: AppBar(title: const Text('Message requests')),
            body: ListView(children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
                child: Text('These people added you with your invite link. Their messages wait here without '
                    'notifying you. Accept to move them to Chats.',
                    style: TextStyle(color: cs.onSurfaceVariant)),
              ),
              for (final c in list)
                ListTile(
                  leading: Avatar(name: c.name, seed: c.id, photo: app.node.photos[c.id], size: 48),
                  title: Text(c.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: Text(c.lastText ?? 'No messages yet', maxLines: 1, overflow: TextOverflow.ellipsis),
                  onTap: () => Navigator.of(context)
                      .push(MaterialPageRoute(builder: (_) => ChatScreen(app: app, cid: c.id))),
                  onLongPress: () => contactActions(context, app, c.id),
                ),
              if (list.isEmpty)
                const Padding(padding: EdgeInsets.all(32), child: Center(child: Text('No requests'))),
            ]),
          );
        },
      );
}

class BlockedScreen extends StatelessWidget {
  final AppState app;
  const BlockedScreen({super.key, required this.app});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([app, app.changes]),
        builder: (context, _) {
          final list = app.node.contacts.values.where((c) => c.blocked).toList();
          final cs = Theme.of(context).colorScheme;
          return Scaffold(
            appBar: AppBar(title: const Text('Blocked')),
            body: ListView(children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
                child: Text('Skibo ignores these people: no messages, calls or strands reach you, and '
                    'your phone does not answer theirs.',
                    style: TextStyle(color: cs.onSurfaceVariant)),
              ),
              for (final c in list)
                ListTile(
                  leading: Avatar(name: c.name, seed: c.id, photo: app.node.photos[c.id], size: 44),
                  title: Text(c.name),
                  trailing: TextButton(onPressed: () => app.setBlocked(c.id, false), child: const Text('Unblock')),
                  onLongPress: () => contactActions(context, app, c.id),
                ),
              if (list.isEmpty)
                const Padding(padding: EdgeInsets.all(32), child: Center(child: Text('Nobody is blocked'))),
            ]),
          );
        },
      );
}
