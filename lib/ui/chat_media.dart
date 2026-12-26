import 'dart:async';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../core/node.dart';
import 'audio_list.dart';
import 'backup.dart' show sizeText;
import 'media_viewer.dart';
import 'photos.dart';

class MediaDraft {
  final Attachment attachment;
  final String? handle;
  final Uint8List? bytes;
  MediaKind get kind => attachment.kind;

  MediaDraft.memory(MediaKind kind, Uint8List data)
    : attachment = Attachment.create(kind, data),
      bytes = data,
      handle = null;

  /// [ms]: how long it plays, when Android does not say.
  MediaDraft.picked(MediaKind kind, Map data, {int ms = 0})
    : attachment = Attachment.describe(
        kind,
        data['size'] as int,
        name: data['name'] as String? ?? '',
        mime: data['mime'] as String? ?? '',
        ms: data['duration'] is int && data['duration'] as int > 0 ? data['duration'] as int : ms,
      ),
      handle = data['handle'] as String,
      bytes = null;

  void discard(AppState app) {
    if (handle != null) unawaited(app.native.discardDraft(handle!));
  }
}

IconData mediaIcon(MediaKind kind) => switch (kind) {
  MediaKind.photo => Icons.photo_outlined,
  MediaKind.video => Icons.videocam_outlined,
  MediaKind.audio => Icons.headphones_rounded,
  MediaKind.voice => Icons.mic_rounded,
  MediaKind.file => Icons.insert_drive_file_outlined,
};

void mediaNotice(BuildContext context, String message) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Text(message),
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.fromLTRB(12, 8, 12, 72),
      ),
    );
}

Future<Picked?> chooseMedia(BuildContext context, AppState app, VoidCallback onPicking) async {
  final source = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    useSafeArea: true,
    builder: (ctx) => SafeArea(
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.only(bottom: 12),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
            child: Text('Attach media', style: Theme.of(ctx).textTheme.titleLarge),
          ),
          for (final (id, label, icon) in [
            ('camera', 'Take a photo', Icons.photo_camera_outlined),
            ('photo', 'Choose a photo', Icons.photo_library_outlined),
            ('video', 'Choose a video', Icons.videocam_outlined),
            ('audio', 'Choose audio', Icons.headphones_rounded),
            ('file', 'Choose a file', Icons.insert_drive_file_outlined),
            ('voice', 'Record a voice note', Icons.mic_rounded),
          ])
            ListTile(
              leading: Icon(icon, color: Theme.of(ctx).colorScheme.primary),
              title: Text(label),
              onTap: () => Navigator.pop(ctx, id),
            ),
        ],
      ),
    ),
  );
  if (source == null || !context.mounted) return null;
  onPicking();
  try {
    final kind = source == 'camera' ? MediaKind.photo : MediaKind.values.byName(source);
    if (kind == MediaKind.voice) return await recordVoice(context, app);
    final storage = kind.gallery && await app.native.galleryAccess();
    if (!context.mounted) return null;
    if (source == 'camera') {
      final raw = await pickPhoto(context, PhotoChoice.camera, maxSide: 2048, quality: 92);
      if (raw == null) return null;
      return (draft: MediaDraft.memory(kind, (await _photo(app, raw))!), send: false);
    }
    final raw = kind == MediaKind.audio && storage ? await pickAudio(context, app) : await app.native.pickMedia(source);
    if (raw == null) return null;
    return (draft: raw is Map ? MediaDraft.picked(kind, raw) : MediaDraft.memory(kind, raw as Uint8List), send: false);
  } catch (_) {
    if (context.mounted) mediaNotice(context, 'Couldn’t open that file. Try another one.');
    return null;
  }
}

/// What was chosen or recorded, and whether to send it at once ([Picked.send],
/// from the voice recorder) or show it as a draft first.
typedef Picked = ({MediaDraft draft, bool send});

Future<Picked?> recordVoice(BuildContext context, AppState app) async {
  if (app.rtc?.call.value != null) {
    mediaNotice(context, 'End your call before recording.');
    return null;
  }
  await app.native.galleryAccess();
  if (!context.mounted) return null;
  final ok = await app.native.voiceAccess();
  if (!context.mounted) return null;
  if (!ok || app.rtc?.call.value != null) {
    mediaNotice(context, 'Microphone access is needed to record a voice note.');
    return null;
  }
  return showModalBottomSheet<Picked>(
    context: context,
    isDismissible: false,
    enableDrag: false,
    useSafeArea: true,
    builder: (_) => _Recorder(app),
  );
}

class _Recorder extends StatefulWidget {
  final AppState app;
  const _Recorder(this.app);
  @override
  State<_Recorder> createState() => _RecorderState();
}

