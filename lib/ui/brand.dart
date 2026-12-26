import 'dart:math';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';

import '../app_state.dart' show Prefs;

import 'skibo_logo_paths.dart';

// The colours of the Skibo logo files.
const kNavy = Color(0xFF0B1530); // Midnight: background
const kSky = Color(0xFF7FD4FF); // Midnight: bird and name
const kClearSky = Color(0xFFBFE3FF); // Clear sky: background
const kDeepNavy = Color(0xFF0B2A6B); // Clear sky: bird and name
const kCoral = Color(0xFFFF5F40); // the dot of the i and of the icon, in both

const kHangup = Color(0xFFE5484D);
const kAccept = Color(0xFF22C38E);

/// [kAccept] for small text. On Clear sky's pale blue the plain green is too
/// faint to read, so it is darker there.
Color onlineText(BuildContext context) =>
    Theme.of(context).brightness == Brightness.dark ? kAccept : const Color(0xFF07694A);

/// The call screen's dark, behind video and avatars alike: a deeper midnight.
const kCallDark = Color(0xFF070E22);

/// The two looks to choose from in Settings. Midnight is the default.
class Look {
  final String id, name;
  const Look(this.id, this.name);

  static const midnight = Prefs.midnight, clearSky = Prefs.clearSky;
}

const kLooks = [Look(Look.midnight, 'Midnight'), Look(Look.clearSky, 'Clear sky')];

/// The logo's own colours for the current look, next to the Material scheme.
@immutable
class Brand extends ThemeExtension<Brand> {
  /// The logo's background; the bird on the app icon.
  final Color ground;

  /// The bird and the name.
  final Color ink;

  /// How strongly the birds show behind a chat.
  final double pattern;

  const Brand({required this.ground, required this.ink, required this.pattern});

  static const midnight = Brand(ground: kNavy, ink: kSky, pattern: 0.065);
  static const clearSky = Brand(ground: kClearSky, ink: kDeepNavy, pattern: 0.06);

  static Brand of(BuildContext context) => Theme.of(context).extension<Brand>() ?? midnight;

  @override
  Brand copyWith({Color? ground, Color? ink, double? pattern}) =>
      Brand(ground: ground ?? this.ground, ink: ink ?? this.ink, pattern: pattern ?? this.pattern);

  @override
  Brand lerp(Brand? other, double t) => other == null
      ? this
      : Brand(
          ground: Color.lerp(ground, other.ground, t)!,
          ink: Color.lerp(ink, other.ink, t)!,
          pattern: pattern + (other.pattern - pattern) * t,
        );
}

ThemeData skiboTheme(String look) {
  final night = look != Look.clearSky;
  final b = night ? Brightness.dark : Brightness.light;
  final cs = night
      ? ColorScheme.fromSeed(seedColor: kSky, brightness: b).copyWith(
          primary: kSky,
          onPrimary: kNavy,
          primaryContainer: const Color(0xFF1D4A78),
          onPrimaryContainer: const Color(0xFFE1F3FF),
          secondary: const Color(0xFF9EC3E8),
          onSecondary: kNavy,
          secondaryContainer: const Color(0xFF1F3A63),
          onSecondaryContainer: const Color(0xFFDCEBFB),
          tertiary: kCoral,
          onTertiary: kNavy,
          error: const Color(0xFFFF7A5C),
          onError: kNavy,
          surface: kNavy,
          onSurface: const Color(0xFFE8F0FF),
          onSurfaceVariant: const Color(0xFFA2B5D4),
          surfaceDim: const Color(0xFF081027),
          surfaceBright: const Color(0xFF233661),
          surfaceContainerLowest: const Color(0xFF071027),
          surfaceContainerLow: const Color(0xFF0F1B3A),
          surfaceContainer: const Color(0xFF132143),
          surfaceContainerHigh: const Color(0xFF192A50),
          surfaceContainerHighest: const Color(0xFF20335C),
          outline: const Color(0xFF5A6F96),
          outlineVariant: const Color(0xFF243860),
          inverseSurface: const Color(0xFFE8F0FF),
          onInverseSurface: const Color(0xFF132143),
          inversePrimary: const Color(0xFF1F5E94),
          surfaceTint: Colors.transparent,
        )
      : ColorScheme.fromSeed(seedColor: kDeepNavy, brightness: b).copyWith(
          primary: kDeepNavy,
          onPrimary: Colors.white,
          primaryContainer: kClearSky,
          onPrimaryContainer: kDeepNavy,
          secondary: const Color(0xFF34558C),
          onSecondary: Colors.white,
          secondaryContainer: const Color(0xFFCCE5FC),
          onSecondaryContainer: kDeepNavy,
          tertiary: kCoral,
          onTertiary: Colors.white,
          error: const Color(0xFFC9381B),
          onError: Colors.white,
          surface: const Color(0xFFE8F4FF),
          onSurface: const Color(0xFF0A1A3D),
          onSurfaceVariant: const Color(0xFF475E86),
          surfaceDim: const Color(0xFFCFE5FA),
          surfaceBright: const Color(0xFFF7FBFF),
          surfaceContainerLowest: Colors.white,
          surfaceContainerLow: const Color(0xFFF2F8FF),
          surfaceContainer: const Color(0xFFDAEDFF),
          surfaceContainerHigh: const Color(0xFFD1E8FF),
          surfaceContainerHighest: const Color(0xFFC6E2FF),
          outline: const Color(0xFF7A90B6),
          outlineVariant: const Color(0xFFC3D7EF),
          inverseSurface: const Color(0xFF12234A),
          onInverseSurface: const Color(0xFFE8F4FF),
          inversePrimary: kSky,
          surfaceTint: Colors.transparent,
        );
  // Button labels in the same font as all other text. A text style without a
  // font family would fall back to the phone maker's own font.
  final label = Typography.material2021(
    platform: defaultTargetPlatform,
  ).black.labelLarge!.copyWith(fontSize: 16, fontWeight: FontWeight.w600);
  return ThemeData(
    useMaterial3: true,
    colorScheme: cs,
    brightness: b,
    extensions: [night ? Brand.midnight : Brand.clearSky],
    scaffoldBackgroundColor: cs.surface,
    appBarTheme: AppBarTheme(
      centerTitle: false,
      backgroundColor: cs.surface,
      foregroundColor: cs.onSurface,
      surfaceTintColor: Colors.transparent,
      scrolledUnderElevation: 0,
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: night ? cs.surfaceContainerLow : cs.surfaceContainerLowest,
      indicatorColor: cs.primaryContainer,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      height: 68,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: night ? cs.surfaceContainerHigh : cs.surfaceContainerLowest,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide.none),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(64, 50),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        textStyle: label,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(64, 50),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        textStyle: label,
      ),
    ),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: cs.primary,
      foregroundColor: cs.onPrimary,
      elevation: 2,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
    ),
    badgeTheme: BadgeThemeData(backgroundColor: kCoral, textColor: night ? kNavy : Colors.white),
    snackBarTheme: const SnackBarThemeData(behavior: SnackBarBehavior.floating),
    dividerTheme: DividerThemeData(color: cs.outlineVariant, space: 1),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: cs.surfaceContainerLow,
      surfaceTintColor: Colors.transparent,
    ),
    dialogTheme: DialogThemeData(backgroundColor: cs.surfaceContainerLow, surfaceTintColor: Colors.transparent),
    popupMenuTheme: PopupMenuThemeData(color: cs.surfaceContainerLow, surfaceTintColor: Colors.transparent),
  );
}

