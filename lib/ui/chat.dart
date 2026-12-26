import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../core/node.dart';
import '../core/search.dart';
import '../rtc/rtc.dart';
import 'calls.dart';
import 'chat_media.dart';
import 'media_viewer.dart';
import 'contacts.dart';
import 'groups.dart';
import 'status.dart';
import 'widgets.dart';

class ChatScreen extends StatefulWidget {
  final AppState app;
  final String cid;
  const ChatScreen({super.key, required this.app, required this.cid});
  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  final _scroll = ScrollController();
  late final _audio = ChatAudio(widget.app, widget.cid);
  MediaDraft? _draft;
  bool _busy = false;

  /// What the next message answers.
  ReplyRef? _reply;

  /// Scrolled up from the newest: a button leads back, with how many came
  /// in meanwhile.
  bool _up = false;
  int _missed = 0;

  /// Bubbles on screen, to find the one a reply answers.
  final _keys = <String, GlobalKey>{};

  /// The bubble just jumped to lights up for a moment.
  String? _lit;
  Timer? _unlight;

  /// Something is typed: the button sends instead of recording.
  bool _typed = false;
  List<Msg> _msgs = const [];

  /// The list starts from this message, with the newer ones built downwards
  /// from it, after a jump to somewhere far up. Null: from the newest.
  String? _anchor;
  static const _start = ValueKey('start');

  /// Counts jumps, so a new one takes over from one still on its way.
  int _jumps = 0;
  bool _moving = false;

  /// The search bar is up: what it looks for ([fold]ed), the messages that
  /// have it, newest first, and the one the list went to.
  final _query = TextEditingController();
  final _queryFocus = FocusNode();
  bool _searching = false;
  String _find = '';
  List<String> _hits = const [];
  String? _hit;
  StreamSubscription<KEvent>? _sub;
  Timer? _clock;

  SkiboNode get node => widget.app.node;
  Rtc get rtc => widget.app.rtc!;

  /// The chat is a group's; null: with one contact.
  Group? get _g => node.groups[widget.cid];

  /// Who wrote a message that is not mine.
  String _author(int? by) => switch (_g) {
    final g? => node.nameIn(g, g.at(by)),
    null => node.contacts[widget.cid]?.name ?? '',
  };

  @override
  void initState() {
    super.initState();
    node.messages(widget.cid).then((m) => mounted ? setState(() => _msgs = m) : null);
    _text.addListener(() {
      final typed = _text.text.trim().isNotEmpty;
      if (typed != _typed && mounted) setState(() => _typed = typed);
    });
    _scroll.addListener(_scrolled);
    _query.addListener(() {
      final find = fold(_query.text.trim());
      if (find == _find) return;
      setState(() => _find = find);
      _look(go: true);
    });
    // Connects, if there is no link yet.
    widget.app.enterChat(widget.cid);
    // "Next try in 2 min" counts down.
    _clock = Timer.periodic(const Duration(seconds: 15), (_) {
      if (mounted && rtc.status(widget.cid).nextTry != null) setState(() {});
    });
    _sub = node.events.listen((e) {
      if (e.cid != widget.cid || !mounted) return;
      if (e.type == 'deleted') {
        if (_audio.msg?.id == e.data) _audio.stop();
        setState(() {
          if (_reply?.id == e.data) _reply = null;
          if (_anchor == e.data) _anchor = null;
          _keys.remove(e.data);
          if (_missed > 0) _missed--;
        });
      }
      if (e.type == 'cleared') {
        bool gone(String? id) => !_msgs.any((m) => m.id == id);
        if (_audio.msg case final m? when gone(m.id)) _audio.stop();
        if (gone(_reply?.id)) _reply = null;
        _keys.removeWhere((id, _) => gone(id));
        _scroll.hasClients ? _fromNewest() : setState(() {});
      }
      if (e.type == 'message' ||
          e.type == 'synced' ||
          e.type == 'status' ||
          e.type == 'media-ready' ||
          e.type == 'groups' ||
          e.type == 'preparing') {
        setState(() {
          if (e.type == 'message' && _up && e.data is Msg && !(e.data as Msg).out && (e.data as Msg).kind != 'news') {
            _missed++;
          }
        });
        if (e.type == 'message') widget.app.chatUpdated(widget.cid);
      }
      if (_searching && const {'message', 'synced', 'status', 'deleted', 'cleared'}.contains(e.type)) _look();
    });
  }

