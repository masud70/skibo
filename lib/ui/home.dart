import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../core/node.dart';
import '../core/search.dart';
import 'backup.dart';
import 'calls.dart';
import 'chat.dart';
import 'contacts.dart';
import 'groups.dart';
import 'network.dart';
import 'settings.dart';
import 'status.dart';
import 'strands.dart';
import 'widgets.dart';

/// Skibo's four tabs: Chats, Strands, Calls and You. A swipe goes to the one
/// beside it, and back goes to Chats before it leaves Skibo.
class HomeScreen extends StatefulWidget {
  final AppState app;
  const HomeScreen({super.key, required this.app});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int _tab = 0;
  final _pages = PageController();

  /// The tab that was tapped, while the pages in between go by.
  int? _going;

  /// Where the finger came down.
  int _from = 0;
  late final _physics = _TabPhysics(() => _from);

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  void _show(int tab) {
    if (tab == _tab) return;
    FocusManager.instance.primaryFocus?.unfocus(); // the search field on Chats
    setState(() => _tab = tab);
  }

  Future<void> _goTo(int tab) async {
    _show(tab);
    if (MediaQuery.disableAnimationsOf(context)) return _pages.jumpToPage(tab);
    _going = tab;
    await _pages.animateToPage(tab, duration: const Duration(milliseconds: 250), curve: Curves.easeOutCubic);
    if (!mounted || _going != tab) return;
    _going = null;
    // A finger may have stopped it halfway.
    _show(_pages.page!.round());
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: _tab == 0,
    onPopInvokedWithResult: (left, _) {
      if (!left && _tab != 0) unawaited(_goTo(0));
    },
    child: _screen(context),
  );

  Widget _screen(BuildContext context) {
    final app = widget.app;
    return ListenableBuilder(
      listenable: Listenable.merge([app, app.changes]),
      builder: (context, _) {
        final node = app.node;
        final unread =
            node.people.where((c) => c.unread > 0 && !c.blocked && !app.isRequest(c)).length +
            node.groups.values.where((g) => g.unread > 0 && g.shown).length;
        final fresh = node.strandOwners.any((o) => node.strandsOf(o).any((s) => !node.strandSeen(o, s.id)));
        final me = node.me!;
        return Scaffold(
          body: NotificationListener<ScrollStartNotification>(
            onNotification: (n) {
              if (n.depth == 0 && n.dragDetails != null) _from = _pages.page!.round();
              return false;
            },
            child: PageView(
              controller: _pages,
              pageSnapping: false, // by its own rule instead: see [_TabPhysics]
              physics: _physics,
              onPageChanged: (i) {
                if (_going == null || _going == i) _show(i);
              },
              children: [
                _Kept(
                  child: ChatsTab(app: app, shown: _tab == 0),
                ),
                _Kept(child: StrandsTab(app: app)),
                _Kept(child: CallsTab(app: app)),
                _Kept(child: SettingsScreen(app: app, tab: true)),
              ],
            ),
          ),
          bottomNavigationBar: NavigationBar(
            selectedIndex: _tab,
            onDestinationSelected: _goTo,
            destinations: [
              NavigationDestination(
                icon: Badge(
                  isLabelVisible: unread > 0,
                  label: Text('$unread'),
                  child: const Icon(Icons.forum_outlined),
                ),
                selectedIcon: Badge(isLabelVisible: unread > 0, label: Text('$unread'), child: const Icon(Icons.forum)),
                label: 'Chats',
              ),
              NavigationDestination(
                icon: Badge(isLabelVisible: fresh, smallSize: 9, child: const Icon(Icons.web_stories_outlined)),
                selectedIcon: Badge(isLabelVisible: fresh, smallSize: 9, child: const Icon(Icons.web_stories)),
                label: 'Strands',
              ),
              const NavigationDestination(
                icon: Icon(Icons.call_outlined),
                selectedIcon: Icon(Icons.call),
                label: 'Calls',
              ),
              NavigationDestination(
                icon: Avatar(name: me.name, seed: me.id, size: 26, photo: node.myPhoto),
                label: 'You',
              ),
            ],
          ),
        );
      },
    );
  }
}

/// A flick turns to the next tab, and so does a slow swipe over a fifth of the
/// screen. Flutter wants half of it, and some phones report a quick, short
/// swipe as one that had come to a stop.
class _TabPhysics extends ScrollPhysics {
  static const enough = .2;

  /// The tab the swipe began on.
  final int Function() from;
  const _TabPhysics(this.from, {super.parent});

  @override
  _TabPhysics applyTo(ScrollPhysics? ancestor) => _TabPhysics(from, parent: buildParent(ancestor));

