import 'dart:async';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/services.dart';

/// A route change needs a fresh connection attempt. A secondary interface
/// change only needs a new address list sent over existing links.
enum NetworkChange { route, addresses }

/// How this phone stands right now, as far as connections depend on it.
class PhoneState {
  /// Whether this network carries IPv6 to the internet: 'ok', 'none' (no
  /// IPv6 here), 'lost' (Android switched it off after a router hiccup,
  /// until Wi-Fi reconnects) or 'unknown'.
  final String v6;

  /// On Wi-Fi or Ethernet, not mobile data.
  final bool wifi, connected;

  /// The network interface in use ('wlan0'), and its IPv6 addresses that
  /// stay the same for days.
  final String? interface;
  final List<String> stable;

  /// The battery, in percent, and whether it is charging.
  final int battery;
  final bool charging;

  const PhoneState({
    this.v6 = 'unknown',
    this.wifi = false,
    this.connected = false,
    this.interface,
    this.stable = const [],
    this.battery = 100,
    this.charging = false,
  });
}

/// What Skibo needs from Android itself (android/.../Platform.kt): links,
/// network changes, notifications, ringing, and staying reachable.
class Native {
  static const _ch = MethodChannel('skibo/platform');
  final _links = StreamController<String>.broadcast();
  final _network = StreamController<NetworkChange>.broadcast();
  final _opens = StreamController<String>.broadcast();
  final _calls = StreamController<String>.broadcast();
  final _replies = StreamController<(String, String)>.broadcast();
  final _reads = StreamController<String>.broadcast();
  final _backupWakes = StreamController<int>.broadcast();
  Stream<int> get backupWakes => _backupWakes.stream;
  Future<void> backupPlan({int? card, int? cloud, required bool wifi}) =>
      _invoke('backupPlan', {'card': card, 'cloud': cloud, 'wifi': wifi});
  Future<void> backupFinished(int id) => _invoke('backupFinished', id);
  final _wakes = StreamController<void>.broadcast();
  final _permissions = StreamController<void>.broadcast();

  Native() {
    _ch.setMethodCallHandler((call) async {
      final a = call.arguments;
      switch (call.method) {
        case 'link' when a is String:
          _links.add(a);
        case 'network':
          _network.add(NetworkChange.route);
        case 'addresses':
          _network.add(NetworkChange.addresses);
        case 'open' when a is String:
          _opens.add(a);
        case 'call' when a is String:
          _calls.add(a);
        case 'reply' when a is Map:
          _replies.add((a['cid'] as String, a['text'] as String));
        case 'read' when a is String:
          _reads.add(a);
        case 'backupDue' when a is int:
          _backupWakes.add(a);
        case 'permissions':
          _permissions.add(null);
        case 'wake':
          _wakes.add(null);
      }
    });
  }

  /// Invite and connection links from a QR scan, a browser or a share.
  Stream<String> get links => _links.stream;

  Stream<NetworkChange> get networkChanges => _network.stream;

  /// A notification was tapped: open this chat ('' for none).
  Stream<String> get opens => _opens.stream;

  /// A call button: accept, decline, hangup, or show.
  Stream<String> get callActions => _calls.stream;

  /// A reply typed into a message notification: (contact, text).
  Stream<(String, String)> get replies => _replies.stream;

  /// "Mark as read" on a message notification.
  Stream<String> get reads => _reads.stream;

  /// Running in the background was just allowed, or no longer is: see [status].
  Stream<void> get permissionChanges => _permissions.stream;

  /// Every quarter of an hour while the phone sleeps: time to look whether
  /// someone rang. Android waits for [awake], at most half a minute.
  Stream<void> get wakes => _wakes.stream;
  Future<void> awake() => _invoke('awake');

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

  Future<PhoneState> phoneState() async {
    final r = await _invoke<Map>('phoneState') ?? const {};
    return PhoneState(
      v6: r['v6'] as String? ?? 'unknown',
      wifi: r['wifi'] == true,
      connected: r['connected'] == true,
      interface: r['interface'] as String?,
      stable: [...(r['stable'] as List? ?? const []).whereType<String>()],
      battery: r['battery'] as int? ?? 100,
      charging: r['charging'] == true,
    );
  }

  /// The Wi-Fi switch (a panel over Skibo where Android has one).
  Future<void> openWifi() => _invoke('openWifi');

  Future<void> share(String text) => _invoke('share', text);

  /// The same for a picture, under the file name [name].
  Future<void> sharePicture(Uint8List png, String name) => _invoke('sharePicture', {'png': png, 'name': name});

