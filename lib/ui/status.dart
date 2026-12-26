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

/// What a contact is called, in one line. After an alias comes the name they
/// chose themselves, smaller: "Sister · Maya Fernandes". Where there is no room
/// for both, the end of that one goes.
class NameLine extends StatelessWidget {
  final Contact c;
  final TextStyle style;
  const NameLine({super.key, required this.c, required this.style});

  @override
  Widget build(BuildContext context) => Text.rich(
    TextSpan(
      text: c.name,
      children: [
        if (c.ownName case final own?)
          TextSpan(
            text: ' · $own',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w400,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
      ],
    ),
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: style,
  );
}

/// How things stand with a contact, in one line: "Active now · Same Wi-Fi",
/// "Connecting…", "Messages only · Next try in 2 min".
class LinkLine extends StatelessWidget {
  final AppState app;
  final Contact c;
  final double size;

  /// For narrow places: only the half that says more, "Same Wi-Fi" in green or
  /// "Messages only". Never both where they happen to fit: that would look
  /// different from phone to phone.
  final bool short;
  const LinkLine({super.key, required this.app, required this.c, this.size = 14, this.short = false});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final s = app.rtc?.status(c.id) ?? const LinkStatus(LinkPhase.offline);
    final active = s.phase == LinkPhase.active && !c.blocked;
    final (state, more) = c.blocked ? ('Blocked', null) : statusText(app.node, s);
    final plain = TextStyle(fontSize: size, color: c.blocked ? cs.error : cs.onSurfaceVariant);
    final first = active ? plain.copyWith(color: onlineText(context), fontWeight: FontWeight.w600) : plain;
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(text: short && active ? more ?? state : state, style: first),
          if (more != null && !short) TextSpan(text: ' · $more', style: plain),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }
}
