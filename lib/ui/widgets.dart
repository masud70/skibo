import 'dart:math';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import 'brand.dart';

export 'brand.dart';

const _palette = [
  Color(0xFF0E7C6B), Color(0xFFC8475B), Color(0xFFB7701A), Color(0xFF4A5DC4),
  Color(0xFF8A4FB8), Color(0xFF1B7AB0), Color(0xFF5F7F22), Color(0xFFB0487F),
];

Color _colorOf(String seed) =>
    _palette[seed.codeUnits.fold<int>(0, (a, b) => (a * 31 + b) & 0xffff) % _palette.length];

/// Someone's name in their own colour, that of their avatar: above what they
/// write in a group.
Color nameColor(BuildContext context, String seed) => Theme.of(context).brightness == Brightness.dark
    ? Color.lerp(_colorOf(seed), Colors.white, .55)!
    : Color.lerp(_colorOf(seed), Colors.black, .12)!;

final _letter = RegExp(r'[\p{L}\p{N}]', unicode: true);

/// The first letters of the first two words: "~Ana~ (work)" gives "AW". A name
/// of only symbols gives its first one.
String initialsOf(String name) {
  final words = name.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
  if (words.isEmpty) return '?';
  final letters = words.map((w) => w.characters.where(_letter.hasMatch).firstOrNull).nonNulls.take(2);
  return letters.isEmpty ? words.first.characters.first : letters.map((c) => c.toUpperCase()).join();
}

class Avatar extends StatelessWidget {
  final String name;
  final String seed;
  final double size;
  final bool online;

  /// A profile photo, shown instead of the initials.
  final Uint8List? photo;

  /// A ring around it for strands: [StrandRing.fresh] for some not yet seen.
  final StrandRing ring;

  /// For a group: people instead of initials.
  final bool group;
  const Avatar({super.key, required this.name, required this.seed, this.size = 48, this.online = false,
      this.photo, this.ring = StrandRing.none, this.group = false});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final initials = initialsOf(name);
    final color = _colorOf(seed);
    final inset = ring == StrandRing.none ? 0.0 : max(4.0, size * 0.08);
    final inner = size - inset * 2;
    final p = photo;
    Widget face = p != null
        ? ClipOval(
            child: Image.memory(p, width: inner, height: inner, fit: BoxFit.cover, gaplessPlayback: true,
                cacheWidth: (inner * MediaQuery.devicePixelRatioOf(context)).round(),
                errorBuilder: (_, _, _) => _initials(initials, color, inner)),
          )
        : _initials(initials, color, inner);
    if (ring != StrandRing.none) {
      face = Container(
        width: size,
        height: size,
        padding: EdgeInsets.all(inset * 0.55),
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: ring == StrandRing.fresh
              ? SweepGradient(colors: [cs.primary, cs.tertiary, cs.primary])
              : null,
          color: ring == StrandRing.seen ? cs.outlineVariant : null,
        ),
        child: Container(
          padding: EdgeInsets.all(inset * 0.45),
          decoration: BoxDecoration(shape: BoxShape.circle, color: cs.surface),
          child: face,
        ),
      );
    }
    // The name is always written next to an avatar, so screen readers skip the picture and only hear "online".
    return Semantics(
      label: online ? 'online' : null,
      excludeSemantics: true,
      child: SizedBox(
        width: size,
        height: size,
        child: Stack(clipBehavior: Clip.none, children: [
          face,
          if (online)
            Positioned(
              right: -1,
              bottom: -1,
              child: Container(
                width: max(12, size * 0.28),
                height: max(12, size * 0.28),
                decoration: BoxDecoration(
                  color: kAccept,
                  shape: BoxShape.circle,
                  border: Border.all(color: cs.surface, width: 2.5),
                ),
              ),
            ),
        ]),
      ),
    );
  }

  Widget _initials(String initials, Color color, double d) => CircleAvatar(
        radius: d / 2,
        backgroundColor: color,
        child: group
            ? Icon(Icons.group, color: Colors.white, size: d * 0.54)
            : Text(initials, style: TextStyle(color: Colors.white, fontSize: d * 0.38, fontWeight: FontWeight.w600)),
      );
}

enum StrandRing { none, fresh, seen }

String two(int n) => n.toString().padLeft(2, '0');

const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/// 23:05 or 11:05 PM, as the phone is set.
String clock(BuildContext context, int ts) {
  final d = DateTime.fromMillisecondsSinceEpoch(ts);
  if (MediaQuery.alwaysUse24HourFormatOf(context)) return '${two(d.hour)}:${two(d.minute)}';
  final h = d.hour % 12 == 0 ? 12 : d.hour % 12;
  return '$h:${two(d.minute)} ${d.hour < 12 ? 'AM' : 'PM'}';
}

/// For the chat list: the time today, then Yesterday, then the date.
/// [withTime]: the time of day after the day too ("Yesterday, 9:41 PM").
String when(BuildContext context, int ts, {bool withTime = false}) {
  if (ts == 0) return '';
  final d = DateTime.fromMillisecondsSinceEpoch(ts);
  final now = DateTime.now();
  if (d.year == now.year && d.month == now.month && d.day == now.day) return clock(context, ts);
  final y = now.subtract(const Duration(days: 1));
  final date = d.year == y.year && d.month == y.month && d.day == y.day ? 'Yesterday' : '${d.day} ${_months[d.month - 1]}';
  return withTime ? '$date, ${clock(context, ts)}' : date;
}

/// For strands: just now, 5 min ago, 3 h ago.
String ago(int ts) {
  final d = DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ts));
  if (d.inMinutes < 1) return 'Just now';
  if (d.inHours < 1) return '${d.inMinutes} min ago';
  return '${d.inHours} h ago';
}

const _weekdays = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];

/// The heading for a day of messages: Today, Yesterday, Tuesday, 3 Dec 2025.
String day(int ts) {
  final d = DateTime.fromMillisecondsSinceEpoch(ts);
  final now = DateTime.now();
  final days = DateTime(now.year, now.month, now.day).difference(DateTime(d.year, d.month, d.day)).inDays;
  if (days == 0) return 'Today';
  if (days == 1) return 'Yesterday';
  if (days > 1 && days < 7) return _weekdays[d.weekday - 1];
  return '${d.day} ${_months[d.month - 1]}${d.year == now.year ? '' : ' ${d.year}'}';
}

bool sameDay(int a, int b) {
  final x = DateTime.fromMillisecondsSinceEpoch(a), y = DateTime.fromMillisecondsSinceEpoch(b);
  return x.year == y.year && x.month == y.month && x.day == y.day;
}
