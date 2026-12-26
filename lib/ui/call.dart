import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../core/node.dart';
import '../core/search.dart';
import '../rtc/rtc.dart';
import 'status.dart';
import 'widgets.dart';

part 'group_call.dart';

/// Shows the call screen above everything else while a call exists.
class CallLayer extends StatelessWidget {
  final AppState app;
  final Widget child;
  const CallLayer({super.key, required this.app, required this.child});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<AnyCall?>(
    valueListenable: app.rtc!.call,
    builder: (context, s, _) => Stack(
      children: [
        child,
        if (s is CallSession)
          Positioned.fill(
            child: CallScreen(app: app, s: s),
          ),
        if (s is RoomCall)
          Positioned.fill(
            child: GroupCallScreen(key: ObjectKey(s), app: app, s: s),
          ),
      ],
    ),
  );
}

class CallScreen extends StatefulWidget {
  final AppState app;
  final CallSession s;
  const CallScreen({super.key, required this.app, required this.s});
  @override
  State<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends State<CallScreen> {
  Timer? _tick, _settle, _hide;

  /// Both videos play and mine fills the screen; theirs is the small one.
  bool _swapped = false;

  /// Where the small video's top left corner was put, as it stands while the
  /// buttons show. Null: bottom right, just above the buttons.
  Offset? _spot;
  bool _dragging = false;

  /// The videos are on their way to new places. Until it gets there, the one
  /// shrinking stays under the photo and buttons rather than covering them.
  bool _moving = false;
  (String?, String?) _was = (null, null);

  /// The buttons show; in a video call a tap on the screen hides them, and so
  /// does [_idle] without a touch.
  bool _buttons = true;

  /// An answered video call, where the buttons can go.
  bool _up = false;

  /// Fingers on the screen now: the buttons stay while there is one.
  int _touches = 0;

  /// How tall the buttons are, measured once they are laid out.
  final _bar = GlobalKey();
  double _barHeight = 90;

  static const _move = Duration(milliseconds: 380), _rise = Duration(milliseconds: 600);
  static const _fade = Duration(milliseconds: 250), _idle = Duration(seconds: 5);

  /// The small video's two sides, the same on every phone: 9:16, as the
  /// camera's picture is.
  static const _short = 130.0, _long = 231.0;

  /// Room between the small video and the buttons under it.
  static const _gap = 12.0;

  /// About 2 cm: a small video this close above the buttons moves down when they go.
  static const _near = 2 * 160 / 2.54;

  /// The call, and the shape of its two pictures. Made once for each call: its
  /// pictures are given back when it ends, and can't be listened to anew then.
  late Listenable _heard = _hear();
  Listenable _hear() => Listenable.merge([widget.s, widget.s.localR, widget.s.remoteR]);

  /// The small video has the shape of its picture, so all of it shows: tall
  /// from a phone held upright, wide from one held sideways. It is smaller only
  /// where there is less [room] above the buttons.
  static Size _tile(RTCVideoValue v, double room) {
    final shape = v.width == 0 || v.height == 0 ? _short / _long : v.aspectRatio;
    final tile = shape < 1 ? Size(_short, min(_short / shape, _long)) : Size(min(_short * shape, _long), _short);
    return tile * min(1, max(0, room) / tile.height);
  }

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => mounted ? setState(() {}) : null);
  }

  @override
  void didUpdateWidget(CallScreen old) {
    super.didUpdateWidget(old);
    if (identical(old.s, widget.s)) return;
    // Another call, right after the last one: it starts afresh.
    _heard = _hear();
    _settle?.cancel();
    _hide?.cancel();
    _swapped = _dragging = _moving = _up = false;
    _buttons = true;
    _spot = null;
    _was = (null, null);
  }

  @override
  void dispose() {
    _tick?.cancel();
    _settle?.cancel();
    _hide?.cancel();
    super.dispose();
  }

  /// The buttons go by themselves after a while with no touch.
  void _arm() {
    _hide?.cancel();
    if (_up && _buttons && _touches == 0) {
      _hide = Timer(_idle, () => mounted ? setState(() => _buttons = false) : null);
    }
  }

  void _lift() {
    _touches = max(0, _touches - 1);
    _arm();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    final rtc = widget.app.rtc!;
    final node = widget.app.node;
    final c = node.contacts[s.cid];
    final name = c?.name ?? 'Contact';
    return ListenableBuilder(
      // Nothing of the last call's videos glides into this one.
      key: ObjectKey(s),
      listenable: _heard,
      builder: (context, _) {
        final pad = MediaQuery.paddingOf(context), size = MediaQuery.sizeOf(context);
        final answered = s.phase == 'active';
        final showRemote = s.video && s.remote != null && answered && !s.peerCamOff;
        final showMine = s.video && !s.camOff && (s.local != null || s.preview != null);
        final both = showRemote && showMine;
        if (!both) _swapped = false;
        // Which video fills the screen and which is the small one. Until the
        // call is answered, mine is the backdrop.
        final (String? big, String? small) = !answered
            ? (showMine ? 'mine' : null, null)
            : both
            ? (_swapped ? ('mine', 'theirs') : ('theirs', 'mine'))
            : (showRemote ? 'theirs' : null, showMine ? 'mine' : null);
        if ((big, small) != _was) {
          _was = (big, small);
          if (small != null) {
            _moving = true;
            _settle?.cancel();
            _settle = Timer(
              _move + const Duration(milliseconds: 40),
              () => mounted ? setState(() => _moving = false) : null,
            );
          }
        }
        // A call to look at: their video, or mine when swapped, fills the screen.
        final watching = answered && big != null;
        // An answered video call: the name goes small to the top, out of the picture's way.
        final up = s.video && answered;
        if (up != _up) {
          _up = up;
          up ? _arm() : _hide?.cancel();
        }
        if (up) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            final h = _bar.currentContext?.size?.height;
            if (mounted && h != null && h != _barHeight) setState(() => _barHeight = h);
          });
        }
        final shown = !up || _buttons;
        final status = switch (s.phase) {
          'calling' => s.rings ? 'Ringing…' : 'Calling…',
          'ringing' => s.video ? 'Incoming video call' : 'Incoming voice call',
          'connecting' => 'Connecting…',
          'active' => _elapsed(s.started),
          _ => 'Call ended',
        };
        const shadow = [Shadow(blurRadius: 10, color: Colors.black54), Shadow(blurRadius: 3, color: Colors.black54)];
        // How the call is going. In a video call it stands under the time, so the picture
        // stays free; in a voice call, just above the buttons. Either way nothing else moves
        // when it changes.
        final way = wayText(node, s.kind, s.kind == PathKind.contact ? rtc.status(s.cid).via : null);
        final chips = [
          if (s.video && answered && s.peerCamOff)
            _Chip(icon: Icons.videocam_off_outlined, text: 'Camera off', dark: s.video),
          if (s.reconnecting)
            _Chip(icon: Icons.sync, text: 'Reconnecting…', dark: s.video)
          else if (way != null && !watching)
            _Chip(icon: Icons.lock_outline, text: way, dark: s.video),
        ];
        final notes = Wrap(alignment: WrapAlignment.center, spacing: 8, runSpacing: 8, children: chips);
        // Who and how long: always at the same place near the top while it rings and in a
        // voice call. Once a video call is answered, small and plain at the very top.
        // The theme's text, as the buttons have. (Not the style above this screen's
        // Material: that is Flutter's warning style, underlined and monospace.)
        final base = Theme.of(context).textTheme.bodyMedium!;
        final who = Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedDefaultTextStyle(
              duration: _rise,
              curve: Curves.easeInOutCubic,
              style: base.merge(
                TextStyle(
                  color: Colors.white,
                  fontSize: up ? 18 : 30,
                  fontWeight: up ? FontWeight.w400 : FontWeight.w700,
                  shadows: shadow,
                ),
              ),
              child: Text(name, maxLines: 1, textAlign: TextAlign.center, overflow: TextOverflow.ellipsis),
            ),
            AnimatedContainer(duration: _rise, curve: Curves.easeInOutCubic, height: up ? 2 : 6),
            AnimatedDefaultTextStyle(
              duration: _rise,
              curve: Curves.easeInOutCubic,
              style: base.merge(
                TextStyle(
                  color: Colors.white.withValues(alpha: up ? 0.95 : 0.78),
                  fontSize: up ? 13.5 : 16,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  shadows: shadow,
                ),
              ),
              child: Text(status, textAlign: TextAlign.center),
            ),
            if (s.video && chips.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 10), child: notes),
          ],
        );
        // The small video never covers the buttons. Close above them, it moves down
        // into their room when they go, and back up when they come.
        final bar = size.height - pad.bottom - 36 - _barHeight;
        // Its lowest bottom edge with the buttons, and without them; and its highest top edge.
        final over = bar - _gap, floor = size.height - pad.bottom - 8, top = pad.top + 8;
        final Size(width: w, height: h) = _tile((small == 'theirs' ? s.remoteR : s.localR).value, over - top);
        final near = min(bar - _near, over - 1);
        // Below the line [near], stretched down into the buttons' room, and back.
        double drop(double b) => b <= near ? b : near + (b - near) * (floor - near) / (over - near);
        double raise(double b) => b <= near ? b : near + (b - near) * (over - near) / (floor - near);
        Offset keep(Offset o) =>
            Offset(o.dx.clamp(8.0, max(8.0, size.width - w - 8)), o.dy.clamp(top, max(top, over - h)));
        Offset place(Offset o) => shown ? o : Offset(o.dx, max(top, drop(o.dy + h) - h));
        final home = Offset(size.width - w - 16, over - h);
        final spot = place(keep(_spot ?? home));
        // Moved by a finger: where it now is on the screen, and where that is with the buttons.
        void move(Offset by) {
          final p = place(keep(_spot ?? home)) + by;
          final y = p.dy.clamp(top, max(top, (shown ? over : floor) - h)).toDouble();
          _spot = keep(Offset(p.dx, shown ? y : raise(y + h) - h));
        }

        Widget video(String which, {required bool little}) {
          final mine = which == 'mine';
          Widget view = AnimatedContainer(
            duration: _move,
            curve: Curves.easeInOutCubic,
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              color: little ? Colors.black : Colors.transparent,
              borderRadius: BorderRadius.circular(little ? 16 : 0),
              boxShadow: little ? const [BoxShadow(blurRadius: 14, color: Colors.black54)] : const [],
            ),
            child: RTCVideoView(
              mine ? s.localR : s.remoteR,
              mirror: mine && s.front,
              objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
            ),
          );
          if (little) {
            // A tap swaps the two; a drag puts it anywhere on the screen.
            view = Semantics(
              button: both,
              label: both ? 'Swap videos' : 'Your camera',
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                // It moves with the finger from where it went down.
                dragStartBehavior: DragStartBehavior.down,
                onTap: both ? () => setState(() => _swapped = !_swapped) : null,
                onPanStart: (_) => setState(() => _dragging = true),
                onPanUpdate: (d) => setState(() => move(d.delta)),
                onPanEnd: (_) => setState(() => _dragging = false),
                onPanCancel: () => setState(() => _dragging = false),
                child: view,
              ),
            );
          }
          return AnimatedPositioned.fromRect(
            key: ValueKey(which),
            rect: little ? spot & Size(w, h) : Offset.zero & size,
            // Under the finger it follows at once; otherwise it glides.
            duration: _dragging ? Duration.zero : _move,
            curve: Curves.easeInOutCubic,
            child: view,
          );
        }

        // Every layer has a key: the videos change layers, and the others keep
        // their place (and their fades) as they do.
        // Any touch, on the picture or a button, keeps the buttons a while longer.
        return Listener(
          onPointerDown: (_) {
            _touches++;
            _hide?.cancel();
          },
          onPointerUp: (_) => _lift(),
          onPointerCancel: (_) => _lift(),
          child: Material(
            color: kCallDark,
            child: Stack(
              fit: StackFit.expand,
              children: [
                DecoratedBox(
                  key: const ValueKey('backdrop'),
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: const Alignment(0, -0.35),
                      radius: 1.1,
                      colors: [Color.lerp(kCallDark, kSky, 0.22)!, kCallDark],
                    ),
                  ),
                ),
                if (big != null) video(big, little: false),
                // Before the call is answered my own picture is only a backdrop: dimmed.
                IgnorePointer(
                  key: const ValueKey('dim'),
                  child: AnimatedOpacity(
                    opacity: !answered && big == 'mine' ? 1 : 0,
                    duration: _move,
                    child: ColoredBox(color: kCallDark.withValues(alpha: 0.5)),
                  ),
                ),
                // Over bright video, white text and buttons vanish: shade the bottom, and the
                // top further on.
                if (watching)
                  Positioned(
                    key: const ValueKey('bottom shade'),
                    bottom: 0,
                    left: 0,
                    right: 0,
                    height: pad.bottom + 240,
                    child: IgnorePointer(
                      child: AnimatedOpacity(opacity: shown ? 1 : 0, duration: _fade, child: const _Scrim(top: false)),
                    ),
                  ),
                // A tap on the picture hides the buttons, and another brings them back.
                if (up)
                  Positioned.fill(
                    key: const ValueKey('tap'),
                    child: Semantics(
                      button: true,
                      label: shown ? 'Hide buttons' : 'Show buttons',
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => setState(() {
                          _buttons = !_buttons;
                          _arm();
                        }),
                      ),
                    ),
                  ),
                if (small != null && _moving) video(small, little: true),
                // Their picture, at a fixed place in the middle, until their video plays.
                if (!watching)
                  Positioned(
                    key: const ValueKey('photo'),
                    top: pad.top + _whoTop + 96,
                    bottom: pad.bottom + 190,
                    left: 0,
                    right: 0,
                    child: IgnorePointer(
                      child: Center(
                        child: _Pulse(
                          on: s.phase == 'calling' || s.phase == 'ringing',
                          child: Avatar(name: name, seed: s.cid, size: 136, photo: node.photos[s.cid]),
                        ),
                      ),
                    ),
                  ),
                if (!s.video && chips.isNotEmpty)
                  Positioned(key: const ValueKey('chips'), left: 24, right: 24, bottom: pad.bottom + 150, child: notes),
                if (!up)
                  Positioned(
                    key: const ValueKey('private'),
                    top: pad.top + 14,
                    left: 0,
                    right: 0,
                    child: const IgnorePointer(child: _Private()),
                  ),
                Positioned(
                  key: const ValueKey('buttons'),
                  left: 16,
                  right: 16,
                  bottom: pad.bottom + 36,
                  child: IgnorePointer(
                    key: _bar,
                    ignoring: !shown,
                    child: AnimatedOpacity(
                      opacity: shown ? 1 : 0,
                      duration: _fade,
                      child: s.phase == 'ringing' ? _incoming(rtc, s) : _controls(rtc, s),
                    ),
                  ),
                ),
                // Settled in its place: above all but the words, to tap and drag.
                if (small != null && !_moving) video(small, little: true),
                // The name, the time and how the call is going are never covered: the small
                // video goes under them, and takes the taps and drags there too.
                if (up)
                  Positioned(
                    key: const ValueKey('top shade'),
                    top: 0,
                    left: 0,
                    right: 0,
                    height: pad.top + 140,
                    child: const _Scrim(top: true),
                  ),
                AnimatedPositioned(
                  key: const ValueKey('who'),
                  duration: _rise,
                  curve: Curves.easeInOutCubic,
                  top: pad.top + (up ? 8 : _whoTop),
                  left: 24,
                  right: 24,
                  child: IgnorePointer(child: who),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// Decline and Accept far apart, at the two sides, so the wrong one is hard to hit.
  Widget _incoming(Rtc rtc, CallSession s) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 24),
    child: Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        _Round(icon: Icons.call_end, label: 'Decline', color: kHangup, onTap: rtc.decline),
        if (s.video) _Round(icon: Icons.call, label: 'Voice only', onTap: () => rtc.accept(withVideo: false)),
        _Round(
          icon: s.video ? Icons.videocam : Icons.call,
          label: 'Accept',
          color: kAccept,
          onTap: () => rtc.accept(withVideo: true),
        ),
      ],
    ),
  );

  Widget _controls(Rtc rtc, CallSession s) => Row(
    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
    children: [
      _Round(
        icon: s.muted ? Icons.mic_off : Icons.mic,
        label: s.muted ? 'Unmute' : 'Mute',
        active: s.muted,
        onTap: rtc.toggleMute,
      ),
      if (s.video) ...[
        _Round(
          icon: s.camOff ? Icons.videocam_off : Icons.videocam,
          label: 'Camera',
          active: s.camOff,
          onTap: rtc.toggleCamera,
        ),
        _Round(icon: Icons.cameraswitch_outlined, label: 'Flip', onTap: rtc.switchCamera),
      ] else
        _Round(
          icon: s.speaker ? Icons.volume_up : Icons.hearing,
          label: 'Speaker',
          active: s.speaker,
          onTap: rtc.toggleSpeaker,
        ),
      _Round(icon: Icons.call_end, label: 'End', color: kHangup, onTap: rtc.hangup),
    ],
  );

  /// Where the name sits, below the "end-to-end encrypted" line.
  static const _whoTop = 64.0;
}

