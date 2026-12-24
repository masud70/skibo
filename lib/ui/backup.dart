import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../core/backup.dart';
import '../core/drive_backup.dart';
import '../core/media_backup.dart';
import '../core/node.dart' show HistorySync, MediaBackup;

/// Where chats are kept, and where copies of them go.
///
/// Everything is saved on this phone the moment it happens: that is where
/// Skibo keeps it. A backup is a copy somewhere else, set up in order: a
/// password first, then one or more places (Google Drive, another app that
/// keeps files, a memory card), how often, and over which network. A place
/// gets everything on the phone as soon as it is connected.
class BackupScreen extends StatefulWidget {
  final AppState app;
  const BackupScreen({super.key, required this.app});

  @override
  State<BackupScreen> createState() => _BackupScreenState();
}

class _BackupScreenState extends State<BackupScreen> {
  String? _busy;
  int? _bytes;

  AppState get app => widget.app;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  void _refresh() {
    app.node.store.size().then((bytes) {
      if (mounted) setState(() => _bytes = bytes);
    });
  }

  Future<void> _run(String what, Future<void> Function() job) async {
    if (_busy != null) return;
    setState(() => _busy = what);
    try {
      await job();
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  void _say(String text) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));

  /// Step one; then straight on to step two, where.
  Future<void> _setPassword() async {
    final pw = await askNewBackupPassword(context);
    if (pw == null || !mounted) return;
    await _run('Getting ready…', () => app.setBackupPassword(pw));
    if (mounted && app.prefs.backupPlaces.isEmpty) await _addPlace();
  }

  Future<void> _changePassword() async {
    final pw = await askNewBackupPassword(context);
    if (pw == null || !mounted) return;
    await _run('Getting ready…', () async {
      await app.setBackupPassword(pw);
      // The copies already made open with the old password: replace them.
      if (app.prefs.backupPlaces.isNotEmpty) await _backUp();
    });
  }

