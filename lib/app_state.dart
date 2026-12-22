import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import 'core/backup.dart';
import 'core/node.dart';
import 'core/store.dart';
import 'native.dart';
import 'rtc/rtc.dart';

/// Secrets (identity keys, storage key) live in Android Keystore-backed storage.
class SecureVault implements Vault {
  static const _s = FlutterSecureStorage();
  @override
  Future<String?> read(String key) => _s.read(key: key);
  @override
  Future<void> write(String key, String value) => _s.write(key: key, value: value);
}

/// What the user chose in Settings. Stored encrypted with everything else.
class Prefs {
  /// Keep running in the background (Android shows a small notification).
  bool reachable;

  /// Show message text in notifications, not just "New message".
  bool previews;

  /// Show the home screen's "notifications are off" banner.
  bool notificationBanner;

  /// Who may message and call me: [everyone] who has me as a contact, or
  /// only [known] contacts (see [Contact.known]). Messages from the others
  /// wait under Requests without a notification; their calls do not ring.
  String messagesFrom, callsFrom;
  static const everyone = 'everyone', known = 'known';

  /// The look: [midnight] (the default) or [clearSky], the two colour
  /// versions of the logo.
  String theme;
  static const midnight = 'midnight', clearSky = 'clearsky';

  /// The version of the terms accepted before creating an identity ('' for none).
  String terms;

  /// Android's "always run in the background" question was asked once already.
  bool askedBackground;

  /// Incoming calls ring with Skibo's own ringtone ([skibo]) or the phone's.
  String ringtone;
  static const skibo = 'skibo', phone = 'phone';

  /// Backups. By default everything stays on this phone only. Once a place is
  /// chosen ([backupUri], [backupPlace] in words), a backup sealed with the
  /// backup password replaces the file there about once a day, on Wi-Fi only
  /// if [backupWifiOnly] (places on the phone itself do not wait).
  String backupUri, backupPlace;
  bool backupLocal, backupWifiOnly;

  /// The last backup written, and why the last try failed ('' if it did not:
  /// [gone] = the place no longer lets Skibo write, or [failed]).
  int lastBackup;
  String backupError;
  static const gone = 'gone', failed = 'failed';

  /// The one-time "back up your chats?" question was shown.
  bool backupAsked;

  Prefs({
    this.reachable = true,
    this.previews = true,
    this.notificationBanner = true,
    this.messagesFrom = everyone,
    this.callsFrom = everyone,
    this.theme = midnight,
    this.terms = '',
    this.askedBackground = false,
    this.ringtone = skibo,
    this.backupUri = '',
    this.backupPlace = '',
    this.backupLocal = false,
    this.backupWifiOnly = true,
    this.lastBackup = 0,
    this.backupError = '',
    this.backupAsked = false,
  });

  Map<String, dynamic> toJson() => {
    'reachable': reachable,
    'previews': previews,
    'banner': notificationBanner, //
    'msgFrom': messagesFrom, 'callFrom': callsFrom, 'theme': theme, //
    'terms': terms, 'askedBg': askedBackground, 'ring': ringtone, //
    'bkUri': backupUri, 'bkPlace': backupPlace, 'bkLocal': backupLocal, 'bkWifi': backupWifiOnly,
    'bkLast': lastBackup, 'bkErr': backupError, 'bkAsked': backupAsked,
  };

  static Prefs fromJson(Object? j) => j is Map
      ? Prefs(
          reachable: j['reachable'] != false,
          previews: j['previews'] != false,
          notificationBanner: j['banner'] != false,
          messagesFrom: j['msgFrom'] == known ? known : everyone,
          callsFrom: j['callFrom'] == known ? known : everyone,
          theme: j['theme'] == clearSky ? clearSky : midnight,
          terms: j['terms'] is String ? j['terms'] as String : '',
          askedBackground: j['askedBg'] == true,
          ringtone: j['ring'] == phone ? phone : skibo,
          backupUri: j['bkUri'] is String ? j['bkUri'] as String : '',
          backupPlace: j['bkPlace'] is String ? j['bkPlace'] as String : '',
          backupLocal: j['bkLocal'] == true,
          backupWifiOnly: j['bkWifi'] != false,
          lastBackup: j['bkLast'] is int ? j['bkLast'] as int : 0,
          backupError: j['bkErr'] == gone || j['bkErr'] == failed ? j['bkErr'] as String : '',
          backupAsked: j['bkAsked'] == true,
        )
      : Prefs();
}

