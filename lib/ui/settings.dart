import 'package:material_ui/material_ui.dart';
import 'package:skibo_link/google_drive.dart' show DriveTrouble;

import '../app_state.dart';
import '../core/node.dart' show ReceiveRule;
import 'backup.dart';
import 'contacts.dart';
import 'network.dart';
import 'photos.dart';
import 'terms.dart';
import 'widgets.dart';

/// Shown under You; the same as `version:` in pubspec.yaml.
const kVersion = '1.3.3';

/// The You tab: your profile, who can reach you, how Skibo looks, and what it
/// needs from Android to reach you.
class SettingsScreen extends StatelessWidget {
  final AppState app;

  /// Shown as a tab (no back button) rather than a page of its own.
  final bool tab;
  const SettingsScreen({super.key, required this.app, this.tab = false});

  String _ruleText(ReceiveRule rule) => switch (rule) {
    ReceiveRule.ask => 'Ask every time',
    ReceiveRule.all => 'Allow any size',
    ReceiveRule.small => 'Allow under 5 MB',
    ReceiveRule.large => 'Allow 5 MB or more',
  };

  Future<void> _receiveMedia(BuildContext context, bool wifi) async {
    final current = wifi ? app.prefs.wifiMedia : app.prefs.cellularMedia;
    final choice = await showModalBottomSheet<ReceiveRule>(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
              child: Text(
                wifi ? 'Receive over Wi-Fi' : 'Receive over cellular',
                style: Theme.of(ctx).textTheme.titleLarge,
              ),
            ),
            for (final r in [ReceiveRule.ask, ReceiveRule.all, ReceiveRule.small, ReceiveRule.large])
              ListTile(
                leading: Icon(current == r ? Icons.radio_button_checked : Icons.radio_button_unchecked),
                title: Text(_ruleText(r)),
                selected: current == r,
                subtitle: Text(switch (r) {
                  ReceiveRule.ask => 'Ask before receiving any size',
                  ReceiveRule.all => 'Receive all attachments automatically',
                  ReceiveRule.small => 'Ask for 5 MB or more',
                  ReceiveRule.large => 'Ask for less than 5 MB',
                }),
                onTap: () => Navigator.pop(ctx, r),
              ),
            const Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                'Applies to photos, videos, audio, voice notes and files from accepted contacts. You can still allow an individual file in the chat.',
              ),
            ),
          ],
        ),
      ),
    );
    if (choice != null) await app.setReceiveRule(wifi: wifi, rule: choice);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([app, app.permissions, app.changes, app.rtc]),
    builder: (context, _) {
      final p = app.permissions.value;
      final node = app.node;
      final me = node.me!;
      final cs = Theme.of(context).colorScheme;
      final blocked = node.contacts.values.where((c) => c.blocked).length;
      final online = node.contacts.values.where((c) => !c.blocked && (app.rtc?.isOnline(c.id) ?? false)).length;
      return Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: !tab,
          title: Text(tab ? 'You' : 'Settings', style: const TextStyle(fontWeight: FontWeight.w800)),
        ),
        body: ListView(
          padding: const EdgeInsets.only(bottom: 32),
          children: [
            // ------------------------------------------------------ profile
            const SizedBox(height: 8),
            Center(
              child: GestureDetector(
                onTap: () => _photo(context),
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Avatar(name: me.name, seed: me.id, size: 112, photo: node.myPhoto),
                    Positioned(
                      right: 0,
                      bottom: 0,
                      child: Material(
                        color: cs.primary,
                        shape: CircleBorder(side: BorderSide(color: cs.surface, width: 3)),
                        child: Padding(
                          padding: const EdgeInsets.all(8),
                          child: Icon(
                            Icons.photo_camera_outlined,
                            size: 20,
                            color: cs.onPrimary,
                            semanticLabel: 'Change profile photo',
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 14),
            Center(
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => _rename(context),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          me.name,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w700),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Icon(Icons.edit_outlined, size: 20, color: cs.onSurfaceVariant, semanticLabel: 'Change name'),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 8),
            _Row(
              icon: Icons.qr_code_2,
              title: 'Invite code',
              onTap: () => _push(context, InviteScreen(app: app)),
            ),

            // ------------------------------------------------------ privacy
            const _Header('Privacy'),
            _Row(
              icon: Icons.chat_bubble_outline,
              title: 'Messages',
              value: _who(app.prefs.messagesFrom),
              onTap: () => _choose(
                context,
                title: 'Who can message me',
                value: app.prefs.messagesFrom,
                onPick: app.setMessagesFrom,
              ),
            ),
            _Row(
              icon: Icons.call_outlined,
              title: 'Calls',
              value: _who(app.prefs.callsFrom),
              onTap: () =>
                  _choose(context, title: 'Who can call me', value: app.prefs.callsFrom, onPick: app.setCallsFrom),
            ),
            _Row(
              icon: Icons.block,
              title: 'Blocked',
              value: blocked == 0 ? 'None' : '$blocked',
              onTap: () => _push(context, BlockedScreen(app: app)),
            ),
            _Row(icon: Icons.link_off, title: 'Reset invite link', onTap: () => _resetInvite(context)),

            // -------------------------------------------------- connections
            const _Header('Receive attachments'),
            for (final wifi in [true, false])
              _Row(
                icon: wifi ? Icons.wifi : Icons.network_cell,
                title: wifi ? 'Over Wi-Fi' : 'Over cellular',
                value: _ruleText(wifi ? app.prefs.wifiMedia : app.prefs.cellularMedia),
                onTap: () => _receiveMedia(context, wifi),
              ),
            const _Header('Connections'),
            _Row(
              icon: Icons.hub_outlined,
              title: 'Network',
              value: online == 0 ? 'No one online' : '$online online',
              onTap: () => _push(context, NetworkScreen(app: app)),
            ),
            SwitchListTile(
              secondary: const Icon(Icons.volunteer_activism_outlined),
              title: const Text('Help my contacts connect'),
              subtitle: const Text(
                'Forward encrypted chats and calls and hold sealed messages for mutual contacts. '
                'Uses Wi-Fi and battery. Pauses below 30% unless charging.',
              ),
              value: app.prefs.helpContacts,
              onChanged: app.setHelpContacts,
            ),
            SwitchListTile(
              secondary: Icon(Icons.inbox_outlined, color: _mailboxProblem == null ? null : cs.error),
              title: const Text('Google Drive mailbox'),
              subtitle: Text(
                app.mailboxBusy
                    ? (app.prefs.mailbox || !app.prefs.mailboxLeft ? 'Setting it up…' : 'Removing the files…')
                    : _mailboxProblem ??
                          (app.prefs.mailbox
                              ? app.prefs.mailboxAccount.isEmpty
                                    ? 'Connect Google Drive to activate. Only sealed messages and attachment notices can wait here.'
                                    : 'Temporary messages in ${app.prefs.mailboxAccount}. Attachments transfer directly.'
                              : app.prefs.mailboxLeft
                              ? 'Off. Its files are removed as soon as Google can be reached.'
                              : 'When a contact can’t be reached, your message waits sealed in your own Google Drive. '
                                    'Connect once after switching this on to share the mailbox link.'),
                style: !app.mailboxBusy && _mailboxProblem != null ? TextStyle(color: cs.error) : null,
              ),
              value: app.prefs.mailbox && app.mailboxTrouble != DriveTrouble.signIn,
              onChanged: app.mailboxBusy ? null : (on) => _mailbox(context, on),
            ),

            if (app.prefs.mailbox && app.prefs.mailboxAccount.isEmpty)
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(left: 58),
                  child: TextButton(
                    onPressed: app.mailboxBusy ? null : () => _mailbox(context, true),
                    child: const Text('Connect Google Drive'),
                  ),
                ),
              ),
            // --------------------------------------------------- appearance
            const _Header('Appearance'),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: Row(
                children: [
                  for (final l in kLooks) ...[
                    if (l != kLooks.first) const SizedBox(width: 12),
                    Expanded(
                      child: _LookCard(app: app, look: l),
                    ),
                  ],
                ],
              ),
            ),

            // ------------------------------------------------ notifications
            const _Header('Notifications'),
            _Check(
              icon: Icons.notifications_outlined,
              title: 'Notifications',
              ok: p['notifications'],
              action: 'Turn on',
              onAction: app.askNotifications,
            ),
            if (p['fullScreen'] == false)
              _Check(
                icon: Icons.phone_locked_outlined,
                title: 'Lock-screen calls',
                ok: false,
                action: 'Allow',
                onAction: app.native.openFullScreenSettings,
              ),
            SwitchListTile(
              secondary: const Icon(Icons.visibility_outlined),
              title: const Text('Message text'),
              value: app.prefs.previews,
              onChanged: app.setPreviews,
            ),
            // Skibo keeps running so calls ring while it is closed, with no
            // notification for it: Android allows that once it may skip
            // battery optimization.
            SwitchListTile(
              secondary: Icon(
                Icons.wifi_tethering,
                color: app.prefs.reachable && p['battery'] == false ? cs.error : null,
              ),
              title: const Text('Background'),
              subtitle: app.prefs.reachable && p['battery'] == false
                  ? Text('Needs permission', style: TextStyle(color: cs.error))
                  : null,
              value: app.prefs.reachable && p['battery'] != false,
              onChanged: (on) async {
                await app.setReachable(on);
                if (on && p['battery'] == false) await app.askBackground();
              },
            ),
            _Row(
              icon: Icons.ring_volume_outlined,
              title: 'Ringtone',
              value: app.prefs.ringtone == Prefs.phone ? 'Phone' : 'Skibo',
              onTap: () => _ringtone(context),
            ),
            _Row(icon: Icons.music_note_outlined, title: 'Message tone', onTap: () => _messageTone(context)),

            // ---------------------------------------------------------- more
            const _Header('More'),
            _Row(
              icon: Icons.backup_outlined,
              iconColor: app.backupProblem ? cs.error : null,
              title: 'Storage and backup',
              value: !app.backupOn
                  ? 'Phone only'
                  : app.prefs.backupPlaces.length == 1
                  ? app.prefs.backupPlaces.single.name
                  : '${app.prefs.backupPlaces.length} places',
              onTap: () => _push(context, BackupScreen(app: app)),
            ),
            _Row(icon: Icons.gavel_outlined, title: 'Terms', onTap: () => _push(context, const TermsScreen())),
            ListTile(
              leading: const SkiboMark(size: 32, tile: true),
              title: const Text('Skibo'),
              trailing: Text(kVersion, style: TextStyle(color: cs.onSurfaceVariant)),
              onTap: () => showAboutDialog(
                context: context,
                applicationName: 'Skibo',
                applicationVersion: kVersion,
                applicationIcon: const SkiboMark(size: 48, tile: true),
              ),
            ),
          ],
        ),
      );
    },
  );

  /// What the user can do something about. That Google cannot be reached
  /// passes by itself.
  String? get _mailboxProblem =>
      app.mailboxSetupError ??
      (!app.prefs.mailbox
          ? null
          : switch (app.mailboxTrouble) {
              DriveTrouble.signIn => 'Needs your permission again',
              DriveTrouble.full => 'Your Google Drive is full',
              DriveTrouble.sharing => 'This Google account can’t share files by link',
              DriveTrouble.setup => 'Check the Android OAuth client and Drive API configuration',
              DriveTrouble.unreachable || null => null,
            });

  Future<void> _mailbox(BuildContext context, bool on) async {
    if (!on) return app.turnOffMailbox();
    final messenger = ScaffoldMessenger.of(context);
    final why = await app.turnOnMailbox();
    if (!context.mounted || why == '') return;
    if (why != null && app.mailboxRegistration != null) {
      final client = app.mailboxRegistration!;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Google Drive setup'),
          scrollable: true,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(why),
              const SizedBox(height: 16),
              const Text('The project owner can check these values in Google Auth Platform → Clients.'),
              const SizedBox(height: 16),
              Text('Android package', style: Theme.of(ctx).textTheme.labelLarge),
              SelectableText(client.package),
              if (client.sha1.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text('Signing certificate SHA-1', style: Theme.of(ctx).textTheme.labelLarge),
                SelectableText(client.sha1),
              ],
            ],
          ),
          actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close'))],
        ),
      );
    } else {
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(why ?? 'The mailbox is ready')));
    }
  }

  void _push(BuildContext context, Widget w) => Navigator.of(context).push(MaterialPageRoute(builder: (_) => w));

  static String _who(String v) => v == Prefs.known ? 'My contacts' : 'Everyone';

  Future<void> _choose(
    BuildContext context, {
    required String title,
    required String value,
    required Future<void> Function(String) onPick,
  }) async {
    final pick = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        Widget option(String v, String label) => ListTile(
          leading: Icon(
            v == value ? Icons.radio_button_checked : Icons.radio_button_unchecked,
            color: v == value ? cs.primary : cs.onSurfaceVariant,
          ),
          title: Text(label),
          onTap: () => Navigator.pop(ctx, v),
        );
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
                child: Text(title, style: Theme.of(ctx).textTheme.titleLarge),
              ),
              option(Prefs.everyone, 'Everyone'),
              option(Prefs.known, 'My contacts'),
              const SizedBox(height: 12),
            ],
          ),
        );
      },
    );
    if (pick != null) await onPick(pick);
  }

  /// Skibo's ringtone or the phone's, each with a button to hear it.
  Future<void> _ringtone(BuildContext context) async {
    final pick = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        Widget option(String v, String label, String preview) => ListTile(
          leading: Icon(
            v == app.prefs.ringtone ? Icons.radio_button_checked : Icons.radio_button_unchecked,
            color: v == app.prefs.ringtone ? cs.primary : cs.onSurfaceVariant,
          ),
          title: Text(label),
          trailing: _Play(app: app, what: preview),
          onTap: () => Navigator.pop(ctx, v),
        );
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
                child: Text('Ringtone', style: Theme.of(ctx).textTheme.titleLarge),
              ),
              option(Prefs.skibo, 'Skibo', 'ring'),
              option(Prefs.phone, 'Phone’s ringtone', 'phone'),
              const SizedBox(height: 12),
            ],
          ),
        );
      },
    );
    await app.native.previewTone(null);
    if (pick != null) await app.setRingtone(pick);
  }

  /// Skibo's message tone, and the way to Android's page to choose another.
  Future<void> _messageTone(BuildContext context) async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Text('Message tone', style: Theme.of(ctx).textTheme.titleLarge),
            ),
            ListTile(
              leading: const Icon(Icons.music_note_outlined),
              title: const Text('Skibo'),
              trailing: _Play(app: app, what: 'note'),
            ),
            ListTile(
              leading: const Icon(Icons.tune),
              title: const Text('Choose another'),
              trailing: const Icon(Icons.open_in_new, size: 20),
              onTap: () {
                Navigator.pop(ctx);
                app.native.openToneSettings();
              },
            ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
    await app.native.previewTone(null);
  }

  Future<void> _photo(BuildContext context) async {
    final from = await askPhotoSource(context, title: 'Profile photo', canRemove: app.node.myPhoto != null);
    if (from == null || !context.mounted) return;
    if (from == PhotoChoice.remove) {
      await app.setPhoto(null);
      return;
    }
    // Picked large enough to zoom into, then cropped to the circle and sent small.
    final picked = await pickPhoto(context, from, maxSide: 1600, quality: 92);
    if (picked == null || !context.mounted) return;
    final png = await cropPhoto(context, picked);
    if (png == null) return;
    await app.setPhoto(await app.native.jpeg(png, quality: 82) ?? png);
  }

  Future<void> _resetInvite(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Reset your invite link?'),
        content: const Text('Links you shared stop working. Your contacts stay.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Reset')),
        ],
      ),
    );
    if (ok != true) return;
    await app.resetInvite();
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Your old invite links no longer work')));
    }
  }

  Future<void> _rename(BuildContext context) async {
    final ctl = TextEditingController(text: app.node.me!.name);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Your name'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: ctl,
              autofocus: true,
              maxLength: 40,
              textCapitalization: TextCapitalization.words,
              onSubmitted: (v) => Navigator.pop(ctx, v),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, ctl.text), child: const Text('Save')),
        ],
      ),
    );
    ctl.dispose();
    if (name != null && name.trim().isNotEmpty) await app.rename(name);
  }
}