  /// Google Drive, another app or a memory card. Once chosen, the place is
  /// connected and gets everything on this phone straight away.
  Future<void> _addPlace() async {
    final card = await app.native.hasMemoryCard();
    if (!mounted) return;
    final kind = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => SingleChildScrollView(child: _AddPlace(card: card)),
    );
    if (kind == null || !mounted) return;
    if (kind == 'drive') {
      return _run('Connecting to Google Drive…', () async {
        try {
          final p = await app.connectDriveBackup();
          if (mounted) await _backUp(only: p.uri);
        } catch (e) {
          if (mounted) _driveProblem(context, e);
        }
      });
    }
    await _run('Connecting…', () async {
      final r = await app.addBackupPlace(existing: kind == 'existing');
      if (!mounted) return;
      if (r.onPhone) {
        _say('That’s on this phone, where your chats already are. Choose a place somewhere else.');
      } else if (r.place != null) {
        setState(() => _busy = 'Syncing with ${r.place!.name}…');
        await _backUp(only: r.place!.uri);
      }
    });
  }

  Future<void> _deleteDrive(BackupPlace p) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete Google Drive backup?'),
        content: Text(
          'This permanently deletes this Skibo backup from ${p.driveAccount} and stops syncing there. Chats on this phone stay.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Delete backup')),
        ],
      ),
    );
    if (!mounted || yes != true) return;
    await _run('Deleting backup…', () async {
      try {
        await app.deleteDriveBackup(p);
        if (mounted) _say('Google Drive backup deleted');
      } catch (e) {
        if (mounted) _driveProblem(context, e);
      }
    });
  }

  Future<void> _backUp({String? only}) async {
    final ok = await app.backupNow(
      only: only,
      unlock: (place, file) async {
        if (!mounted) return null;
        BackupKey? key;
        final opened = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => _Unlock(app: app, file: file, place: place.name, onUnlock: (value) => key = value),
        );
        return opened == true ? key : null;
      },
    );
    if (!mounted) return;
    final places = [
      for (final p in app.prefs.backupPlaces)
        if (only == null || p.uri == only) p,
    ];
    if (!ok && app.waitingForBackupWifi && places.any((p) => !p.card)) {
      _say('Connect to Wi-Fi to back up with media.');
    } else if (ok) {
      _say(places.length == 1 ? 'Synced with ${places.single.name}' : 'Synced with ${places.length} places');
    } else {
      final bad = places.where((p) => p.error.isNotEmpty).firstOrNull;
      _say(bad == null ? _problem(Prefs.failed) : '${bad.name}: ${_problem(bad.error)}');
    }
    _refresh();
  }

  Future<void> _remove(BackupPlace p) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: Icon(placeIcon(p)),
        title: Text('Remove ${p.name}?'),
        content: const Text('Skibo stops backing up there. The last backup file stays where it is.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Remove')),
        ],
      ),
    );
    if (ok == true) await app.removeBackupPlace(p.uri);
  }

  Future<void> _every() async {
    final pick = await _choose<int>('How often', app.prefs.backupEvery, const [
      (Prefs.daily, 'Daily'),
      (Prefs.weekly, 'Weekly'),
      (Prefs.monthly, 'Monthly'),
      (Prefs.manual, 'Only when I tap Sync now'),
    ]);
    if (pick != null) await app.setBackupEvery(pick);
  }

  Future<void> _network() async {
    final pick = await _choose<bool>('Back up over', app.prefs.backupWifiOnly, const [
      (true, 'Wi-Fi only'),
      (false, 'Wi-Fi or mobile data'),
    ]);
    if (pick != null) await app.setBackupWifiOnly(pick);
  }

  static const _mediaOptions = [
    (MediaBackup.off, 'Off'),
    (MediaBackup.wifi, 'Wi-Fi only'),
    (MediaBackup.any, 'Wi-Fi and cellular'),
  ];

  Future<void> _media() async {
    final pick = await _choose<MediaBackup>('Back up attachments', app.prefs.mediaBackup, _mediaOptions);
    if (pick != null) await app.setMediaBackup(pick);
  }

  /// One of [options], as a sheet with the current [value] marked.
  Future<T?> _choose<T>(String title, T value, List<(T, String)> options) => showModalBottomSheet<T>(
    context: context,
    showDragHandle: true,
    builder: (ctx) {
      final cs = Theme.of(ctx).colorScheme;
      return SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Text(title, style: Theme.of(ctx).textTheme.titleLarge),
            ),
            for (final (v, label) in options)
              ListTile(
                leading: Icon(
                  v == value ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                  color: v == value ? cs.primary : cs.onSurfaceVariant,
                ),
                title: Text(label),
                onTap: () => Navigator.pop(ctx, v),
              ),
            const SizedBox(height: 12),
          ],
        ),
      );
    },
  );

  Future<void> _turnOff() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.cloud_off_outlined),
        title: const Text('Turn off backup?'),
        content: const Text(
          'Skibo stops backing up and forgets your backup password. Your chats stay on this phone, '
          'and the backup files stay where they are.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Turn off')),
        ],
      ),
    );
    if (ok == true) await app.turnOffBackup();
  }

  static String _problem(String error) => error == 'auth'
      ? 'Add Google Drive again to renew access.'
      : error == Prefs.gone
      ? 'Skibo can no longer access this backup. Remove it and add it again.'
      : 'Couldn’t sync. Check the file and your connection.';

  static String everyText(int days) => switch (days) {
    Prefs.weekly => 'Weekly',
    Prefs.monthly => 'Monthly',
    Prefs.manual => 'When I tap',
    _ => 'Daily',
  };

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: app,
    builder: (context, _) {
      final cs = Theme.of(context).colorScheme;
      final p = app.prefs;
      final busy = _busy ?? (app.backingUp ? 'Syncing…' : null);
      final ready = app.backupPasswordSet;
      return Scaffold(
        appBar: AppBar(title: const Text('Storage and backup')),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(0, 8, 0, 32),
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: _OnThisPhone(bytes: _bytes),
            ),
            const _Header('Backup'),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Text(
                'Sync restores missing items and applies deletions made in Skibo.',
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
            ),
            if (busy != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 8, 24, 8),
                child: Row(
                  children: [
                    const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2.4)),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(busy, style: TextStyle(color: cs.onSurfaceVariant)),
                    ),
                  ],
                ),
              ),
            if (!ready) ...[
              const _Step(
                n: 1,
                active: true,
                title: 'Set a backup password',
                text: 'You need it to restore. Skibo can’t reset it.',
              ),
              const _Step(
                n: 2,
                title: 'Choose where',
                text: 'Google Drive, another app that keeps files, or a memory card. One or more.',
              ),
              const _Step(
                n: 3,
                title: 'Choose how often',
                text: 'Daily, weekly or monthly, on Wi-Fi only or mobile data too.',
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    icon: const Icon(Icons.key_outlined),
                    label: const Text('Set a backup password'),
                    onPressed: busy != null ? null : _setPassword,
                  ),
                ),
              ),
            ] else ...[
              for (final place in p.backupPlaces)
                _PlaceTile(
                  place: place,
                  enabled: busy == null,
                  onBackUp: () => _run('Syncing with ${place.name}…', () => _backUp(only: place.uri)),
                  onRemove: () => _remove(place),
                  onDelete: place.driveAccount == null ? null : () => _deleteDrive(place),
                ),
              ListTile(
                leading: Icon(Icons.add, color: cs.primary),
                title: Text(
                  p.backupPlaces.isEmpty ? 'Add a place to back up to' : 'Add another place',
                  style: TextStyle(color: cs.primary, fontWeight: FontWeight.w600),
                ),
                onTap: busy != null ? null : _addPlace,
              ),
              if (p.backupPlaces.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      icon: const Icon(Icons.sync),
                      label: const Text('Sync now'),
                      onPressed: busy != null ? null : () => _run('Syncing…', _backUp),
                    ),
                  ),
                ),
              const _Header('Settings'),
              ListTile(
                leading: const Icon(Icons.event_repeat),
                title: const Text('How often'),
                subtitle: p.backupEvery == Prefs.manual
                    ? null
                    : const Text('At 3 AM local time, or as soon as an allowed connection is available.'),
                trailing: _Value(everyText(p.backupEvery)),
                onTap: _every,
              ),
              ListTile(
                leading: Icon(p.backupWifiOnly ? Icons.wifi : Icons.network_cell),
                title: const Text('Back up over'),
                trailing: _Value(p.backupWifiOnly ? 'Wi-Fi only' : 'Wi-Fi or mobile data'),
                onTap: _network,
              ),
              if (app.backupOn)
                ListTile(
                  leading: const Icon(Icons.perm_media_outlined),
                  title: const Text('Back up attachments'),
                  subtitle: Text(_mediaOptions.firstWhere((e) => e.$1 == p.mediaBackup).$2),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: busy == null ? _media : null,
                ),
              ListTile(
                leading: const Icon(Icons.key_outlined),
                title: const Text('Password'),
                trailing: const _Value('Change'),
                onTap: busy != null ? null : _changePassword,
              ),
              ListTile(
                leading: Icon(Icons.cloud_off_outlined, color: cs.error),
                title: Text('Turn off backup', style: TextStyle(color: cs.error)),
                onTap: busy != null ? null : _turnOff,
              ),
            ],
            const SizedBox(height: 16),
            const _Facts(),
          ],
        ),
      );
    },
  );
}

