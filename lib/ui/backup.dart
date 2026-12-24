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
/// Skibo keeps it. A backup is a copy somewhere else. The one in the user's
/// Google account is always there. More copies can go to files, in another
/// app or on a memory card: those are sealed with a password. A place gets
/// everything on the phone as soon as it is connected.
class BackupScreen extends StatefulWidget {
  final AppState app;
  const BackupScreen({super.key, required this.app});

  @override
  State<BackupScreen> createState() => _BackupScreenState();
}

class _BackupScreenState extends State<BackupScreen> {
  /// What is going on, and in which row: a place, or one of these.
  ({Object at, String what})? _busy;
  static const _google = 'google', _add = 'add', _password = 'password', _all = 'all';

  /// What the row [at] says while Skibo works on it. Null: nothing is going on
  /// there.
  String? _doing(Object at) => _busy?.at == at ? _busy!.what : null;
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

  Future<void> _run(Object at, String what, Future<void> Function() job) async {
    if (_busy != null) return;
    setState(() => _busy = (at: at, what: what));
    try {
      await job();
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  void _say(String text) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));

  Future<void> _changePassword() async {
    final pw = await askNewBackupPassword(context);
    if (pw == null || !mounted) return;
    await _run(_password, 'Getting ready…', () async {
      await app.setBackupPassword(pw);
      // The copies already made open with the old password: replace them.
      if (app.prefs.backupPlaces.isNotEmpty) await _backUp();
    });
  }

  /// Another app or a memory card. Once chosen, the place is connected and
  /// gets everything on this phone straight away. The first one needs a
  /// password, as anyone who finds the file could open it otherwise.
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
    if (!app.backupPasswordSet || !app.prefs.backupPlaces.any((p) => p.driveAccount == null)) {
      final pw = await askNewBackupPassword(context);
      if (pw == null || !mounted) return;
      await _run(_add, 'Getting ready…', () => app.setBackupPassword(pw));
      if (!mounted) return;
    }
    await _run(_add, 'Connecting…', () async {
      final r = await app.addBackupPlace(existing: kind == 'existing');
      if (!mounted) return;
      if (r.onPhone) {
        _say('That’s on this phone, where your chats already are. Choose a place somewhere else.');
      } else if (r.place != null) {
        setState(() => _busy = (at: r.place!, what: 'Syncing…'));
        await _backUp(only: r.place!.uri);
      }
    });
  }

  /// Google asks which account. The backup and the mailbox move there.
  Future<void> _changeGoogle() async {
    final had = app.prefs.google;
    if (had.isNotEmpty) {
      final yes = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Change Google account?'),
          content: Text(
            'Your backup and mailbox move to the account you choose next. '
            'Once they are there, Skibo deletes its files in $had.',
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Choose account')),
          ],
        ),
      );
      if (yes != true || !mounted) return;
    }
    await _askGoogle();
  }

  Future<void> _askGoogle({bool renew = false}) => _run(_google, 'Connecting to Google…', () async {
    try {
      final done = await app.changeGoogle((account, others) async {
        if (!mounted) return false;
        return confirmDeleteBackups(context, account, others, moving: true);
      }, renew: renew);
      if (!mounted || !done) return;
      final place = app.drivePlace!;
      _say(place.error.isEmpty ? 'Backed up to ${place.driveAccount}' : _problem(place.error));
      _refresh();
    } catch (e) {
      if (driveProblem(e) case final why? when mounted) _say(why);
    }
  });

  Future<void> _deleteDrive() async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete the backup in Google Drive?'),
        content: const Text(
          'Without it, your account and chats are lost if you lose this phone or remove Skibo. '
          'Your chats on this phone stay. Automatic backup is turned off.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Delete backup')),
        ],
      ),
    );
    if (!mounted || yes != true) return;
    await _run(_google, 'Deleting the backup…', () async {
      try {
        await app.deleteDriveBackup();
        if (mounted) _say('Google Drive backup deleted');
      } catch (e) {
        if (driveProblem(e) case final why? when mounted) _say(why);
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
          builder: (_) => _Unlock(app: app, file: file, place: place.title, onUnlock: (value) => key = value),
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
      _say(places.length == 1 ? 'Synced with ${places.single.title}' : 'Synced with ${places.length} places');
    } else {
      final bad = places.where((p) => p.error.isNotEmpty).firstOrNull;
      _say(bad == null ? _problem(Prefs.failed) : '${bad.title}: ${_problem(bad.error)}');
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

  static String _problem(String error) => error == 'auth'
      ? 'Google needs your permission again.'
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
      final busy = _busy != null || app.backingUp;
      String? syncing(BackupPlace place) => app.syncing.contains(place) ? 'Syncing…' : null;
      final drive = app.drivePlace;
      final files = [
        for (final place in p.backupPlaces)
          if (place.driveAccount == null) place,
      ];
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
            if (drive != null)
              _PlaceTile(
                place: drive,
                doing: _doing(_google) ?? _doing(drive) ?? syncing(drive),
                enabled: !busy,
                onBackUp: () => _run(drive, 'Syncing…', () => _backUp(only: drive.uri)),
                onDelete: _deleteDrive,
                onGoogle: _changeGoogle,
                onAllow: () => _askGoogle(renew: true),
              )
            else
              ListTile(
                leading: _RowIcon(Icons.add_to_drive, color: cs.primary, doing: _doing(_google)),
                title: Text(
                  'Connect your Google account',
                  style: TextStyle(color: cs.primary, fontWeight: FontWeight.w600),
                ),
                subtitle: const Text('So your account and chats can come back on another phone.'),
                onTap: busy ? null : _changeGoogle,
              ),
            if (app.backupOn)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    icon: const Icon(Icons.sync),
                    label: const Text('Sync now'),
                    onPressed: busy ? null : () => _run(_all, 'Syncing…', _backUp),
                  ),
                ),
              ),
            if (app.backupOn) ...[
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
              ListTile(
                leading: const Icon(Icons.perm_media_outlined),
                title: const Text('Back up attachments'),
                subtitle: Text(_mediaOptions.firstWhere((e) => e.$1 == p.mediaBackup).$2),
                trailing: const Icon(Icons.chevron_right),
                onTap: busy ? null : _media,
              ),
            ],
            const _Header('Other copies'),
            for (final place in files)
              _PlaceTile(
                place: place,
                doing: _doing(place) ?? syncing(place),
                enabled: !busy,
                onBackUp: () => _run(place, 'Syncing…', () => _backUp(only: place.uri)),
                onRemove: () => _remove(place),
              ),
            ListTile(
              leading: _RowIcon(Icons.add, color: cs.primary, doing: _doing(_add)),
              title: Text(
                files.isEmpty ? 'Add a backup file' : 'Add another file',
                style: TextStyle(color: cs.primary, fontWeight: FontWeight.w600),
              ),
              subtitle: files.isEmpty ? const Text('In another app or on a memory card, with a password.') : null,
              onTap: busy ? null : _addPlace,
            ),
            if (files.isNotEmpty)
              ListTile(
                leading: _RowIcon(Icons.key_outlined, doing: _doing(_password)),
                title: const Text('Password'),
                trailing: const _Value('Change'),
                onTap: busy ? null : _changePassword,
              ),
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