class AppState extends ChangeNotifier {
  final SkiboNode node;
  final native = Native();

  /// Ticks on every engine event, for screens that show live data.
  final changes = ValueNotifier<int>(0);

  /// What Android allows Skibo: notifications, battery, fullScreen (calls on
  /// the lock screen). Empty until the first check.
  final permissions = ValueNotifier<Map<String, bool>>(const {});
  Rtc? rtc;
  Prefs prefs = Prefs();
  String? pendingLink;
  String? pendingOpen;
  String? error;

  String? _openChat;
  final _notifyTimers = <String, Timer>{};
  final _notified = <String>{};

  CallSession? _call;
  String _phase = '';
  bool _callShown = false, _holdingMedia = false;

  AppState._(this.node) {
    node.events.listen(_onEvent);
    native.links.listen(_onLink);
    native.networkChanges.listen((_) => _onNetworkChange());
    native.opens.listen(_onOpen);
    native.callActions.listen(_onCallAction);
    native.replies.listen(_onReply);
    native.reads.listen(_onRead);
  }

  /// An app around [node] and [rtc] that are already running.
  @visibleForTesting
  factory AppState.running(SkiboNode node, Rtc rtc) {
    final app = AppState._(node)..rtc = rtc;
    app._wireRtc(rtc);
    return app;
  }

  void _wireRtc(Rtc r) {
    r.call.addListener(_onCallChanged);
    r.callAllowed = (cid) => prefs.callsFrom == Prefs.everyone || (node.contacts[cid]?.known ?? false);
  }

  static Future<AppState> boot() async {
    final dir = Directory('${(await getApplicationSupportDirectory()).path}/skibo');
    final node = SkiboNode(Store(dir), SecureVault())..log = kReleaseMode ? null : (m) => debugPrint('skibo: $m');
    await node.load();
    final app = AppState._(node);
    app.prefs = Prefs.fromJson(await node.store.readDoc('settings'));
    if (node.hasIdentity) await app._startNetwork();
    // Android holds back links and notification taps until now.
    await app.native.ready();
    unawaited(app.refreshPermissions());
    return app;
  }

  /// On screen and in use. False while the engine runs in the background.
  bool get foreground => WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  /// The open chat can really be read: Skibo is on screen and no call covers
  /// it. A call can also bring Skibo up over a locked phone.
  bool get _chatVisible => foreground && _call == null;

  /// The chat on screen, if any.
  String? get openChat => _openChat;

  String _nameOf(String cid) => node.contacts[cid]?.name ?? 'Skibo contact';

  // ------------------------------------------------------------ links, opens

  void _onLink(String text) {
    if (!text.contains('skibo://add/') && !text.contains(SkiboNode.connectScheme)) {
      return;
    }
    pendingLink = text;
    notifyListeners();
  }

  String? takeLink() {
    final l = pendingLink;
    pendingLink = null;
    return l;
  }

  /// A notification was tapped.
  void _onOpen(String cid) {
    if (!node.contacts.containsKey(cid)) return;
    pendingOpen = cid;
    notifyListeners();
  }

  String? takeOpen() {
    final c = pendingOpen;
    pendingOpen = null;
    return c;
  }

  // ---------------------------------------------------------------- identity

  Future<void> createIdentity(String name) async {
    await node.createIdentity(name);
    await _startNetwork();
    notifyListeners();
    // Without notifications, whatever arrives while Skibo is closed goes unseen.
    unawaited(native.requestNotifications().then((_) => refreshPermissions()));
  }

  Future<void> rename(String name) async {
    await node.rename(name);
    notifyListeners();
  }

  Future<void> deleteContact(String cid) async {
    _notifyTimers.remove(cid)?.cancel();
    _notified.remove(cid);
    rtc?.disconnect(cid);
    await node.deleteContact(cid);
    await native.forget(cid);
    notifyListeners();
  }