/// The top card: everything is kept on this phone, saved as it happens.
class _OnThisPhone extends StatelessWidget {
  final int? bytes;
  const _OnThisPhone({required this.bytes});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      elevation: 0,
      color: cs.surfaceContainerHigh,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 22, 20, 20),
        child: Column(
          children: [
            _Bubble(icon: Icons.smartphone, color: cs.primary),
            const SizedBox(height: 14),
            Text(
              'Saved on this phone',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 4),
            Text(
              'Every message is saved here the moment it’s sent or received, encrypted.',
              textAlign: TextAlign.center,
              style: TextStyle(color: cs.onSurfaceVariant),
            ),
            if (bytes != null && bytes! > 0) ...[
              const SizedBox(height: 8),
              Text(
                '${sizeText(bytes!)} on this phone',
                style: TextStyle(color: cs.primary, fontWeight: FontWeight.w600),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _Bubble extends StatelessWidget {
  final IconData icon;
  final Color color;
  const _Bubble({required this.icon, required this.color});

  @override
  Widget build(BuildContext context) => Container(
    width: 64,
    height: 64,
    decoration: BoxDecoration(color: color.withValues(alpha: 0.16), shape: BoxShape.circle),
    child: Icon(icon, color: color, size: 30),
  );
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

/// One step of setting up, before the password is set. Later steps are dimmed.
class _Step extends StatelessWidget {
  final int n;
  final String title, text;
  final bool active;
  const _Step({required this.n, required this.title, required this.text, this.active = false});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final dim = active ? 1.0 : 0.5;
    return Opacity(
      opacity: dim,
      child: ListTile(
        leading: CircleAvatar(
          radius: 15,
          backgroundColor: active ? cs.primary : cs.surfaceContainerHighest,
          foregroundColor: active ? cs.onPrimary : cs.onSurfaceVariant,
          child: Text('$n', style: const TextStyle(fontWeight: FontWeight.w700)),
        ),
        title: Text(title),
        subtitle: Text(text),
      ),
    );
  }
}

/// A connected place: when it was last backed up to, or what went wrong.
class _PlaceTile extends StatelessWidget {
  final BackupPlace place;
  final bool enabled;
  final VoidCallback onBackUp, onRemove;
  final VoidCallback? onDelete;
  const _PlaceTile({
    required this.place,
    required this.enabled,
    required this.onBackUp,
    required this.onRemove,
    this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final problem = place.error.isNotEmpty;
    return ListTile(
      leading: Icon(problem ? Icons.sync_problem : placeIcon(place), color: problem ? cs.error : cs.primary),
      title: Text(place.name),
      subtitle: Text(
        problem
            ? _BackupScreenState._problem(place.error)
            : place.last == 0
            ? 'No backup yet'
            : 'Last sync ${whenText(place.last)}',
        style: TextStyle(color: problem ? cs.error : null),
      ),
      trailing: PopupMenuButton<String>(
        tooltip: 'More for ${place.name}',
        enabled: enabled,
        onSelected: (v) => v == 'now'
            ? onBackUp()
            : v == 'delete'
            ? onDelete?.call()
            : onRemove(),
        itemBuilder: (_) => [
          const PopupMenuItem(value: 'now', child: Text('Sync now')),
          const PopupMenuItem(value: 'remove', child: Text('Remove')),
          if (onDelete != null) const PopupMenuItem(value: 'delete', child: Text('Delete Drive backup')),
        ],
      ),
    );
  }
}

/// The sheet of places to add. Each says what happens on the next screen.
class _AddPlace extends StatelessWidget {
  final bool card;
  const _AddPlace({required this.card});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
            child: Text('Back up to', style: Theme.of(context).textTheme.titleLarge),
          ),
          ListTile(
            leading: Icon(Icons.add_to_drive, color: cs.primary),
            title: const Text('Google Drive'),
            subtitle: const Text(
              'Choose a Google account. Your encrypted backup stays hidden in Drive and can be restored in Skibo.',
            ),
            onTap: () => Navigator.pop(context, 'drive'),
          ),
          ListTile(
            leading: Icon(Icons.cloud_outlined, color: cs.primary),
            title: const Text('Another app'),
            subtitle: const Text('OneDrive, Dropbox or another app that keeps files. Find it under ☰.'),
            onTap: () => Navigator.pop(context, 'other'),
          ),
          ListTile(
            enabled: card,
            leading: Icon(Icons.sd_card_outlined, color: card ? cs.primary : null),
            title: const Text('Memory card'),
            subtitle: Text(
              card
                  ? 'On the next screen, tap ☰ at the top left, then SD card, then Save.'
                  : 'No memory card in this phone.',
            ),
            onTap: () => Navigator.pop(context, 'card'),
          ),
          ListTile(
            leading: Icon(Icons.sync, color: cs.primary),
            title: const Text('Connect existing backup file'),
            subtitle: const Text('For a visible backup file, tap ☰ in the file picker to find its location.'),
            onTap: () => Navigator.pop(context, 'existing'),
          ),
          const SizedBox(height: 12),
        ],
      ),
    );
  }
}

