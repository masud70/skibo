import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../core/node.dart';
import 'chat.dart';
import 'widgets.dart';

/// Every call, with every contact and group, newest first. Nothing here left the phone:
/// each side keeps its own call history.
class CallsTab extends StatelessWidget {
  final AppState app;
  const CallsTab({super.key, required this.app});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Calls', style: TextStyle(fontWeight: FontWeight.w800))),
        body: ListenableBuilder(
          listenable: Listenable.merge([app, app.changes, app.rtc]),
          builder: (context, _) => FutureBuilder<List<(String, Msg)>>(
            future: app.node.calls(),
            builder: (context, snap) {
              final all = snap.data;
              if (all == null) return const SizedBox.shrink();
              final calls = [
                for (final e in all)
                  if (app.node.contacts[e.$1]?.blocked == false || app.node.groups.containsKey(e.$1)) e,
              ];
              if (calls.isEmpty) return const _NoCalls();
              return ListView.builder(
                padding: const EdgeInsets.only(bottom: 24),
                itemCount: calls.length,
                itemBuilder: (_, i) => _CallTile(app: app, cid: calls[i].$1, m: calls[i].$2),
              );
            },
          ),
        ),
      );
}

/// The icon and colour for a call, by who made it and how it ended.
(IconData, Color) callLook(BuildContext context, Msg m) {
  final cs = Theme.of(context).colorScheme;
  if (!m.out && (m.result == CallResult.missed || m.result == CallResult.silenced)) return (Icons.call_missed, cs.error);
  if (m.out && m.result != CallResult.ok) return (Icons.call_missed_outgoing, cs.onSurfaceVariant);
  return (m.out ? Icons.call_made : Icons.call_received, m.result == CallResult.ok ? kAccept : cs.onSurfaceVariant);
}

/// How a call went, in a few words: 2 min 16 sec, No answer, Missed.
String callOutcome(Msg m) => switch (m.result) {
      CallResult.ok => m.secs > 0 ? Msg.talkTime(m.secs) : (m.out ? 'Outgoing' : 'Incoming'),
      CallResult.missed => m.out ? 'Not answered' : 'Missed',
      CallResult.declined => 'Declined',
      CallResult.cancelled => 'Cancelled',
      CallResult.noAnswer => 'No answer',
      CallResult.busy => 'Busy',
      CallResult.failed => 'Couldn’t connect',
      CallResult.silenced => 'Silenced: not in your contacts',
      _ => '',
    };

class _CallTile extends StatelessWidget {
  final AppState app;
  final String cid;
  final Msg m;
  const _CallTile({required this.app, required this.cid, required this.m});

  @override
  Widget build(BuildContext context) {
    final c = app.node.contacts[cid], g = app.node.groups[cid];
    final name = g?.name ?? c?.name;
    if (name == null) return const SizedBox.shrink();
    final can = g == null ? app.rtc?.status(cid).canCall : app.rtc?.canCallGroup(cid);
    final cs = Theme.of(context).colorScheme;
    final (icon, color) = callLook(context, m);
    final missed = !m.out && m.result == CallResult.missed;
    return ListTile(
      contentPadding: const EdgeInsets.fromLTRB(16, 2, 8, 2),
      leading: Avatar(name: name, seed: cid, group: g != null, photo: app.node.photos[cid], size: 48),
      title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis,
          style: TextStyle(fontWeight: FontWeight.w600, color: missed ? cs.error : null)),
      subtitle: Row(children: [
        Icon(icon, size: 16, color: color),
        const SizedBox(width: 6),
        Flexible(
          child: Text('${when(context, m.ts, withTime: true)} · ${callOutcome(m)}',
              maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
      ]),
      trailing: IconButton(
        tooltip: m.video ? 'Video call $name' : 'Call $name',
        icon: Icon(m.video ? Icons.videocam_outlined : Icons.call_outlined),
        color: cs.primary,
        // Grey while no call can get through.
        onPressed: !(can ?? false)
            ? null
            : () async {
                final err = g == null
                    ? await app.rtc!.startCall(cid, video: m.video)
                    : await app.rtc!.startGroupCall(cid, video: m.video);
                if (err != null && context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(err)));
                }
              },
      ),
      onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => ChatScreen(app: app, cid: cid))),
    );
  }
}

class _NoCalls extends StatelessWidget {
  const _NoCalls();

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.call_outlined, size: 48, color: cs.outline),
          const SizedBox(height: 16),
          Text('No calls yet', style: t.titleLarge?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          Text('Open a chat and tap the phone or camera to call. Calls need a live connection.',
              textAlign: TextAlign.center, style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant)),
        ]),
      ),
    );
  }
}