  @override
  Simulation? createBallisticSimulation(ScrollMetrics position, double velocity) {
    if (position.outOfRange) return super.createBallisticSimulation(position, velocity);
    final at = position.pixels / position.viewportDimension, moved = at - from();
    final tolerance = toleranceFor(position);
    final tab = velocity.abs() > tolerance.velocity
        ? (at + velocity.sign / 2).round()
        : moved.abs() >= enough && moved.abs() <= 1
        ? from() + moved.sign.toInt()
        : at.round();
    final target = (tab * position.viewportDimension).clamp(position.minScrollExtent, position.maxScrollExtent);
    if ((target - position.pixels).abs() < tolerance.distance) return null;
    return ScrollSpringSimulation(spring, position.pixels, target, velocity, tolerance: tolerance);
  }

  @override
  bool get allowImplicitScrolling => false;
}

/// A tab stays as it was left, also while another one is in front.
class _Kept extends StatefulWidget {
  final Widget child;
  const _Kept({required this.child});
  @override
  State<_Kept> createState() => _KeptState();
}

class _KeptState extends State<_Kept> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}

void push(BuildContext context, Widget w) => Navigator.of(context).push(MaterialPageRoute(builder: (_) => w));

class ChatsTab extends StatefulWidget {
  final AppState app;

  /// The tab in front. The others stay built behind it.
  final bool shown;
  const ChatsTab({super.key, required this.app, this.shown = true});
  @override
  State<ChatsTab> createState() => _ChatsTabState();
}

class _ChatsTabState extends State<ChatsTab> {
  final _search = TextEditingController();
  String get _query => _search.text.trim();

  @override
  void initState() {
    super.initState();
    _search.addListener(() => setState(() {}));
  }

  @override
  void didUpdateWidget(ChatsTab old) {
    super.didUpdateWidget(old);
    // Another tab: coming back shows all chats again.
    if (old.shown && !widget.shown) _search.clear();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _clear() {
    _search.clear();
    FocusManager.instance.primaryFocus?.unfocus();
  }

  // Back leaves the search first, then Skibo.
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !widget.shown || _search.text.isEmpty,
    onPopInvokedWithResult: (left, _) {
      if (!left && widget.shown) _clear();
    },
    child: _tab(context),
  );

  Widget _tile(Object chat) => switch (chat) {
    Group g => GroupTile(key: ValueKey(g.id), app: widget.app, g: g),
    Contact c => ChatTile(key: ValueKey(c.id), app: widget.app, c: c, online: widget.app.rtc!.isOnline(c.id)),
    _ => const SizedBox.shrink(),
  };

  static int _activity(Object chat) => switch (chat) {
    Group g => g.activity,
    Contact c => c.lastTs == 0 ? c.added : c.lastTs,
    _ => 0,
  };

