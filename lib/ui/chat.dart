import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../core/node.dart';
import '../rtc/rtc.dart';
import 'calls.dart';
import 'chat_media.dart';
import 'media_viewer.dart';
import 'contacts.dart';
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
  MediaDraft? _draft;
  bool _busy = false;
  List<Msg> _msgs = const [];
  StreamSubscription<KEvent>? _sub;
  Timer? _clock;

  SkiboNode get node => widget.app.node;
  Rtc get rtc => widget.app.rtc!;

  @override
  void initState() {
    super.initState();
    node.messages(widget.cid).then((m) => mounted ? setState(() => _msgs = m) : null);
    // Connects, if there is no link yet.
    widget.app.enterChat(widget.cid);
    // "Next try in 2 min" counts down.
    _clock = Timer.periodic(const Duration(seconds: 15), (_) {
      if (mounted && rtc.status(widget.cid).nextTry != null) setState(() {});
    });
    _sub = node.events.listen((e) {
      if (e.cid != widget.cid || !mounted) return;
      if (e.type == 'message' || e.type == 'status' || e.type == 'media-ready' || e.type == 'preparing') {
        setState(() {});
        if (e.type == 'message') widget.app.chatUpdated(widget.cid);
      }
    });
  }

  @override
  void dispose() {
    _draft?.discard(widget.app);
    widget.app.leaveChat(widget.cid);
    _clock?.cancel();
    _sub?.cancel();
    _text.dispose();
    super.dispose();
  }

  Future<void> _attach({bool voice = false}) async {
    if (_busy) return;
    if (!rtc.supportsMedia(widget.cid)) {
      mediaNotice(context, 'Your contact needs to update Skibo to receive media.');
      return;
    }
    try {
      final app = widget.app;
      if (voice) setState(() => _busy = true);
      final pick = voice
          ? await recordVoice(context, app)
          : await chooseMedia(context, app, () => setState(() => _busy = true));
      if (mounted && pick != null && node.contacts[widget.cid]?.blocked == false) {
        _draft?.discard(app);
        setState(() => _draft = pick);
      } else {
        pick?.discard(app);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _send() async {
    final t = _text.text.trim(), draft = _draft;
    if (_busy || (t.isEmpty && draft == null)) return;
    if (draft == null) {
      _text.clear();
      await node.sendText(widget.cid, t);
      return;
    }
    if (t.length > Attachment.maxCaption) {
      mediaNotice(context, 'Use up to ${Attachment.maxCaption} characters for the caption.');
      return;
    }
    if (!rtc.supportsMedia(widget.cid)) {
      mediaNotice(context, 'Your contact needs to update Skibo to receive media.');
      return;
    }
    final app = widget.app, cid = widget.cid;
    _text.clear();
    setState(() => _draft = null);
    try {
      if (draft.bytes != null) {
        await app.node.sendMedia(cid, draft.kind, draft.bytes!, caption: t);
      } else {
        await app.node.sendFile(cid, draft.attachment, app.native.mediaReader(handle: draft.handle), caption: t);
      }
    } catch (_) {
      if (mounted) {
        if (_text.text.isEmpty && _draft == null) _text.text = t;
        mediaNotice(context, 'Couldn’t prepare this attachment. Check free space and choose it again.');
      }
    } finally {
      draft.discard(app);
    }
  }

  Future<void> _call(bool video) async {
    final err = await rtc.startCall(widget.cid, video: video);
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

  Future<void> _menu(String pick, String name) async {
    switch (pick) {
      case 'view':
        _contact();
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

  @override
  Widget build(BuildContext context) {
    final preparing = node.preparing(widget.cid);
    final messages = preparing.isEmpty ? _msgs : [..._msgs, ...preparing];
    if (node.contacts[widget.cid] == null) return const Scaffold();
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: Listenable.merge([rtc, widget.app]),
      builder: (context, _) {
        final c = node.contacts[widget.cid];
        if (c == null) return const Scaffold();
        final st = rtc.status(widget.cid);
        final online = st.phase == LinkPhase.active;
        return Scaffold(
          appBar: AppBar(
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
                        Text(
                          c.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                        ),
                        LinkLine(app: widget.app, c: c, size: 13, narrow: true),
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
                  if (!online && !c.blocked) const PopupMenuItem(value: 'link', child: Text('Share connection link')),
                  PopupMenuItem(value: c.blocked ? 'unblock' : 'block', child: Text(c.blocked ? 'Unblock' : 'Block')),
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
                  Expanded(
                    child: ListView.builder(
                      reverse: true,
                      padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
                      itemCount: messages.length + 1,
                      itemBuilder: (_, i) {
                        if (i == messages.length) return _Privacy(name: c.name);
                        final k = messages.length - 1 - i;
                        final m = messages[k];
                        final prev = k > 0 ? messages[k - 1] : null;
                        final newDay = prev == null || !sameDay(prev.ts, m.ts);
                        // Bubbles from the same side within a few minutes form one group.
                        bool joins(Msg? o) =>
                            o != null &&
                            o.kind == 'text' &&
                            m.kind == 'text' &&
                            o.out == m.out &&
                            sameDay(o.ts, m.ts) &&
                            (o.ts - m.ts).abs() < 5 * 60 * 1000;
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (newDay) _Day(ts: m.ts),
                            m.kind == 'call'
                                ? CallBubble(m: m, onCall: st.canCall && !c.blocked ? () => _call(m.video) : null)
                                : _Bubble(app: widget.app, cid: widget.cid, m: m, first: newDay || !joins(prev)),
                          ],
                        );
                      },
                    ),
                  ),
                  if (c.blocked)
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
                    SafeArea(
                      top: false,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(12, 4, 8, 10),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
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
                                    minLines: 1,
                                    maxLines: _draft == null ? 5 : 3,
                                    textCapitalization: TextCapitalization.sentences,
                                    decoration: InputDecoration(
                                      hintText: _draft == null ? 'Message' : 'Add a caption',
                                      suffixIcon: _draft != null
                                          ? null
                                          : IconButton(
                                              tooltip: 'Record a voice note',
                                              icon: const Icon(Icons.mic_none_rounded),
                                              onPressed: _busy ? null : () => _attach(voice: true),
                                            ),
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
                                IconButton.filled(
                                  icon: _busy
                                      ? SizedBox.square(
                                          dimension: 20,
                                          child: CircularProgressIndicator(strokeWidth: 2, color: cs.primary),
                                        )
                                      : const Icon(Icons.send_rounded),
                                  onPressed: _busy ? null : _send,
                                  tooltip: 'Send',
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        );
      },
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
  final bool first;
  const _Bubble({required this.app, required this.cid, required this.m, this.first = true});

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
      'sent' => (Icons.done, m.media == null ? 'Sent' : 'Attachment pending'),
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
          child: MergeSemantics(
            child: Material(
              color: bg,
              shape: shape,
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onLongPress: () => _actions(context, label),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 7, 10, 6),
                  child: m.media != null
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            ChatAttachment(key: ValueKey(m.id), app: app, cid: cid, message: m, color: fg),
                            if (m.text.isNotEmpty && m.st != 'cancelled')
                              Padding(
                                padding: const EdgeInsets.only(top: 6),
                                child: Text(m.text, style: TextStyle(color: fg, fontSize: 16, height: 1.3)),
                              ),
                            const SizedBox(height: 4),
                            Align(alignment: Alignment.centerRight, child: meta),
                          ],
                        )
                      : Stack(
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(bottom: 2),
                              child: Text.rich(
                                TextSpan(
                                  children: [
                                    TextSpan(text: m.text),
                                    WidgetSpan(child: SizedBox(width: room, height: 12)),
                                  ],
                                ),
                                style: TextStyle(color: fg, fontSize: 16, height: 1.3),
                                textWidthBasis: TextWidthBasis.longestLine,
                              ),
                            ),
                            Positioned(right: 0, bottom: 0, child: meta),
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

  Future<void> _actions(BuildContext context, String status) async {
    final copy = await showModalBottomSheet<bool>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (m.text.isNotEmpty && m.st != 'cancelled')
              ListTile(
                leading: const Icon(Icons.copy_outlined),
                title: Text(m.media == null ? 'Copy text' : 'Copy caption'),
                onTap: () => Navigator.pop(ctx, true),
              ),
            ListTile(
              leading: Icon(m.out ? Icons.info_outline : Icons.schedule),
              title: Text(m.out ? status : 'Received'),
              subtitle: Text('${day(m.ts)}, ${clock(ctx, m.ts)}'),
              enabled: false,
            ),
          ],
        ),
      ),
    );
    if (copy != true) return;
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
  final String name;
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
                'Messages and calls are end-to-end encrypted: only you and $name can read or hear them. '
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
  const CallBubble({super.key, required this.m, this.onCall});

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
    final detail = missed && m.result == CallResult.missed
        ? (onCall == null ? 'Call back once connected' : 'Tap to call back')
        : callOutcome(m);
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
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(10, 10, 12, 8),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.end,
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
                      Flexible(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              title,
                              style: TextStyle(
                                color: missed ? cs.error : fg,
                                fontWeight: FontWeight.w600,
                                fontSize: 15,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(arrow, size: 14, color: out ? fg.withValues(alpha: 0.7) : arrowColor),
                                const SizedBox(width: 4),
                                Flexible(
                                  child: Text(
                                    detail,
                                    style: TextStyle(color: fg.withValues(alpha: 0.75), fontSize: 13),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 14),
                      Text(clock(context, m.ts), style: TextStyle(color: fg.withValues(alpha: 0.6), fontSize: 11)),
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
