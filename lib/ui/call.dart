import 'dart:async';

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../rtc/rtc.dart';
import 'status.dart';
import 'widgets.dart';

/// Shows the call screen above everything else while a call exists.
class CallLayer extends StatelessWidget {
  final AppState app;
  final Widget child;
  const CallLayer({super.key, required this.app, required this.child});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<CallSession?>(
        valueListenable: app.rtc!.call,
        builder: (context, s, _) => Stack(children: [
          child,
          if (s != null) Positioned.fill(child: CallScreen(app: app, s: s)),
        ]),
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
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => mounted ? setState(() {}) : null);
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.s;
    final rtc = widget.app.rtc!;
    final node = widget.app.node;
    final c = node.contacts[s.cid];
    final name = c?.name ?? 'Contact';
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        final pad = MediaQuery.paddingOf(context);
        final showRemote = s.video && s.remote != null && s.phase == 'active' && !s.peerCamOff;
        final status = switch (s.phase) {
          'calling' => 'Calling…',
          'ringing' => s.video ? 'Incoming video call' : 'Incoming voice call',
          'connecting' => 'Connecting…',
          'active' => _elapsed(s.started),
          _ => 'Call ended',
        };
        const shadow = [Shadow(blurRadius: 10, color: Colors.black54)];
        // Who and how long: always at the same place near the top, whatever the call does.
        final who = Column(mainAxisSize: MainAxisSize.min, children: [
          Text(name,
              maxLines: 1,
              textAlign: TextAlign.center,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white, fontSize: 30, fontWeight: FontWeight.w700, shadows: shadow)),
          const SizedBox(height: 6),
          Text(status,
              textAlign: TextAlign.center,
              style: TextStyle(
                  color: Colors.white.withValues(alpha: 0.78),
                  fontSize: 16,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  shadows: shadow)),
        ]);
        // How the call is going: just above the buttons, so nothing else moves when it changes.
        final way = wayText(node, s.kind, s.kind == PathKind.contact ? rtc.status(s.cid).via : null);
        final chips = [
          if (s.video && s.phase == 'active' && s.peerCamOff)
            const _Chip(icon: Icons.videocam_off_outlined, text: 'Camera off'),
          if (s.reconnecting)
            const _Chip(icon: Icons.sync, text: 'Reconnecting…')
          else if (way != null && !showRemote)
            _Chip(icon: Icons.lock_outline, text: way),
        ];
        return Material(
          color: kCallDark,
          child: Stack(fit: StackFit.expand, children: [
            if (showRemote)
              RTCVideoView(s.remoteR, objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover)
            else
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: RadialGradient(
                    center: const Alignment(0, -0.35),
                    radius: 1.1,
                    colors: [Color.lerp(kCallDark, kSky, 0.22)!, kCallDark],
                  ),
                ),
              ),
            // Over bright video, white text and buttons vanish: shade the top and bottom.
            if (showRemote) ...[
              Positioned(top: 0, left: 0, right: 0, height: pad.top + 180, child: const _Scrim(top: true)),
              Positioned(bottom: 0, left: 0, right: 0, height: pad.bottom + 240, child: const _Scrim(top: false)),
            ],
            Positioned(top: pad.top + _whoTop, left: 24, right: 24, child: who),
            // Their picture, at a fixed place in the middle, until their video plays.
            if (!showRemote)
              Positioned(
                top: pad.top + _whoTop + 96,
                bottom: pad.bottom + 190,
                left: 0,
                right: 0,
                child: Center(
                  child: _Pulse(
                    on: s.phase == 'calling' || s.phase == 'ringing',
                    child: Avatar(name: name, seed: s.cid, size: 136, photo: node.photos[s.cid]),
                  ),
                ),
              ),
            if (chips.isNotEmpty)
              Positioned(
                left: 24,
                right: 24,
                bottom: pad.bottom + 150,
                child: Wrap(alignment: WrapAlignment.center, spacing: 8, runSpacing: 8, children: chips),
              ),
            if (!showRemote)
              Positioned(
                top: pad.top + 14,
                left: 0,
                right: 0,
                child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  Icon(Icons.lock_outline, size: 13, color: Colors.white.withValues(alpha: 0.6)),
                  const SizedBox(width: 6),
                  Text('End-to-end encrypted · Skibo',
                      style: TextStyle(color: Colors.white.withValues(alpha: 0.6), fontSize: 12.5)),
                ]),
              ),
            if (s.video && s.local != null && !s.camOff && s.phase != 'ringing')
              Positioned(
                top: pad.top + _whoTop + 96,
                right: 16,
                width: 104,
                height: 148,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: RTCVideoView(s.localR, mirror: true, objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover),
                ),
              ),
            Positioned(
              left: 16,
              right: 16,
              bottom: pad.bottom + 36,
              child: s.phase == 'ringing' ? _incoming(rtc, s) : _controls(rtc, s),
            ),
          ]),
        );
      },
    );
  }

  /// Decline and Accept far apart, at the two sides, so the wrong one is hard to hit.
  Widget _incoming(Rtc rtc, CallSession s) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
          _Round(icon: Icons.call_end, label: 'Decline', color: kHangup, onTap: rtc.decline),
          if (s.video) _Round(icon: Icons.call, label: 'Voice only', onTap: () => rtc.accept(withVideo: false)),
          _Round(icon: s.video ? Icons.videocam : Icons.call, label: 'Accept', color: kAccept,
              onTap: () => rtc.accept(withVideo: true)),
        ]),
      );

  Widget _controls(Rtc rtc, CallSession s) => Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
        _Round(icon: s.muted ? Icons.mic_off : Icons.mic, label: s.muted ? 'Unmute' : 'Mute',
            active: s.muted, onTap: rtc.toggleMute),
        if (s.video) ...[
          _Round(icon: s.camOff ? Icons.videocam_off : Icons.videocam, label: 'Camera', active: s.camOff, onTap: rtc.toggleCamera),
          _Round(icon: Icons.cameraswitch_outlined, label: 'Flip', onTap: rtc.switchCamera),
        ] else
          _Round(icon: s.speaker ? Icons.volume_up : Icons.hearing, label: 'Speaker', active: s.speaker, onTap: rtc.toggleSpeaker),
        _Round(icon: Icons.call_end, label: 'End', color: kHangup, onTap: rtc.hangup),
      ]);

  /// Where the name sits, below the "end-to-end encrypted" line.
  static const _whoTop = 64.0;

  String _elapsed(DateTime? start) {
    if (start == null) return '';
    final d = DateTime.now().difference(start);
    return '${d.inMinutes}:${two(d.inSeconds % 60)}';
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
    return MergeSemantics(child: Semantics(button: true, child: Column(mainAxisSize: MainAxisSize.min, children: [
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
    ])));
  }
}

class _Chip extends StatelessWidget {
  final IconData icon;
  final String text;
  const _Chip({required this.icon, required this.text});

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(20)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, size: 14, color: Colors.white),
          const SizedBox(width: 6),
          Text(text, style: const TextStyle(color: Colors.white, fontSize: 13)),
        ]),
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
      builder: (context, child) => Stack(alignment: Alignment.center, clipBehavior: Clip.none, children: [
        for (final phase in const [0.0, 0.5])
          Builder(builder: (_) {
            final t = (_c.value + phase) % 1.0;
            return Container(
              width: 136 * (1 + t * 0.45),
              height: 136 * (1 + t * 0.45),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white.withValues(alpha: 0.22 * (1 - t)), width: 2),
              ),
            );
          }),
        child!,
      ]),
    );
  }
}