  /// Everyone whose alias or own name fits, also those who wait for an answer,
  /// and groups.
  Widget _found(List<Object> all) {
    final found = [
      for (final o in all)
        if (namesMatch(_query, o is Contact ? [o.name, o.card.name] : [(o as Group).name])) o,
    ];
    if (found.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(32, 40, 32, 0),
        child: Text('No chats found for “$_query”', textAlign: TextAlign.center),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 88),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      itemCount: found.length,
      itemBuilder: (_, i) => _tile(found[i]),
    );
  }

  Widget _tab(BuildContext context) {
    final app = widget.app, rtc = app.rtc!;
    return ListenableBuilder(
      listenable: Listenable.merge([app, app.changes, rtc, app.permissions]),
      builder: (context, _) {
        final node = app.node;
        final all = <Object>[...node.people.where((c) => !c.blocked), ...node.groups.values.where((g) => g.shown)]
          ..sort((a, b) => _activity(b) - _activity(a));
        final requests = all.whereType<Contact>().where(app.isRequest).toList();
        final chats = [
          for (final o in all)
            if (o is! Contact || !app.isRequest(o)) o,
        ];
        final online = chats.whereType<Contact>().where((c) => rtc.isOnline(c.id)).length;
        final asked = requests.isEmpty ? 0 : 1; // the first line, if someone new asks
        final network = online == 1 ? '1 contact online' : '$online contacts online';
        final cs = Theme.of(context).colorScheme;
        return Scaffold(
          appBar: AppBar(
            // The app icon in its own colours, then the name.
            title: Row(
              children: [
                ExcludeSemantics(
                  child: TickerMode(enabled: widget.shown, child: const LiveMark(size: 34)),
                ),
                const SizedBox(width: 12),
                const SkiboWordmark(height: 26),
              ],
            ),
            actions: [
              IconButton(
                tooltip: 'Network: $network',
                onPressed: () => push(context, NetworkScreen(app: app)),
                icon: Semantics(
                  label: 'Network, $network',
                  excludeSemantics: true,
                  child: Badge(
                    isLabelVisible: online > 0,
                    label: Text('$online'),
                    backgroundColor: cs.primary,
                    textColor: cs.onPrimary,
                    child: const Icon(Icons.hub_outlined),
                  ),
                ),
              ),
              IconButton(
                tooltip: 'New group',
                icon: const Icon(Icons.group_add_outlined),
                onPressed: () => push(context, NewGroupScreen(app: app)),
              ),
              IconButton(
                tooltip: 'My invite code',
                icon: const Icon(Icons.qr_code_2),
                onPressed: () => push(context, InviteScreen(app: app)),
              ),
              const SizedBox(width: 4),
            ],
          ),
          body: Column(
            children: [
              if (all.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                  child: TextField(
                    controller: _search,
                    textInputAction: TextInputAction.search,
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: 'Search chats',
                      prefixIcon: const Icon(Icons.search),
                      suffixIcon: _search.text.isEmpty
                          ? null
                          : IconButton(tooltip: 'Clear search', icon: const Icon(Icons.close), onPressed: _clear),
                    ),
                  ),
                ),
              if (app.error != null) MaterialBanner(content: Text(app.error!), actions: const [SizedBox.shrink()]),
              if (app.permissions.value['notifications'] == false && app.prefs.notificationBanner)
                MaterialBanner(
                  leading: Icon(Icons.notifications_off_outlined, color: cs.error),
                  content: const Text(
                    "Notifications are off. You won't know when a message or call "
                    'arrives while Skibo is closed.',
                  ),
                  actions: [
                    TextButton(onPressed: app.hideNotificationBanner, child: const Text('Not now')),
                    TextButton(onPressed: app.askNotifications, child: const Text('Turn on')),
                  ],
                ),
              if (app.drivePlace?.error == 'auth')
                MaterialBanner(
                  leading: Icon(Icons.sync_problem, color: cs.error),
                  content: const Text('Google needs your permission to back up your account and chats.'),
                  actions: [
                    TextButton(
                      onPressed: () => push(context, BackupScreen(app: app)),
                      child: const Text('Open'),
                    ),
                  ],
                ),
              if (!app.backupOn && !app.prefs.backupAsked && chats.isNotEmpty)
                MaterialBanner(
                  leading: Icon(Icons.backup_outlined, color: cs.primary),
                  content: const Text('Your chats are only on this phone. Keep a backup?'),
                  actions: [
                    TextButton(onPressed: app.backupAskedOnce, child: const Text('Not now')),
                    TextButton(
                      onPressed: () {
                        app.backupAskedOnce();
                        push(context, BackupScreen(app: app));
                      },
                      child: const Text('Set up'),
                    ),
                  ],
                ),
              Expanded(
                child: all.isEmpty
                    ? TickerMode(
                        enabled: widget.shown,
                        child: _Empty(app: app),
                      )
                    : _query.isNotEmpty
                    ? _found(all)
                    : ListView.builder(
                        padding: const EdgeInsets.only(bottom: 88),
                        itemCount: asked + chats.length,
                        itemBuilder: (context, i) {
                          if (i >= asked) return _tile(chats[i - asked]);
                          return ListTile(
                            contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
                            leading: CircleAvatar(
                              radius: 26,
                              backgroundColor: cs.secondaryContainer,
                              child: Icon(Icons.mark_email_unread_outlined, color: cs.onSecondaryContainer),
                            ),
                            title: const Text('Message requests', style: TextStyle(fontWeight: FontWeight.w600)),
                            subtitle: Text(
                              requests.length == 1
                                  ? '${requests.first.name} added you'
                                  : '${requests.length} people added you',
                            ),
                            trailing: Icon(Icons.chevron_right, color: cs.onSurfaceVariant),
                            onTap: () => push(context, RequestsScreen(app: app)),
                          );
                        },
                      ),
              ),
            ],
          ),
          floatingActionButton: FloatingActionButton(
            heroTag: 'add-contact',
            tooltip: 'Add contact',
            onPressed: () => push(context, AddContactScreen(app: app)),
            child: const Icon(Icons.person_add_alt_1),
          ),
        );
      },
    );
  }
}

