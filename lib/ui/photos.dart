import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';

enum PhotoChoice { camera, gallery, remove }

/// Asks where a photo should come from. [canRemove]: also offer to remove one.
Future<PhotoChoice?> askPhotoSource(BuildContext context, {required String title, bool canRemove = false}) =>
    showModalBottomSheet<PhotoChoice>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
            child: Text(title, style: Theme.of(ctx).textTheme.titleLarge),
          ),
          ListTile(
            leading: const Icon(Icons.photo_camera_outlined),
            title: const Text('Take a photo'),
            onTap: () => Navigator.pop(ctx, PhotoChoice.camera),
          ),
          ListTile(
            leading: const Icon(Icons.photo_library_outlined),
            title: const Text('Choose from gallery'),
            onTap: () => Navigator.pop(ctx, PhotoChoice.gallery),
          ),
          if (canRemove)
            ListTile(
              leading: Icon(Icons.delete_outline, color: Theme.of(ctx).colorScheme.error),
              title: Text('Remove photo', style: TextStyle(color: Theme.of(ctx).colorScheme.error)),
              onTap: () => Navigator.pop(ctx, PhotoChoice.remove),
            ),
        ]),
      ),
    );

/// A round photo with a camera on it: tap it for another one. Without [onTap],
/// only the photo.
class PhotoButton extends StatelessWidget {
  final Widget child;
  final String label;
  final VoidCallback? onTap;
  const PhotoButton({super.key, required this.child, required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    if (onTap == null) return child;
    final cs = Theme.of(context).colorScheme;
    return GestureDetector(
      onTap: onTap,
      child: Stack(clipBehavior: Clip.none, children: [
        child,
        Positioned(
          right: 0,
          bottom: 0,
          child: Material(
            color: cs.primary,
            shape: CircleBorder(side: BorderSide(color: cs.surface, width: 3)),
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: Icon(Icons.photo_camera_outlined, size: 20, color: cs.onPrimary, semanticLabel: label),
            ),
          ),
        ),
      ]),
    );
  }
}

/// A photo from the camera or gallery, scaled down to [maxSide] and
/// compressed by Android, so it is small enough to send phone to phone. As it
/// is without them.
Future<Uint8List?> pickPhoto(BuildContext context, PhotoChoice from, {double? maxSide, int? quality}) async {
  try {
    final f = await ImagePicker().pickImage(
      source: from == PhotoChoice.camera ? ImageSource.camera : ImageSource.gallery,
      maxWidth: maxSide,
      maxHeight: maxSide,
      imageQuality: quality,
      requestFullMetadata: false,
    );
    return await f?.readAsBytes();
  } on PlatformException catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(e.code.contains('camera')
              ? 'Skibo needs camera access to take a photo.'
              : 'Could not open that photo.')));
    }
    return null;
  }
}

/// Lets the person move and zoom [photo] under a circle, as it will show as a
/// profile picture. Returns what is inside the circle as a square PNG of
/// [size] pixels, or null when they cancel.
Future<Uint8List?> cropPhoto(BuildContext context, Uint8List photo, {int size = 384}) async {
  final ui.Image image;
  try {
    image = (await (await ui.instantiateImageCodec(photo)).getNextFrame()).image;
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not open that photo.')));
    }
    return null;
  }
  if (!context.mounted) return null;
  return Navigator.of(context).push<Uint8List>(
      MaterialPageRoute(fullscreenDialog: true, builder: (_) => CropScreen(image: image, size: size)));
}

class CropScreen extends StatefulWidget {
  final ui.Image image;

  /// Width and height of the result, in pixels.
  final int size;
  const CropScreen({super.key, required this.image, this.size = 384});

  @override
  State<CropScreen> createState() => _CropScreenState();
}

class _CropScreenState extends State<CropScreen> {
  Rect _hole = Rect.zero; // the circle's square, in screen points
  double _scale = 1; // screen points per photo pixel
  Offset _offset = Offset.zero; // where the photo's top-left corner is
  double _startScale = 1;
  Offset _startOffset = Offset.zero, _startFocal = Offset.zero;
  bool _busy = false;

  ui.Image get _img => widget.image;