/// What a backup includes and who can open it.
class _Facts extends StatelessWidget {
  const _Facts();

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    Widget fact(IconData icon, String text) => ListTile(
      dense: true,
      leading: Icon(icon, size: 20, color: cs.onSurfaceVariant),
      title: Text(text, style: TextStyle(color: cs.onSurfaceVariant)),
    );
    return Column(
      children: [
        fact(
          Icons.perm_media_outlined,
          'Captions and local file locations are always included. Attachment backup is optional. Wi-Fi only delays the whole cloud backup until Wi-Fi is available.',
        ),
        fact(Icons.lock_outline, 'Backups are encrypted with your password'),
        fact(Icons.visibility_off_outlined, 'Nobody else can open them'),
        fact(
          Icons.swap_horiz,
          'A photo removed from Gallery can come back at the next sync. Delete it in Skibo to remove it from your backup.',
        ),
      ],
    );
  }
}

class _Value extends StatelessWidget {
  final String text;
  const _Value(this.text);

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 160),
          child: Text(
            text,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: cs.onSurfaceVariant),
          ),
        ),
        const SizedBox(width: 4),
        Icon(Icons.chevron_right, color: cs.onSurfaceVariant),
      ],
    );
  }
}

IconData placeIcon(BackupPlace place) => place.card
    ? Icons.sd_card_outlined
    : place.name.startsWith('Google Drive')
    ? Icons.add_to_drive
    : Icons.cloud_outlined;