  /// One thing to send, from the gallery ('photo', 'video') or the phone's
  /// file picker ('audio', 'file'). Null when nothing was chosen.
  Future<Object?> pickMedia(String kind) => _ch.invokeMethod<Object>('pickMedia', kind);

  /// Whether Skibo may list the audio on this phone. Asks if it can.
  Future<bool> audioAccess() async => await _invoke<bool>('audioAccess') ?? false;

  /// That list, newest first: id, title, artist, ms and size of each.
  Future<List<Map>> audioList() async => (await _ch.invokeMethod<List>('audioList'))!.cast<Map>();

  /// One of the list, as [pickMedia] gives it.
  Future<Object?> audioOpen(int id) => _ch.invokeMethod<Object>('audioOpen', id);
  Future<void> discardDraft(String handle) => _invoke('discardDraft', handle);
  Future<bool> voiceAccess() async => await _invoke<bool>('voiceAccess') ?? false;

  /// Whether Skibo may use the camera and microphone already. Never asks.
  Future<bool> callAccess() async => await _invoke<bool>('callAccess') ?? false;
  Future<bool> voiceStart() async => await _invoke<bool>('voiceStart') ?? false;
  Future<Map?> voiceStop(bool keep) => _invoke<Map>('voiceStop', keep);
  Future<bool> galleryAccess() async => await _invoke<bool>('galleryAccess') ?? false;
  Future<Uint8List> galleryPhoto(String location) async =>
      (await _ch.invokeMethod<Uint8List>('galleryPhoto', location))!;
  Future<bool> galleryDelete(String location, int size) async =>
      await _invoke<bool>('galleryDelete', {'location': location, 'size': size}) ?? false;

  Future<bool> galleryValid(String location, int size) async =>
      await _invoke<bool>('galleryValid', {'location': location, 'size': size}) ?? false;

  Stream<Uint8List> mediaReader({String? handle, String? location}) async* {
    final id = (await _ch.invokeMethod<String>('mediaReader', {'handle': ?handle, 'location': ?location}))!;
    try {
      while (true) {
        final bytes = await _ch.invokeMethod<Uint8List>('mediaRead', id);
        if (bytes == null) return;
        yield bytes;
      }
    } finally {
      await _invoke('mediaClose', id);
    }
  }

  Future<String?> _copy(String id, Stream<Uint8List> source) async {
    var ok = false;
    try {
      final buffer = BytesBuilder(copy: false);
      await for (final part in source) {
        buffer.add(part);
        if (buffer.length >= 256 * 1024) {
          await _ch.invokeMethod<void>('mediaWrite', {'id': id, 'data': buffer.takeBytes()});
        }
      }
      if (buffer.isNotEmpty) await _ch.invokeMethod<void>('mediaWrite', {'id': id, 'data': buffer.takeBytes()});
      ok = true;
    } finally {
      if (!ok) await _invoke('mediaFinish', {'id': id, 'ok': false});
    }
    return _ch.invokeMethod<String>('mediaFinish', {'id': id, 'ok': true});
  }

  /// Saves media in Skibo's gallery folders, or a file under its own [name] in
  /// Download/Skibo. Returns where it is.
  Future<String> publish(String kind, String mime, String name, Stream<Uint8List> source) async {
    final id = (await _ch.invokeMethod<String>('galleryStart', {'kind': kind, 'mime': mime, 'name': name}))!;
    return (await _copy(id, source))!;
  }

  /// The text of the first QR code the open camera [track] sees. Null when
  /// stopped.
  Future<String?> scanCode(String track) => _invoke<String>('scanCode', track);
  Future<void> scanStop() => _invoke('scanStop');

  /// The text of the QR code in [picture]. Null when there is none.
  Future<String?> readCode(Uint8List picture) => _invoke<String>('readCode', picture);

  /// Android's page about Skibo, with its permissions.
  Future<void> openAppSettings() => _invoke('openAppSettings');

  /// Opens a saved file in the app the phone has for it. False if there is none.
  Future<bool> openFile(String location) async => await _invoke<bool>('openFile', location) ?? false;

  Future<Map?> prepareMedia(int session, Uint8List? bytes, {required bool video, String? handle, String? location}) =>
      _invoke<Map>('prepareMedia', {
        'session': session,
        'bytes': ?bytes,
        'video': video,
        'handle': ?handle,
        'location': ?location,
      });

  Future<Map?> controlMedia(int session, String action, [int? position]) =>
      _invoke<Map>('controlMedia', {'session': session, 'action': action, 'position': ?position});