class _RecorderState extends State<_Recorder> with WidgetsBindingObserver {
  Timer? timer;
  final elapsed = Stopwatch();
  bool finishing = false;
  AppState get app => widget.app;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    app.rtc?.call.addListener(_call);
    unawaited(_start());
  }

  Future<void> _start() async {
    if (app.rtc?.call.value != null || !await app.native.voiceStart()) {
      if (mounted && !finishing) {
        mediaNotice(context, 'Couldn’t start the microphone.');
        Navigator.pop(context);
      }
      return;
    }
    if (!mounted || finishing) return;
    elapsed.start();
    // Often enough that the seconds turn on time.
    setState(() => timer = Timer.periodic(const Duration(milliseconds: 200), (_) => setState(() {})));
  }

  void _call() {
    if (app.rtc?.call.value != null) unawaited(_end(false));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) unawaited(_end(false));
  }

  /// [keep]: to look at first, or with [send] to send at once.
  Future<void> _end(bool keep, {bool send = false}) async {
    if (finishing) return;
    setState(() => finishing = true);
    timer?.cancel();
    elapsed.stop();
    final owner = app;
    final result = await owner.native.voiceStop(keep);
    final draft = result == null ? null : MediaDraft.picked(MediaKind.voice, result, ms: elapsed.elapsedMilliseconds);
    if (!mounted) {
      draft?.discard(owner);
      return;
    }
    if (keep && draft == null) mediaNotice(context, 'Couldn’t save the voice note. Try a longer recording.');
    final route = ModalRoute.of(context);
    if (route?.isCurrent == true) {
      Navigator.pop(context, draft == null ? null : (draft: draft, send: send));
    } else if (route != null && route.isActive) {
      draft?.discard(app);
      Navigator.of(context).removeRoute(route);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    app.rtc?.call.removeListener(_call);
    timer?.cancel();
    if (!finishing) unawaited(app.native.voiceStop(false));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme, text = Theme.of(context).textTheme;
    final ms = elapsed.elapsedMilliseconds, started = timer != null || finishing;
    final ready = timer != null && !finishing;
    // The dot blinks while the microphone listens.
    final on = !started || finishing || ms % 1000 < 600;
    return SafeArea(
      child: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 28, 24, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AnimatedOpacity(
                    opacity: on ? 1 : .15,
                    duration: const Duration(milliseconds: 180),
                    child: Container(
                      width: 10,
                      height: 10,
                      decoration: BoxDecoration(color: cs.error, shape: BoxShape.circle),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    !started
                        ? 'Starting microphone…'
                        : finishing
                        ? 'Saving…'
                        : 'Recording',
                    style: text.titleSmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              // How long it is so far, big enough to read at a glance.
              Text(
                clockText(ms),
                semanticsLabel: 'Length ${clockText(ms)}',
                style: text.displayMedium?.copyWith(
                  color: cs.onSurface,
                  fontWeight: FontWeight.w300,
                  fontFeatures: const [ui.FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(height: 22),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _RecorderChoice(
                    icon: Icons.delete_outline_rounded,
                    label: 'Cancel',
                    onTap: finishing ? null : () => _end(false),
                  ),
                  _RecorderChoice(icon: Icons.stop_rounded, label: 'Review', onTap: ready ? () => _end(true) : null),
                  _RecorderChoice(
                    icon: Icons.send_rounded,
                    label: 'Send',
                    main: true,
                    onTap: ready ? () => _end(true, send: true) : null,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A round button with its name under it. The name can be tapped too.
class _RecorderChoice extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool main;
  const _RecorderChoice({required this.icon, required this.label, required this.onTap, this.main = false});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final size = main ? 64.0 : 56.0;
    final style = IconButton.styleFrom(fixedSize: Size.square(size));
    final button = main
        ? IconButton.filled(onPressed: onTap, tooltip: label, style: style, icon: Icon(icon, size: 28))
        : IconButton.filledTonal(onPressed: onTap, tooltip: label, style: style, icon: Icon(icon, size: 26));
    return SizedBox(
      width: 88,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(height: 64, child: Center(child: button)),
          const SizedBox(height: 6),
          ExcludeSemantics(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: onTap == null ? cs.onSurface.withValues(alpha: .38) : cs.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Re-encode only the visible pixels. Keep orientation, drop EXIF location
/// and camera metadata, and bound the decoded size of high resolution photos.
Future<Uint8List?> _photo(AppState app, Uint8List raw) async {
  final codec = await ui.instantiateImageCodecWithSize(
    await ui.ImmutableBuffer.fromUint8List(raw),
    getTargetSize: (width, height) {
      final scale = min(1.0, 2048 / max(width, height));
      return ui.TargetImageSize(width: max(1, (width * scale).round()), height: max(1, (height * scale).round()));
    },
  );
  try {
    final image = (await codec.getNextFrame()).image;
    try {
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      return png == null ? null : await app.native.jpeg(Uint8List.sublistView(png), quality: 86);
    } finally {
      image.dispose();
    }
  } finally {
    codec.dispose();
  }
}

class DraftPreview extends StatelessWidget {
  final MediaDraft draft;
  final VoidCallback? remove, open;
  const DraftPreview({super.key, required this.draft, required this.remove, required this.open});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      color: cs.surfaceContainerHigh,
      child: ListTile(
        contentPadding: const EdgeInsets.fromLTRB(10, 4, 6, 4),
        onTap: open,
        leading: ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: SizedBox.square(
            dimension: 50,
            child: draft.kind == MediaKind.photo
                ? Image.memory(
                    draft.bytes!,
                    fit: BoxFit.cover,
                    cacheWidth: 150,
                    errorBuilder: (_, _, _) => const Icon(Icons.broken_image_outlined),
                  )
                : ColoredBox(
                    color: cs.primaryContainer,
                    child: Icon(mediaIcon(draft.kind), color: cs.onPrimaryContainer),
                  ),
          ),
        ),
        title: Text(
          '${draft.attachment.label} · ${sizeText(draft.attachment.size)}',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Text(
          draft.kind == MediaKind.file
              ? 'File · Original quality'
              : draft.attachment.ms > 0
              ? '${clockText(draft.attachment.ms)} · Tap to listen'
              : 'Tap to preview',
        ),
        trailing: IconButton(icon: const Icon(Icons.close_rounded), tooltip: 'Remove attachment', onPressed: remove),
      ),
    );
  }
}

/// Plays voice notes and audio files inside a chat, one at a time, while the
/// user goes on reading and writing. It belongs to the chat screen, not to a
/// bubble: a bubble scrolled out of sight is thrown away, the sound is not.
class ChatAudio extends ChangeNotifier with WidgetsBindingObserver {
  final AppState app;
  final String cid;
  ChatAudio(this.app, this.cid) {
    mediaSession.addListener(_taken);
    app.rtc?.call.addListener(_call);
    WidgetsBinding.instance.addObserver(this);
  }

  /// The message that is playing, or paused part of the way through.
  Msg? msg;
  int duration = 0, position = 0;
  bool playing = false, loading = false;
  int? _session;
  Timer? _poll;
  bool _reading = false, _disposed = false;

  bool isFor(Msg m) => msg?.id == m.id;

  /// How long it plays: from the player once it is ready, until then as the
  /// sender saved it.
  int get length => duration > 0 ? duration : msg?.media?.ms ?? 0;
  bool get _mine => _session != null && mediaSession.value == _session;

  /// Plays [m], or pauses it. Returns what to tell the user if it cannot.
  Future<String?> toggle(Msg m) async {
    if (loading) return null;
    if (isFor(m) && _mine && duration > 0) {
      await _control(playing ? 'pause' : 'play');
      return null;
    }
    if (app.rtc?.call.value != null) return 'End your call before playing this.';
    final from = isFor(m) ? position : 0;
    _poll?.cancel();
    _poll = null;
    msg = m;
    duration = isFor(m) ? duration : 0;
    position = from;
    playing = false;
    loading = true;
    _changed();
    try {
      final node = app.node;
      // Received audio goes to the gallery as soon as it is complete; until
      // then, and for my own while it is sending, it is read from here.
      if (!node.inGallery(m) && m.complete && await app.native.galleryAccess()) await node.publish(cid, m);
      final location = node.inGallery(m) ? m.location : null;
      final bytes = location == null ? await node.mediaBytes(cid, m) : null;
      if (_disposed || !isFor(m)) return null;
      final s = _session = nextMediaSession();
      mediaSession.value = s;
      final r = await app.native
          .prepareMedia(s, bytes, video: false, location: location)
          .timeout(const Duration(seconds: 15), onTimeout: () => null);
      if (_disposed || s != _session || !_mine) return null;
      if (r == null) {
        msg = null;
        return 'This phone couldn’t play it.';
      }
      duration = r['duration'] as int;
      if (from > 0 && from < duration) await app.native.controlMedia(s, 'seek', from);
      loading = false;
      await _control('play');
      return null;
    } catch (_) {
      if (isFor(m)) msg = null;
      return 'This recording is unavailable on this phone.';
    } finally {
      loading = false;
      _changed();
    }
  }

  /// Moves to [ms]. Before it plays, it starts there.
  Future<void> seek(Msg m, int ms) async {
    if (!isFor(m)) {
      if (playing) await _control('pause');
      msg = m;
      duration = 0;
    }
    position = ms;
    _changed();
    if (_mine && duration > 0) await _control('seek', ms);
  }

  /// Stops and forgets what was playing.
  void stop() {
    _poll?.cancel();
    _poll = null;
    final s = _session;
    if (s != null && mediaSession.value == s) {
      unawaited(app.native.controlMedia(s, 'close'));
      mediaSession.value = null;
    }
    _session = null;
    msg = null;
    playing = false;
    duration = position = 0;
    _changed();
  }

  Future<void> _control(String action, [int? at]) async {
    final s = _session;
    if (s == null || !_mine) return;
    if (action == 'status') {
      if (_reading) return;
      _reading = true;
    }
    final Map? r;
    try {
      r = await app.native.controlMedia(s, action, at);
    } finally {
      if (action == 'status') _reading = false;
    }
    if (_disposed || s != _session) return;
    if (r == null) {
      _stopped();
      return;
    }
    final now = r['playing'] == true;
    final pos = (r['position'] as int? ?? 0).clamp(0, duration);
    // It stopped by itself: at the end. Back to the start, like a tape.
    final ended = action == 'status' && playing && !now;
    playing = now;
    position = ended ? 0 : pos;
    if (ended) unawaited(app.native.controlMedia(s, 'seek', 0));
    if (playing) {
      _poll ??= Timer.periodic(const Duration(milliseconds: 250), (_) => unawaited(_control('status')));
    } else {
      _poll?.cancel();
      _poll = null;
    }
    _changed();
  }

  void _stopped() {
    _poll?.cancel();
    _poll = null;
    playing = false;
    _changed();
  }

  // Someone else took the player: the full screen viewer, or another chat.
  void _taken() {
    if (_session != null && !_mine && (playing || loading)) {
      loading = false;
      _stopped();
    }
  }

  void _call() {
    if (app.rtc?.call.value != null && playing) unawaited(_control('pause'));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && playing) unawaited(_control('pause'));
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    stop();
    _disposed = true;
    mediaSession.removeListener(_taken);
    app.rtc?.call.removeListener(_call);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}

/// Minutes and seconds, as on a player.
String clockText(int ms) => '${ms ~/ 60000}:${(ms ~/ 1000 % 60).toString().padLeft(2, '0')}';

/// What is playing in this chat, above the messages: it can be paused or
/// closed while its bubble is far up.
class NowPlaying extends StatelessWidget {
  final ChatAudio audio;

  /// Who sent it, if not me.
  final String Function(Msg) name;
  const NowPlaying({super.key, required this.audio, required this.name});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: audio,
    builder: (context, _) {
      final m = audio.msg;
      if (m == null || (!audio.playing && !audio.loading && audio.position == 0)) return const SizedBox.shrink();
      final cs = Theme.of(context).colorScheme;
      final who = m.out ? 'You' : name(m);
      final what = m.media!.kind == MediaKind.voice ? 'Voice note' : 'Audio';
      return Material(
        color: cs.surfaceContainer,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 0),
          child: Row(
            children: [
              IconButton(
                tooltip: audio.playing ? 'Pause' : 'Play',
                onPressed: () async {
                  final why = await audio.toggle(m);
                  if (why != null && context.mounted) mediaNotice(context, why);
                },
                icon: Icon(audio.playing ? Icons.pause_rounded : Icons.play_arrow_rounded, color: cs.primary),
              ),
              Expanded(
                child: Text(
                  '$what · $who',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13.5, color: cs.onSurface, fontWeight: FontWeight.w600),
                ),
              ),
              if (audio.length > 0)
                Text(
                  '${clockText(audio.position)} / ${clockText(audio.length)}',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: cs.onSurfaceVariant,
                    fontFeatures: const [ui.FontFeature.tabularFigures()],
                  ),
                ),
              IconButton(
                tooltip: 'Stop',
                onPressed: audio.stop,
                icon: Icon(Icons.close_rounded, size: 20, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
      );
    },
  );
}

/// A round button in a bubble: play, download, or unsend with the progress
/// around it. [dark]: on a photo or video.
class _Round extends StatelessWidget {
  final IconData icon;
  final String? tooltip, label;
  final VoidCallback? onTap;
  final double? progress;
  final bool busy, dark;
  final Color color;
  final double size;
  const _Round({
    required this.icon,
    required this.color,
    this.tooltip,
    this.label,
    this.onTap,
    this.progress,
    this.busy = false,
    this.dark = false,
    this.size = 44,
  });

  @override
  Widget build(BuildContext context) {
    final fg = dark ? Colors.white : color;
    Widget circle = SizedBox.square(
      dimension: size,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Material(
            color: dark ? Colors.black.withValues(alpha: .5) : color.withValues(alpha: .13),
            shape: const CircleBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onTap,
              child: SizedBox.expand(
                child: Icon(icon, color: fg, size: size * .52),
              ),
            ),
          ),
          if (busy || progress != null)
            Positioned.fill(
              child: IgnorePointer(
                child: CircularProgressIndicator(
                  value: busy ? null : progress,
                  strokeWidth: 2.5,
                  color: fg,
                  backgroundColor: busy ? null : fg.withValues(alpha: .2),
                ),
              ),
            ),
        ],
      ),
    );
    circle = Semantics(button: onTap != null, label: tooltip, excludeSemantics: true, child: circle);
    if (tooltip != null && onTap != null) circle = Tooltip(message: tooltip, child: circle);
    if (label == null) return circle;
    return Column(mainAxisSize: MainAxisSize.min, children: [circle, const SizedBox(height: 6), _Pill(label!)]);
  }
}

/// A few white words on a dark pill, over a photo or video.
class _Pill extends StatelessWidget {
  final String text;
  final IconData? icon;
  const _Pill(this.text, {this.icon});

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    decoration: BoxDecoration(color: Colors.black.withValues(alpha: .5), borderRadius: BorderRadius.circular(10)),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (icon != null) ...[Icon(icon, size: 15, color: Colors.white), const SizedBox(width: 4)],
        Flexible(
          child: Text(
            text,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w500),
          ),
        ),
      ],
    ),
  );
}

/// The kind of a file, as its ending says: PDF, ZIP, DOCX.
String _ending(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || name.length - dot > 6) return '';
  final e = name.substring(dot + 1).toUpperCase();
  return RegExp(r'^[A-Z0-9]{1,5}$').hasMatch(e) ? e : '';
}

/// Only load image bytes for a visible bubble. Never decode a video until the
/// user taps its play button. Voice notes and audio play in the chat.
class ChatAttachment extends StatefulWidget {
  final AppState app;
  final String cid;
  final Msg message;
  final Color color;

  /// Plays voice notes and audio in this chat.
  final ChatAudio? audio;

  /// In the bottom corner of a photo or video: the time and ticks, when no
  /// caption goes under it.
  final Widget? corner;

  /// At the end of a voice note's, audio's or file's last line: the time and
  /// ticks, when no caption goes under it. No line of their own.
  final Widget? meta;

  /// How wide [meta] is, with a gap: the room a line keeps for it at its end.
  final double metaRoom;
  const ChatAttachment({
    super.key,
    required this.app,
    required this.cid,
    required this.message,
    required this.color,
    this.audio,
    this.corner,
    this.meta,
    this.metaRoom = 0,
  });

  /// Photos and videos fill their bubble; the others are a row.
  static bool tile(Msg m) =>
      m.media != null && m.st != 'cancelled' && (m.media!.kind == MediaKind.photo || m.media!.kind == MediaKind.video);

  /// A voice note, audio or a file: it can carry the time and ticks on its own line ([meta]).
  static bool row(Msg m) => m.media != null && m.st != 'cancelled' && !tile(m);

  /// How wide photos, videos and players are in a bubble.
  static double width(BuildContext context) => min(MediaQuery.sizeOf(context).width * .72, 300);

  @override
  State<ChatAttachment> createState() => _ChatAttachmentState();
}

class _ChatAttachmentState extends State<ChatAttachment> with WidgetsBindingObserver {
  String _location = '';
  bool _missing = false;
  Timer? _check;
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _location = m.location;
    if (m.location.startsWith('private:')) {
      // Recover an interrupted save after an app restart.
      unawaited(widget.app.node.publish(widget.cid, m));
    }
    unawaited(_validate());
    _check = Timer.periodic(const Duration(seconds: 15), (_) {
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) unawaited(_validate());
    });
  }

  @override
  void didUpdateWidget(ChatAttachment oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_location != m.location) {
      _location = m.location;
      _forgetPhoto();
      _missing = false;
      unawaited(_validate());
    }
  }

  Future<void> _validate() async {
    if (_checking || !_whole) return;
    _checking = true;
    final location = m.location;
    try {
      final missing = !await widget.app.node.available(widget.cid, m);
      if (mounted && location == m.location && missing != _missing) {
        setState(() {
          _missing = missing;
          _forgetPhoto();
        });
      }
    } finally {
      _checking = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_validate());
  }

  @override
  void dispose() {
    _check?.cancel();
    _listen(null);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<Uint8List>? _image;
  bool _opening = false;

  // The photo as drawn, and its shape once it is known.
  Uint8List? _bytes;
  ImageProvider? _provider;
  double? _aspect;
  (ImageStream, ImageStreamListener)? _stream;

  void _forgetPhoto() {
    _image = null;
    _bytes = null;
    _provider = null;
    _aspect = null;
    _listen(null);
  }

  void _listen((ImageStream, ImageStreamListener)? s) {
    final old = _stream;
    if (old != null) old.$1.removeListener(old.$2);
    _stream = s;
    s?.$1.addListener(s.$2);
  }

  ImageProvider _photo(Uint8List bytes) {
    final had = _provider;
    if (had != null && identical(bytes, _bytes)) return had;
    _bytes = bytes;
    final p = _provider = ResizeImage(MemoryImage(bytes), width: 800, height: 800, policy: ResizeImagePolicy.fit);
    late final ImageStreamListener l;
    l = ImageStreamListener((info, _) {
      final w = info.image.width, h = info.image.height;
      info.dispose();
      // It can come at once, while this bubble is being built.
      scheduleMicrotask(() {
        if (mounted && identical(_provider, p) && w > 0 && h > 0) setState(() => _aspect = w / h);
      });
    }, onError: (_, _) {});
    _listen((p.resolve(ImageConfiguration.empty), l));
    return p;
  }

  Msg get m => widget.message;
  Attachment get a => m.media!;
  bool get _available => !_missing && (m.canUnsend || m.complete);

  /// Null: a chat with one contact.
  Group? get _g => widget.app.node.groups[widget.cid];

  /// All of it is here. What I send to a group stays, for whoever gets it later.
  bool get _whole => m.complete || (_g != null && m.canUnsend);

  /// Whether files may come in this chat.
  bool get _open {
    if (_g case final g?) return g.active;
    final c = widget.app.node.contacts[widget.cid];
    return c != null && !c.blocked && c.known;
  }

  Future<Uint8List> _photoBytes() => widget.app.node.inGallery(m)
      ? widget.app.native.galleryPhoto(m.location)
      : widget.app.node.mediaBytes(widget.cid, m);

  Future<void> _tap() async {
    final app = widget.app, cid = widget.cid;
    if (_opening) return;
    if (!_available) {
      if (m.out || !_open) return;
      final group = _g != null;
      if (m.st != 'waiting') {
        await app.native.galleryAccess();
        await app.node.requestMedia(cid, m);
        if (group) app.rtc!.media.retry(m);
      } else if (group) {
        app.rtc!.media.retry(m);
        app.node.seekFile(cid, m, now: true);
      } else {
        app.rtc!.retry(cid);
        app.rtc!.media.refresh(cid);
      }
      return;
    }
    setState(() => _opening = true);
    try {
      if (!await app.node.available(cid, m)) {
        if (mounted) setState(() => _missing = true);
        return;
      }
      final file = a.kind == MediaKind.file;
      if (!app.node.inGallery(m) && _whole) {
        if (!await app.native.galleryAccess()) {
          if (mounted) {
            mediaNotice(
              context,
              file ? 'Allow storage access to save this file.' : 'Allow gallery access to save this media.',
            );
          }
          return;
        }
        await app.node.publish(cid, m);
      }
      if (a.kind != MediaKind.photo && !app.node.inGallery(m)) {
        if (mounted) {
          mediaNotice(
            context,
            'Couldn’t save ${file ? 'this file' : 'to the gallery'} yet. Check free space and try again.',
          );
        }
        return;
      }
      if (file) {
        final ok = await app.native.openFile(m.location);
        if (!ok && mounted) mediaNotice(context, 'No app on this phone opens this file. It is in Download/Skibo.');
        return;
      }
      if (a.kind == MediaKind.photo && !app.node.inGallery(m) && a.size > 2048 * 2048 * 4) {
        if (mounted) mediaNotice(context, 'Save to the gallery before viewing this photo.');
        return;
      }
      final bytes = a.kind == MediaKind.photo ? await (_image ?? _photoBytes()) : null;
      if (mounted && m.st != 'deleted') {
        await viewMedia(context, app, a.kind, bytes, m.text, location: m.location, message: m);
      }
    } catch (_) {
      if (mounted) mediaNotice(context, 'This attachment is unavailable on this phone.');
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  Future<void> _unsend() async {
    try {
      await widget.app.node.unsend(widget.cid, m);
    } catch (_) {
      if (mounted) mediaNotice(context, 'Couldn’t unsend this file.');
    }
  }

  @override
  Widget build(BuildContext context) {
    if (m.st == 'cancelled') {
      return Text(
        'Attachment unsent',
        style: TextStyle(color: widget.color, fontStyle: FontStyle.italic),
      );
    }
    final rtc = widget.app.rtc!;
    return ListenableBuilder(
      listenable: rtc.media,
      builder: (context, _) {
        final cid = widget.cid, c = widget.app.node.contacts[cid], group = _g != null;
        final preparing = m.st == 'preparing';
        final direct = rtc.media.direct(cid),
            progress = preparing
                ? m.prepared
                : direct || group
                ? rtc.media.progress(m)
                : null;
        // Sent to a group, it is on its way for as long as someone lacks it: no
        // progress, and deleting it takes it back.
        final waiting = !m.out && !_available, sending = preparing || (m.canUnsend && !group);
        // They may download it: one tap.
        final allow = m.st == 'offered' && _open;
        // Short: the time goes after it on the same line.
        final String? status;
        if (preparing) {
          status = 'Preparing · ${(m.prepared * 100).floor()}%';
        } else if (_missing || m.st == 'unavailable') {
          status = 'No longer on this phone';
        } else if (group && waiting && !_open) {
          status = 'Not downloaded';
        } else if ((sending || waiting) && c?.blocked == true) {
          status = 'Transfer paused';
        } else if (waiting && !group && c?.known != true) {
          status = 'Accept to receive media';
        } else if (allow) {
          status = null;
        } else if (waiting && m.st == 'failed') {
          status = 'Couldn’t download · Tap to retry';
        } else if (sending && m.awaitingPermission && progress == null) {
          status = 'Waiting to be accepted';
        } else if (group && waiting) {
          // From whoever has it: its sender, or another member.
          status = progress == null ? 'Waiting for a member who has it' : 'Receiving · ${(progress * 100).round()}%';
        } else if (waiting || sending) {
          status = !direct
              ? 'Waiting for connection'
              : !rtc.supportsMedia(cid)
              ? 'Your contact needs to update Skibo'
              : progress == null
              ? (sending ? (m.permissionRevision > 0 ? 'Waiting for download' : 'Waiting to be accepted') : 'Queued')
              : '${sending ? 'Sending' : 'Receiving'} · ${(progress * 100).round()}%';
        } else {
          status = null;
        }
        final tappable =
            !(_opening ||
                _missing ||
                m.st == 'unavailable' ||
                m.st == 'offered' ||
                (m.out && a.kind == MediaKind.file) || // the sender has it already
                (sending && !(a.kind == MediaKind.photo && _available)) ||
                (waiting && !_open));
        // Download, retry or unsend: the one thing to do now. As big as play on a voice note or audio
        // (a photo or video makes its own, larger).
        const round = 40.0;
        final _Round? action = sending
            ? _Round(
                icon: Icons.close_rounded,
                tooltip: 'Unsend',
                color: widget.color,
                progress: progress,
                busy: progress == null && !m.awaitingPermission && direct && !preparing,
                size: round,
                onTap: _unsend,
              )
            : allow
            ? _Round(icon: Icons.download_rounded, tooltip: 'Download', color: widget.color, size: round, onTap: _tap)
            : waiting
            ? _Round(
                icon: m.st == 'failed' ? Icons.refresh_rounded : Icons.download_rounded,
                tooltip: m.st == 'failed' ? 'Try again' : 'Download',
                color: widget.color,
                progress: progress,
                size: round,
                onTap: tappable ? _tap : null,
              )
            : null;
        return ChatAttachment.tile(m)
            ? _tile(context, status, action, tappable, allow)
            : _row(context, status, action, tappable, allow);
      },
    );
  }

  /// A photo or a video, as wide as the bubble.
  Widget _tile(BuildContext context, String? status, _Round? action, bool tappable, bool allow) {
    final w = ChatAttachment.width(context);
    final photo = a.kind == MediaKind.photo;
    final showPhoto = _available && photo && (widget.app.node.inGallery(m) || a.size <= 2048 * 2048 * 4);
    final aspect = (showPhoto ? _aspect : null) ?? (photo ? 4 / 3 : 16 / 9);
    final h = (w / aspect).clamp(w * .56, w * 1.3);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final Widget back;
    if (showPhoto) {
      back = FutureBuilder<Uint8List>(
        future: _image ??= _photoBytes(),
        builder: (_, snapshot) => snapshot.hasData
            ? Image(
                image: _photo(snapshot.data!),
                fit: BoxFit.cover,
                gaplessPlayback: true,
                semanticLabel: 'Open photo',
                errorBuilder: (_, _, _) => const Center(child: Icon(Icons.broken_image_outlined)),
              )
            : Center(
                child: snapshot.hasError
                    ? Icon(Icons.broken_image_outlined, color: widget.color)
                    : SizedBox.square(
                        dimension: 28,
                        child: CircularProgressIndicator(strokeWidth: 2.5, color: widget.color),
                      ),
              ),
      );
    } else {
      // Nothing of a video is decoded before it plays, and a photo that is
      // not here yet has no picture: a plain tile with its kind.
      back = DecoratedBox(
        decoration: BoxDecoration(
          gradient: photo
              ? null
              : const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0xFF1B2640), Color(0xFF0B1220)],
                ),
          color: photo ? widget.color.withValues(alpha: dark ? .10 : .08) : null,
        ),
        // A faint picture only where no button covers the middle.
        child: photo && action == null
            ? Center(child: Icon(Icons.image_outlined, size: 56, color: widget.color.withValues(alpha: .18)))
            : null,
      );
    }
    final Widget? center = action != null
        ? _Round(
            icon: action.icon,
            tooltip: action.tooltip,
            color: action.color,
            progress: action.progress,
            busy: action.busy,
            onTap: action.onTap,
            dark: true,
            size: 52,
            label: sending(action) ? null : sizeText(a.size),
          )
        : !photo && _available
        ? _Round(
            icon: Icons.play_arrow_rounded,
            tooltip: 'Play video',
            color: widget.color,
            busy: _opening,
            onTap: tappable ? _tap : null,
            dark: true,
            size: 56,
          )
        : _opening
        ? const SizedBox.square(dimension: 32, child: CircularProgressIndicator(color: Colors.white))
        : null;
    return SizedBox(
      width: w,
      height: h,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: tappable && !allow ? _tap : null,
            child: Stack(
              fit: StackFit.expand,
              children: [
                back,
                ?center == null ? null : Center(child: center),
                if (status != null)
                  Positioned(
                    left: 8,
                    top: 8,
                    right: 8,
                    child: Align(alignment: Alignment.topLeft, child: _Pill(status)),
                  ),
                if (!photo && (action == null || sending(action)))
                  Positioned(left: 8, bottom: 8, child: _Pill(sizeText(a.size), icon: Icons.videocam_rounded)),
                ?widget.corner == null ? null : Positioned(right: 6, bottom: 6, child: widget.corner!),
              ],
            ),
          ),
        ),
      ),
    );
  }

  static bool sending(_Round r) => r.tooltip == 'Unsend';

  /// A voice note, audio or a file: a row.
  Widget _row(BuildContext context, String? status, _Round? action, bool tappable, bool allow) {
    final w = ChatAttachment.width(context), color = widget.color, audio = widget.audio;
    final sound = a.kind == MediaKind.voice || a.kind == MediaKind.audio;
    final small = TextStyle(color: color.withValues(alpha: .75), fontSize: 13);
    if (sound && action == null && status == null && _available && audio != null) {
      return SizedBox(
        width: w,
        child: _Player(audio: audio, m: m, color: color, meta: widget.meta),
      );
    }
    final file = a.kind == MediaKind.file, ending = file ? _ending(a.label) : '';
    final Widget leading =
        action ??
        (file && ending.isNotEmpty && !_opening
            ? Container(
                width: 40,
                height: 40,
                alignment: Alignment.center,
                decoration: BoxDecoration(color: color.withValues(alpha: .13), borderRadius: BorderRadius.circular(8)),
                child: Text(
                  ending,
                  style: TextStyle(color: color, fontWeight: FontWeight.w800, fontSize: ending.length > 3 ? 10 : 12),
                ),
              )
            : _Round(icon: mediaIcon(a.kind), color: color, busy: _opening, size: 40));
    // The download button says it is not here yet.
    final detail =
        status ?? [if (a.ms > 0) clockText(a.ms), sizeText(a.size), if (ending.isNotEmpty) ending].join(' · ');
    return SizedBox(
      width: w,
      child: InkWell(
        onTap: tappable && !allow ? _tap : null,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Row(
            children: [
              leading,
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            a.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: color, fontWeight: FontWeight.w600, fontSize: 15),
                          ),
                        ),
                        // What it is, as on the player, when a button stands in its place.
                        if (action != null) Icon(mediaIcon(a.kind), size: 18, color: color.withValues(alpha: .55)),
                      ],
                    ),
                    const SizedBox(height: 2),
                    if (widget.meta case final meta?)
                      // The time at the end of the last line when it fits there, under it when not.
                      SizedBox(
                        width: double.infinity,
                        child: Stack(
                          children: [
                            Text.rich(
                              TextSpan(
                                children: [
                                  TextSpan(text: detail),
                                  WidgetSpan(child: SizedBox(width: widget.metaRoom, height: 12)),
                                ],
                              ),
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: small,
                            ),
                            Positioned(right: 0, bottom: 0, child: meta),
                          ],
                        ),
                      )
                    else
                      Text(detail, maxLines: 2, overflow: TextOverflow.ellipsis, style: small),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A voice note or audio that plays right here: play, a bar to move along,