/// "820 KB", "2.4 MB".
String sizeText(int bytes) {
  if (bytes < 1000 * 1000) return '${(bytes / 1000).ceil()} KB';
  if (bytes < 1000 * 1000 * 1000) return '${(bytes / 1000 / 1000).toStringAsFixed(1)} MB';
  return '${(bytes / 1000 / 1000 / 1000).toStringAsFixed(1)} GB';
}

/// "today 09:14", "yesterday" or "3 days ago".
String whenText(int ms, {DateTime? now}) {
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  final n = now ?? DateTime.now();
  final days = DateTime(n.year, n.month, n.day).difference(DateTime(t.year, t.month, t.day)).inDays;
  if (days <= 0) return 'today ${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  if (days == 1) return 'yesterday';
  return '$days days ago';
}

/// A new backup password, typed twice. Null if they backed out.
Future<String?> askNewBackupPassword(BuildContext context) =>
    showDialog<String>(context: context, builder: (_) => const _NewPassword());

class _NewPassword extends StatefulWidget {
  const _NewPassword();
  @override
  State<_NewPassword> createState() => _NewPasswordState();
}

class _NewPasswordState extends State<_NewPassword> {
  final _a = TextEditingController(), _b = TextEditingController();
  bool _show = false;

  @override
  void dispose() {
    _a.dispose();
    _b.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final short = _a.text.isNotEmpty && _a.text.length < 8;
    final differ = _b.text.isNotEmpty && _a.text != _b.text;
    final ok = _a.text.length >= 8 && _a.text == _b.text;
    return AlertDialog(
      icon: const Icon(Icons.key_outlined),
      title: const Text('Backup password'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'You need it to restore. Skibo can’t reset it.',
            textAlign: TextAlign.center,
            style: TextStyle(color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _a,
            autofocus: true,
            obscureText: !_show,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: 'Password',
              errorText: short ? 'At least 8 characters' : null,
              suffixIcon: IconButton(
                tooltip: _show ? 'Hide password' : 'Show password',
                icon: Icon(_show ? Icons.visibility_off_outlined : Icons.visibility_outlined),
                onPressed: () => setState(() => _show = !_show),
              ),
            ),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _b,
            obscureText: !_show,
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => ok ? Navigator.pop(context, _a.text) : null,
            decoration: InputDecoration(labelText: 'Again', errorText: differ ? 'Not the same' : null),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        TextButton(onPressed: ok ? () => Navigator.pop(context, _a.text) : null, child: const Text('OK')),
      ],
    );
  }
}

void _driveProblem(BuildContext context, Object e) {
  if (e is DriveBackupError && e.reason == 'cancelled') return;
  final reason = e is DriveBackupError ? e.reason : '';
  final message = switch (reason) {
    'denied' || 'ask' => 'Allow access to Skibo’s private app data in Google Drive.',
    'missing' => 'Google Play services are required to use Google Drive.',
    'unregistered' => 'Google doesn’t recognize this Android build.',
    'none' => 'No hidden Skibo backup found. Try another Google account or choose a backup file.',
    _ => 'Couldn’t access the Google Drive backup. Check your connection and try again.',
  };
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
}

