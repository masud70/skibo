import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../core/drive_backup.dart';
import 'backup.dart';
import 'terms.dart';
import 'widgets.dart';

/// The way in, one step after the other: the terms, what Android must allow,
/// the Google account, and then the Skibo account saved there. Only without
/// one is there a new account to make.
class OnboardingScreen extends StatefulWidget {
  final AppState app;
  const OnboardingScreen({super.key, required this.app});
  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen> {
  final _name = TextEditingController();
  AppState get app => widget.app;

  /// What is going on, in words. Nothing can be tapped meanwhile.
  String? _busy;
  String? _problem;

  /// The accounts saved in Google Drive. Null: not looked yet.
  List<DriveSnapshot>? _found;

  /// This phone has no Google Play services, so nothing can be saved there.
  bool _noGoogle = false, _without = false;

  @override
  void initState() {
    super.initState();
    // Closed halfway through setup: the account was chosen already.
    if (termsAccepted(app) && !app.node.hasIdentity && app.prefs.google.isNotEmpty) unawaited(_look());
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _run(String what, Future<void> Function() job) async {
    if (_busy != null) return;
    setState(() {
      _busy = what;
      _problem = null;
    });
    try {
      await job();
    } catch (e) {
      if (mounted) setState(() => _problem = driveProblem(e));
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _google() => _run('Connecting…', () async {
    try {
      await app.chooseGoogle();
      _found = await app.findBackups();
    } on DriveBackupError catch (e) {
      _noGoogle = e.reason == 'missing';
      rethrow;
    }
  });

  Future<void> _look() => _run('Looking for your account…', () async => _found = await app.findBackups());

  Future<void> _otherGoogle() async {
    _found = null;
    _problem = null;
    await app.forgetGoogle();
    if (mounted) setState(() {});
  }

  Future<void> _bringBack(DriveSnapshot backup) =>
      _run('Bringing back your chats…', () => restoreFromDrive(context, app, backup));

  /// One Google account holds one Skibo account, so a new one takes the place
  /// of what is there. Only with a clear yes.
  Future<void> _startOver() async {
    final found = _found!;
    final yes = await confirmDeleteBackups(context, app.prefs.google, found);
    if (!yes || !mounted) return;
    await _run('Deleting the backup…', () async {
      await app.deleteBackups(found);
      _found = const [];
    });
  }

  Future<void> _create() async {
    if (_name.text.trim().isEmpty) return;
    await _run('Starting…', () => app.createIdentity(_name.text));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([app, app.permissions]),
    builder: (context, _) {
      final (step, page) = _step();
      return AnimatedSwitcher(
        duration: const Duration(milliseconds: 250),
        child: KeyedSubtree(key: ValueKey(step), child: page),
      );
    },
  );

  (String, Widget) _step() {
    if (!termsAccepted(app)) {
      return ('terms', TermsScreen(onAccept: () => app.acceptTerms(kTermsVersion)));
    }
    if (app.permissionsToAsk) return ('permissions', PermissionsScreen(app: app));
    if (app.prefs.google.isEmpty && !_without) return ('google', _googlePage());
    if (app.prefs.google.isNotEmpty) {
      final found = _found;
      if (found == null) return ('looking', _lookingPage());
      if (found.isNotEmpty) {
        return (
          'found',
          _Found(
            app: app,
            found: found,
            busy: _busy,
            problem: _problem,
            onPick: _bringBack,
            onNew: _startOver,
            onOther: _otherGoogle,
          ),
        );
      }
    }
    return ('name', _namePage());
  }

  Widget _googlePage() => _Page(
    icon: Icons.add_to_drive,
    title: 'Connect your Google account',
    text:
        'Your account, contacts and chats are backed up in your own Google Drive. '
        'They come back when you reinstall Skibo or change phones.',
    problem: _problem,
    children: [
      _Wide(label: _busy ?? 'Continue with Google', onPressed: _busy != null ? null : _google),
      if (_noGoogle)
        TextButton(
          onPressed: () => setState(() {
            _without = true;
            _problem = null;
          }),
          child: const Text('Continue without a backup'),
        ),
      const SizedBox(height: 16),
      const _Note(
        'Skibo sees only its own files. Whoever can sign in to this Google account can restore your backup, '
        'so keep it safe.',
      ),
    ],
  );

  Widget _lookingPage() => _Page(
    icon: Icons.add_to_drive,
    title: _problem == null ? 'Looking for your account…' : 'Couldn’t look for your account',
    text: app.prefs.google,
    problem: _problem,
    children: _problem == null
        ? const [CircularProgressIndicator()]
        : [
            _Wide(label: 'Try again', onPressed: _look),
            TextButton(onPressed: _otherGoogle, child: const Text('Use another Google account')),
          ],
  );

  Widget _namePage() => _Page(
    top: const Column(
      children: [
        SkiboMark(size: 88, tile: true),
        SizedBox(height: 22),
        SkiboWordmark(height: 46),
        SizedBox(height: 16),
      ],
    ),
    title: 'Create your account',
    text: _without ? 'Without Google, your chats are only on this phone.' : 'Backed up to ${app.prefs.google}',
    problem: _problem,
    children: [
      TextField(
        controller: _name,
        enabled: _busy == null,
        textAlign: TextAlign.center,
        textCapitalization: TextCapitalization.words,
        textInputAction: TextInputAction.done,
        onSubmitted: (_) => _create(),
        onChanged: (_) => setState(() {}),
        decoration: const InputDecoration(hintText: 'Your name'),
      ),
      const SizedBox(height: 14),
      _Wide(label: _busy ?? 'Start', onPressed: _name.text.trim().isEmpty || _busy != null ? null : _create),
      const SizedBox(height: 8),
      TextButton.icon(
        icon: const Icon(Icons.settings_backup_restore, size: 20),
        label: const Text('Restore from a backup file'),
        onPressed: _busy != null ? null : () => _run('Opening backup…', () => restoreFromFile(context, app)),
      ),
      if (!_without)
        TextButton(onPressed: _busy != null ? null : _otherGoogle, child: const Text('Use another Google account')),
    ],
  );
}

/// The Skibo accounts saved in this Google account. With a single one, Skibo
/// goes on by itself after a moment to read whose it is.
class _Found extends StatefulWidget {
  final AppState app;
  final List<DriveSnapshot> found;
  final String? busy, problem;
  final void Function(DriveSnapshot) onPick;
  final VoidCallback onNew, onOther;
  const _Found({
    required this.app,
    required this.found,
    required this.busy,
    required this.problem,
    required this.onPick,
    required this.onNew,
    required this.onOther,
  });
  @override
  State<_Found> createState() => _FoundState();
}

class _FoundState extends State<_Found> {
  Timer? _timer;
  int _left = 5;

  @override
  void initState() {
    super.initState();
    final only = widget.found.singleOrNull;
    // One with attachments can be large, and a password has to be typed.
    if (only == null || !only.open || only.size > 20 * 1000 * 1000 || widget.busy != null) {
      _left = 0;
      return;
    }
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      setState(() => _left--);
      if (_left == 0) _go(only);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _stop() {
    _timer?.cancel();
    if (_left > 0) setState(() => _left = 0);
  }

  void _go(DriveSnapshot backup) {
    _stop();
    widget.onPick(backup);
  }

  @override
  Widget build(BuildContext context) {
    final only = widget.found.singleOrNull, busy = widget.busy != null;
    return _Page(
      top: only?.owner == null
          ? null
          : Padding(
              padding: const EdgeInsets.only(bottom: 20),
              child: Avatar(name: only!.owner!, seed: only.name, size: 96),
            ),
      icon: Icons.settings_backup_restore,
      title: only == null
          ? 'Choose your account'
          : only.owner == null
          ? 'Your Skibo account was found'
          : 'Welcome back, ${only.owner}',
      text: only == null
          ? 'These are saved in ${widget.app.prefs.google}.'
          : '${backupText(only)}\n${widget.app.prefs.google}',
      problem: widget.problem,
      children: [
        if (only != null)
          _Wide(
            label: widget.busy ?? (_left > 0 ? 'Continue ($_left)' : 'Continue'),
            onPressed: busy ? null : () => _go(only),
          )
        else ...[
          for (final b in widget.found)
            Card(
              child: ListTile(
                leading: b.owner == null
                    ? const Icon(Icons.lock_outline)
                    : Avatar(name: b.owner!, seed: b.name, size: 40),
                title: Text(b.owner ?? 'Saved with a password'),
                subtitle: Text(backupText(b)),
                enabled: !busy,
                onTap: () => _go(b),
              ),
            ),
          if (busy) Padding(padding: const EdgeInsets.only(top: 12), child: Text(widget.busy!)),
        ],
        const SizedBox(height: 8),
        TextButton(
          onPressed: busy
              ? null
              : () {
                  _stop();
                  widget.onNew();
                },
          child: const Text('Create a new account instead'),
        ),
        TextButton(
          onPressed: busy
              ? null
              : () {
                  _stop();
                  widget.onOther();
                },
          child: const Text('Use another Google account'),
        ),
        const SizedBox(height: 12),
        const _Note('Use your account on one phone at a time.'),
      ],
    );
  }
}

/// What to do about the background when Android's question didn't settle it.
String _backgroundProblem(AppState app) => app.permissions.value['restricted'] == true
    ? 'Tap Allow, open the battery setting there and choose Unrestricted or No restrictions.'
    : 'Skibo can’t be used without running in the background. Tap Allow, and say yes when Android asks.';

/// Android no longer lets Skibo run in the background: this covers everything
/// until it does. Only a call goes over it.
class BackgroundScreen extends StatefulWidget {
  final AppState app;
  const BackgroundScreen({super.key, required this.app});
  @override
  State<BackgroundScreen> createState() => _BackgroundScreenState();
}

class _BackgroundScreenState extends State<BackgroundScreen> {
  bool _asking = false, _asked = false;

  Future<void> _ask() async {
    setState(() => _asking = true);
    await widget.app.askBackground();
    if (!mounted) return;
    setState(() {
      _asking = false;
      _asked = true;
    });
  }

  @override
  Widget build(BuildContext context) => _Page(
    icon: Icons.wifi_tethering,
    title: 'Let Skibo run in the background',
    text: 'Without it, messages and calls can’t reach you while Skibo is closed.',
    problem: _asked ? _backgroundProblem(widget.app) : null,
    children: [_Wide(label: 'Allow', onPressed: _asking ? null : _ask)],
  );
}

/// What Android has to allow so that calls and messages get through. Also
/// shown once to people who had Skibo before this page existed. The rest can
/// be left out, but there is no way on without the background.
class PermissionsScreen extends StatefulWidget {
  final AppState app;
  const PermissionsScreen({super.key, required this.app});
  @override
  State<PermissionsScreen> createState() => _PermissionsScreenState();
}

class _PermissionsScreenState extends State<PermissionsScreen> {
  bool _asking = false, _asked = false;

  /// Everything is selected until the user takes it out. Never the background.
  final _off = <String>{};
  Set<String> get _selected => widget.app.permissionsMissing.difference(_off);

  @override
  void initState() {
    super.initState();
    widget.app.permissions.addListener(_check);
  }

  @override
  void dispose() {
    widget.app.permissions.removeListener(_check);
    super.dispose();
  }

  /// All that was selected is allowed, perhaps on Android's own page: on to the
  /// next step.
  void _check() {
    if (widget.app.prefs.askedPermissions) return;
    if (!widget.app.permissionsToAsk || (_asked && _selected.isEmpty)) unawaited(widget.app.permissionsAsked());
  }

  Future<void> _ask() async {
    setState(() => _asking = _asked = true);
    await widget.app.askPermissions(_selected);
    if (!mounted) return;
    setState(() => _asking = false);
    _check();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme, p = widget.app.permissions.value;
    final background = widget.app.backgroundMissing;
    Widget row(String what, IconData icon, String title, String text) => p[what] == false && what != 'battery'
        ? CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            secondary: Icon(icon, color: cs.primary),
            title: Text(title),
            subtitle: Text(text),
            checkboxShape: const CircleBorder(),
            value: !_off.contains(what),
            onChanged: _asking ? null : (on) => setState(() => on! ? _off.remove(what) : _off.add(what)),
          )
        : ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(icon, color: cs.primary),
            title: Text(title),
            subtitle: Text(text),
            trailing: Text(p[what]! ? 'Allowed' : 'Required', style: TextStyle(color: cs.primary)),
          );
    return _Page(
      icon: Icons.notifications_active_outlined,
      title: 'Never miss a call',
      text: 'Tap Allow, and say yes each time Android asks.',
      problem: _asked && !_asking && background ? _backgroundProblem(widget.app) : null,
      children: [
        if (p.containsKey('battery'))
          row('battery', Icons.wifi_tethering, 'Background', 'Stay reachable while Skibo is closed'),
        if (p.containsKey('notifications'))
          row('notifications', Icons.notifications_outlined, 'Notifications', 'For messages and calls'),
        if (p.containsKey('fullScreen'))
          row(
            'fullScreen',
            Icons.phone_locked_outlined,
            'Lock-screen calls',
            p['fullScreen'] == false ? 'Turn on the switch on the next page' : 'Calls ring while the phone is locked',
          ),
        const SizedBox(height: 24),
        _Wide(label: _selected.isEmpty ? 'Continue' : 'Allow', onPressed: _asking ? null : _ask),
        if (!background) TextButton(onPressed: widget.app.permissionsAsked, child: const Text('Not now')),
      ],
    );
  }
}

/// One step: a picture, a title, a line of text and what can be done.
class _Page extends StatelessWidget {
  final IconData? icon;
  final Widget? top;
  final String title, text;
  final String? problem;
  final List<Widget> children;
  const _Page({this.icon, this.top, required this.title, required this.text, this.problem, required this.children});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, box) => SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: box.maxHeight - 48),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  top ??
                      Container(
                        width: 88,
                        height: 88,
                        margin: const EdgeInsets.only(bottom: 24),
                        decoration: BoxDecoration(color: cs.primaryContainer, shape: BoxShape.circle),
                        child: Icon(icon, color: cs.onPrimaryContainer, size: 40),
                      ),
                  Text(
                    title,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    text,
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 15, height: 1.4, color: cs.onSurfaceVariant),
                  ),
                  const SizedBox(height: 28),
                  if (problem != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 16),
                      child: Text(
                        problem!,
                        textAlign: TextAlign.center,
                        style: TextStyle(color: cs.error),
                      ),
                    ),
                  ...children,
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Wide extends StatelessWidget {
  final String label;
  final VoidCallback? onPressed;
  const _Wide({required this.label, required this.onPressed});
  @override
  Widget build(BuildContext context) => SizedBox(
    width: double.infinity,
    child: FilledButton(onPressed: onPressed, child: Text(label)),
  );
}

class _Note extends StatelessWidget {
  final String text;
  const _Note(this.text);
  @override
  Widget build(BuildContext context) => Text(
    text,
    textAlign: TextAlign.center,
    style: TextStyle(fontSize: 13, height: 1.4, color: Theme.of(context).colorScheme.onSurfaceVariant),
  );
}