/// One conversation in a list. Long press for more.
class ChatTile extends StatelessWidget {
  final AppState app;
  final Contact c;
  final bool online;
  const ChatTile({super.key, required this.app, required this.c, required this.online});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final node = app.node;
    final unread = c.unread > 0;
    final strands = node.strandsOf(c.id);
    final ring = strands.isEmpty
        ? StrandRing.none
        : strands.any((s) => !node.strandSeen(c.id, s.id))
        ? StrandRing.fresh
        : StrandRing.seen;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
      leading: Semantics(
        button: strands.isNotEmpty,
        label: strands.isEmpty ? null : 'View ${c.name}’s strand',
        onTap: strands.isEmpty ? null : () => push(context, StrandViewer(app: app, owners: [c.id])),
        excludeSemantics: true,
        child: GestureDetector(
          onTap: strands.isEmpty ? null : () => push(context, StrandViewer(app: app, owners: [c.id])),
          child: Avatar(name: c.name, seed: c.id, photo: node.photos[c.id], ring: ring, online: online, size: 52),
        ),
      ),
      title: NameLine(
        c: c,
        style: TextStyle(fontWeight: unread ? FontWeight.w800 : FontWeight.w600),
      ),
      subtitle: Text(
        c.lastText ??
            (!c.known
                ? 'Added you with your invite'
                : c.clearedAt > 0
                ? 'No messages'
                : 'Say hello'),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: unread ? cs.onSurface : cs.onSurfaceVariant),
      ),
      trailing: _Latest(ts: c.lastText == null ? 0 : c.lastTs, unread: c.unread),
      onTap: () {
        FocusManager.instance.primaryFocus?.unfocus(); // no keyboard on the way back to a search
        push(context, ChatScreen(app: app, cid: c.id));
      },
      onLongPress: () => contactActions(context, app, c.id),
    );
  }
}

/// When the last message came, and how many are unread.
class _Latest extends StatelessWidget {
  final int ts, unread;
  const _Latest({required this.ts, required this.unread});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Text(when(context, ts), style: TextStyle(fontSize: 12, color: unread > 0 ? cs.primary : cs.onSurfaceVariant)),
        const SizedBox(height: 4),
        if (unread > 0)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(color: cs.primary, borderRadius: BorderRadius.circular(10)),
            child: Text(
              '$unread',
              style: TextStyle(color: cs.onPrimary, fontSize: 12, fontWeight: FontWeight.w700),
            ),
          ),
      ],
    );
  }
}

/// A group in the list of chats. Long press for who is in it.
class GroupTile extends StatelessWidget {
  final AppState app;
  final Group g;
  const GroupTile({super.key, required this.app, required this.g});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme, unread = g.unread > 0;
    final by = g.lastBy == null ? '' : '${app.node.nameIn(g, g.at(g.lastBy))}: ';
    final call = g.active && (app.rtc?.inGroupCall(g.id).isNotEmpty ?? false);
    final video = call && app.rtc!.groupCallHasVideo(g.id);
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
      leading: Avatar(name: g.name, seed: g.id, size: 52, group: true, photo: app.node.photos[g.id]),
      title: Text(
        g.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontWeight: unread ? FontWeight.w800 : FontWeight.w600),
      ),
      subtitle: Row(
        children: [
          if (call)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: Icon(video ? Icons.videocam : Icons.call, size: 16, color: kAccept),
            ),
          Expanded(
            child: Text(
              call
                  ? '${video ? 'Video' : 'Voice'} call going on'
                  : '$by${g.lastText ?? (g.clearedAt > 0 ? 'No messages' : '')}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: unread || call ? cs.onSurface : cs.onSurfaceVariant),
            ),
          ),
        ],
      ),
      trailing: _Latest(ts: g.lastText == null ? 0 : g.lastTs, unread: g.unread),
      onTap: () {
        FocusManager.instance.primaryFocus?.unfocus();
        push(context, ChatScreen(app: app, cid: g.id));
      },
      onLongPress: () => push(context, GroupScreen(app: app, gid: g.id)),
    );
  }
}

class _Empty extends StatelessWidget {
  final AppState app;
  const _Empty({required this.app});
  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const LiveMark(size: 76),
            const SizedBox(height: 24),
            Text('No one here yet', style: t.headlineSmall?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            Text(
              'Skibo only connects people who invite each other. Show your code to a friend, '
              'or open an invite link you received.',
              textAlign: TextAlign.center,
              style: t.bodyLarge?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 24),
            FilledButton.icon(
              icon: const Icon(Icons.qr_code_2),
              label: const Text('Show my invite code'),
              onPressed: () => push(context, InviteScreen(app: app)),
            ),
          ],
        ),
      ),
    );
  }
}