String _elapsed(DateTime? start) {
  if (start == null) return '';
  final d = DateTime.now().difference(start);
  return '${d.inMinutes}:${two(d.inSeconds % 60)}';
}

class _Private extends StatelessWidget {
  const _Private();

  @override
  Widget build(BuildContext context) {
    final color = Colors.white.withValues(alpha: 0.6);
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(Icons.lock_outline, size: 13, color: color),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            'End-to-end encrypted · Skibo',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: color, fontSize: 12.5),
          ),
        ),
      ],
    );
  }
}

class _Scrim extends StatelessWidget {
  final bool top;
  const _Scrim({required this.top});

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: top ? Alignment.topCenter : Alignment.bottomCenter,
          end: top ? Alignment.bottomCenter : Alignment.topCenter,
          colors: const [Color(0xB3000000), Color(0x00000000)],
        ),
      ),
    ),
  );
}

class _Round extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color? color;
  final bool active;
  final VoidCallback onTap;
  const _Round({required this.icon, required this.label, required this.onTap, this.color, this.active = false});

  @override
  Widget build(BuildContext context) {
    final bg = color ?? (active ? Colors.white : Colors.white24);
    final fg = color != null ? Colors.white : (active ? Colors.black87 : Colors.white);
    // One node for screen readers: "End, button", not a nameless button.
    return MergeSemantics(
      child: Semantics(
        button: true,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Material(
              color: bg,
              shape: const CircleBorder(),
              child: InkWell(
                customBorder: const CircleBorder(),
                onTap: onTap,
                child: SizedBox(width: 66, height: 66, child: Icon(icon, color: fg, size: 30)),
              ),
            ),
            const SizedBox(height: 8),
            Text(label, style: const TextStyle(color: Colors.white, fontSize: 13)),
          ],
        ),
      ),
    );
  }
}

