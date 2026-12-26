import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'brand.dart';

/// [link] as a picture (PNG) to send to someone: the code of "My invite code",
/// whose it is ([name]), and what to do with it.
///
/// Every square of the code is a whole number of pixels and the white around
/// it is wide, so it can still be read after an app has made it smaller.
Future<Uint8List> invitePicture(String link, String name) async {
  final code = QrImage(QrCode.fromData(data: link, errorCorrectLevel: QrErrorCorrectLevel.M));
  const quiet = 4; // squares of white on each side, as the standard asks for
  final dot = (1200 / (code.moduleCount + 2 * quiet)).floorToDouble();
  final width = dot * (code.moduleCount + 2 * quiet), edge = dot * quiet, side = dot * code.moduleCount;

  TextPainter text(String s, double size, FontWeight weight, Color color) => TextPainter(
    text: TextSpan(
      text: s,
      style: TextStyle(fontSize: size, height: 1.3, fontWeight: weight, color: color),
    ),
    textAlign: TextAlign.center,
    textDirection: TextDirection.ltr,
    maxLines: 2,
    ellipsis: '…',
  )..layout(minWidth: width - 2 * edge, maxWidth: width - 2 * edge);
  final who = text(name, width * .055, FontWeight.w700, kNavy);
  final how = text(
    'Add me on Skibo. Scan this code there, or choose this picture with “Upload QR code”.',
    width * .034,
    FontWeight.w400,
    kNavy.withValues(alpha: .75),
  );
  final height = (width + who.height + how.height + edge * 1.5).ceilToDouble();

  final recorder = ui.PictureRecorder();
  final c = Canvas(recorder)..drawRect(Rect.fromLTWH(0, 0, width, height), Paint()..color = Colors.white);
  final black = Paint()
    ..color = Colors.black
    ..isAntiAlias = false;
  for (var row = 0; row < code.moduleCount; row++) {
    for (var col = 0; col < code.moduleCount; col++) {
      if (code.isDark(row, col)) c.drawRect(Rect.fromLTWH(edge + col * dot, edge + row * dot, dot, dot), black);
    }
  }
  // The bird, as large as on the screen (see InviteCode).
  final middle = Offset(edge + side / 2, edge + side / 2), hole = side / 5;
  c.drawRRect(
    RRect.fromRectAndRadius(Rect.fromCenter(center: middle, width: hole, height: hole), Radius.circular(hole * .2)),
    Paint()..color = Colors.white,
  );
  drawMark(c, middle, hole * .8, kNavy);
  who.paint(c, Offset(edge, width));
  how.paint(c, Offset(edge, width + who.height + edge * .25));

  final picture = recorder.endRecording();
  final image = await picture.toImage(width.toInt(), height.toInt());
  picture.dispose();
  try {
    return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
  } finally {
    image.dispose();
    who.dispose();
    how.dispose();
  }
}