/// The icon of a row. While Skibo works on that row ([doing]), a spinner takes
/// its place, so nothing on the page moves.
class _RowIcon extends StatelessWidget {
  final IconData icon;
  final Color? color;
  final String? doing;
  const _RowIcon(this.icon, {this.color, this.doing});

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 24,
    child: doing == null
        ? Icon(icon, color: color)
        : Padding(
            padding: const EdgeInsets.all(2),
            child: CircularProgressIndicator(strokeWidth: 2.4, semanticsLabel: doing),
          ),
  );
}

/// A connected place: when it was last backed up to, or what went wrong.
class _PlaceTile extends StatelessWidget {
  final BackupPlace place;

  /// What Skibo is doing there now.
  final String? doing;
  final bool enabled;
  final VoidCallback onBackUp;
  final VoidCallback? onRemove, onDelete, onGoogle, onAllow;
  const _PlaceTile({
    required this.place,
    required this.doing,
    required this.enabled,
    required this.onBackUp,
    this.onRemove,
    this.onDelete,
    this.onGoogle,
    this.onAllow,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final problem = place.error.isNotEmpty;
    return ListTile(
      leading: _RowIcon(
        problem ? Icons.sync_problem : placeIcon(place),
        color: problem ? cs.error : cs.primary,
        doing: doing,
      ),
      title: Text(place.title),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (place.driveAccount != null) Text(place.driveAccount!, maxLines: 1, overflow: TextOverflow.ellipsis),
          // The row stays as tall as it was, whatever it says meanwhile.
          Stack(
            children: [
              Visibility.maintain(
                visible: doing == null,
                child: Text(
                  problem
                      ? _BackupScreenState._problem(place.error)
                      : place.last == 0
                      ? 'No backup yet'
                      : 'Last sync ${whenText(place.last)}',
                  style: TextStyle(color: problem ? cs.error : null),
                ),
              ),
              if (doing != null) Text(doing!),
            ],
          ),
        ],
      ),
      trailing: PopupMenuButton<VoidCallback>(
        tooltip: 'More for ${place.name}',
        enabled: enabled,
        onSelected: (act) => act(),
        itemBuilder: (_) => [
          PopupMenuItem(value: onBackUp, child: const Text('Sync now')),
          if (onGoogle != null) PopupMenuItem(value: onGoogle, child: const Text('Change Google account')),
          if (onRemove != null) PopupMenuItem(value: onRemove, child: const Text('Remove')),
          if (onDelete != null) PopupMenuItem(value: onDelete, child: const Text('Delete Drive backup')),
        ],
      ),
      onTap: enabled && place.error == 'auth' ? onAllow : null,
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
        fact(
          Icons.lock_outline,
          'Your Google account protects the backup in Google Drive. Other copies open only with your password.',
        ),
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

/// Why Google Drive did not work, in words. Null if they only backed out.
String? driveProblem(Object e) => switch (e is DriveBackupError ? e.reason : '') {
  'cancelled' => null,
  'denied' || 'ask' => 'Allow Skibo to keep its own data in your Google Drive.',
  'missing' => 'This phone has no Google Play services, so Skibo can’t use Google Drive.',
  'unregistered' => 'Google doesn’t recognize this Android build.',
  'full' => 'This Google Drive is full.',
  'busy' => 'Skibo is still syncing. Try again in a moment.',
  _ when e is BackupError || e is FormatException => 'This backup can’t be opened.',
  _ => 'Google can’t be reached. Check your connection and try again.',
};

/// "3 contacts · saved today 13:54".
String backupText(DriveSnapshot b) => [
  if (b.contacts case final n?) n == 1 ? '1 contact' : '$n contacts' else sizeText(b.size),
  'saved ${whenText(b.modified.millisecondsSinceEpoch)}',
].join(' · ');

/// One Google account holds one Skibo account. What is there goes only after
/// a clear yes. [moving]: this phone's account takes its place, else a new one.
Future<bool> confirmDeleteBackups(
  BuildContext context,
  String account,
  List<DriveSnapshot> backups, {
  bool moving = false,
}) async {
  final cs = Theme.of(context).colorScheme;
  final yes = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      icon: Icon(Icons.delete_outline, color: cs.error),
      title: Text(backups.length == 1 ? 'Delete the saved account?' : 'Delete the saved accounts?'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            moving
                ? '$account already holds another Skibo account. To use it here, delete that one first:'
                : 'A new account takes the place of what is saved in $account:',
          ),
          const SizedBox(height: 12),
          for (final b in backups)
            Text(
              '• ${b.owner ?? 'Saved with a password'} (${backupText(b)})',
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
          const SizedBox(height: 12),
          const Text('Its contacts and chats can’t be brought back after that.'),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        TextButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: Text('Delete backup', style: TextStyle(color: cs.error)),
        ),
      ],
    ),
  );
  return yes == true;
}

