import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import 'backup.dart';
import 'terms.dart';
import 'widgets.dart';

class OnboardingScreen extends StatefulWidget {
  final AppState app;
  const OnboardingScreen({super.key, required this.app});
  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen> {
  final _name = TextEditingController();
  bool _busy = false;

  Future<void> _create() async {
    if (_name.text.trim().isEmpty || _busy) return;
    setState(() => _busy = true);
    await widget.app.createIdentity(_name.text);
  }

  @override
  Widget build(BuildContext context) {
    // First the terms; accepting them leads on to the identity.
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 250),
      child: termsAccepted(widget.app)
          ? KeyedSubtree(key: const ValueKey('identity'), child: _identity(context))
          : TermsScreen(key: const ValueKey('terms'), onAccept: () => widget.app.acceptTerms(kTermsVersion)),
    );
  }

  Widget _identity(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    Widget point(IconData icon, String label) => Expanded(
      child: Column(
        children: [
          Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(color: cs.primaryContainer, shape: BoxShape.circle),
            child: Icon(icon, color: cs.onPrimaryContainer, size: 24),
          ),
          const SizedBox(height: 8),
          Text(
            label,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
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
                  const SkiboMark(size: 88, tile: true),
                  const SizedBox(height: 22),
                  const SkiboWordmark(height: 46),
                  const SizedBox(height: 40),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      point(Icons.cloud_off_outlined, 'No servers'),
                      point(Icons.phonelink_lock_outlined, 'No number'),
                      point(Icons.group_outlined, 'Invite only'),
                    ],
                  ),
                  const SizedBox(height: 40),
                  TextField(
                    controller: _name,
                    textAlign: TextAlign.center,
                    textCapitalization: TextCapitalization.words,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _create(),
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(hintText: 'Your name'),
                  ),
                  const SizedBox(height: 14),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: _name.text.trim().isEmpty || _busy ? null : _create,
                      child: Text(_busy ? 'Starting…' : 'Start'),
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextButton.icon(
                    icon: const Icon(Icons.settings_backup_restore, size: 20),
                    label: const Text('Restore a backup'),
                    onPressed: _busy ? null : () => restoreFromBackup(context, widget.app),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