class _Chip extends StatelessWidget {
  final IconData icon;
  final String text;

  /// To stand on a picture, however bright it is.
  final bool dark;
  final int lines;
  const _Chip({required this.icon, required this.text, required this.dark, this.lines = 1});

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
    decoration: BoxDecoration(
      color: dark ? Colors.black54 : Colors.white.withValues(alpha: 0.12),
      borderRadius: BorderRadius.circular(20),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 14, color: Colors.white),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            text,
            maxLines: lines,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Colors.white, fontSize: 13),
          ),
        ),
      ],
    ),
  );
}

/// Soft rings around the avatar while the call rings.
class _Pulse extends StatefulWidget {
  final bool on;
  final Widget child;
  const _Pulse({required this.on, required this.child});
  @override
  State<_Pulse> createState() => _PulseState();
}

class _PulseState extends State<_Pulse> with SingleTickerProviderStateMixin {
  late final _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800));

  @override
  void initState() {
    super.initState();
    if (widget.on) _c.repeat();
  }

  @override
  void didUpdateWidget(_Pulse old) {
    super.didUpdateWidget(old);
    if (widget.on && !_c.isAnimating) _c.repeat();
    if (!widget.on && _c.isAnimating) _c.stop();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.on || MediaQuery.disableAnimationsOf(context)) return widget.child;
    return AnimatedBuilder(
      animation: _c,
      child: widget.child,
      builder: (context, child) => Stack(
        alignment: Alignment.center,
        clipBehavior: Clip.none,
        children: [
          for (final phase in const [0.0, 0.5])
            Builder(
              builder: (_) {
                final t = (_c.value + phase) % 1.0;
                return Container(
                  width: 136 * (1 + t * 0.45),
                  height: 136 * (1 + t * 0.45),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white.withValues(alpha: 0.22 * (1 - t)), width: 2),
                  ),
                );
              },
            ),
          child!,
        ],
      ),
    );
  }
}