  /// [photo]: the contact's profile photo, for the notification's avatar.
  /// [reply]: whether it can be answered from there.
  Future<void> notifyMessage({
    required String cid,
    required String name,
    required List<String> texts,
    required List<int> times,
    required bool private,
    Uint8List? photo,
    bool reply = true,
  }) => _invoke('notifyMessage', {
    'cid': cid,
    'name': name,
    'texts': texts,
    'times': times,
    'private': private,
    'photo': photo,
    'reply': reply,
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
    String? text,
  }) => _invoke('notifyCall', {'cid': cid, 'name': name, 'video': video, 'wake': wake, 'photo': photo, 'text': ?text});

  /// Removes the incoming call notification; the phone keeps ringing.
  Future<void> hideCall() => _invoke('hideCall');

  /// Removes the incoming call notification and stops ringing.
  Future<void> cancelCall() => _invoke('cancelCall');

  Future<void> missedCall({required String cid, required String name, required bool video, Uint8List? photo}) =>
      _invoke('missedCall', {'cid': cid, 'name': name, 'video': video, 'photo': photo});

  Future<void> ring(bool on) => _invoke('ring', on);

  Future<void> ringback(bool on) => _invoke('ringback', on);

  /// From now on Skibo keeps running in the background, also after a restart.
  Future<void> reachable() => _invoke('reachable', true);

  /// The screen stays on while Skibo is in front.
  Future<void> keepScreenOn(bool on) => _invoke('keepScreenOn', on);

  /// Holds the microphone (and camera) for a call outside the app, with an
  /// ongoing-call notification.
  Future<void> callActive({required bool active, bool video = false, String name = '', String cid = ''}) =>
      _invoke('callActive', {'active': active, 'video': video, 'name': name, 'cid': cid});

  /// What Android allows Skibo: notifications, battery (running in the
  /// background), full-screen calls. And whether it is "restricted" under the
  /// app's battery settings, which only the user can change there.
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
  Future<({String uri, String place, String kind})?> backupCreate({bool existing = false}) async {
    final r = await _invoke<Map>(existing ? 'backupConnect' : 'backupCreate');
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

  Future<bool> hasMemoryCard() async => await _invoke<bool>('hasMemoryCard') ?? false;

  /// Android's "open" screen, for restoring: the file chosen, or null.
  Future<String?> backupOpen() => _invoke<String>('backupOpen');
  Future<String> backupRead(String uri) async => (await _ch.invokeMethod<String>('backupRead', uri))!;
  Future<String> backupStage() async => (await _ch.invokeMethod<String>('backupStage'))!;

  /// Replaces the backup file. Null when written, else "gone" or "failed".
  Future<String?> backupWrite(String uri, Uint8List? data, {String? path}) async {
    // Null is the platform's success reply. A missing or failed channel
    // must never count as a completed backup.
    if (data != null && data.length > 256 * 1024 * 1024) return 'failed';
    try {
      return await _ch.invokeMethod<String>('backupWrite', {'uri': uri, 'data': ?data, 'path': ?path});
    } on MissingPluginException {
      return 'failed';
    } on PlatformException {
      return 'failed';
    }
  }

  Future<void> backupForget(String uri) => _invoke('backupForget', uri);

  Future<void> openFullScreenSettings() => _invoke('openFullScreenSettings');

  /// Google's permission to keep files in the user's own Drive: a token that
  /// lasts an hour, or why there is none. That is 'ask' (the user has to say
  /// yes first), 'cancelled', 'unregistered' (Google does not know this app),
  /// 'denied' (Drive scope unchecked), 'missing', 'offline' or 'failed'.
  ///
  /// [bad]: a token Google no longer takes. With [ask], the user is asked if
  /// need be, and chooses the account unless [account] says which. The token
  /// is for the mailbox, for the hidden [backup], or for [both].
  Future<({String? token, String error, String code, String package, String sha1})> driveToken({
    String? account,
    String? bad,
    bool ask = false,
    bool backup = false,
    bool both = false,
  }) async {
    final r = await _invoke<Map>('driveToken', {
      'account': account,
      'bad': bad,
      'ask': ask,
      if (backup) 'backup': true,
      if (both) 'both': true,
    });
    return (
      token: r?['token'] as String?,
      error: r?['error'] as String? ?? (r == null ? 'missing' : ''),
      code: r?['code'] as String? ?? '',
      package: r?['package'] as String? ?? '',
      sha1: r?['sha1'] as String? ?? '',
    );
  }

  /// Gives that permission back.
  Future<void> driveRevoke(String account) => _invoke('driveRevoke', account);
}