  /// See [Contact.blocked]. Their notifications go too.
  Future<void> setBlocked(String cid, bool blocked) async {
    if (blocked) {
      _notifyTimers.remove(cid)?.cancel();
      _notified.remove(cid);
      await native.cancelMessages(cid);
    }
    await node.setBlocked(cid, blocked);
    notifyListeners();
  }

  /// Someone who added me with my invite becomes a contact I chose.
  Future<void> accept(String cid) async {
    await node.accept(cid);
    notifyListeners();
  }

  /// Unknown contacts whose messages wait under Requests (with that setting).
  bool isRequest(Contact c) => !c.known && !c.blocked && prefs.messagesFrom == Prefs.known;

  /// Sets or removes my profile photo; contacts get it when they next link.
  Future<void> setPhoto(Uint8List? jpeg) async {
    await node.setPhoto(jpeg);
    notifyListeners();
  }

  Future<void> resetInvite() => node.resetInvite();

  // ----------------------------------------------------------------- strands

  Future<void> postStrand({required String kind, String text = '', int bg = 0, Uint8List? image}) async {
    await node.postStrand(kind: kind, text: text, bg: bg, image: image);
    notifyListeners();
  }

  Future<void> deleteStrand(String id) async {
    await node.deleteStrand(id);
    notifyListeners();
  }

  /// I looked at a contact's strand: tell them, the first time.
  Future<void> viewStrand(String owner, String id) async {
    if (owner.isEmpty) return;
    if (await node.markStrandSeen(owner, id)) rtc?.strandSeen(owner, id);
  }

  Future<void> _startNetwork() async {
    await native.multicastLock();
    try {
      await node.start();
    } catch (e) {
      error = 'Skibo could not open its network port: $e';
    }
    final r = rtc = Rtc(node)..start();
    _wireRtc(r);
    await native.reachable(prefs.reachable);
    await native.setRingtone(prefs.ringtone);
    // The daily backup: looked at every half hour, and a minute after start.
    _backupTimer ??= Timer.periodic(const Duration(minutes: 30), (_) => unawaited(dailyBackup()));
    _backupSoon ??= Timer(const Duration(minutes: 1), () => unawaited(dailyBackup()));
  }

  // ------------------------------------------------------------------ backup

  Timer? _backupTimer, _backupSoon;

  /// After a failed backup, the next try waits an hour.
  int _retryAfter = 0;

  /// A backup is being written now.
  bool backingUp = false;

  bool get backupOn => prefs.backupUri.isNotEmpty;

  /// Asks where backups should go (Android's own "save to" screen, so Google
  /// Drive or any other app that keeps files). False if they backed out.
  Future<bool> chooseBackupPlace() async {
    final r = await native.backupCreate();
    if (r == null) return false;
    if (prefs.backupUri.isNotEmpty && prefs.backupUri != r.uri) await native.backupForget(prefs.backupUri);
    prefs
      ..backupUri = r.uri
      ..backupPlace = r.place
      ..backupLocal = r.local
      ..backupError = ''
      ..backupAsked = true;
    notifyListeners();
    await _savePrefs();
    return true;
  }

  /// The key made from the backup password stays on this phone, so the daily
  /// backup needs no password. The password itself is not kept.
  Future<void> setBackupPassword(String password) async {
    final k = await BackupKey.fromPassword(password);
    await node.vault.write(_backupKeyName, jsonEncode(k.toJson()));
    notifyListeners();
  }

  static const _backupKeyName = 'backup_key';

  Future<bool> hasBackupPassword() async => (await node.vault.read(_backupKeyName) ?? '').isNotEmpty;

  Future<void> setBackupWifiOnly(bool on) async {
    prefs.backupWifiOnly = on;
    notifyListeners();
    await _savePrefs();
    if (!on) unawaited(dailyBackup());
  }