  /// The photo always covers the whole circle...
  double get _minScale => math.max(_hole.width / _img.width, _hole.height / _img.height);

  /// ...and can be enlarged up to eight times that.
  double get _maxScale => _minScale * 8;

  void _layout(Size view) {
    final d = (math.min(view.width, view.height) - 48).clamp(120.0, 420.0);
    final hole = Rect.fromCenter(center: view.center(Offset.zero), width: d, height: d);
    if (hole == _hole) return;
    _hole = hole;
    _scale = _minScale; // start filling the circle, centred
    _offset = hole.center - Offset(_img.width * _scale / 2, _img.height * _scale / 2);
  }

  Offset _clamp(Offset o, double s) => Offset(
        o.dx.clamp(_hole.right - _img.width * s, _hole.left),
        o.dy.clamp(_hole.bottom - _img.height * s, _hole.top),
      );

  void _onStart(ScaleStartDetails d) {
    _startScale = _scale;
    _startOffset = _offset;
    _startFocal = d.localFocalPoint;
  }

  void _onUpdate(ScaleUpdateDetails d) {
    final s = (_startScale * d.scale).clamp(_minScale, _maxScale);
    // The point of the photo first under the fingers stays under them.
    final held = (_startFocal - _startOffset) / _startScale;
    setState(() {
      _scale = s;
      _offset = _clamp(d.localFocalPoint - held * s, s);
    });
  }

  /// The part of the photo inside the circle, in photo pixels.
  Rect get _source => Rect.fromLTWH((_hole.left - _offset.dx) / _scale, (_hole.top - _offset.dy) / _scale,
      _hole.width / _scale, _hole.height / _scale);

  Future<void> _done() async {
    setState(() => _busy = true);
    final out = widget.size;
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawImageRect(_img, _source, Rect.fromLTWH(0, 0, out.toDouble(), out.toDouble()),
        Paint()..filterQuality = FilterQuality.high);
    final picture = recorder.endRecording();
    final cropped = await picture.toImage(out, out);
    final png = await cropped.toByteData(format: ui.ImageByteFormat.png);
    picture.dispose();
    cropped.dispose();
    if (mounted) Navigator.pop(context, png?.buffer.asUint8List());
  }

  @override
  Widget build(BuildContext context) {
    final pad = MediaQuery.paddingOf(context);
    return Scaffold(
      backgroundColor: Colors.black,
      body: Column(children: [
        SizedBox(height: pad.top + 8),
        Text('Move and zoom', style: TextStyle(color: Colors.white.withValues(alpha: 0.7), fontSize: 15)),
        Expanded(
          child: LayoutBuilder(builder: (context, box) {
            _layout(box.biggest);
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onScaleStart: _onStart,
              onScaleUpdate: _onUpdate,
              child: ClipRect(
                child: Stack(children: [
                  Positioned(
                    left: _offset.dx,
                    top: _offset.dy,
                    width: _img.width * _scale,
                    height: _img.height * _scale,
                    child: RawImage(image: _img, fit: BoxFit.fill, filterQuality: FilterQuality.medium),
                  ),
                  Positioned.fill(child: IgnorePointer(child: CustomPaint(painter: _HolePainter(_hole)))),
                ]),
              ),
            );
          }),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(16, 8, 16, pad.bottom + 16),
          child: Row(children: [
            TextButton(
              style: TextButton.styleFrom(foregroundColor: Colors.white),
              onPressed: _busy ? null : () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            const Spacer(),
            FilledButton(onPressed: _busy ? null : _done, child: const Text('Done')),
          ]),
        ),
      ]),
    );
  }
}

/// Shades everything but the circle.
class _HolePainter extends CustomPainter {
  final Rect hole;
  const _HolePainter(this.hole);

  @override
  void paint(Canvas canvas, Size size) {
    final shade = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size)
      ..addOval(hole);
    canvas.drawPath(shade, Paint()..color = const Color(0xA6000000));
    canvas.drawOval(
        hole,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5
          ..color = Colors.white.withValues(alpha: 0.8));
  }

  @override
  bool shouldRepaint(_HolePainter old) => old.hole != hole;
}