/// Google hides app data from the system file picker. Existing documents
/// made using earlier versions remain restorable through that picker.
Future<bool> restoreFromBackup(BuildContext context, AppState app) async {
  final useDrive = await showModalBottomSheet<bool>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.add_to_drive),
            title: const Text('Google Drive'),
            subtitle: const Text('Find hidden backups in your Google account'),
            onTap: () => Navigator.pop(ctx, true),
          ),
          ListTile(
            leading: const Icon(Icons.folder_open),
            title: const Text('Choose a backup file'),
            subtitle: const Text('Files from older versions, other apps or a memory card'),
            onTap: () => Navigator.pop(ctx, false),
          ),
        ],
      ),
    ),
  );
  if (useDrive == null || !context.mounted) return false;
  DriveBackup? drive;
  BackupPlace? place;
  DriveSnapshot? selected;
  File? stage;
  try {
    if (useDrive) {
      final client = drive = app.backupDrive(ask: true);
      place = BackupPlace.drive(await client.account());
      final files = await client.list();
      if (files.isEmpty) throw const DriveBackupError('none');
      if (!context.mounted) return false;
      selected = files.length == 1
          ? files.single
          : await showDialog<DriveSnapshot>(
              context: context,
              builder: (ctx) => SimpleDialog(
                title: const Text('Choose a Skibo backup'),
                children: [
                  for (final item in files)
                    SimpleDialogOption(
                      onPressed: () => Navigator.pop(ctx, item),
                      child: Text('${item.modified.toString().substring(0, 16)} · ${sizeText(item.size)}'),
                    ),
                ],
              ),
            );
      if (selected == null || !context.mounted) return false;
      stage = File(await app.native.backupStage());
      await client.download(selected, stage);
    } else {
      final path = await app.native.backupOpen();
      if (path == null) return false;
      stage = File(path);
    }
    final file = await BackupSource.read(stage);
    if (!context.mounted) return false;
    return await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => _Unlock(app: app, file: file, drivePlace: place, driveName: selected?.name),
        ) ==
        true;
  } catch (e) {
    if (context.mounted) {
      if (useDrive) {
        _driveProblem(context, e);
      } else {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('That file isn’t a Skibo backup')));
      }
    }
    return false;
  } finally {
    drive?.close();
    if (stage != null && await stage.exists()) await stage.delete();
  }
}

class _Unlock extends StatefulWidget {
  final AppState app;
  final BackupSource file;
  final String? place, driveName;
  final BackupPlace? drivePlace;
  final ValueChanged<BackupKey>? onUnlock;
  const _Unlock({required this.app, required this.file, this.place, this.onUnlock, this.drivePlace, this.driveName});
  @override
  State<_Unlock> createState() => _UnlockState();
}

class _UnlockState extends State<_Unlock> {
  final _pw = TextEditingController();
  bool _busy = false, _show = false;
  String? _error;

  @override
  void dispose() {
    _pw.dispose();
    super.dispose();
  }

  Future<void> _open() async {
    if (_pw.text.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (widget.onUnlock case final unlock?) {
        final key = await backupKeyForFile(widget.file.metadata, _pw.text);
        final data = await openBackupWithKeys(widget.file.metadata, [key]);
        widget.app.node.checkSyncArchive(data);
        unlock(key);
      } else {
        await widget.app.restore(widget.file, _pw.text, drivePlace: widget.drivePlace, driveName: widget.driveName);
      }
      if (mounted) Navigator.pop(context, true);
    } on BackupError catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.reason == BackupError.wrongPassword ? 'Wrong password' : 'This backup can’t be opened';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'This backup can’t be opened';
      });
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: AlertDialog(
      icon: const Icon(Icons.settings_backup_restore),
      title: Text(widget.place == null ? 'Restore' : 'Sync with ${widget.place}'),
      content: TextField(
        controller: _pw,
        autofocus: true,
        enabled: !_busy,
        obscureText: !_show,
        onSubmitted: (_) => _open(),
        onChanged: (_) => setState(() {}),
        decoration: InputDecoration(
          labelText: 'Backup password',
          helperText: widget.onUnlock == null
              ? null
              : 'Use the password for this file. Sync will save it with your current backup password.',
          helperMaxLines: 4,
          errorText: _error,
          suffixIcon: IconButton(
            tooltip: _show ? 'Hide password' : 'Show password',
            icon: Icon(_show ? Icons.visibility_off_outlined : Icons.visibility_outlined),
            onPressed: () => setState(() => _show = !_show),
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: _busy ? null : () => Navigator.pop(context, false), child: const Text('Cancel')),
        TextButton(
          onPressed: _busy || _pw.text.isEmpty ? null : _open,
          child: Text(
            _busy
                ? 'Opening…'
                : widget.onUnlock == null
                ? 'Restore'
                : 'Sync now',
          ),
        ),
      ],
    ),
  );
}