/// and the time.
class _Player extends StatefulWidget {
  final ChatAudio audio;
  final Msg m;
  final Color color;

  /// The time and ticks, at the end of the line under the bar.
  final Widget? meta;
  const _Player({required this.audio, required this.m, required this.color, this.meta});

  @override
  State<_Player> createState() => _PlayerState();
}

class _PlayerState extends State<_Player> {
  double? _drag;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.audio,
    builder: (context, _) {
      final audio = widget.audio, m = widget.m, color = widget.color, a = m.media!;
      final mine = audio.isFor(m), voice = a.kind == MediaKind.voice;
      // The saved length shows before it is played, and lets it start part way.
      final total = mine && audio.duration > 0 ? audio.duration : a.ms;
      final at = _drag?.round() ?? (mine ? audio.position : 0);
      final playing = mine && audio.playing, loading = mine && audio.loading;
      final time = total > 0
          ? (playing || at > 0 ? '${clockText(at)} / ${clockText(total)}' : clockText(total))
          : sizeText(a.size);
      final slider = SliderTheme.of(context).copyWith(
        trackHeight: 3,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6, disabledThumbRadius: 5),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
        activeTrackColor: color,
        inactiveTrackColor: color.withValues(alpha: .25),
        thumbColor: color,
        overlayColor: color.withValues(alpha: .12),
        disabledActiveTrackColor: color.withValues(alpha: .6),
        disabledInactiveTrackColor: color.withValues(alpha: .25),
        disabledThumbColor: color.withValues(alpha: .6),
      );
      return Row(
        children: [
          _Round(
            icon: playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
            tooltip: playing ? 'Pause' : 'Play',
            color: color,
            size: 40,
            busy: loading,
            onTap: () async {
              final why = await audio.toggle(m);
              if (why != null && context.mounted) mediaNotice(context, why);
            },
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: SizedBox(
                        height: 26,
                        child: SliderTheme(
                          data: slider,
                          child: Slider(
                            value: total == 0 ? 0 : at.clamp(0, total).toDouble(),
                            max: total == 0 ? 1 : total.toDouble(),
                            onChanged: total == 0 ? null : (v) => setState(() => _drag = v),
                            onChangeEnd: total == 0
                                ? null
                                : (v) {
                                    setState(() => _drag = null);
                                    unawaited(audio.seek(m, v.round()));
                                  },
                          ),
                        ),
                      ),
                    ),
                    Icon(
                      voice ? Icons.mic_rounded : Icons.headphones_rounded,
                      size: 18,
                      semanticLabel: voice ? 'Voice note' : 'Audio',
                      color: color.withValues(alpha: .55),
                    ),
                  ],
                ),
                // How long, then the time it came: one line.
                Padding(
                  padding: const EdgeInsets.only(left: 12),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          time,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: color.withValues(alpha: .75),
                            fontSize: 12.5,
                            fontFeatures: const [ui.FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                      if (widget.meta case final meta?) ...[const SizedBox(width: 8), meta],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    },
  );
}
