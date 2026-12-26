import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../core/node.dart';
import 'widgets.dart';

/// Android plays one thing at a time: whoever prepares last has the player.
/// Each player takes a number here, and [mediaSession] says whose turn it is,
/// so that a voice note in a bubble stops when another one starts.
int nextMediaSession() => ++_sessions;
int _sessions = 0;
final mediaSession = ValueNotifier<int?>(null);

/// A photo is zoomable. Audio and video use the Android decoder with an
/// Android content URI and a Flutter texture.
Future<void> viewMedia(
  BuildContext context,
  AppState app,
  MediaKind kind,
  Uint8List? bytes,
  String caption, {
  String? handle,
  String? location,
  Msg? message,
}) => Navigator.of(context).push<void>(
  MaterialPageRoute(
    fullscreenDialog: true,
    builder: (_) => _Viewer(
      app: app,
      kind: kind,
      bytes: bytes,
      caption: caption,
      handle: handle,
      location: location,
      message: message,
    ),
  ),
);

class _Viewer extends StatefulWidget {
  final AppState app;
  final MediaKind kind;
  final Uint8List? bytes;
  final String? handle, location;
  final String caption;
  final Msg? message;
  const _Viewer({
    required this.app,
    required this.kind,
    required this.bytes,
    required this.caption,
    this.message,
    this.handle,
    this.location,
  });

  @override
  State<_Viewer> createState() => _ViewerState();
}

class _ViewerState extends State<_Viewer> with WidgetsBindingObserver {
  final _session = nextMediaSession();
  Timer? _poll;
  StreamSubscription<KEvent>? _changes;
  bool _playing = false, _failed = false, _reading = false;
  int _duration = 0, _position = 0;
  double? _drag;
  int? _texture;
  double _ratio = 1;
  bool get _photo => widget.kind == MediaKind.photo;

  @override
  void initState() {
    super.initState();
    if (widget.message != null) {
      _changes = widget.app.node.events.listen((e) {
        if (!mounted || !{'deleted', 'cleared'}.contains(e.type) || widget.message?.st != 'deleted') return;
        final route = ModalRoute.of(context);
        if (route != null && route.isActive) Navigator.of(context).removeRoute(route);
      });
    }
    if (_photo) return;
    WidgetsBinding.instance.addObserver(this);
    widget.app.rtc?.call.addListener(_callChanged);
    unawaited(_prepare());
  }

  Future<void> _prepare() async {
    mediaSession.value = _session;
    final result = await widget.app.native
        .prepareMedia(
          _session,
          widget.bytes,
          video: widget.kind == MediaKind.video,
          handle: widget.handle,
          location: widget.location,
        )
        .timeout(const Duration(seconds: 15), onTimeout: () => null);
    if (!mounted) return;
    if (result == null) {
      setState(() => _failed = true);
      return;
    }
    setState(() {
      _duration = result['duration'] as int;
      _texture = result['texture'] as int?;
      if (_texture != null) _ratio = (result['width'] as int) / (result['height'] as int);
    });
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
        widget.app.rtc?.call.value == null &&
        ModalRoute.of(context)?.isCurrent == true) {
      await _control('play');
    }
    if (!mounted) return;
    _poll = Timer.periodic(const Duration(milliseconds: 350), (_) {
      if (_playing && !_reading) unawaited(_control('status'));
    });
  }

  Future<void> _control(String action, [int? position]) async {
    if (_failed || _duration == 0) return;
    _reading = true;
    final result = await widget.app.native.controlMedia(_session, action, position);
    _reading = false;
    if (!mounted) return;
    setState(() {
      _failed = result == null;
      _playing = result?['playing'] == true;
      _position = (result?['position'] as int? ?? 0).clamp(0, _duration);
    });
  }

  void _callChanged() {
    if (widget.app.rtc?.call.value != null) unawaited(_control('pause'));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) unawaited(_control('pause'));
  }

  @override
  void dispose() {
    _changes?.cancel();
    if (!_photo) {
      _poll?.cancel();
      WidgetsBinding.instance.removeObserver(this);
      widget.app.rtc?.call.removeListener(_callChanged);
      unawaited(widget.app.native.controlMedia(_session, 'close'));
      if (mediaSession.value == _session) mediaSession.value = null;
    }
    super.dispose();
  }

  String _time(int t) => '${t ~/ 60000}:${two(t ~/ 1000 % 60)}';

  @override
  Widget build(BuildContext context) {
    const error = Text('This phone couldn’t open the attachment.', textAlign: TextAlign.center);
    return Scaffold(
      appBar: AppBar(title: Text(widget.kind.label)),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: Center(
                child: _photo
                    ? InteractiveViewer(
                        maxScale: 6,
                        child: Image(
                          image: ResizeImage(
                            MemoryImage(widget.bytes!),
                            width: 2048,
                            height: 2048,
                            policy: ResizeImagePolicy.fit,
                          ),
                          fit: BoxFit.contain,
                          errorBuilder: (_, _, _) => error,
                        ),
                      )
                    : _failed
                    ? error
                    : _duration == 0
                    ? const CircularProgressIndicator()
                    : _texture != null
                    ? AspectRatio(
                        aspectRatio: _ratio,
                        child: Texture(textureId: _texture!),
                      )
                    : Icon(Icons.graphic_eq_rounded, size: 92, color: Theme.of(context).colorScheme.primary),
              ),
            ),
            if (!_photo && !_failed && _duration > 0)
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 4, 16, 12),
                child: Row(
                  children: [
                    IconButton.filled(
                      tooltip: _playing ? 'Pause' : 'Play',
                      onPressed: () => _control(_playing ? 'pause' : 'play'),
                      icon: Icon(_playing ? Icons.pause_rounded : Icons.play_arrow_rounded),
                    ),
                    Expanded(
                      child: Slider(
                        value: _drag ?? _position.toDouble(),
                        max: _duration.toDouble(),
                        onChanged: (v) => setState(() => _drag = v),
                        onChangeEnd: (v) {
                          setState(() => _drag = null);
                          unawaited(_control('seek', v.round()));
                        },
                      ),
                    ),
                    Text('${_time(_drag?.round() ?? _position)} / ${_time(_duration)}'),
                  ],
                ),
              ),
            if (widget.caption.isNotEmpty)
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .22),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
                  child: Text(widget.caption, textAlign: TextAlign.center),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