  void _scrolled() {
    if (_moving || !mounted) return;
    final below = _scroll.offset - _scroll.position.minScrollExtent, up = below > 300;
    if (up != _up) {
      setState(() {
        _up = up;
        if (!up) _missed = 0;
      });
    }
    // Back at the newest: from here on, new messages come into view again.
    if (_anchor != null && below < 1) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _moving || _anchor == null || !_scroll.hasClients) return;
        if (_scroll.offset - _scroll.position.minScrollExtent < 1) _fromNewest();
      });
    }
  }

  /// The list as it starts out, with the newest message at the bottom.
  void _fromNewest() {
    setState(() {
      _anchor = null;
      _up = false;
      _missed = 0;
    });
    // Until the list is laid out again, its ends are still those from before.
    _moving = true;
    _scroll.jumpTo(0);
    _moving = false;
  }

  // ------------------------------------------------------------------ search

  void _openSearch() {
    _focus.unfocus();
    setState(() => _searching = true);
    WidgetsBinding.instance.addPostFrameCallback((_) => _queryFocus.requestFocus());
  }

  void _closeSearch() {
    _query.clear();
    setState(() {
      _searching = false;
      _find = '';
      _hits = const [];
      _hit = null;
    });
  }

  /// Finds the messages again. With [go], the list goes to one of them: the
  /// one it was at if that still fits, or else the newest.
  void _look({bool go = false}) {
    final hits = _find.isEmpty
        ? const <String>[]
        : [
            for (final m in _msgs.reversed)
              if (m.kind != 'call' && m.kind != 'news' && m.st != 'cancelled' && fold(m.text).contains(_find)) m.id,
          ];
    final hit = hits.contains(_hit) ? _hit : hits.firstOrNull;
    final moved = hit != _hit;
    setState(() {
      _hits = hits;
      _hit = hit;
    });
    if (go && moved && hit != null) unawaited(_jumpTo(hit, light: false));
  }

  /// On to an older match, or with -1 back to a newer one.
  void _step(int by) {
    final at = _hits.indexOf(_hit ?? '') + by;
    if (at < 0 || at >= _hits.length) return;
    setState(() => _hit = _hits[at]);
    unawaited(_jumpTo(_hits[at], light: false));
  }

  PreferredSizeWidget _searchBar(ColorScheme cs) {
    final at = _hits.indexOf(_hit ?? '');
    return AppBar(
      titleSpacing: 0,
      leading: IconButton(tooltip: 'Close search', icon: const Icon(Icons.arrow_back), onPressed: _closeSearch),
      title: TextField(
        controller: _query,
        focusNode: _queryFocus,
        textInputAction: TextInputAction.search,
        decoration: const InputDecoration(
          hintText: 'Search messages',
          filled: false,
          border: InputBorder.none,
          contentPadding: EdgeInsets.zero,
        ),
      ),
      actions: [
        if (_find.isNotEmpty)
          Semantics(
            liveRegion: true,
            child: Text(
              _hits.isEmpty ? 'No matches' : '${at + 1} of ${_hits.length}',
              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
            ),
          ),
        IconButton(
          tooltip: 'Older match',
          icon: const Icon(Icons.keyboard_arrow_up),
          onPressed: at + 1 < _hits.length ? () => _step(1) : null,
        ),
        IconButton(
          tooltip: 'Newer match',
          icon: const Icon(Icons.keyboard_arrow_down),
          onPressed: at > 0 ? () => _step(-1) : null,
        ),
      ],
    );
  }

  @override
  void dispose() {
    _draft?.discard(widget.app);
    _audio.dispose();
    widget.app.leaveChat(widget.cid);
    _clock?.cancel();
    _sub?.cancel();
    _unlight?.cancel();
    _text.dispose();
    _focus.dispose();
    _query.dispose();
    _queryFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// Answer [m] with the next message.
  void _replyTo(Msg m) {
    setState(() => _reply = ReplyRef.to(m));
    _focus.requestFocus();
  }

  void _toNewest() {
    _jumps++;
    if (_anchor != null) return _fromNewest();
    if (_scroll.hasClients && _scroll.offset > 0) {
      unawaited(_scroll.animateTo(0, duration: const Duration(milliseconds: 280), curve: Curves.easeOutCubic));
    }
  }

  /// Goes to the message [id] and lights it up. One that isn't built yet can
  /// be thousands of messages away, so the list then starts anew from there.
  Future<void> _jumpTo(String id, {bool light = true}) async {
    if (!_msgs.any((m) => m.id == id)) {
      mediaNotice(context, 'That message is no longer in this chat.');
      return;
    }
    final jump = ++_jumps, far = _keys[id]?.currentContext == null;
    if (far) {
      if (!_scroll.hasClients) return;
      _moving = true;
      setState(() => _anchor = id);
      _scroll.jumpTo(0);
      await WidgetsBinding.instance.endOfFrame;
      _moving = false;
      if (!mounted || jump != _jumps) return;
    }
    final target = _keys[id]?.currentContext;
    if (target == null || !target.mounted) return;
    await Scrollable.ensureVisible(
      target,
      alignment: .4,
      duration: far ? Duration.zero : const Duration(milliseconds: 280),
      curve: Curves.easeOutCubic,
    );
    if (!mounted || jump != _jumps) return;
    _scrolled();
    if (!light) return;
    setState(() => _lit = id);
    _unlight?.cancel();
    _unlight = Timer(const Duration(milliseconds: 1200), () => mounted ? setState(() => _lit = null) : null);
  }

  Future<void> _attach({bool voice = false}) async {
    if (_busy) return;
    if (_g == null && !rtc.supportsMedia(widget.cid)) {
      mediaNotice(context, 'Your contact needs to update Skibo to receive media.');
      return;
    }
    final app = widget.app;
    Picked? pick;
    try {
      if (voice) setState(() => _busy = true);
      pick = voice
          ? await recordVoice(context, app)
          : await chooseMedia(context, app, () => setState(() => _busy = true));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (pick == null) return;
    if (!mounted || !(_g?.active ?? node.contacts[widget.cid]?.blocked == false)) {
      pick.draft.discard(app);
    } else if (pick.send) {
      // Sent straight from the recorder.
      await _sendDraft(pick.draft, '');
    } else {
      _draft?.discard(app);
      setState(() => _draft = pick!.draft);
    }
  }

  Future<void> _send() async {
    final t = _text.text.trim(), draft = _draft, reply = _reply;
    if (_busy || (t.isEmpty && draft == null)) return;
    if (draft != null) return _sendDraft(draft, t);
    _text.clear();
    setState(() => _reply = null);
    _toNewest();
    try {
      await node.sendText(widget.cid, t, reply: reply);
    } on GroupProblem catch (e) {
      // Taken out of the group while writing.
      if (!mounted) return;
      if (_text.text.isEmpty) _text.text = t;
      mediaNotice(context, e.text);
    }
  }

  /// Sends [draft] with the caption [t], answering what [_reply] holds.
  Future<void> _sendDraft(MediaDraft draft, String t) async {
    if (t.length > Attachment.maxCaption) {
      mediaNotice(context, 'Use up to ${Attachment.maxCaption} characters for the caption.');
      return;
    }
    if (_g == null && !rtc.supportsMedia(widget.cid)) {
      mediaNotice(context, 'Your contact needs to update Skibo to receive media.');
      if (_draft != draft) draft.discard(widget.app);
      return;
    }
    final app = widget.app, cid = widget.cid, reply = _reply;
    _text.clear();
    setState(() {
      if (_draft == draft) _draft = null;
      _reply = null;
    });
    _toNewest();
    try {
      if (draft.bytes != null) {
        await app.node.sendMedia(cid, draft.kind, draft.bytes!, caption: t, reply: reply);
      } else {
        await app.node.sendFile(
          cid,
          draft.attachment,
          app.native.mediaReader(handle: draft.handle),
          caption: t,
          reply: reply,
        );
      }
    } catch (e) {
      if (mounted) {
        if (_text.text.isEmpty && _draft == null) _text.text = t;
        if (_reply == null) setState(() => _reply = reply);
        mediaNotice(
          context,
          e is GroupProblem ? e.text : 'Couldn’t prepare this attachment. Check free space and choose it again.',
        );
      }
    } finally {
      draft.discard(app);
    }
  }

  /// [open]: messages can be answered.
  Widget _list(List<Msg> messages, {required String name, required bool open, required bool canCall}) {
    final g = _g;
    Map<String, Msg>? byId;
    Msg? original(String id) => (byId ??= {for (final m in messages) m.id: m})[id];
    final lit = Theme.of(context).colorScheme.primary.withValues(alpha: .16);
    Widget item(int i) {
      if (i == messages.length) return _Privacy(name: g == null ? name : null);
      final k = messages.length - 1 - i;
      final m = messages[k];
      final prev = k > 0 ? messages[k - 1] : null;
      final newDay = prev == null || !sameDay(prev.ts, m.ts);
      // Bubbles from the same side within a few minutes form one group.
      bool same(Msg? o) =>
          o != null &&
          o.kind != 'call' &&
          o.kind != 'news' &&
          o.out == m.out &&
          o.by == m.by &&
          sameDay(o.ts, m.ts) &&
          (o.ts - m.ts).abs() < 5 * 60 * 1000;
      final ref = m.reply;
      final canReply = open && m.kind != 'call' && m.kind != 'news' && m.st != 'cancelled' && m.st != 'preparing';
      final quoted = ref == null ? null : original(ref.id);
      final starts = newDay || !same(prev);
      final first = starts || prev.kind != 'text' || m.kind != 'text';
      final bubble = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (newDay) _Day(ts: m.ts),
          m.kind == 'call'
              ? CallBubble(
                  m: m,
                  onCall: canCall ? () => _call(m.video) : null,
                  from: g == null || m.by == null ? null : _author(m.by),
                )
              : m.kind == 'news'
              ? _News(text: g == null ? '' : node.newsText(g, m))
              : _Bubble(
                  app: widget.app,
                  cid: widget.cid,
                  m: m,
                  audio: _audio,
                  first: first,
                  name: g == null || ref == null ? name : _author(quoted?.by ?? ref.by),
                  group: g,
                  author: g != null && !m.out && starts ? g.at(m.by) : null,
                  onReply: canReply ? () => _replyTo(m) : null,
                  original: quoted,
                  onQuote: ref == null ? null : () => _jumpTo(ref.id),
                  find: _find,
                ),
        ],
      );
      // Still being prepared: not in the log yet, and nothing to jump to.
      if (m.st == 'preparing') return bubble;
      return KeyedSubtree(
        key: _keys.putIfAbsent(m.id, GlobalKey.new),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 350),
          decoration: BoxDecoration(
            color: _lit == m.id || _hit == m.id ? lit : lit.withValues(alpha: 0),
            borderRadius: BorderRadius.circular(12),
          ),
          child: bubble,
        ),
      );
    }

    // Everything newer than the message the list starts from.
    final start = _anchor == null ? -1 : messages.indexWhere((m) => m.id == _anchor);
    final newer = start < 0 ? 0 : messages.length - 1 - start;
    return CustomScrollView(
      controller: _scroll,
      reverse: true,
      center: newer == 0 ? null : _start,
      slivers: [
        if (newer > 0)
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            sliver: SliverList.builder(itemCount: newer, itemBuilder: (_, i) => item(newer - 1 - i)),
          ),
        SliverPadding(
          key: _start,
          padding: EdgeInsets.fromLTRB(12, 12, 12, newer == 0 ? 8 : 0),
          sliver: SliverList.builder(itemCount: messages.length + 1 - newer, itemBuilder: (_, i) => item(newer + i)),
        ),
      ],
    );
  }

  Future<void> _call(bool video) async {
    final err = _g == null
        ? await rtc.startCall(widget.cid, video: video)
        : await rtc.startGroupCall(widget.cid, video: video);
    if (err != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(err)));
    }
  }

  Future<void> _reconnect(String name) async {
    final share = await showModalBottomSheet<bool>(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 20),
          children: [
            Text('Connect across networks', style: Theme.of(ctx).textTheme.titleLarge),
            const SizedBox(height: 12),
            Text(
              'Send $name a private connection link using another app. It shares your current '
              'network addresses with $name and expires in 10 minutes.',
            ),
            const SizedBox(height: 12),
            Text(
              'Keep Skibo open on both phones. Ask $name to open the link or paste it under Add contact. '
              'If both networks changed, exchange links in both directions. '
              'Some networks still block direct connections.',
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              onPressed: () => Navigator.pop(ctx, true),
              icon: const Icon(Icons.ios_share),
              label: const Text('Share connection link'),
            ),
            TextButton.icon(
              onPressed: () => Navigator.pop(ctx, false),
              icon: const Icon(Icons.copy),
              label: const Text('Copy connection link'),
            ),
          ],
        ),
      ),
    );
    if (share == null || !mounted || !node.contacts.containsKey(widget.cid)) return;
    try {
      final link = await node.connectionLink(widget.cid);
      if (!mounted) return;
      rtc.retry(widget.cid);
      if (share) {
        await widget.app.native.share(link);
      } else {
        await Clipboard.setData(ClipboardData(text: link));
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Connection link copied')));
        }
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('Could not create a connection link. Try again.')));
      }
    }
  }

  void _contact() => Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) => ContactScreen(app: widget.app, cid: widget.cid),
    ),
  );

  void _group() => Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) => GroupScreen(app: widget.app, gid: widget.cid),
    ),
  );

  Future<void> _menu(String pick, String name) async {
    switch (pick) {
      case 'group':
        _group();
      case 'leave':
        await leaveGroup(context, widget.app, widget.cid);
      case 'delete-group':
        final nav = Navigator.of(context);
        if (await deleteGroup(context, widget.app, widget.cid) && mounted) nav.pop();
      case 'view':
        _contact();
      case 'search':
        _openSearch();
      case 'clear':
        await _clear(name);
      case 'link':
        await _reconnect(name);
      case 'block':
        await confirmBlock(context, widget.app, widget.cid);
      case 'unblock':
        await widget.app.setBlocked(widget.cid, false);
      case 'delete':
        if (await confirmDelete(context, widget.app, widget.cid) && mounted) Navigator.of(context).pop();
    }
  }

  /// Empties the chat on this phone, after asking.
  Future<void> _clear(String name) async {
    final waiting = _msgs.any((m) => m.out && m.kind == 'text' && m.st == 'pending');
    final sure = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Clear this conversation?'),
        content: Text(
          'This deletes all messages, photos and files in it from this phone. It cannot be undone. '
          '${_g == null ? '$name keeps theirs and is not told.' : 'The others keep theirs and are not told.'}\n\n'
          'What Skibo saved in your phone’s own folders stays there.'
          '${waiting ? ' Messages that are not delivered yet are still sent.' : ''}',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Clear'),
          ),
        ],
      ),
    );
    if (sure == true) await node.clearChat(widget.cid);
  }

  AppBar _groupBar(Group g, ColorScheme cs) {
    final names = [for (final m in g.members) m.id == node.me!.id ? 'You' : node.nameIn(g, m.id)];
    final under = switch (g.standing) {
      Standing.member =>
        names.length == 1 ? 'Only you' : (names..sort((a, b) => a == 'You' ? 1 : (b == 'You' ? -1 : 0))).join(', '),
      Standing.removed => 'You were removed',
      Standing.left => 'You left',
      _ => membersText(g.size),
    };
    return AppBar(
      titleSpacing: 0,
      title: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: _group,
        child: Row(
          children: [
            Avatar(name: g.name, seed: g.id, size: 38, group: true, photo: node.photos[g.id]),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    g.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                  ),
                  Text(
                    under,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [
        // Someone wants to join, and I decide.
        if (node.isAdmin(g) && g.requests.isNotEmpty)
          IconButton(
            tooltip: g.requests.length == 1 ? '1 person wants to join' : '${g.requests.length} people want to join',
            icon: Badge(label: Text('${g.requests.length}'), child: const Icon(Icons.person_add_alt_1)),
            onPressed: _group,
          ),
        // Grey while nobody can be reached.
        if (g.active) ...[
          IconButton(
            icon: const Icon(Icons.call_outlined),
            tooltip: 'Voice call',
            onPressed: rtc.canCallGroup(g.id) ? () => _call(false) : null,
          ),
          IconButton(
            icon: const Icon(Icons.videocam_outlined),
            tooltip: 'Video call',
            onPressed: rtc.canCallGroup(g.id) ? () => _call(true) : null,
          ),
        ],
        PopupMenuButton<String>(
          tooltip: 'More',
          onSelected: (v) => _menu(v, g.name),
          itemBuilder: (_) => [
            const PopupMenuItem(value: 'group', child: Text('Group info')),
            const PopupMenuItem(value: 'search', child: Text('Search')),
            PopupMenuItem(value: 'clear', enabled: _msgs.isNotEmpty, child: const Text('Clear conversation')),
            g.active
                ? const PopupMenuItem(value: 'leave', child: Text('Leave group'))
                : const PopupMenuItem(value: 'delete-group', child: Text('Delete group')),
          ],
        ),
      ],
    );
  }

  Widget _groupScreen(Group g, List<Msg> messages, ColorScheme cs) => Scaffold(
    appBar: _searching ? _searchBar(cs) : _groupBar(g, cs),
    body: Stack(
      children: [
        const Positioned.fill(child: ChatBackdrop()),
        Column(
          children: [
            if (const {Standing.invited, Standing.asked, Standing.denied}.contains(g.standing))
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
                child: JoinCard(app: widget.app, g: g),
              ),
            if (rtc.inGroupCall(g.id) case final there when there.isNotEmpty && g.active)
              _Going(
                names: [for (final id in there) node.nameIn(g, id)],
                video: rtc.groupCallHasVideo(g.id),
                onJoin: rtc.call.value == null ? () => _call(false) : null,
              ),
            NowPlaying(audio: _audio, name: (m) => _author(m.by)),
            Expanded(
              child: _messagesArea(
                _list(messages, name: g.name, open: g.active, canCall: g.active && rtc.canCallGroup(g.id)),
              ),
            ),
            if (_searching)
              const SafeArea(top: false, child: SizedBox.shrink())
            else if (g.active)
              _composer(cs)
            else if (g.standing == Standing.removed || g.standing == Standing.left)
              SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 14, 20, 16),
                  child: Text(
                    g.standing == Standing.removed
                        ? 'You were removed from this group. You can’t write here any more.'
                        : 'You left this group. You can’t write here any more.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: cs.onSurfaceVariant),
                  ),
                ),
              )
            else
              const SafeArea(top: false, child: SizedBox.shrink()),
          ],
        ),
      ],
    ),
  );

  /// The list, with the way back to the newest on top of it.
  Widget _messagesArea(Widget list) => Stack(
    children: [
      Positioned.fill(child: list),
      Positioned(
        right: 12,
        bottom: 10,
        child: _Newest(shown: _up, missed: _missed, onTap: _toNewest),
      ),
    ],
  );

  /// Where the next message is written.
  Widget _composer(ColorScheme cs) => SafeArea(
    top: false,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 8, 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_reply case final reply?)
            Padding(
              padding: const EdgeInsets.only(bottom: 6, right: 4),
              child: _ReplyBar(
                reply: reply,
                name: _author(reply.by),
                seed: _g?.at(reply.by),
                onClose: () => setState(() => _reply = null),
              ),
            ),
          if (_draft case final draft?)
            Padding(
              padding: const EdgeInsets.only(bottom: 6, right: 4),
              child: DraftPreview(
                draft: draft,
                open: _busy || draft.kind == MediaKind.file
                    ? null
                    : () => viewMedia(
                        context,
                        widget.app,
                        draft.kind,
                        draft.bytes,
                        _text.text.trim(),
                        handle: draft.handle,
                      ),
                remove: _busy
                    ? null
                    : () {
                        draft.discard(widget.app);
                        setState(() => _draft = null);
                      },
              ),
            ),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _text,
                  focusNode: _focus,
                  minLines: 1,
                  maxLines: _draft == null ? 5 : 3,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: InputDecoration(
                    hintText: _draft == null ? 'Message' : 'Add a caption',
                    prefixIcon: IconButton(
                      icon: const Icon(Icons.add_circle_outline_rounded),
                      color: cs.primary,
                      tooltip: 'Attach media',
                      onPressed: _busy ? null : _attach,
                    ),
                    contentPadding: const EdgeInsets.fromLTRB(0, 12, 16, 12),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              // Records while nothing is written, sends once something is.
              Builder(
                builder: (context) {
                  final send = _typed || _draft != null;
                  return IconButton.filled(
                    icon: _busy
                        ? SizedBox.square(
                            dimension: 20,
                            child: CircularProgressIndicator(strokeWidth: 2, color: cs.primary),
                          )
                        : AnimatedSwitcher(
                            duration: const Duration(milliseconds: 160),
                            transitionBuilder: (child, a) => ScaleTransition(scale: a, child: child),
                            child: Icon(send ? Icons.send_rounded : Icons.mic_rounded, key: ValueKey(send)),
                          ),
                    onPressed: _busy ? null : (send ? _send : () => _attach(voice: true)),
                    tooltip: send ? 'Send' : 'Record a voice note',
                  );
                },
              ),
            ],
          ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final preparing = node.preparing(widget.cid);
    final messages = [..._msgs, ...preparing];
    if (node.contacts[widget.cid] == null && _g == null) return const Scaffold();
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: Listenable.merge([rtc, widget.app]),
      builder: (context, _) {
        if (_g case final g?) {
          return PopScope(
            canPop: !_searching,
            onPopInvokedWithResult: (left, _) => left ? null : _closeSearch(),
            child: _groupScreen(g, messages, cs),
          );
        }
        final c = node.contacts[widget.cid];
        if (c == null) return const Scaffold();
        final st = rtc.status(widget.cid);
        final online = st.phase == LinkPhase.active;
        final screen = Scaffold(
          appBar: _searching
              ? _searchBar(cs)
              : AppBar(
                  titleSpacing: 0,
                  title: InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: _contact,
                    child: Row(
                      children: [
                        Avatar(name: c.name, seed: c.id, size: 38, online: online, photo: node.photos[c.id]),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              NameLine(
                                c: c,
                                style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                              ),
                              LinkLine(app: widget.app, c: c, size: 13, short: true),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  actions: [
                    // Grey while no call can get through.
                    if (!c.blocked) ...[
                      IconButton(
                        icon: const Icon(Icons.call_outlined),
                        tooltip: 'Voice call',
                        onPressed: st.canCall ? () => _call(false) : null,
                      ),
                      IconButton(
                        icon: const Icon(Icons.videocam_outlined),
                        tooltip: 'Video call',
                        onPressed: st.canCall ? () => _call(true) : null,
                      ),
                    ],
                    PopupMenuButton<String>(
                      tooltip: 'More',
                      onSelected: (v) => _menu(v, c.name),
                      itemBuilder: (_) => [
                        const PopupMenuItem(value: 'view', child: Text('View contact')),
                        const PopupMenuItem(value: 'search', child: Text('Search')),
                        PopupMenuItem(
                          value: 'clear',
                          enabled: _msgs.isNotEmpty,
                          child: const Text('Clear conversation'),
                        ),
                        if (!online && !c.blocked)
                          const PopupMenuItem(value: 'link', child: Text('Share connection link')),
                        PopupMenuItem(
                          value: c.blocked ? 'unblock' : 'block',
                          child: Text(c.blocked ? 'Unblock' : 'Block'),
                        ),
                        const PopupMenuItem(value: 'delete', child: Text('Delete contact')),
                      ],
                    ),
                  ],
                ),
          body: Stack(
            children: [
              const Positioned.fill(child: ChatBackdrop()),
              Column(
                children: [
                  if (!c.known && !c.blocked)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
                      child: RequestCard(app: widget.app, cid: c.id),
                    ),
                  if (widget.app.ipv6Lost && !online && !c.blocked)
                    MaterialBanner(
                      leading: Icon(Icons.wifi_off, color: cs.tertiary),
                      content: const Text(
                        'Android switched off IPv6 on this Wi-Fi after a hiccup in the router. '
                        'Until it’s back, phones on other networks are harder to reach. '
                        'Turn Wi-Fi off and on to fix it.',
                      ),
                      actions: [TextButton(onPressed: widget.app.openWifi, child: const Text('Open Wi-Fi'))],
                    )
                  else if (st.nextTry != null && !c.blocked)
                    _NoCalls(status: st, onTry: () => rtc.retry(widget.cid)),
                  NowPlaying(audio: _audio, name: (_) => c.name),
                  Expanded(
                    child: _messagesArea(
                      _list(messages, name: c.name, open: !c.blocked, canCall: st.canCall && !c.blocked),
                    ),
                  ),
                  if (_searching)
                    const SafeArea(top: false, child: SizedBox.shrink())
                  else if (c.blocked)
                    SafeArea(
                      top: false,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 8, 12, 12),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                'You blocked ${c.name}. Nothing from them reaches you.',
                                style: TextStyle(color: cs.onSurfaceVariant),
                              ),
                            ),
                            TextButton(
                              onPressed: () => widget.app.setBlocked(c.id, false),
                              child: const Text('Unblock'),
                            ),
                          ],
                        ),
                      ),
                    )
                  else
                    _composer(cs),
                ],
              ),
            ],
          ),
        );
        // Back closes the search first.
        return PopScope(
          canPop: !_searching,
          onPopInvokedWithResult: (left, _) => left ? null : _closeSearch(),
          child: screen,
        );
      },
    );
  }
}

