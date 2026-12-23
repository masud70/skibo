import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../core/node.dart';
import '../rtc/rtc.dart';
import 'chat.dart';
import 'status.dart';
import 'widgets.dart';

/// Who this phone is connected to, and in what way: a plain answer first,
/// then each contact.
class NetworkScreen extends StatefulWidget {
  final AppState app;
  const NetworkScreen({super.key, required this.app});
  @override
  State<NetworkScreen> createState() => _NetworkScreenState();
}

class _NetworkScreenState extends State<NetworkScreen> {
  Timer? _clock;
  bool _busy = false;
  final _home = TextEditingController();
  String? _homeMsg;

  SkiboNode get node => widget.app.node;

  @override
  void initState() {
    super.initState();
    // "Next try in 2 min" counts down.
    _clock = Timer.periodic(const Duration(seconds: 15), (_) => mounted ? setState(() {}) : null);
  }

  @override
  void dispose() {
    _clock?.cancel();
    _home.dispose();
    super.dispose();
  }

  Future<void> _lookAgain(List<Contact> contacts) async {
    setState(() => _busy = true);
    for (final c in contacts) {
      if (!(widget.app.rtc?.isOnline(c.id) ?? true)) widget.app.rtc!.retry(c.id);
    }
    await widget.app.lookAround();
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _addHome() async {
    if (_home.text.trim().isEmpty) return;
    setState(() => _homeMsg = 'Checking…');
    try {
      final ok = await node.addHome(_home.text);
      if (ok) _home.clear();
      setState(() => _homeMsg = ok ? null : 'No Skibo device answered at that address.');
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
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.app, widget.app.changes, ?widget.app.rtc]),
    builder: (context, _) => _page(context),
  );

  /// The best connected first.
  static int _rank(LinkPhase p) => switch (p) {
    LinkPhase.active => 0,
    LinkPhase.connecting => 1,
    LinkPhase.messagesOnly => 2,
    LinkPhase.offline => 3,
    LinkPhase.resting => 4,
  };

  Widget _page(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final rtc = widget.app.rtc;
    final rank = {
      for (final c in node.contacts.values)
        if (!c.blocked && !widget.app.isRequest(c)) c: _rank(rtc?.status(c.id).phase ?? LinkPhase.offline),
    };
    final contacts = rank.keys.toList()
      ..sort((a, b) {
        final d = rank[a]! - rank[b]!;
        return d != 0 ? d : a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
    final linked = rank.values.where((r) => r == 0).length;
    final (title, icon, color) = contacts.isEmpty
        ? ('No contacts yet', Icons.people_outline, cs.onSurfaceVariant)
        : linked > 0
        ? ('Connected', Icons.check_circle, kAccept)
        : ('Looking for your contacts', Icons.travel_explore, cs.onSurfaceVariant);
    const corner = Radius.circular(16);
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
      body: CustomScrollView(
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
            sliver: SliverList.list(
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
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(title, style: t.titleLarge?.copyWith(fontWeight: FontWeight.w700)),
                          Text(
                            widget.app.onWifi ? 'This phone is on Wi-Fi' : 'This phone is on mobile data',
                            style: TextStyle(color: cs.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),
                Row(
                  children: [
                    Expanded(
                      child: _Stat(value: '$linked', label: linked == 1 ? 'contact online' : 'contacts online'),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: _Stat(value: '${contacts.length}', label: contacts.length == 1 ? 'contact' : 'contacts'),
                    ),
                  ],
                ),
                if (widget.app.ipv6Lost) ...[
                  const SizedBox(height: 16),
                  _Ipv6Lost(onFix: widget.app.openWifi),
                ],
                if (node.link.bookWorks == false) ...[
                  const SizedBox(height: 16),
                  Text(
                    'This network blocks the public phone book. Contacts are still found on the same Wi-Fi, '
                    'where they were last, and through contacts you both have.',
                    style: TextStyle(color: cs.onSurfaceVariant),
                  ),
                ],
                if (contacts.isNotEmpty) ...[
                  const SizedBox(height: 24),
                  Text('Contacts', style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
                  const SizedBox(height: 8),
                ],
              ],
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            sliver: DecoratedSliver(
              decoration: BoxDecoration(color: cs.surfaceContainer, borderRadius: const BorderRadius.all(corner)),
              sliver: SliverList.builder(
                itemCount: contacts.length,
                itemBuilder: (_, i) => Material(
                  type: MaterialType.transparency,
                  child: _ContactTile(
                    app: widget.app,
                    c: contacts[i],
                    online: rank[contacts[i]] == 0,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.vertical(
                        top: i == 0 ? corner : Radius.zero,
                        bottom: i == contacts.length - 1 ? corner : Radius.zero,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
            sliver: SliverToBoxAdapter(
              child: FilledButton.tonalIcon(
                icon: _busy
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.refresh),
                label: Text(_busy ? 'Looking…' : 'Look again'),
                onPressed: _busy ? null : () => _lookAgain(contacts),
              ),
            ),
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

/// Android switched IPv6 off on this Wi-Fi (see [AppState.ipv6Lost]).
class _Ipv6Lost extends StatelessWidget {
  final VoidCallback onFix;
  const _Ipv6Lost({required this.onFix});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 8, 6),
      decoration: BoxDecoration(color: cs.tertiaryContainer, borderRadius: BorderRadius.circular(16)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.wifi_off, color: cs.onTertiaryContainer),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'IPv6 is off on this Wi-Fi',
                  style: TextStyle(fontWeight: FontWeight.w700, color: cs.onTertiaryContainer),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: Text(
              'Android switched it off after a hiccup in the router. Until it’s back, phones on other '
              'networks are harder to reach. Turning Wi-Fi off and on fixes it.',
              style: TextStyle(color: cs.onTertiaryContainer),
            ),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(onPressed: onFix, child: const Text('Open Wi-Fi')),
          ),
        ],
      ),
    );
  }
}

/// One contact: whether they are connected right now, and in what way. A tap
/// opens the chat.
class _ContactTile extends StatelessWidget {
  final AppState app;
  final Contact c;
  final bool online;
  final ShapeBorder shape;
  const _ContactTile({required this.app, required this.c, required this.online, required this.shape});

  @override
  Widget build(BuildContext context) => ListTile(
    shape: shape,
    onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => ChatScreen(app: app, cid: c.id))),
    leading: Avatar(name: c.name, seed: c.id, photo: app.node.photos[c.id], size: 40, online: online),
    title: Text(c.name, maxLines: 1, overflow: TextOverflow.ellipsis),
    subtitle: LinkLine(app: app, c: c),
    trailing: const Icon(Icons.chevron_right),
  );
}
