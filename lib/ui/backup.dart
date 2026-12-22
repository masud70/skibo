import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../core/backup.dart';

/// Where chats are kept. Always on this phone, encrypted; and if a place is
/// chosen, also a backup there once a day: Google Drive, another app that
/// keeps files, or a folder on the phone or its memory card.
class BackupScreen extends StatefulWidget {
  final AppState app;
  const BackupScreen({super.key, required this.app});

  @override
  State<BackupScreen> createState() => _BackupScreenState();
}

class _BackupScreenState extends State<BackupScreen> {
  String? _busy;

  AppState get app => widget.app;

  Future<void> _run(String what, Future<void> Function() job) async {
    if (_busy != null) return;
    setState(() => _busy = what);
    try {
      await job();
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  /// A password first (the backup is useless without it), then the place.
  Future<void> _setUp() async {
    final pw = await askNewBackupPassword(context);
    if (pw == null || !mounted) return;
    await _run('Getting ready…', () async {
      await app.setBackupPassword(pw);
      if (!await app.chooseBackupPlace()) return;
      await _backUp();
    });
  }

  Future<void> _backUp() async {
    final ok = await app.backupNow();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(ok ? 'Backed up to ${app.prefs.backupPlace}' : _problem(app.prefs.backupError))),
    );
  }

  Future<void> _changePassword() async {
    final pw = await askNewBackupPassword(context);
    if (pw == null || !mounted) return;
    await _run('Getting ready…', () async {
      await app.setBackupPassword(pw);
      await _backUp();
    });
  }

