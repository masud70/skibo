import 'dart:async';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../core/node.dart';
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
  MediaDraft.picked(MediaKind kind, Map data)
    : attachment = Attachment.describe(
        kind,
        data['size'] as int,
        name: data['name'] as String? ?? '',
        mime: data['mime'] as String? ?? '',
      ),
      handle = data['handle'] as String,
      bytes = null;

  void discard(AppState app) {
    if (handle != null) unawaited(app.native.discardDraft(handle!));
  }
}

IconData _icon(MediaKind kind) => switch (kind) {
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

Future<MediaDraft?> chooseMedia(BuildContext context, AppState app, VoidCallback onPicking) async {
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
            ('photo', 'Choose a photo', Icons.photo_library_outlined),
            ('camera', 'Take a photo', Icons.photo_camera_outlined),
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
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 12, 24, 4),
            child: Text(
              'Files transfer directly after the receiver allows them. Choose a file to send an original without conversion.',
              style: Theme.of(ctx).textTheme.bodySmall,
            ),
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
    if (kind.gallery) await app.native.galleryAccess();
    if (!context.mounted) return null;
    if (source == 'camera') {
      final raw = await pickPhoto(context, PhotoChoice.camera, maxSide: 2048, quality: 92);
      if (raw == null) return null;
      return MediaDraft.memory(kind, (await _photo(app, raw))!);
    }
    final raw = await app.native.pickMedia(source);
    if (raw == null) return null;
    if (raw is Map) return MediaDraft.picked(kind, raw);
    return MediaDraft.memory(kind, raw as Uint8List);
  } catch (_) {
    if (context.mounted) mediaNotice(context, 'Couldn’t open that file. Try another one.');
    return null;
  }
}

Future<MediaDraft?> recordVoice(BuildContext context, AppState app) async {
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
  return showModalBottomSheet<MediaDraft>(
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
    setState(() => timer = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {})));
  }

  void _call() {
    if (app.rtc?.call.value != null) unawaited(_end(false));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) unawaited(_end(false));
  }

  Future<void> _end(bool keep) async {
    if (finishing) return;
    finishing = true;
    timer?.cancel();
    final owner = app;
    final result = await owner.native.voiceStop(keep);
    final draft = result == null ? null : MediaDraft.picked(MediaKind.voice, result);
    if (!mounted) {
      draft?.discard(owner);
      return;
    }
    if (keep && draft == null) mediaNotice(context, 'Couldn’t save the voice note. Try a longer recording.');
    final route = ModalRoute.of(context);
    if (route?.isCurrent == true) {
      Navigator.pop(context, draft);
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
    final seconds = elapsed.elapsed.inSeconds;
    return SafeArea(
      child: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.mic_rounded, color: Theme.of(context).colorScheme.error, size: 36),
              const SizedBox(height: 8),
              Text(
                timer == null
                    ? 'Starting microphone…'
                    : 'Recording  ${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 20),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 14,
                runSpacing: 8,
                children: [
                  TextButton(onPressed: () => _end(false), child: const Text('Discard')),
                  FilledButton.icon(
                    onPressed: timer == null ? null : () => _end(true),
                    icon: const Icon(Icons.stop_rounded),
                    label: const Text('Stop and review'),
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
                    child: Icon(_icon(draft.kind), color: cs.onPrimaryContainer),
                  ),
          ),
        ),
        title: Text(
          '${draft.attachment.label} · ${sizeText(draft.attachment.size)}',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Text(draft.kind == MediaKind.file ? 'File · Original quality' : 'Tap to preview'),
        trailing: IconButton(icon: const Icon(Icons.close_rounded), tooltip: 'Remove attachment', onPressed: remove),
      ),
    );
  }
}