/// My own bubbles: the sky of the logo, deep at midnight and pale by day.
(Color, Color) mineColors(BuildContext context) {
  final cs = Theme.of(context).colorScheme;
  return (cs.primaryContainer, cs.onPrimaryContainer);
}

/// The ticks on [mineColors]: grey, and blue once the message was read. The
/// bubble is blue itself, so the grey is a plain one and the blue a strong one.
Color tickColor(BuildContext context, {required bool seen}) => Theme.of(context).brightness == Brightness.dark
    ? (seen ? const Color(0xFF45C4FF) : const Color(0xFFB9BEC7))
    : (seen ? const Color(0xFF0A5CF5) : const Color(0xFF636B78));

/// The other person's bubbles: white by day, a lifted midnight at night.
(Color, Color) theirColors(BuildContext context) {
  final cs = Theme.of(context).colorScheme;
  final night = Theme.of(context).brightness == Brightness.dark;
  return (night ? cs.surfaceContainerHigh : cs.surfaceContainerLowest, cs.onSurface);
}

// ------------------------------------------------------------------ the logo

final _parsed = <LogoArt, (Path, Path)>{};

(Path, Path) _paths(LogoArt a) => _parsed[a] ??= (svgPath(a.main), svgPath(a.dot));

/// An SVG path's d attribute as a [Path]. The logo uses only absolute
/// M, L, Q, C and Z.
Path svgPath(String d) {
  final t = RegExp(r'[A-Za-z]|-?(?:\d+\.?\d*|\.\d+)').allMatches(d).map((m) => m[0]!).toList();
  final p = Path();
  var i = 0;
  var c = 'M';
  double n() => double.parse(t[i++]);
  while (i < t.length) {
    if (RegExp(r'^[A-Za-z]$').hasMatch(t[i])) {
      c = t[i++];
      if (c == 'Z' || c == 'z') {
        p.close();
        continue;
      }
    }
    switch (c) {
      case 'M':
        p.moveTo(n(), n());
        c = 'L'; // numbers after a moveto are line segments
      case 'L':
        p.lineTo(n(), n());
      case 'Q':
        p.quadraticBezierTo(n(), n(), n(), n());
      case 'C':
        p.cubicTo(n(), n(), n(), n(), n(), n());
      default:
        throw FormatException('Unsupported SVG path command $c');
    }
  }
  return p;
}

void _drawArt(Canvas c, LogoArt a, Rect into, Color ink, Color dot) {
  final (main, dots) = _paths(a);
  c.save();
  c.translate(into.left, into.top);
  c.scale(into.width / a.width, into.height / a.height);
  c.translate(-a.left, -a.top);
  c.drawPath(main, Paint()..color = ink);
  c.drawPath(dots, Paint()..color = dot);
  c.restore();
}