/// [text] with every place that has [find] marked, as with a highlighter.
TextSpan _marked(String text, String find) {
  final places = placesOf(find, text);
  if (places.isEmpty) return TextSpan(text: text);
  const mark = TextStyle(backgroundColor: Color(0xFFFFD54F), color: Color(0xFF1B1B1B));
  var from = 0;
  return TextSpan(
    children: [
      for (final (start, end) in places) ...[
        if (start > from) TextSpan(text: text.substring(from, start)),
        TextSpan(text: text.substring(start, from = end), style: mark),
      ],
      if (from < text.length) TextSpan(text: text.substring(from)),
    ],
  );
}

/// A call of the group is going on, and I am not in it.
class _Going extends StatelessWidget {
  final List<String> names;
  final bool video;

  /// Comes in with sound only: whoever wants to be seen turns the camera on.
  final VoidCallback? onJoin;
  const _Going({required this.names, required this.video, required this.onJoin});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      child: Material(
        color: cs.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(16),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
          child: Row(
            children: [
              Icon(video ? Icons.videocam : Icons.call, size: 20, color: kAccept),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${video ? 'Video' : 'Voice'} call going on',
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    Text(
                      names.join(', '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size(64, 40)),
                onPressed: onJoin,
                child: const Text('Join'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Something that happened in the group: who joined, who left.
class _News extends StatelessWidget {
  final String text;
  const _News({required this.text});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Container(
        margin: const EdgeInsets.only(top: 6, bottom: 2),
        constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * .8),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(color: cs.surfaceContainer, borderRadius: BorderRadius.circular(12)),
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
        ),
      ),
    );
  }
}

/// No link right now: why the call buttons are grey, when Skibo tries again,
/// and a button to try at once.
class _NoCalls extends StatelessWidget {
  final LinkStatus status;
  final VoidCallback onTry;
  const _NoCalls({required this.status, required this.onTry});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final messages = status.phase == LinkPhase.messagesOnly;
    return Material(
      color: cs.surfaceContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 4, 0),
        child: Row(
          children: [
            Icon(Icons.phone_disabled_outlined, size: 18, color: cs.onSurfaceVariant),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                '${messages ? 'Calls need a connection.' : 'Not reachable now.'} ${nextTryText(status.nextTry)}.',
                style: TextStyle(fontSize: 13.5, color: cs.onSurfaceVariant),
              ),
            ),
            TextButton(onPressed: onTry, child: const Text('Try now')),
          ],
        ),
      ),
    );
  }
}