/// During setup: the account saved in Google Drive comes back. Only a backup
/// from Skibo 1.3.3 still asks for its password, for the last time.
Future<void> restoreFromDrive(BuildContext context, AppState app, DriveSnapshot from) async {
  final stage = await app.fetchBackup(from);
  try {
    final file = await BackupSource.read(stage);
    if (context.mounted) await _restore(context, app, file, from: from);
  } finally {
    if (await stage.exists()) await stage.delete();
  }
}

/// During setup: a backup file from another app or a memory card. Older
/// versions of Skibo kept one in Google Drive where everybody can see it.
Future<void> restoreFromFile(BuildContext context, AppState app) async {
  final path = await app.native.backupOpen();
  if (path == null) return;
  final stage = File(path);
  try {
    final file = await BackupSource.read(stage);
    if (context.mounted) await _restore(context, app, file);
  } finally {
    if (await stage.exists()) await stage.delete();
  }
}

Future<void> _restore(BuildContext context, AppState app, BackupSource file, {DriveSnapshot? from}) async {
  if (!backupNeedsPassword(file.metadata)) return app.restore(file, from: from);
  await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _Unlock(app: app, file: file, from: from),
  );
}

class _Unlock extends StatefulWidget {
  final AppState app;
  final BackupSource file;
  final String? place;
  final DriveSnapshot? from;
  final ValueChanged<BackupKey>? onUnlock;
  const _Unlock({required this.app, required this.file, this.place, this.onUnlock, this.from});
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
        await widget.app.restore(widget.file, password: _pw.text, from: widget.from);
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
          helperText: widget.from != null
              ? 'An earlier version of Skibo saved this with a password. You need it only this once.'
              : widget.onUnlock == null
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