  Future<void> _turnOff() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.cloud_off_outlined),
        title: const Text('Turn off backup?'),
        content: const Text('Your chats stay on this phone. The last backup file stays where it is.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Turn off')),
        ],
      ),
    );
    if (ok == true) await app.turnOffBackup();
  }

  static String _problem(String error) => error == Prefs.gone
      ? 'Skibo can no longer write there. Choose the place again.'
      : 'Couldn’t back up. Skibo tries again later.';

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: app,
    builder: (context, _) {
      final cs = Theme.of(context).colorScheme;
      final p = app.prefs;
      final on = app.backupOn;
      final busy = _busy ?? (app.backingUp ? 'Backing up…' : null);
      return Scaffold(
        appBar: AppBar(title: const Text('Backup')),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(0, 8, 0, 32),
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: _Status(app: app),
            ),
            if (busy != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 16, 24, 0),
                child: Row(
                  children: [
                    const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2.4)),
                    const SizedBox(width: 12),
                    Text(busy, style: TextStyle(color: cs.onSurfaceVariant)),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  icon: Icon(on ? Icons.backup_outlined : Icons.add_to_drive),
                  label: Text(on ? 'Back up now' : 'Set up backup'),
                  onPressed: busy != null ? null : (on ? () => _run('Backing up…', _backUp) : _setUp),
                ),
              ),
            ),
            if (!on) ...[
              const SizedBox(height: 12),
              const _Places(),
            ] else ...[
              const SizedBox(height: 8),
              ListTile(
                leading: Icon(placeIcon(p.backupPlace, local: p.backupLocal)),
                title: const Text('Place'),
                trailing: _Value(p.backupPlace),
                onTap: busy != null ? null : () => _run('Choosing…', () async => app.chooseBackupPlace()),
              ),
              ListTile(
                leading: const Icon(Icons.key_outlined),
                title: const Text('Password'),
                trailing: const _Value('Change'),
                onTap: busy != null ? null : _changePassword,
              ),
              SwitchListTile(
                secondary: const Icon(Icons.wifi),
                title: const Text('Wi-Fi only'),
                subtitle: Text(p.backupLocal ? 'Not needed: this place is on the phone' : 'No mobile data'),
                value: p.backupWifiOnly,
                onChanged: p.backupLocal ? null : app.setBackupWifiOnly,
              ),
              ListTile(
                leading: Icon(Icons.cloud_off_outlined, color: cs.error),
                title: Text('Turn off', style: TextStyle(color: cs.error)),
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

/// The big card at the top: where chats are and when the last backup was.
class _Status extends StatelessWidget {
  final AppState app;
  const _Status({required this.app});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final p = app.prefs;
    final on = app.backupOn;
    final problem = on && p.backupError.isNotEmpty;
    final last = p.lastBackup == 0 ? 'Not yet' : 'Last backup ${whenText(p.lastBackup)}';
    return Card(
      elevation: 0,
      color: problem ? cs.errorContainer : cs.surfaceContainerHigh,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 24, 20, 22),
        child: Column(
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _Bubble(icon: Icons.smartphone, color: cs.primary),
                if (on) ...[
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: Icon(Icons.arrow_forward, color: cs.onSurfaceVariant),
                  ),
                  _Bubble(
                    icon: problem ? Icons.sync_problem : placeIcon(p.backupPlace, local: p.backupLocal),
                    color: problem ? cs.error : cs.tertiary,
                  ),
                ],
              ],
            ),
            const SizedBox(height: 16),
            Text(
              on ? p.backupPlace : 'On this phone only',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 4),
            Text(
              problem
                  ? _BackupScreenState._problem(p.backupError)
                  : on
                  ? last
                  : 'A backup keeps your chats if you lose or change phones.',
              textAlign: TextAlign.center,
              style: TextStyle(color: problem ? cs.onErrorContainer : cs.onSurfaceVariant),
            ),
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

/// Where a backup can go, before one is set up.
class _Places extends StatelessWidget {
  const _Places();

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    Widget place(IconData icon, String label) => Expanded(
      child: Column(
        children: [
          Icon(icon, color: cs.onSurfaceVariant),
          const SizedBox(height: 6),
          Text(
            label,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          place(Icons.add_to_drive, 'Google Drive'),
          place(Icons.cloud_outlined, 'Other apps'),
          place(Icons.smartphone, 'This phone'),
          place(Icons.sd_card_outlined, 'Memory card'),
        ],
      ),
    );
  }
}

/// Three short facts, so nobody wonders who can read the backup.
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
        fact(Icons.lock_outline, 'Encrypted with your password'),
        fact(Icons.event_repeat, 'Once a day'),
        fact(Icons.visibility_off_outlined, 'Nobody else can open it'),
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

IconData placeIcon(String place, {required bool local}) => switch (place) {
  'Google Drive' => Icons.add_to_drive,
  'Memory card' => Icons.sd_card_outlined,
  _ when local => Icons.folder_outlined,
  _ => Icons.cloud_outlined,
};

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

/// Setting up a new phone from a backup file: pick it, then its password.
/// True once restored.
Future<bool> restoreFromBackup(BuildContext context, AppState app) async {
  final file = await app.native.backupOpen();
  if (file == null || !context.mounted) return false;
  if (!isBackup(file)) {
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('That file isn’t a Skibo backup')));
    return false;
  }
  return await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _Unlock(app: app, file: file),
      ) ==
      true;
}

class _Unlock extends StatefulWidget {
  final AppState app;
  final Uint8List file;
  const _Unlock({required this.app, required this.file});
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
      await widget.app.restore(widget.file, _pw.text);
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
  Widget build(BuildContext context) => AlertDialog(
    icon: const Icon(Icons.settings_backup_restore),
    title: const Text('Restore'),
    content: TextField(
      controller: _pw,
      autofocus: true,
      enabled: !_busy,
      obscureText: !_show,
      onSubmitted: (_) => _open(),
      onChanged: (_) => setState(() {}),
      decoration: InputDecoration(
        labelText: 'Backup password',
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
      TextButton(onPressed: _busy || _pw.text.isEmpty ? null : _open, child: Text(_busy ? 'Opening…' : 'Restore')),
    ],
  );
}