  /// Writes a backup now. False if it could not (see [Prefs.backupError]).
  Future<bool> backupNow() async {
    final kj = await node.vault.read(_backupKeyName) ?? '';
    if (!backupOn || kj.isEmpty || backingUp) return false;
    backingUp = true;
    notifyListeners();
    try {
      final file = await sealBackup(await node.exportArchive(), BackupKey.fromJson(jsonDecode(kj) as Map));
      final error = await native.backupWrite(prefs.backupUri, file);
      prefs.backupError = error == null ? '' : (error == Prefs.gone ? Prefs.gone : Prefs.failed);
      if (error == null) prefs.lastBackup = DateTime.now().millisecondsSinceEpoch;
      return error == null;
    } catch (_) {
      prefs.backupError = Prefs.failed;
      return false;
    } finally {
      backingUp = false;
      notifyListeners();
      await _savePrefs();
    }
  }

  /// Once a day at most, and on Wi-Fi only if so set (a place on the phone
  /// itself needs no network). A failed try waits an hour.
  Future<void> dailyBackup() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!backupOn || now - prefs.lastBackup < const Duration(days: 1).inMilliseconds) return;
    if (now < _retryAfter || backingUp) return;
    if (!prefs.backupLocal && prefs.backupWifiOnly && !await native.unmetered()) return;
    if (!await backupNow()) _retryAfter = now + const Duration(hours: 1).inMilliseconds;
  }

  /// Back to keeping everything on this phone only.
  Future<void> turnOffBackup() async {
    if (prefs.backupUri.isNotEmpty) await native.backupForget(prefs.backupUri);
    prefs
      ..backupUri = ''
      ..backupPlace = ''
      ..backupLocal = false
      ..backupError = ''
      ..lastBackup = 0;
    await node.vault.write(_backupKeyName, '');
    notifyListeners();
    await _savePrefs();
  }

  Future<void> backupAskedOnce() async {
    prefs.backupAsked = true;
    notifyListeners();
    await _savePrefs();
  }

  /// Setting up from a backup instead of a new identity. Throws [BackupError]
  /// for a wrong password or a file that is not a Skibo backup.
  Future<void> restore(Uint8List file, String password) async {
    final archive = await openBackup(file, password);
    await node.importArchive(archive);
    // The old phone's settings, but not where its backups went: Android's
    // permission for that place stayed on the old phone.
    final docs = archive['docs'];
    prefs = Prefs.fromJson(docs is Map ? docs['settings'] : null)
      ..terms = prefs.terms
      ..askedBackground = false
      ..backupUri = ''
      ..backupPlace = ''
      ..backupLocal = false
      ..lastBackup = 0
      ..backupError = ''
      ..backupAsked = false;
    await _savePrefs();
    // The same password for the backups this phone will make.
    await setBackupPassword(password);
    await _startNetwork();
    notifyListeners();
    unawaited(native.requestNotifications().then((_) => refreshPermissions()));
  }

  // ---------------------------------------------------------------- settings

  Future<void> setReachable(bool on) async {
    prefs.reachable = on;
    notifyListeners();
    await _savePrefs();
    await native.reachable(on);
  }

  Future<void> setPreviews(bool on) async {
    prefs.previews = on;
    notifyListeners();
    await _savePrefs();
  }

  Future<void> setMessagesFrom(String who) async {
    prefs.messagesFrom = who;
    notifyListeners();
    await _savePrefs();
  }

  Future<void> setCallsFrom(String who) async {
    prefs.callsFrom = who;
    notifyListeners();
    await _savePrefs();
  }

  Future<void> setRingtone(String tone) async {
    prefs.ringtone = tone == Prefs.phone ? Prefs.phone : Prefs.skibo;
    notifyListeners();
    await _savePrefs();
    await native.setRingtone(prefs.ringtone);
  }

  Future<void> setTheme(String theme) async {
    prefs.theme = theme == Prefs.clearSky ? Prefs.clearSky : Prefs.midnight;
    notifyListeners();
    await _savePrefs();
  }

  Future<void> hideNotificationBanner() async {
    prefs.notificationBanner = false;
    notifyListeners();
    await _savePrefs();
  }

  Future<void> _savePrefs() => node.store.writeDoc('settings', prefs.toJson());

  Future<void> refreshPermissions() async {
    final p = await native.status();
    if (!mapEquals(p, permissions.value)) permissions.value = p;
    await _askBackground();
  }

  /// Once, on screen and after setup: Android's "always run in the
  /// background?" question. That is what lets Skibo stay reachable while it is
  /// closed without showing any notification. After a no, the Background
  /// switch under You asks again.
  Future<void> _askBackground() async {
    if (!foreground || !node.hasIdentity || !prefs.reachable || prefs.askedBackground) {
      return;
    }
    if (permissions.value['battery'] != false) return;
    prefs.askedBackground = true;
    await _savePrefs();
    await askBackground();
  }

  /// Asks Android to let Skibo run in the background, then reads the answer.
  Future<void> askBackground() async {
    await native.requestBattery();
    final p = await native.status();
    if (!mapEquals(p, permissions.value)) permissions.value = p;
  }

  /// The terms were accepted: setup can go on.
  Future<void> acceptTerms(String version) async {
    prefs.terms = version;
    notifyListeners();
    await _savePrefs();
  }

  /// Asks Android for notifications. Once someone has said no twice, Android
  /// stops asking and answers at once: then open Skibo's notification settings.
  Future<void> askNotifications() async {
    final asked = DateTime.now();
    final ok = await native.requestNotifications();
    if (!ok && DateTime.now().difference(asked) < const Duration(milliseconds: 600)) {
      await native.openNotificationSettings();
    }
    await refreshPermissions();
  }

  // ----------------------------------------------------------------- lifecycle

  void onLifecycle(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        final open = _openChat;
        if (open != null && _chatVisible) _seen(open);
        if (_phase == 'ringing' && _callShown) {
          // Skibo's own call screen is up; the notification would cover it.
          _callShown = false;
          unawaited(native.hideCall());
        }
        unawaited(refreshPermissions());
        unawaited(lookAround());
      case AppLifecycleState.hidden || AppLifecycleState.paused:
        final s = _call;
        if (s != null && _phase == 'ringing' && !_callShown) {
          _callShown = true;
          unawaited(
            native.notifyCall(cid: s.cid, name: _nameOf(s.cid), video: s.video, wake: false, photo: node.photos[s.cid]),
          );
        }
      default:
        break;
    }
  }

  /// Back in the foreground: networks may have changed, so look around again.
  Future<void> lookAround() async {
    if (rtc == null || !node.networkStarted) return;
    await node.dht.ensureOpen();
    final joining = node.rejoin();
    rtc?.kick();
    await joining;
    rtc?.refreshAddresses();
  }

  Timer? _netSettle;

  /// Wi-Fi to mobile data (or back): addresses changed, so old paths are dead.
  /// Wait for the new network to settle, then rejoin and reconnect.
  void _onNetworkChange() {
    _netSettle?.cancel();
    _netSettle = Timer(const Duration(seconds: 2), () async {
      node.log?.call('network changed');
      if (rtc == null || !node.networkStarted) return;
      await node.dht.ensureOpen();
      final joining = node.rejoin(networkChanged: true);
      rtc?.kick(fresh: true);
      await joining;
      rtc?.refreshAddresses();
    });
  }

  // ------------------------------------------------------------------ messages

  /// ChatScreen reports itself, so the chat on screen does not also notify.
  void enterChat(String cid) {
    _openChat = cid;
    if (_chatVisible) _seen(cid);
  }

  void leaveChat(String cid) {
    if (_openChat == cid) _openChat = null;
  }

  /// Something changed in the chat on screen. It counts as read only if the
  /// screen is really in use: a chat left open in the background still notifies.
  void chatUpdated(String cid) {
    if (_chatVisible && _openChat == cid) _seen(cid);
  }

  void _seen(String cid) {
    _notifyTimers.remove(cid)?.cancel();
    unawaited(node.markRead(cid));
    if (_notified.remove(cid)) unawaited(native.cancelMessages(cid));
  }

  void _onEvent(KEvent e) {
    changes.value++;
    final m = e.data, cid = e.cid;
    if (e.type == 'message' && m is Msg && !m.out && cid != null) {
      _messageArrived(cid);
    }
  }

  void _messageArrived(String cid) {
    // In Skibo, the chat list or the chat itself already shows it. Another
    // chat on screen gets the notification, as does a closed Skibo.
    if (foreground && (_openChat == null || _openChat == cid)) return;
    // A request waits quietly until it is opened.
    final c = node.contacts[cid];
    if (c == null || c.blocked || isRequest(c)) return;
    // Waiting messages arrive in a burst when a contact comes back: one alert.
    _notifyTimers[cid]?.cancel();
    _notifyTimers[cid] = Timer(const Duration(milliseconds: 400), () => _postChat(cid));
  }

  Future<void> _postChat(String cid) async {
    _notifyTimers.remove(cid);
    final c = node.contacts[cid];
    if (c == null || c.unread == 0 || (foreground && _openChat == cid)) return;
    final incoming = (await node.messages(cid)).where((m) => !m.out).toList();
    final shown = incoming.sublist(max(0, incoming.length - min(c.unread, 8)));
    if (shown.isEmpty) return;
    _notified.add(cid);
    await native.notifyMessage(
      cid: cid,
      name: c.name,
      texts: [for (final m in shown) m.text],
      times: [for (final m in shown) m.ts],
      private: !prefs.previews,
      photo: node.photos[cid],
    );
  }

  /// Typed into a message notification.
  Future<void> _onReply((String, String) r) async {
    final (cid, text) = r;
    final t = text.trim();
    if (!node.contacts.containsKey(cid) || t.isEmpty) return;
    _notified.remove(cid);
    await node.sendText(cid, t);
    await node.markRead(cid);
    final rtc = this.rtc;
    if (rtc != null && !rtc.isOnline(cid)) unawaited(rtc.connect(cid));
  }

  void _onRead(String cid) {
    _notified.remove(cid);
    unawaited(node.markRead(cid));
  }

  // --------------------------------------------------------------------- calls

  void _onCallChanged() {
    final s = rtc?.call.value;
    if (identical(s, _call)) return;
    _call?.removeListener(_onCallUpdate);
    _call = s;
    _phase = '';
    _callShown = false;
    if (s != null) {
      s.addListener(_onCallUpdate);
      _onCallUpdate();
    }
  }

  /// Rings, notifies and holds the microphone as the call moves along.
  void _onCallUpdate() {
    final s = _call;
    if (s == null) return;
    final was = _phase, now = s.phase;
    _phase = now;
    if (now != was) {
      switch (now) {
        case 'ringing':
          if (foreground) {
            unawaited(native.ring(true));
          } else {
            _callShown = true;
            unawaited(native.notifyCall(cid: s.cid, name: _nameOf(s.cid), video: s.video, photo: node.photos[s.cid]));
          }
        case 'calling':
          unawaited(native.ringback(true));
        case 'connecting' || 'active':
          if (was == 'ringing') unawaited(native.cancelCall());
          if (was == 'calling') unawaited(native.ringback(false));
        case 'ended':
          if (was == 'ringing') {
            unawaited(native.cancelCall());
            if (!s.declined) {
              // Opening the chat clears it, as it does a message notification.
              _notified.add(s.cid);
              unawaited(native.missedCall(cid: s.cid, name: _nameOf(s.cid), video: s.video, photo: node.photos[s.cid]));
            }
          }
          if (was == 'calling') unawaited(native.ringback(false));
          _holdingMedia = false;
          // Also lets the screen lock again if the call rang over the lock screen.
          unawaited(native.callActive(active: false));
          // The chat under the call shows again, unless the phone was locked
          // and Skibo stepped back: give Android a moment to say which.
          Timer(const Duration(seconds: 1), () {
            final open = _openChat;
            if (open != null && _chatVisible) _seen(open);
          });
          return;
      }
    }
    // Once the call has the microphone, keep it when Skibo leaves the screen.
    final local = s.local;
    if (local != null && !_holdingMedia) {
      _holdingMedia = true;
      unawaited(
        native.callActive(active: true, video: local.getVideoTracks().isNotEmpty, name: _nameOf(s.cid), cid: s.cid),
      );
    }
  }

  void _onCallAction(String action) {
    final r = rtc, s = r?.call.value;
    if (r == null || s == null) return;
    switch (action) {
      case 'accept':
        unawaited(r.accept(withVideo: s.video));
      case 'decline':
        unawaited(r.decline());
      case 'hangup':
        unawaited(r.hangup());
    }
  }
}
