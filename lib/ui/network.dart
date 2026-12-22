import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../core/dht.dart';
import '../core/node.dart';
import 'widgets.dart';

/// How this phone reaches others: a plain answer first, the devices it talks
/// to, and the numbers only for those who ask.
class NetworkScreen extends StatefulWidget {
  final AppState app;
  const NetworkScreen({super.key, required this.app});
  @override
  State<NetworkScreen> createState() => _NetworkScreenState();
}

class _NetworkScreenState extends State<NetworkScreen> {
  Map<String, Object>? _info;
  Timer? _timer;
  bool _busy = false;
  final _home = TextEditingController();
  String? _homeMsg;

  SkiboNode get node => widget.app.node;

  @override
  void initState() {
    super.initState();
    _load();
    _timer = Timer.periodic(const Duration(seconds: 3), (_) => _load());
  }

  @override
  void dispose() {
    _timer?.cancel();
    _home.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (!node.started) return;
    final i = await node.networkInfo();
    if (mounted) setState(() => _info = i);
  }

  Future<void> _lookAgain() async {
    setState(() => _busy = true);
    await widget.app.lookAround();
    await _load();
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _addHome() async {
    if (_home.text.trim().isEmpty) return;
    setState(() => _homeMsg = 'Checking…');
    try {
      final ok = await node.addHome(_home.text);
      if (ok) _home.clear();
      setState(() => _homeMsg = ok ? null : 'No Skibo device answered at that address.');
      await _load();
    } on FormatException catch (e) {
      setState(() => _homeMsg = e.message);
    }
  }

  /// Home devices: Skibo devices the user runs themselves, such as a home
  /// computer, kept off the main page because few people need them.
  Future<void> _homes() async {
    _homeMsg = null;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) {
          Future<void> add() async {
            await _addHome();
            set(() {});
          }

          return Padding(
            padding: EdgeInsets.fromLTRB(20, 0, 20, 20 + MediaQuery.viewInsetsOf(ctx).bottom),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Home devices', style: Theme.of(ctx).textTheme.titleLarge),
                for (final h in node.homes)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.computer_outlined),
                    title: Text(h),
                    trailing: IconButton(
                      icon: const Icon(Icons.close),
                      tooltip: 'Remove',
                      onPressed: () async {
                        await node.removeHome(h);
                        set(() {});
                        if (mounted) setState(() {});
                      },
                    ),
                  ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _home,
                        keyboardType: TextInputType.url,
                        onSubmitted: (_) => add(),
                        decoration: InputDecoration(
                          hintText: 'Address',
                          errorText: _homeMsg == 'Checking…' ? null : _homeMsg,
                          helperText: _homeMsg == 'Checking…' ? _homeMsg : null,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.tonal(onPressed: add, child: const Text('Add')),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final i = _info;
    final peers = node.started ? (node.dht.peers..sort((a, b) => b.seen.compareTo(a.seen))) : <Peer>[];
    final rtc = widget.app.rtc;
    final linked = node.contacts.keys.where((c) => rtc?.isOnline(c) ?? false).length;
    final (title, icon, color) = switch ((peers.length, i?['verdict'])) {
      (0, _) => ('Looking for others', Icons.travel_explore, cs.onSurfaceVariant),
      (_, 'strict') => ('Connected, with limits', Icons.warning_amber_rounded, cs.error),
      _ => ('Connected', Icons.check_circle, kAccept),
    };
    return Scaffold(
      appBar: AppBar(
        title: const Text('Network'),
        actions: [
          PopupMenuButton<String>(
            onSelected: (_) => _homes(),
            itemBuilder: (_) => const [PopupMenuItem(value: 'homes', child: Text('Home devices'))],
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
        children: [
          Row(
            children: [
              Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(color: color.withValues(alpha: 0.14), shape: BoxShape.circle),
                child: Icon(icon, color: color, size: 30),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Text(title, style: t.titleLarge?.copyWith(fontWeight: FontWeight.w700)),
              ),
            ],
          ),
          const SizedBox(height: 20),
          Row(
            children: [
              Expanded(
                child: _Stat(value: '${peers.length}', label: peers.length == 1 ? 'device' : 'devices'),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _Stat(value: '$linked', label: linked == 1 ? 'contact online' : 'contacts online'),
              ),
            ],
          ),
          const SizedBox(height: 24),
          Text('Devices', style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          if (peers.isEmpty)
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(color: cs.surfaceContainer, borderRadius: BorderRadius.circular(16)),
              child: Text('None yet', style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant)),
            )
          else
            Container(
              decoration: BoxDecoration(color: cs.surfaceContainer, borderRadius: BorderRadius.circular(16)),
              child: Column(
                children: [for (final p in peers) _PeerTile(app: widget.app, p: p)],
              ),
            ),
          const SizedBox(height: 16),
          FilledButton.tonalIcon(
            icon: _busy
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh),
            label: Text(_busy ? 'Looking…' : 'Look again'),
            onPressed: _busy ? null : _lookAgain,
          ),
        ],
      ),
    );
  }
}

class _Stat extends StatelessWidget {
  final String value, label;
  const _Stat({required this.value, required this.label});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(color: cs.surfaceContainer, borderRadius: BorderRadius.circular(16)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            value,
            style: TextStyle(fontSize: 28, fontWeight: FontWeight.w800, color: cs.primary),
          ),
          Text(label, style: TextStyle(color: cs.onSurfaceVariant)),
        ],
      ),
    );
  }
}

/// One device in the network: whose it is, if this phone knows, and where.
class _PeerTile extends StatelessWidget {
  final AppState app;
  final Peer p;
  const _PeerTile({required this.app, required this.p});

  @override
  Widget build(BuildContext context) {
    final node = app.node;
    final cs = Theme.of(context).colorScheme;
    final home = node.homes.contains(p.addr);
    final owner = node.contacts.values.where((c) => c.addrs.contains(p.addr)).firstOrNull;
    final secs = DateTime.now().difference(p.seen).inSeconds;
    final heard = secs < 10
        ? 'active now'
        : secs < 60
        ? 'heard ${secs}s ago'
        : 'heard ${secs ~/ 60} min ago';
    final where = SkiboNode.isPrivate(p.ip) ? 'Same network' : 'Over the internet';
    return ListTile(
      leading: owner != null
          ? Avatar(name: owner.name, seed: owner.id, photo: node.photos[owner.id], size: 40)
          : CircleAvatar(
              radius: 20,
              backgroundColor: cs.surfaceContainerHighest,
              child: Icon(home ? Icons.computer_outlined : Icons.devices_other_outlined, color: cs.onSurfaceVariant),
            ),
      title: Text(
        owner != null
            ? '${owner.name}’s phone'
            : home
            ? 'Your home device'
            : 'Skibo device',
      ),
      subtitle: Text('$where · $heard'),
    );
  }
}