class _Bubble extends StatelessWidget {
  final AppState app;
  final String cid;
  final Msg m;
  final ChatAudio audio;
  final bool first;

  /// Whose message this one answers, if it was not mine.
  final String name;

  /// The group it is in, and who wrote it, where their name goes above it.
  final Group? group;
  final String? author;

  /// Answers this message; null where it cannot be answered.
  final VoidCallback? onReply;

  /// The message this one answers, if it is still here, and a jump to it.
  final Msg? original;
  final VoidCallback? onQuote;

  /// What is searched for, [fold]ed: marked in the text.
  final String find;
  const _Bubble({
    required this.app,
    required this.cid,
    required this.m,
    required this.audio,
    this.first = true,
    this.name = '',
    this.group,
    this.author,
    this.onReply,
    this.original,
    this.onQuote,
    this.find = '',
  });

  @override
  Widget build(BuildContext context) {
    final out = m.out;
    final (mineBg, mineFg) = mineColors(context);
    final (theirBg, theirFg) = theirColors(context);
    final bg = out ? mineBg : theirBg;
    final fg = out ? mineFg : theirFg;
    final (icon, label) = switch (m.st) {
      'preparing' => (Icons.schedule, 'Preparing attachment'),
      'pending' => (Icons.schedule, 'Waiting to send'),
      'sent' => (Icons.done, m.media == null || group != null ? 'Sent' : 'Attachment pending'),
      'cancelled' => (Icons.block_outlined, 'Unsent'),
      'unavailable' => (Icons.link_off, 'Unavailable'),
      'seen' => (Icons.done_all, 'Seen'),
      _ => (Icons.done_all, 'Delivered'),
    };
    final time = clock(context, m.ts);
    final metaStyle = DefaultTextStyle.of(context).style
        .merge(TextStyle(color: fg.withValues(alpha: 0.7), fontSize: 11));
    final meta = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(time, style: metaStyle),
        if (out) ...[
          const SizedBox(width: 4),
          Icon(
            icon,
            size: 15,
            semanticLabel: label,
            color: tickColor(context, seen: m.st == 'seen'),
          ),
        ],
      ],
    );
    // The time sits at the end of the last line when it fits there, and on a
    // line of its own when it does not: the text keeps room for it at its end.
    final painter = TextPainter(
      text: TextSpan(text: time, style: metaStyle),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final room = painter.width + (out ? 19 : 0) + 10;
    painter.dispose();
    Widget withTime(String text) => Stack(
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 2),
          child: Text.rich(
            TextSpan(
              children: [
                _marked(text, find),
                WidgetSpan(child: SizedBox(width: room, height: 12)),
              ],
            ),
            style: TextStyle(color: fg, fontSize: 16, height: 1.3),
            textWidthBasis: TextWidthBasis.longestLine,
          ),
        ),
        Positioned(right: 0, bottom: 0, child: meta),
      ],
    );
    final caption = m.media != null && m.text.isNotEmpty && m.st != 'cancelled' ? m.text : '';
    final tile = ChatAttachment.tile(m);
    // A voice note, audio or file without a caption keeps the time on its last line.
    final inline = ChatAttachment.row(m) && caption.isEmpty;
    // On a photo or video without a caption, the time sits on the picture.
    final corner = Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(color: Colors.black.withValues(alpha: .45), borderRadius: BorderRadius.circular(10)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(time, style: const TextStyle(color: Colors.white, fontSize: 11)),
          if (out) ...[
            const SizedBox(width: 3),
            Icon(
              icon,
              size: 15,
              semanticLabel: label,
              color: m.st == 'seen' ? const Color(0xFF45C4FF) : Colors.white.withValues(alpha: .85),
            ),
          ],
        ],
      ),
    );
    final attachment = m.media == null
        ? null
        : ChatAttachment(
            key: ValueKey(m.id),
            app: app,
            cid: cid,
            message: m,
            color: fg,
            audio: audio,
            corner: tile && caption.isEmpty ? corner : null,
            meta: inline ? meta : null,
            metaRoom: room,
          );
    final ref = m.st == 'cancelled' ? null : m.reply;
    final quote = ref == null
        ? null
        : _Quote(
            reply: ref,
            original: original,
            name: name,
            seed: group?.at(original?.by ?? ref.by),
            color: fg,
            onTap: onQuote,
          );
    final by = author == null
        ? null
        : Text(
            app.node.nameIn(group!, author),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: nameColor(context, author!), fontSize: 13, fontWeight: FontWeight.w700),
          );
    const r = Radius.circular(18), tail = Radius.circular(5);
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.only(
        topLeft: out || first ? r : tail,
        topRight: !out || first ? r : tail,
        bottomLeft: out ? r : tail,
        bottomRight: out ? tail : r,
      ),
    );
    return Align(
      alignment: out ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.78),
        child: Padding(
          padding: EdgeInsets.only(top: first ? 8 : 2),
          child: _Swipe(
            onReply: onReply,
            child: MergeSemantics(
              child: Material(
                color: bg,
                shape: shape,
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onLongPress: () => _actions(context, label),
                  child: attachment == null
                      ? quote == null && by == null
                            ? Padding(padding: const EdgeInsets.fromLTRB(12, 7, 10, 6), child: withTime(m.text))
                            // As wide as the quote or the text, whichever is wider.
                            : IntrinsicWidth(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    if (by != null)
                                      Padding(padding: const EdgeInsets.fromLTRB(12, 6, 10, 0), child: by),
                                    if (quote != null)
                                      Padding(padding: const EdgeInsets.fromLTRB(4, 4, 4, 0), child: quote),
                                    Padding(
                                      padding: EdgeInsets.fromLTRB(12, quote == null ? 1 : 5, 10, 6),
                                      child: withTime(m.text),
                                    ),
                                  ],
                                ),
                              )
                      : tile
                      // A photo or video fills the bubble, with a thin edge.
                      ? Padding(
                          padding: const EdgeInsets.all(3),
                          child: SizedBox(
                            width: ChatAttachment.width(context),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                if (by != null) Padding(padding: const EdgeInsets.fromLTRB(9, 3, 7, 4), child: by),
                                if (quote != null) Padding(padding: const EdgeInsets.only(bottom: 3), child: quote),
                                attachment,
                                if (caption.isNotEmpty)
                                  Padding(padding: const EdgeInsets.fromLTRB(9, 6, 7, 3), child: withTime(caption)),
                              ],
                            ),
                          ),
                        )
                      : Padding(
                          padding: EdgeInsets.fromLTRB(8, inline ? 6 : 8, 10, 6),
                          child: SizedBox(
                            width: m.st == 'cancelled' ? null : ChatAttachment.width(context),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (by != null) Padding(padding: const EdgeInsets.fromLTRB(4, 0, 0, 4), child: by),
                                if (quote != null)
                                  Padding(
                                    padding: const EdgeInsets.only(bottom: 8),
                                    child: SizedBox(width: double.infinity, child: quote),
                                  ),
                                attachment,
                                if (caption.isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.fromLTRB(4, 6, 0, 0),
                                    child: Text.rich(
                                      _marked(caption, find),
                                      style: TextStyle(color: fg, fontSize: 16, height: 1.3),
                                    ),
                                  ),
                                if (!inline) ...[
                                  const SizedBox(height: 2),
                                  Align(alignment: Alignment.centerRight, child: meta),
                                ],
                              ],
                            ),
                          ),
                        ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _confirmDelete(BuildContext context) async {
    final forAll = m.out && (group?.active ?? true);
    final everyone = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(m.media == null ? 'Delete message?' : 'Delete attachment?'),
        content: Text(
          [
            if (m.complete && m.media != null || group != null && m.canUnsend)
              'Skibo will try to remove its saved file.',
            if (m.canUnsend && forAll)
              group == null
                  ? 'Delete for me lets the transfer continue.'
                  : 'After Delete for me, members can still download it.',
            if (forAll)
              'Deletion for everyone isn’t guaranteed. Saved, moved or forwarded copies may remain.'
            else if (m.media == null || !m.complete)
              'This removes your copy only.',
          ].join(' '),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Delete for me')),
          if (forAll)
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text('Delete for everyone', style: TextStyle(color: Theme.of(ctx).colorScheme.error)),
            ),
        ],
      ),
    );
    if (everyone == null) return;
    String? error;
    try {
      if (!await app.node.deleteMessage(cid, m, everyone: everyone)) {
        error = 'This message can no longer be deleted. The limit is 10 minutes.';
      }
    } catch (_) {
      error = 'Couldn’t finish deleting. Please try again.';
    }
    if (error != null && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error)));
    }
  }

  /// Who read it, who has it, and who does not yet.
  List<Widget> _reached(Group g) {
    String names(Iterable<int> who) => [for (final p in who) app.node.nameIn(g, g.at(p))].join(', ');
    final seen = m.to.where(m.saw.contains), got = m.to.where((p) => m.got.contains(p) && !m.saw.contains(p));
    final waiting = m.to.where((p) => !m.got.contains(p) && g.has(g.at(p) ?? ''));
    return [
      for (final (icon, title, who) in [
        (Icons.visibility_outlined, 'Seen by', seen),
        (Icons.done_all, 'Delivered to', got),
        (Icons.schedule, 'Waiting for', waiting),
      ])
        if (who.isNotEmpty) ListTile(leading: Icon(icon), title: Text(title), subtitle: Text(names(who))),
    ];
  }

  Future<void> _actions(BuildContext context, String status) async {
    final pick = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            if (onReply != null)
              ListTile(
                leading: const Icon(Icons.reply_rounded),
                title: const Text('Reply'),
                onTap: () => Navigator.pop(ctx, 'reply'),
              ),
            if (m.text.isNotEmpty && m.st != 'cancelled')
              ListTile(
                leading: const Icon(Icons.copy_outlined),
                title: Text(m.media == null ? 'Copy text' : 'Copy caption'),
                onTap: () => Navigator.pop(ctx, 'copy'),
              ),
            if (m.canDelete)
              ListTile(
                leading: Icon(Icons.delete_outline, color: Theme.of(ctx).colorScheme.error),
                title: const Text('Delete'),
                onTap: () => Navigator.pop(ctx, 'delete'),
              ),
            ListTile(
              leading: Icon(m.out ? Icons.info_outline : Icons.schedule),
              title: Text(m.out ? status : 'Received'),
              subtitle: Text('${day(m.ts)}, ${clock(ctx, m.ts)}'),
              enabled: false,
            ),
            if (group case final g? when m.out) ..._reached(g),
          ],
        ),
      ),
    );
    if (pick == 'delete' && context.mounted) return _confirmDelete(context);
    if (pick == 'reply' && m.st != 'deleted') onReply?.call();
    if (m.st == 'deleted') return;
    if (pick != 'copy') return;
    await Clipboard.setData(ClipboardData(text: m.text));
    if (context.mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('Copied')));
    }
  }
}

