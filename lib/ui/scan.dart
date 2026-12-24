import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../core/invite.dart';

/// The back camera, looking for a Skibo code: an invite or a connection link.
/// Closes with the link once it sees one. The pictures stay on this phone.
class ScanScreen extends StatefulWidget {
  final AppState app;
  const ScanScreen({super.key, required this.app});
  @override
  State<ScanScreen> createState() => _ScanScreenState();
}

class _ScanScreenState extends State<ScanScreen> with WidgetsBindingObserver {
  final _picture = RTCVideoRenderer();
  Future<void>? _ready;
  MediaStream? _stream;
  Future<void> _turn = Future.value();

  /// Skibo is off the screen, or a call covers it and may want the camera.
  bool _hidden = false, _away = false;
  bool _blocked = false, _other = false, _torch = false, _light = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.app.rtc?.call.addListener(_look);
    _next();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Not on "inactive": Android's question about the camera causes it too.
    if (state == AppLifecycleState.inactive) return;
    _hidden = state != AppLifecycleState.resumed;
    _look();
  }

  void _look() {
    final away = _hidden || widget.app.rtc?.call.value != null;
    if (away == _away) return;
    _away = away;
    _next();
  }

  /// Opens or closes the camera, one after the other.
  void _next() => _turn = _turn.then((_) => _away || !mounted ? _close() : _open());

  Future<void> _open() async {
    if (_stream != null) return;
    try {
      await (_ready ??= _picture.initialize());
      final s = _stream = await navigator.mediaDevices.getUserMedia({
        'audio': false,
        // An invite is a dense code: the more detail, the better.
        'video': {'facingMode': 'environment', 'width': 1920, 'height': 1080},
      });
      if (_away || !mounted) return; // closed in the next turn
      _picture.srcObject = s;
      setState(() => _blocked = false);
      unawaited(_read(s));
      final torch = await s.getVideoTracks().first.hasTorch();
      if (mounted) setState(() => _torch = torch);
    } catch (_) {
      if (mounted && _stream == null) setState(() => _blocked = true);
    }
  }

  Future<void> _close() async {
    final s = _stream;
    _stream = null;
    if (s == null) return;
    await widget.app.native.scanStop();
    if (mounted) setState(() => _torch = _light = false);
    try {
      _picture.srcObject = null;
      for (final t in s.getTracks()) {
        await t.stop();
      }
      await s.dispose();
    } catch (_) {}
  }

  Future<void> _read(MediaStream s) async {
    final id = s.getVideoTracks().first.id!;
    while (true) {
      final text = await widget.app.native.scanCode(id);
      if (!mounted || _stream != s || text == null) return;
      if (Invite.parse(text) != null || linkCode('connect', text) != null) {
        unawaited(HapticFeedback.mediumImpact());
        return Navigator.of(context).pop(text);
      }
      setState(() => _other = true);
      await Future<void>.delayed(const Duration(seconds: 1));
      if (!mounted || _stream != s) return;
    }
  }

  Future<void> _switchLight() async {
    final on = !_light;
    try {
      await _stream?.getVideoTracks().first.setTorch(on);
      if (mounted) setState(() => _light = on);
    } catch (_) {}
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.app.rtc?.call.removeListener(_look);
    unawaited(
      _turn.then((_) => _close()).then((_) async {
        if (_picture.textureId != null) await _picture.dispose();
      }),
    );
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Colors.black,
    extendBodyBehindAppBar: true,
    appBar: AppBar(
      title: const Text('Scan a code'),
      backgroundColor: Colors.transparent,
      foregroundColor: Colors.white,
      systemOverlayStyle: SystemUiOverlayStyle.light,
      actions: [
        if (_torch)
          IconButton(
            icon: Icon(_light ? Icons.flashlight_off_rounded : Icons.flashlight_on_rounded),
            tooltip: _light ? 'Light off' : 'Light on',
            onPressed: _switchLight,
          ),
      ],
    ),
    body: _blocked ? _noCamera(context) : _camera(context),
  );

  Widget _camera(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final side = (box.biggest.shortestSide * .8).clamp(0.0, 420.0);
      final hole = Rect.fromCenter(center: Offset(box.maxWidth / 2, box.maxHeight * .45), width: side, height: side);
      return Stack(
        fit: StackFit.expand,
        children: [
          if (_stream != null) RTCVideoView(_picture, objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover),
          CustomPaint(painter: _Frame(hole)),
          Positioned(
            left: 28,
            right: 28,
            top: hole.bottom + 24,
            child: Text(
              _other
                  ? 'That isn’t a Skibo code. On your friend’s phone, tap the QR code icon at the top of Chats.'
                  : 'Point the camera at your friend’s code. They find it with the QR code icon at the top of Chats.',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white, fontSize: 16, height: 1.35),
            ),
          ),
        ],
      );
    },
  );

  Widget _noCamera(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.no_photography_outlined, color: Colors.white, size: 48),
          const SizedBox(height: 16),
          const Text(
            'Skibo can’t use the camera. Allow it in Android’s settings, then come back here.',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.white, fontSize: 16, height: 1.35),
          ),
          const SizedBox(height: 20),
          FilledButton(onPressed: widget.app.native.openAppSettings, child: const Text('Open settings')),
        ],
      ),
    ),
  );
}

/// Dims all but the square to hold the code in.
class _Frame extends CustomPainter {
  final Rect hole;
  const _Frame(this.hole);

  @override
  void paint(Canvas canvas, Size size) {
    final r = RRect.fromRectAndRadius(hole, const Radius.circular(28));
    canvas.drawPath(
      Path()
        ..fillType = PathFillType.evenOdd
        ..addRect(Offset.zero & size)
        ..addRRect(r),
      Paint()..color = const Color(0x8C000000),
    );
    canvas.drawRRect(
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3
        ..color = Colors.white,
    );
  }

  @override
  bool shouldRepaint(_Frame old) => old.hole != hole;
}