/// The bird, [width] wide around [center], for a picture made outside a widget.
void drawMark(Canvas c, Offset center, double width, Color ink) => _drawArt(
  c,
  skiboSymbol,
  Rect.fromCenter(center: center, width: width, height: width / skiboSymbol.aspect),
  ink,
  kCoral,
);

class _ArtPainter extends CustomPainter {
  final LogoArt art;
  final Color ink, dot;
  _ArtPainter(this.art, this.ink, this.dot);

  @override
  void paint(Canvas c, Size s) => _drawArt(c, art, Offset.zero & s, ink, dot);

  @override
  bool shouldRepaint(_ArtPainter old) => old.art != art || old.ink != ink || old.dot != dot;
}

/// The bird and its dot. With [tile] it is the app icon exactly as on the
/// phone's home screen, in its original colours whatever the look: a midnight
/// bird and coral dot on sky. [size] is the tile's side, or the bird's width
/// without a tile. [ink]: the bird's colour, where it is not on the look's own
/// ground.
class SkiboMark extends StatelessWidget {
  final double size;
  final bool tile;
  final Color? ink;
  const SkiboMark({super.key, this.size = 40, this.tile = false, this.ink});

  @override
  Widget build(BuildContext context) {
    final b = Brand.of(context);
    if (!tile) {
      return Semantics(
        label: 'Skibo',
        child: CustomPaint(
          size: Size(size, size / skiboSymbol.aspect),
          painter: _ArtPainter(skiboSymbol, ink ?? b.ink, kCoral),
        ),
      );
    }
    // On the icon the bird is 64% as wide as the square.
    final w = size * 0.64;
    return Semantics(
      label: 'Skibo',
      child: Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(color: kSky, borderRadius: BorderRadius.circular(size * 0.23)),
        child: CustomPaint(size: Size(w, w / skiboSymbol.aspect), painter: _ArtPainter(skiboSymbol, kNavy, kCoral)),
      ),
    );
  }
}

/// The name on its own, [height] tall; the dot of the i is coral.
class SkiboWordmark extends StatelessWidget {
  final double height;
  const SkiboWordmark({super.key, this.height = 32});

  @override
  Widget build(BuildContext context) => Semantics(
    label: 'Skibo',
    child: CustomPaint(
      size: Size(height * skiboWordmark.aspect, height),
      painter: _ArtPainter(skiboWordmark, Brand.of(context).ink, kCoral),
    ),
  );
}

/// The bird beside the name, [height] tall.
class SkiboLogo extends StatelessWidget {
  final double height;
  const SkiboLogo({super.key, this.height = 26});

  @override
  Widget build(BuildContext context) => Semantics(
    label: 'Skibo',
    child: CustomPaint(
      size: Size(height * skiboHorizontal.aspect, height),
      painter: _ArtPainter(skiboHorizontal, Brand.of(context).ink, kCoral),
    ),
  );
}

/// Behind a conversation: the bird, scattered at different sizes and angles,
/// faint enough to read over. The pattern repeats every [_tile] and stays put
/// while the messages scroll.
class ChatBackdrop extends StatelessWidget {
  const ChatBackdrop({super.key});

  @override
  Widget build(BuildContext context) {
    final b = Brand.of(context);
    return ExcludeSemantics(
      child: RepaintBoundary(
        child: CustomPaint(
          size: Size.infinite,
          painter: _Backdrop(b.ink.withValues(alpha: b.pattern), kCoral.withValues(alpha: b.pattern * 1.8)),
        ),
      ),
    );
  }
}

class _Backdrop extends CustomPainter {
  final Color ink, dot;
  _Backdrop(this.ink, this.dot);

  static const _tile = Size(236, 276);

  // Where each bird sits in the tile (fractions), its width and its tilt.
  static const _birds = <(double, double, double, double)>[
    (0.15, 0.11, 42, -16),
    (0.62, 0.06, 26, 18),
    (0.92, 0.30, 32, -6),
    (0.40, 0.33, 24, 30),
    (0.72, 0.58, 44, 9),
    (0.16, 0.57, 30, -28),
    (0.45, 0.82, 28, -8),
    (0.90, 0.88, 22, 24),
  ];

  @override
  void paint(Canvas c, Size s) {
    c.clipRect(Offset.zero & s);
    final a = skiboSymbol;
    for (var ty = -_tile.height; ty < s.height + _tile.height; ty += _tile.height) {
      for (var tx = -_tile.width; tx < s.width + _tile.width; tx += _tile.width) {
        for (final (x, y, w, deg) in _birds) {
          final h = w / a.aspect;
          c.save();
          c.translate(tx + x * _tile.width, ty + y * _tile.height);
          c.rotate(deg * pi / 180);
          _drawArt(c, a, Rect.fromCenter(center: Offset.zero, width: w, height: h), ink, dot);
          c.restore();
        }
      }
    }
  }

  @override
  bool shouldRepaint(_Backdrop old) => old.ink != ink || old.dot != dot;
}