/// One of the two looks, shown as a little chat in its own colours.
class _LookCard extends StatelessWidget {
  final AppState app;
  final Look look;
  const _LookCard({required this.app, required this.look});

  @override
  Widget build(BuildContext context) {
    final on = app.prefs.theme == look.id;
    final cs = Theme.of(context).colorScheme;
    final preview = skiboTheme(look.id);
    void pick() => app.setTheme(look.id);
    Widget bubble(Color c, double w) => Container(
      width: w,
      height: 18,
      decoration: BoxDecoration(color: c, borderRadius: BorderRadius.circular(9)),
    );
    return Semantics(
      button: true,
      selected: on,
      label: '${look.name} look',
      onTap: pick,
      excludeSemantics: true,
      child: GestureDetector(
        onTap: pick,
        child: Column(
          children: [
            Container(
              height: 128,
              clipBehavior: Clip.antiAlias,
              decoration: BoxDecoration(
                color: preview.colorScheme.surface,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: on ? cs.primary : cs.outlineVariant, width: on ? 2.5 : 1),
              ),
              child: Theme(
                data: preview,
                child: Builder(
                  builder: (context) {
                    final (theirs, _) = theirColors(context);
                    final (mine, _) = mineColors(context);
                    return Stack(
                      children: [
                        const Positioned.fill(child: ChatBackdrop()),
                        Padding(
                          padding: const EdgeInsets.all(12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const SkiboLogo(height: 15),
                              const Spacer(),
                              bubble(theirs, 64),
                              const SizedBox(height: 6),
                              Align(alignment: Alignment.centerRight, child: bubble(mine, 80)),
                            ],
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(on ? Icons.check_circle : Icons.circle_outlined, size: 18, color: on ? cs.primary : cs.outline),
                const SizedBox(width: 6),
                Text(look.name, style: TextStyle(fontWeight: on ? FontWeight.w700 : FontWeight.w500)),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  final String text;
  const _Header(this.text);

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(20, 24, 20, 4),
    child: Text(
      text,
      style: TextStyle(color: Theme.of(context).colorScheme.primary, fontWeight: FontWeight.w700, fontSize: 14),
    ),
  );
}

/// Something Android must allow: a red icon and a button while it is off.
/// [ok] null: not known yet.
class _Check extends StatelessWidget {
  final IconData icon;
  final String title, action;
  final bool? ok;
  final Future<void> Function() onAction;
  const _Check({
    required this.icon,
    required this.title,
    required this.ok,
    required this.action,
    required this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final needed = ok == false;
    return ListTile(
      leading: Icon(icon, color: needed ? cs.error : null),
      title: Text(title),
      trailing: needed
          ? FilledButton.tonal(
              style: FilledButton.styleFrom(minimumSize: const Size(64, 40)),
              onPressed: onAction,
              child: Text(action),
            )
          : Text(ok == null ? '' : 'On', style: TextStyle(color: cs.onSurfaceVariant)),
    );
  }
}

/// Plays a tone once, or stops it.
class _Play extends StatefulWidget {
  final AppState app;
  final String what;
  const _Play({required this.app, required this.what});
  @override
  State<_Play> createState() => _PlayState();
}

class _PlayState extends State<_Play> {
  bool _playing = false;

  @override
  Widget build(BuildContext context) => IconButton.filledTonal(
    tooltip: _playing ? 'Stop' : 'Play',
    icon: Icon(_playing ? Icons.stop : Icons.play_arrow),
    onPressed: () async {
      setState(() => _playing = !_playing);
      await widget.app.native.previewTone(_playing ? widget.what : null);
      // A ringtone plays for 10 seconds (Ringer.PREVIEW_MS), the message tone
      // for 2; then the button goes back by itself.
      if (_playing) {
        await Future<void>.delayed(Duration(seconds: widget.what == 'note' ? 2 : 10));
        if (mounted) setState(() => _playing = false);
      }
    },
  );
}

/// A setting: its name, and its value on the right.
class _Row extends StatelessWidget {
  final IconData icon;
  final Color? iconColor;
  final String title;
  final String? value;
  final VoidCallback onTap;
  const _Row({required this.icon, required this.title, required this.onTap, this.value, this.iconColor});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListTile(
      leading: Icon(icon, color: iconColor),
      title: Text(title),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (value != null) Text(value!, style: TextStyle(color: cs.onSurfaceVariant)),
          const SizedBox(width: 4),
          Icon(Icons.chevron_right, color: cs.onSurfaceVariant),
        ],
      ),
      onTap: onTap,
    );
  }
}
