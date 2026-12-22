import 'dart:async';

import 'package:flutter/services.dart';

/// What Skibo needs from Android itself (android/.../Platform.kt): links,
/// network changes, notifications, ringing, and staying reachable.
class Native {
  static const _ch = MethodChannel('skibo/platform');
  final _links = StreamController<String>.broadcast();
  final _network = StreamController<void>.broadcast();
  final _opens = StreamController<String>.broadcast();
  final _calls = StreamController<String>.broadcast();
  final _replies = StreamController<(String, String)>.broadcast();
  final _reads = StreamController<String>.broadcast();

  Native() {
    _ch.setMethodCallHandler((call) async {
      final a = call.arguments;
      switch (call.method) {
        case 'link' when a is String:
          _links.add(a);
        case 'network':
          _network.add(null);
        case 'open' when a is String:
          _opens.add(a);
        case 'call' when a is String:
          _calls.add(a);
        case 'reply' when a is Map:
          _replies.add((a['cid'] as String, a['text'] as String));
        case 'read' when a is String:
          _reads.add(a);
      }
    });
  }

  /// Invite and connection links from a QR scan, a browser or a share.
  Stream<String> get links => _links.stream;

  /// The phone moved to another network (or got one back).
  Stream<void> get networkChanges => _network.stream;

  /// A notification was tapped: open this chat ('' for none).
  Stream<String> get opens => _opens.stream;

  /// A call button: accept, decline, hangup, or show.
  Stream<String> get callActions => _calls.stream;

  /// A reply typed into a message notification: (contact, text).
  Stream<(String, String)> get replies => _replies.stream;

  /// "Mark as read" on a message notification.
  Stream<String> get reads => _reads.stream;

  Future<T?> _invoke<T>(String method, [Object? args]) async {
    try {
      return await _ch.invokeMethod<T>(method, args);
    } on MissingPluginException {
      return null; // tests, or a platform without the channel
    } on PlatformException {
      return null;
    }
  }

  /// Listeners are in place: Android may deliver what it held back.
  Future<void> ready() => _invoke('ready');

  /// Android drops Wi-Fi multicast unless an app holds this lock; Skibo needs
  /// it to find other Skibo phones on the same network.
  Future<void> multicastLock() => _invoke('multicastLock');

  Future<void> share(String text) => _invoke('share', text);

  /// [photo]: the contact's profile photo, for the notification's avatar.
  Future<void> notifyMessage({
    required String cid,
    required String name,
    required List<String> texts,
    required List<int> times,
    required bool private,
    Uint8List? photo,
  }) => _invoke('notifyMessage', {
    'cid': cid,
    'name': name,
    'texts': texts,
    'times': times,
    'private': private,
    'photo': photo,
  });

  Future<void> cancelMessages(String cid) => _invoke('cancelMessages', cid);

  /// A deleted contact: removes their notifications and chat shortcut.
  Future<void> forget(String cid) => _invoke('forget', cid);

  /// Posts the incoming call (full screen on a locked phone) and rings.
  /// [wake] false: Skibo just left the screen; if the screen went off, that
  /// was the power button, so Android silences the call instead.
  Future<void> notifyCall({
    required String cid,
    required String name,
    required bool video,
    bool wake = true,
    Uint8List? photo,
  }) => _invoke('notifyCall', {'cid': cid, 'name': name, 'video': video, 'wake': wake, 'photo': photo});

  /// Removes the incoming call notification; the phone keeps ringing.
  Future<void> hideCall() => _invoke('hideCall');

  /// Removes the incoming call notification and stops ringing.
  Future<void> cancelCall() => _invoke('cancelCall');

  Future<void> missedCall({required String cid, required String name, required bool video, Uint8List? photo}) =>
      _invoke('missedCall', {'cid': cid, 'name': name, 'video': video, 'photo': photo});

  Future<void> ring(bool on) => _invoke('ring', on);

  Future<void> ringback(bool on) => _invoke('ringback', on);

  /// Keeps Skibo running in the background (a foreground service).
  Future<void> reachable(bool on) => _invoke('reachable', on);

  /// Holds the microphone (and camera) for a call outside the app, with an
  /// ongoing-call notification.
  Future<void> callActive({required bool active, bool video = false, String name = '', String cid = ''}) =>
      _invoke('callActive', {'active': active, 'video': video, 'name': name, 'cid': cid});

  /// What Android allows Skibo: notifications, battery, full-screen calls.
  Future<Map<String, bool>> status() async {
    final m = await _invoke<Map<Object?, Object?>>('status');
    return {for (final e in (m ?? const {}).entries) '${e.key}': e.value == true};
  }

  Future<bool> requestNotifications() async => await _invoke<bool>('requestNotifications') ?? false;

  /// Android's "Let Skibo always run in the background?" question. With a yes,
  /// Skibo keeps running with no notification; with a no, Android stops it a
  /// minute after it leaves the screen. Answers once that question closes.
  Future<bool> requestBattery() async => await _invoke<bool>('requestBattery') ?? false;

  /// A PNG as a JPEG of the given quality: much smaller, to send to contacts.
  Future<Uint8List?> jpeg(Uint8List png, {int quality = 82}) =>
      _invoke<Uint8List>('jpeg', {'png': png, 'quality': quality});

  Future<void> openNotificationSettings() => _invoke('openNotificationSettings');

  /// Skibo's ringtone ("skibo") or the phone's ("phone") for incoming calls.
  Future<void> setRingtone(String tone) => _invoke('setRingtone', tone);

  /// Plays "ring", "phone" or "note" once; null stops it.
  Future<void> previewTone(String? what) => _invoke('previewTone', what);

  /// Android's page for the message sound, to choose another one.
  Future<void> openToneSettings() => _invoke('openToneSettings');

  /// Android's "save to" screen for a backup file: Google Drive, another app
  /// that keeps files, or a memory card. Null if they backed out. Where the
  /// file is: [kind] 'phone' (this phone's own storage), 'card' or 'other'.
  Future<({String uri, String place, String kind})?> backupCreate() async {
    final r = await _invoke<Map>('backupCreate');
    if (r == null || r['uri'] is! String) return null;
    final kind = r['kind'];
    return (
      uri: r['uri'] as String,
      place: r['place'] as String? ?? 'Another app',
      kind: kind == 'phone' || kind == 'card' ? kind as String : 'other',
    );
  }

  /// Deletes a file just made by [backupCreate] and lets it go.
  Future<void> backupDiscard(String uri) => _invoke('backupDiscard', uri);

  /// What this phone offers for backups: Google Drive installed, a memory card in it.
  Future<({bool drive, bool card})> backupOptions() async {
    final r = await _invoke<Map>('backupOptions');
    return (drive: r?['drive'] != false, card: r?['card'] == true);
  }

  /// An app's page in the Play Store. False if nothing could open it.
  Future<bool> openStore(String package) async => await _invoke<bool>('openStore', package) ?? false;

  /// Android's "open" screen, for restoring: the file chosen, or null.
  Future<Uint8List?> backupOpen() => _invoke<Uint8List>('backupOpen');

  /// Replaces the backup file. Null when written, else "gone" or "failed".
  Future<String?> backupWrite(String uri, Uint8List data) => _invoke<String>('backupWrite', {'uri': uri, 'data': data});

  Future<void> backupForget(String uri) => _invoke('backupForget', uri);

  /// On Wi-Fi (or another network that does not count data).
  Future<bool> unmetered() async => await _invoke<bool>('unmetered') ?? false;

  Future<void> openFullScreenSettings() => _invoke('openFullScreenSettings');
}
