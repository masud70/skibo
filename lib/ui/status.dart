import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../core/node.dart';
import '../rtc/rtc.dart';
import 'brand.dart';

/// The way a link runs: "Same Wi-Fi", "Direct, IPv6", "Through Rina".
String? wayText(SkiboNode node, PathKind? kind, String? via) => switch (kind) {
  PathKind.sameWifi => 'Same Wi-Fi',
  PathKind.ipv6 => 'Direct, IPv6',
  PathKind.ipv4 => 'Direct, IPv4',
  PathKind.contact => 'Through ${node.contacts[via]?.name ?? 'a contact'}',
  null => null,
};

/// When a contact is tried again: "Next try in 2 min". Null: not planned.
String? nextTryText(DateTime? at) {
  if (at == null) return null;
  final s = at.difference(DateTime.now()).inSeconds;
  return s <= 0 ? 'Next try soon' : 'Next try in ${(s + 59) ~/ 60} min';
}

/// How things stand with a contact: the state, and more about it.
(String, String?) statusText(SkiboNode node, LinkStatus s) => switch (s.phase) {
  LinkPhase.active => ('Active now', wayText(node, s.kind, s.via)),
  LinkPhase.connecting => ('Connecting…', null),
  LinkPhase.messagesOnly => ('Messages only', nextTryText(s.nextTry)),
  LinkPhase.offline => ('Offline', nextTryText(s.nextTry)),
  LinkPhase.resting => ('Connects when you chat', null),
};

/// How things stand with a contact, in one line: "Active now · Same Wi-Fi",
/// "Connecting…", "Messages only · Next try in 2 min".
class LinkLine extends StatelessWidget {
  final AppState app;
  final Contact c;
  final double size;

  /// For narrow places: where both halves do not fit, only the one that says
  /// more is shown.
  final bool narrow;
  const LinkLine({super.key, required this.app, required this.c, this.size = 14, this.narrow = false});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final s = app.rtc?.status(c.id) ?? const LinkStatus(LinkPhase.offline);
    final active = s.phase == LinkPhase.active && !c.blocked;
    final (state, more) = c.blocked ? ('Blocked', null) : statusText(app.node, s);
    final plain = TextStyle(fontSize: size, color: c.blocked ? cs.error : cs.onSurfaceVariant);
    final green = plain.copyWith(color: onlineText(context), fontWeight: FontWeight.w600);
    final both = TextSpan(
      children: [
        TextSpan(text: state, style: active ? green : plain),
        if (more != null) TextSpan(text: ' · $more', style: plain),
      ],
    );
    Widget line(InlineSpan text) => Text.rich(text, maxLines: 1, overflow: TextOverflow.ellipsis);
    if (!narrow || more == null) return line(both);
    return LayoutBuilder(
      builder: (context, box) {
        final style = DefaultTextStyle.of(context).style;
        final p = TextPainter(
          text: TextSpan(style: style, children: [both]),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          maxLines: 1,
        )..layout();
        final fits = p.width <= box.maxWidth;
        p.dispose();
        return fits ? line(both) : line(TextSpan(text: active ? more : state, style: active ? green : plain));
      },
    );
  }
}