class _Day extends StatelessWidget {
  final int ts;
  const _Day({required this.ts});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Container(
        margin: const EdgeInsets.only(top: 16, bottom: 6),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(color: cs.surfaceContainer, borderRadius: BorderRadius.circular(12)),
        child: Text(
          day(ts),
          style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant),
        ),
      ),
    );
  }
}

/// The top of every chat: where these messages go, and where they do not.
class _Privacy extends StatelessWidget {
  /// Null: a group.
  final String? name;
  const _Privacy({required this.name});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Container(
        constraints: const BoxConstraints(maxWidth: 320),
        margin: const EdgeInsets.only(top: 8, bottom: 4),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(color: cs.surfaceContainer, borderRadius: BorderRadius.circular(14)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.lock_outline, size: 16, color: cs.primary),
            const SizedBox(width: 10),
            Flexible(
              child: Text(
                name == null
                    ? 'Messages are end-to-end encrypted: only the members of this group can read them. '
                          'There is no Skibo server.'
                    : 'Messages and calls are end-to-end encrypted: only you and $name can read or hear them. '
                          'There is no Skibo server.',
                style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant, height: 1.35),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A call in the chat, on the side of whoever made it: how it went, how long
/// it lasted, and a tap to call again.
class CallBubble extends StatelessWidget {
  final Msg m;
  final VoidCallback? onCall;

  /// Who called the group.
  final String? from;
  const CallBubble({super.key, required this.m, this.onCall, this.from});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final out = m.out;
    final (mineBg, mineFg) = mineColors(context);
    final (theirBg, theirFg) = theirColors(context);
    final bg = out ? mineBg : theirBg;
    final fg = out ? mineFg : theirFg;
    final missed = !out && (m.result == CallResult.missed || m.result == CallResult.silenced);
    final (arrow, arrowColor) = callLook(context, m);
    final kind = m.video ? 'video call' : 'voice call';
    final title = missed
        ? (m.result == CallResult.silenced ? 'Silenced $kind' : 'Missed $kind')
        : (m.video ? 'Video call' : 'Voice call');
    final who = from == null ? '' : '$from · ';
    final detail = missed && m.result == CallResult.missed
        ? (onCall == null ? 'Call back once connected' : 'Tap to call back')
        // The title says it was silenced already.
        : m.result == CallResult.silenced
        ? 'Not in your contacts'
        : callOutcome(m);
    final time = Text(clock(context, m.ts), style: TextStyle(color: fg.withValues(alpha: 0.6), fontSize: 11));
    const r = Radius.circular(18), tail = Radius.circular(5);
    return Align(
      alignment: out ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.78),
        child: Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Material(
            color: bg,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.only(
                topLeft: r,
                topRight: r,
                bottomLeft: out ? r : tail,
                bottomRight: out ? tail : r,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onCall,
              child: Semantics(
                button: onCall != null,
                hint: onCall == null ? null : 'Call again',
                // Every call the same size, whatever happened: one line each, and the time
                // beside the title so the second line has the whole width.
                child: Container(
                  width: ChatAttachment.width(context),
                  padding: const EdgeInsets.fromLTRB(10, 10, 12, 10),
                  child: Row(
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: (missed ? cs.error : fg).withValues(alpha: missed ? 0.14 : 0.08),
                        ),
                        child: Icon(m.video ? Icons.videocam : Icons.call, size: 20, color: missed ? cs.error : fg),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.baseline,
                              textBaseline: TextBaseline.alphabetic,
                              children: [
                                Expanded(
                                  child: Text(
                                    title,
                                    maxLines: 1,
                                    softWrap: false,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: missed ? cs.error : fg,
                                      fontWeight: FontWeight.w600,
                                      fontSize: 15,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                time,
                              ],
                            ),
                            const SizedBox(height: 2),
                            Row(
                              children: [
                                Icon(arrow, size: 14, color: out ? fg.withValues(alpha: 0.7) : arrowColor),
                                const SizedBox(width: 4),
                                Expanded(
                                  child: Text(
                                    '$who$detail',
                                    maxLines: 1,
                                    softWrap: false,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(color: fg.withValues(alpha: 0.75), fontSize: 13),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Drag a bubble to the right to answer it. It comes back by itself; past
/// [_trigger] the phone ticks, and letting go then starts the reply.
class _Swipe extends StatefulWidget {
  final VoidCallback? onReply;
  final Widget child;
  const _Swipe({required this.onReply, required this.child});

  @override
  State<_Swipe> createState() => _SwipeState();
}

class _SwipeState extends State<_Swipe> with SingleTickerProviderStateMixin {
  static const _reach = 72.0, _trigger = 52.0;
  late final AnimationController _back = AnimationController(vsync: this, duration: const Duration(milliseconds: 200))
    ..addListener(() => setState(() => _dx = _from * (1 - Curves.easeOutCubic.transform(_back.value))));
  double _dx = 0, _from = 0;
  bool _armed = false;

  @override
  void dispose() {
    _back.dispose();
    super.dispose();
  }

  void _move(DragUpdateDetails d) {
    _back.stop();
    // Harder to pull the further it goes.
    final pull = d.delta.dx * (1 - (_dx / _reach) * .6);
    setState(() => _dx = (_dx + pull).clamp(0.0, _reach));
    final armed = _dx >= _trigger;
    if (armed && !_armed) HapticFeedback.selectionClick();
    _armed = armed;
  }

  void _let() {
    if (_armed) widget.onReply?.call();
    _armed = false;
    _from = _dx;
    if (_dx > 0) _back.forward(from: 0);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.onReply == null) return widget.child;
    final cs = Theme.of(context).colorScheme;
    final shown = (_dx / _trigger).clamp(0.0, 1.0);
    return GestureDetector(
      onHorizontalDragUpdate: _move,
      onHorizontalDragEnd: (_) => _let(),
      onHorizontalDragCancel: _let,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          if (_dx > 0)
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              child: Center(
                child: Opacity(
                  opacity: shown,
                  child: Transform.scale(
                    scale: .6 + .4 * shown,
                    child: Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: _armed ? cs.primary : cs.surfaceContainerHighest,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(Icons.reply_rounded, size: 20, color: _armed ? cs.onPrimary : cs.onSurfaceVariant),
                    ),
                  ),
                ),
              ),
            ),
          Transform.translate(offset: Offset(_dx, 0), child: widget.child),
        ],
      ),
    );
  }
}

/// Who wrote a quoted message, and the colour that marks them.
/// In a group ([seed]: who it is), that is the colour of their name.
(String, Color) _quoted(BuildContext context, bool mine, String name, String? seed) {
  final cs = Theme.of(context).colorScheme;
  return mine ? ('You', cs.primary) : (name, seed == null ? cs.tertiary : nameColor(context, seed));
}

/// The message a reply answers, at the top of its bubble. A tap goes to it.
class _Quote extends StatelessWidget {
  final ReplyRef reply;
  final Msg? original;
  final String name;

  /// In a group: who wrote the original.
  final String? seed;
  final Color color;
  final VoidCallback? onTap;
  const _Quote({
    required this.reply,
    required this.original,
    required this.name,
    required this.color,
    this.seed,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    // This phone's own copy when it has one: it says if it was unsent since.
    final o = original;
    final (who, accent) = _quoted(context, o?.out ?? reply.mine, name, seed);
    final text = o == null ? reply.text : ReplyRef.to(o).text;
    final kind = o == null ? reply.kind : o.media?.kind;
    return Semantics(
      button: onTap != null,
      label: 'Reply to $who',
      child: Material(
        color: color.withValues(alpha: .07),
        borderRadius: BorderRadius.circular(10),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(width: 4, color: accent),
                Flexible(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(8, 5, 10, 6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          who,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: accent, fontWeight: FontWeight.w700, fontSize: 13),
                        ),
                        const SizedBox(height: 1),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (kind != null) ...[
                              Icon(mediaIcon(kind), size: 15, color: color.withValues(alpha: .6)),
                              const SizedBox(width: 4),
                            ],
                            Flexible(
                              child: Text(
                                text.isEmpty ? (kind?.label ?? '') : text,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: color.withValues(alpha: .78), fontSize: 14, height: 1.25),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Above the box: what the next message answers, with a way out.
class _ReplyBar extends StatelessWidget {
  final ReplyRef reply;
  final String name;

  /// In a group: who wrote it.
  final String? seed;
  final VoidCallback onClose;
  const _ReplyBar({required this.reply, required this.name, required this.onClose, this.seed});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final (_, accent) = _quoted(context, reply.mine, name, seed);
    return Material(
      color: cs.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(width: 4, color: accent),
            const SizedBox(width: 12),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      reply.mine ? 'Replying to yourself' : 'Replying to $name',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: accent, fontWeight: FontWeight.w700, fontSize: 13),
                    ),
                    const SizedBox(height: 2),
                    Row(
                      children: [
                        if (reply.kind case final kind?) ...[
                          Icon(mediaIcon(kind), size: 15, color: cs.onSurfaceVariant),
                          const SizedBox(width: 4),
                        ],
                        Expanded(
                          child: Text(
                            reply.text.isEmpty ? (reply.kind?.label ?? '') : reply.text,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: cs.onSurfaceVariant, fontSize: 14),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            IconButton(icon: const Icon(Icons.close_rounded, size: 20), tooltip: 'Cancel reply', onPressed: onClose),
          ],
        ),
      ),
    );
  }
}

/// Scrolled up: back to the newest message, with how many came in meanwhile.
class _Newest extends StatelessWidget {
  final bool shown;
  final int missed;
  final VoidCallback onTap;
  const _Newest({required this.shown, required this.missed, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 160),
      transitionBuilder: (child, a) => FadeTransition(
        opacity: a,
        child: ScaleTransition(scale: Tween(begin: .8, end: 1.0).animate(a), child: child),
      ),
      child: !shown
          ? const SizedBox.shrink()
          : Badge(
              isLabelVisible: missed > 0,
              label: Text(missed > 99 ? '99+' : '$missed'),
              backgroundColor: cs.primary,
              textColor: cs.onPrimary,
              offset: const Offset(-2, -4),
              child: Material(
                color: theirColors(context).$1,
                shape: const CircleBorder(),
                elevation: 3,
                shadowColor: Colors.black54,
                child: IconButton(
                  tooltip: missed > 0 ? 'Jump to newest, $missed new' : 'Jump to newest',
                  icon: Icon(Icons.keyboard_double_arrow_down_rounded, color: cs.onSurfaceVariant),
                  onPressed: onTap,
                ),
              ),
            ),
    );
  }
}
