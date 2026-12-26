// A microphone, a camera and a loudspeaker for tests: what the WebRTC plugin
// asks the phone's system for.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

abstract final class FakeMedia {
  /// Whether the user lets the app use the microphone and the camera.
  static bool allowed = true;

  /// The same for the camera alone.
  static bool camera = true;
  static Future<void>? permission;

  /// What was asked for, in order.
  static final asked = <String>[];

  /// Streams and pictures that were made and not given back.
  static final open = <String>{};
  static int _n = 0;

  static void install() {
    final m = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
    allowed = camera = true;
    permission = null;
    asked.clear();
    open.clear();
    m.setMockMethodCallHandler(const MethodChannel('FlutterWebRTC.Event'), (_) async => null);
    m.setMockMethodCallHandler(const MethodChannel('FlutterWebRTC.Method'), (c) async {
      final a = c.arguments is Map ? c.arguments as Map : const {};
      asked.add(c.method);
      switch (c.method) {
        case 'getUserMedia':
          await permission;
          final video = (a['constraints'] as Map)['video'] != false, audio = (a['constraints'] as Map)['audio'] != false;
          if (!allowed || (video && !camera)) throw PlatformException(code: 'getUserMedia', message: 'not allowed');
          final n = ++_n;
          open.add('stream $n');
          Map<String, Object> track(String kind) => {'id': '$kind$n', 'label': kind, 'kind': kind, 'enabled': true};
          return {
            'streamId': '$n',
            'audioTracks': [if (audio) track('audio')],
            'videoTracks': [if (video) track('video')],
          };
        case 'streamDispose':
          open.remove('stream ${a['streamId']}');
        case 'createVideoRenderer':
          final n = ++_n;
          open.add('picture $n');
          m.setMockMethodCallHandler(MethodChannel('FlutterWebRTC/Texture$n'), (_) async => null);
          return {'textureId': n};
        case 'videoRendererDispose':
          open.remove('picture ${a['textureId']}');
      }
      return null;
    });
  }
}

/// What the other phone sends, as it arrives here.
class FakeStream extends MediaStream {
  final List<MediaStreamTrack> tracks;
  FakeStream(String id, this.tracks) : super(id, 'remote');
  @override
  List<MediaStreamTrack> getTracks() => tracks;
  @override
  List<MediaStreamTrack> getAudioTracks() => [for (final t in tracks) if (t.kind == 'audio') t];
  @override
  List<MediaStreamTrack> getVideoTracks() => [for (final t in tracks) if (t.kind == 'video') t];
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class FakeTrack extends MediaStreamTrack {
  @override
  final String kind;
  FakeTrack(this.kind);
  @override
  String get id => 'their $kind';
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}
