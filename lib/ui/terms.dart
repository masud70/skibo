import 'package:flutter/services.dart' show SystemNavigator;
import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import 'widgets.dart';

/// The version of [kTerms]. Changing the terms means a new version, and setup
/// asks for it again.
const kTermsVersion = '2026-12-22.3';

/// Skibo's terms, short and in plain words. A draft: have a lawyer review it
/// before Skibo is published.
const kTerms = <(String, String)>[
  (
    'No servers',
    'Skibo connects your phone directly to your contacts’ phones. Nobody, including the makers of Skibo, '
        'runs a server that stores or can read your messages, calls or strands.',
  ),
  (
    'Your keys, your data',
    'Your identity is a key made on this phone, and your contacts and messages are stored here, encrypted. '
        'If you turn on backup, Skibo also saves encrypted copies in places you choose, such as your own '
        'Google Drive or a memory card, as often as you choose. Only your backup password opens them. Without '
        'a backup, losing this phone or removing Skibo loses them for good.',
  ),
  (
    'What others can see',
    'The people you talk to, and other Skibo devices that help phones find each other, can see your '
        'device’s internet address. Your phone helps other Skibo phones find each other in the same way.',
  ),
  (
    'Running in the background',
    'To receive messages and calls while it is closed, Skibo keeps running in the background. '
        'This uses some battery and data.',
  ),
  (
    'Use it fairly',
    'Don’t use Skibo to break the law, harass people, send spam, or share anything you have no right to share. '
        'You are responsible for what you send. You must be old enough to accept these terms where you live.',
  ),
  (
    'Not for emergencies',
    'Skibo can’t call emergency services. Messages and calls only get through when both phones are online '
        'and can reach each other.',
  ),
  (
    'No warranty',
    'Skibo is provided as it is, without any warranty. As far as the law allows, its makers are not liable for '
        'lost data, missed messages or calls, or other harm from using it.',
  ),
  ('Changes', 'If these terms change, Skibo asks you to accept the new version.'),
];

/// The terms. With [onAccept] it is the first step of setup, and the only way
/// on is to accept them; without, it is a page to read them again.
class TermsScreen extends StatelessWidget {
  final Future<void> Function()? onAccept;
  const TermsScreen({super.key, this.onAccept});

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final setup = onAccept != null;
    final body = ListView(
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
      children: [
        if (setup) ...[
          const SizedBox(height: 24),
          const Center(child: SkiboMark(size: 64, tile: true)),
          const SizedBox(height: 18),
          Center(
            child: Text('Terms', style: t.headlineMedium?.copyWith(fontWeight: FontWeight.w800)),
          ),
          const SizedBox(height: 24),
        ],
        for (final (title, text) in kTerms) ...[
          Text(title, style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          Text(text, style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant, height: 1.4)),
          const SizedBox(height: 18),
        ],
      ],
    );
    if (!setup) {
      return Scaffold(
        appBar: AppBar(title: const Text('Terms')),
        body: body,
      );
    }
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            Expanded(child: body),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 16),
              child: Column(
                children: [
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(onPressed: onAccept, child: const Text('Accept')),
                  ),
                  const SizedBox(height: 4),
                  TextButton(onPressed: SystemNavigator.pop, child: const Text('Decline')),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Setup's first step: the terms, until they are accepted.
bool termsAccepted(AppState app) => app.prefs.terms == kTermsVersion;