/// Only load image bytes for a visible bubble. Never decode a video or
/// start audio until the user taps its play button.
class ChatAttachment extends StatefulWidget {
  final AppState app;
  final String cid;
  final Msg message;
  final Color color;
  const ChatAttachment({super.key, required this.app, required this.cid, required this.message, required this.color});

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
    if (m.complete && a.kind.gallery && m.location.startsWith('private:')) {
      // Recover an interrupted gallery publication after an app restart.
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
      _image = null;
      _missing = false;
      unawaited(_validate());
    }
  }

  Future<void> _validate() async {
    if (_checking || !m.complete) return;
    _checking = true;
    final location = m.location;
    try {
      final missing = !await widget.app.node.available(widget.cid, m);
      if (mounted && location == m.location && missing != _missing) {
        setState(() {
          _missing = missing;
          _image = null;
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
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<Uint8List>? _image;
  bool _opening = false;

  Msg get m => widget.message;
  Attachment get a => m.media!;
  bool get _available => !_missing && (m.canUnsend || m.complete);
  Future<Uint8List> _photoBytes() => widget.app.node.inGallery(m)
      ? widget.app.native.galleryPhoto(m.location)
      : widget.app.node.mediaBytes(widget.cid, m);

  Future<void> _tap() async {
    final app = widget.app, cid = widget.cid;
    if (_opening) return;
    if (!_available) {
      if (m.out) return;
      final c = app.node.contacts[cid];
      if (c == null || c.blocked || !c.known) return;
      if (m.st == 'waiting') {
        app.rtc!.retry(cid);
        app.rtc!.media.refresh(cid);
      } else {
        if (a.kind.gallery) await app.native.galleryAccess();
        await app.node.requestMedia(cid, m);
      }
      return;
    }
    setState(() => _opening = true);
    try {
      if (!await app.node.available(cid, m)) {
        if (mounted) setState(() => _missing = true);
        return;
      }
      if (a.kind == MediaKind.file) {
        final ok = await app.native.exportFile(a.label, app.node.mediaStream(cid, m));
        if (ok && mounted) mediaNotice(context, 'Copy saved.');
        return;
      }
      if (!app.node.inGallery(m) && m.complete) {
        if (!await app.native.galleryAccess()) {
          if (mounted) mediaNotice(context, 'Allow gallery access to save this media.');
          return;
        }
        await app.node.publish(cid, m);
      }
      if (a.kind != MediaKind.photo && !app.node.inGallery(m)) {
        if (mounted) mediaNotice(context, 'Couldn’t save to the gallery yet. Check free space and try again.');
        return;
      }
      if (a.kind == MediaKind.photo && !app.node.inGallery(m) && a.size > 2048 * 2048 * 4) {
        if (mounted) mediaNotice(context, 'Save to the gallery before viewing this photo.');
        return;
      }
      final bytes = a.kind == MediaKind.photo ? await (_image ?? _photoBytes()) : null;
      if (mounted) await viewMedia(context, app, a.kind, bytes, m.text, location: m.location);
    } catch (_) {
      if (mounted) mediaNotice(context, 'This attachment is unavailable on this phone.');
    } finally {
      if (mounted) setState(() => _opening = false);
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
        final cid = widget.cid, c = widget.app.node.contacts[cid];
        final preparing = m.st == 'preparing';
        final direct = rtc.media.direct(cid),
            progress = preparing
                ? m.prepared
                : direct
                ? rtc.media.progress(m)
                : null;
        final waiting = !m.out && !_available, sending = preparing || m.canUnsend;
        final String? status;
        if (preparing) {
          status = 'Preparing · ${(m.prepared * 100).floor()}%';
        } else if (_missing || m.st == 'unavailable') {
          status = 'File moved, renamed, deleted or unavailable on this phone';
        } else if ((sending || waiting) && c?.blocked == true) {
          status = 'Transfer paused';
        } else if (waiting && c?.known != true) {
          status = 'Accept to receive media';
        } else if (waiting && m.st == 'offered') {
          status = 'Permission required to receive this attachment';
        } else if (waiting && m.st == 'failed') {
          status = 'Couldn’t download · Tap to retry';
        } else if (sending && m.awaitingPermission && progress == null) {
          status = 'Waiting for receiver permission';
        } else if (waiting || sending) {
          status = !direct
              ? 'Waiting for a direct connection'
              : !rtc.supportsMedia(cid)
              ? 'Your contact needs to update Skibo'
              : progress == null
              ? (sending
                    ? (m.permissionRevision > 0 ? 'Waiting for download' : 'Waiting for receiver permission')
                    : 'Queued')
              : '${sending ? 'Sending' : 'Receiving'} · ${(progress * 100).round()}%';
        } else if (a.kind == MediaKind.file) {
          status = 'Encrypted on this phone · Tap to save a copy';
        } else if (!widget.app.node.inGallery(m)) {
          status = 'Tap to save to gallery';
        } else {
          status = null;
        }
        final color = widget.color;
        final showPhoto =
            _available && a.kind == MediaKind.photo && (widget.app.node.inGallery(m) || a.size <= 2048 * 2048 * 4);
        final showPlay = _available && !showPhoto && a.kind.gallery && m.complete;
        return InkWell(
          onTap:
              _opening ||
                  _missing ||
                  m.st == 'unavailable' ||
                  m.st == 'offered' ||
                  (sending && !showPhoto) ||
                  (waiting && (c?.blocked != false || c?.known != true))
              ? null
              : _tap,
          borderRadius: BorderRadius.circular(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (showPhoto)
                ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: FutureBuilder<Uint8List>(
                    future: _image ??= _photoBytes(),
                    builder: (_, snapshot) => snapshot.hasData
                        ? Image(
                            image: ResizeImage(
                              MemoryImage(snapshot.data!),
                              width: 800,
                              height: 800,
                              policy: ResizeImagePolicy.fit,
                            ),
                            width: double.infinity,
                            height: 190,
                            fit: BoxFit.cover,
                            semanticLabel: 'Open photo',
                            errorBuilder: (_, _, _) => const Center(child: Icon(Icons.broken_image_outlined)),
                          )
                        : SizedBox(
                            height: 150,
                            child: Center(
                              child: snapshot.hasError
                                  ? const Icon(Icons.broken_image_outlined)
                                  : const CircularProgressIndicator(),
                            ),
                          ),
                  ),
                )
              else
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Row(
                    children: [
                      CircleAvatar(
                        backgroundColor: color.withValues(alpha: .12),
                        foregroundColor: color,
                        child: _opening
                            ? const CircularProgressIndicator()
                            : Icon(
                                showPlay
                                    ? Icons.play_arrow_rounded
                                    : waiting
                                    ? Icons.download_rounded
                                    : _icon(a.kind),
                              ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              a.label,
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: color, fontWeight: FontWeight.w600, fontSize: 16),
                            ),
                            Text(sizeText(a.size), style: TextStyle(color: color.withValues(alpha: .8))),
                          ],
                        ),
                      ),
                      if (showPlay) Icon(_icon(a.kind), color: color),
                    ],
                  ),
                ),
              if (status != null)
                Padding(
                  padding: const EdgeInsets.only(top: 5),
                  child: Text(status, style: TextStyle(color: color.withValues(alpha: .85), fontSize: 13)),
                ),
              if (m.st == 'offered' && c?.blocked == false && c?.known == true)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: FilledButton.tonalIcon(
                    onPressed: _tap,
                    icon: const Icon(Icons.download_rounded, size: 18),
                    label: const Text('Allow'),
                  ),
                ),
              if (sending)
                TextButton.icon(
                  onPressed: () async {
                    try {
                      await widget.app.node.unsend(cid, m);
                    } catch (_) {
                      if (context.mounted) mediaNotice(context, 'Couldn’t unsend this file.');
                    }
                  },
                  style: TextButton.styleFrom(foregroundColor: color),
                  icon: const Icon(Icons.undo_rounded, size: 18),
                  label: const Text('Unsend'),
                ),
              if (progress != null && (sending || waiting))
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: LinearProgressIndicator(value: progress),
                ),
            ],
          ),
        );
      },
    );
  }
}
