import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';
import 'package:skibo_link/google_drive.dart';
import 'package:skibo_link/skibo_link.dart' show LinkNetwork;

import 'core/backup.dart';
import 'core/drive_backup.dart';
import 'core/invite.dart';
import 'core/media_backup.dart';
import 'core/node.dart';
import 'core/store.dart';
import 'native.dart';
import 'rtc/rtc.dart';

/// Networking starts only after this revision has been accepted.
const kTermsVersion = '2026-12-24.3';

/// Secrets (identity keys, storage key) live in Android Keystore-backed storage.
class SecureVault implements Vault {
  static const _s = FlutterSecureStorage();
  @override
  Future<String?> read(String key) => _s.read(key: key);
  @override
  Future<void> write(String key, String value) => _s.write(key: key, value: value);
}

/// A place backups go, away from this phone: Google Drive, another app that
/// keeps files, or a memory card. [last] is when a backup was last written
/// there (0 for never), [error] why the last try failed ('' if it did not).
class BackupPlace {
  final String uri;
  final String name;
  final bool card, existing;
  static const _drivePrefix = 'skibo-drive:';
  String? get driveAccount => uri.startsWith(_drivePrefix) ? uri.substring(_drivePrefix.length) : null;
  factory BackupPlace.drive(String email) => BackupPlace(uri: '$_drivePrefix$email', name: 'Google Drive · $email');

  /// Its name without the account, where there is little room.
  String get title => driveAccount == null ? name : 'Google Drive';

  int last;
  String error;

  BackupPlace({
    required this.uri,
    required this.name,
    this.card = false,
    this.existing = false,
    this.last = 0,
    this.error = '',
  });

  Map<String, dynamic> toJson() => {
    'uri': uri,
    'name': name,
    'card': card,
    if (existing) 'existing': true,
    'last': last,
    'err': error,
  };

  static BackupPlace? fromJson(Object? j) => j is Map && j['uri'] is String && (j['uri'] as String).isNotEmpty
      ? BackupPlace(
          uri: j['uri'] as String,
          name: j['name'] is String ? j['name'] as String : 'Another app',
          card: j['card'] == true,
          existing: j['existing'] == true,
          last: j['last'] is int ? j['last'] as int : 0,
          error: const {Prefs.gone, Prefs.failed, 'auth'}.contains(j['err']) ? j['err'] as String : '',
        )
      : null;
}

/// What the user chose in Settings. Stored encrypted with everything else.
class Prefs {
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

  /// The page about what Android must allow was answered: during setup, or on
  /// the first start of a version that has it.
  bool askedPermissions;

  /// Incoming calls ring with Skibo's own ringtone ([skibo]) or the phone's.
  String ringtone;
  static const skibo = 'skibo', phone = 'phone';

  /// The one Google account Skibo uses, chosen before anything else: the
  /// backup lies there, and the mailbox. Empty on a phone without Google.
  String google;

  /// Accounts used before, whose backup and mailbox are still to be removed.
  List<String> googleLeft;

  /// Backups. Everything is kept on this phone, saved the moment it happens;
  /// a backup is a copy somewhere else. One goes to [google] without a
  /// password. The other [backupPlaces] are files, sealed with the backup
  /// password. All follow a local calendar schedule ([manual]: only when
  /// asked), on Wi-Fi only if [backupWifiOnly] (a memory card needs no network).
  List<BackupPlace> backupPlaces;
  bool backupWifiOnly;
  MediaBackup mediaBackup;
  ReceiveRule wifiMedia, cellularMedia;
  int backupEvery;
  static const daily = 1, weekly = 7, monthly = 30, manual = 0;

  /// Why a place's last backup failed: it no longer lets Skibo write ([gone]), or it [failed].
  static const gone = 'gone', failed = 'failed';

  /// The one-time "back up your chats?" question was shown.
  bool backupAsked;

  /// When two of my contacts cannot reach each other directly, this phone
  /// passes their sealed packets on (on Wi-Fi, with enough battery).
  bool helpContacts;

  /// Messages for contacts who cannot be reached may wait, sealed, in the
  /// user's own Google Drive. [mailboxAccount]: where it is set up, which is
  /// [google] as soon as that can be reached.
  bool mailbox;
  String mailboxAccount;

  /// The mailbox was turned off, but its files could not be removed yet.
  bool mailboxLeft;

  Prefs({
    this.previews = true,
    this.notificationBanner = true,
    this.messagesFrom = everyone,
    this.callsFrom = everyone,
    this.theme = midnight,
    this.terms = '',
    this.askedPermissions = false,
    this.google = '',
    List<String>? googleLeft,
    this.ringtone = skibo,
    List<BackupPlace>? backupPlaces,
    this.backupWifiOnly = true,
    this.backupEvery = daily,
    this.backupAsked = false,
    this.wifiMedia = ReceiveRule.ask,
    this.cellularMedia = ReceiveRule.ask,
    this.mediaBackup = MediaBackup.off,
    this.helpContacts = true,
    this.mailbox = true,
    this.mailboxAccount = '',
    this.mailboxLeft = false,
  }) : backupPlaces = backupPlaces ?? [],
       googleLeft = googleLeft ?? [];

  Map<String, dynamic> toJson() => {
    'previews': previews,
    'banner': notificationBanner, //
    'msgFrom': messagesFrom, 'callFrom': callsFrom, 'theme': theme, //
    'terms': terms, 'askedPerm': askedPermissions, 'ring': ringtone, //
    'google': google, 'googleLeft': googleLeft, //
    'wifiMedia': wifiMedia.name, 'cellularMedia': cellularMedia.name, 'mediaBackup': mediaBackup.name,
    'bkPlaces': [for (final p in backupPlaces) p.toJson()],
    'bkWifi': backupWifiOnly, 'bkEvery': backupEvery, 'bkAsked': backupAsked, //
    'help': helpContacts, 'box': mailbox, 'boxAcct': mailboxAccount, 'boxLeft': mailboxLeft, //
  };

  static Prefs fromJson(Object? j) => j is Map
      ? Prefs(
          previews: j['previews'] != false,
          notificationBanner: j['banner'] != false,
          messagesFrom: j['msgFrom'] == known ? known : everyone,
          callsFrom: j['callFrom'] == known ? known : everyone,
          theme: j['theme'] == clearSky ? clearSky : midnight,
          terms: j['terms'] is String ? j['terms'] as String : '',
          askedPermissions: j['askedPerm'] == true,
          google: j['google'] is String ? j['google'] as String : '',
          googleLeft: [...?(j['googleLeft'] as List?)?.whereType<String>()],
          ringtone: j['ring'] == phone ? phone : skibo,
          backupPlaces: _places(j),
          backupWifiOnly: j['bkWifi'] != false,
          backupEvery: const [daily, weekly, monthly, manual].contains(j['bkEvery']) ? j['bkEvery'] as int : daily,
          backupAsked: j['bkAsked'] == true,
          wifiMedia: ReceiveRule.parse(j['wifiMedia']),
          cellularMedia: ReceiveRule.parse(j['cellularMedia']),
          mediaBackup: MediaBackup.values.where((v) => v.name == j['mediaBackup']).firstOrNull ?? MediaBackup.off,
          helpContacts: j['help'] != false,
          mailbox: j['box'] != false,
          mailboxAccount: j['boxAcct'] is String ? j['boxAcct'] as String : '',
          mailboxLeft: j['boxLeft'] == true,
        )
      : Prefs();

  static List<BackupPlace> _places(Map j) {
    if (j['bkPlaces'] is List) return [...(j['bkPlaces'] as List).map(BackupPlace.fromJson).nonNulls];
    // Version 1.0.0 had one place. One on the phone itself was no backup, so
    // it is left out; a memory card or anything else carries on.
    final uri = j['bkUri'], name = j['bkPlace'];
    if (uri is! String || uri.isEmpty) return [];
    final card = name == 'Memory card';
    if (j['bkLocal'] == true && !card) return [];
    return [
      BackupPlace(
        uri: uri,
        name: name is String ? name : 'Another app',
        card: card,
        last: j['bkLast'] is int ? j['bkLast'] as int : 0,
        error: j['bkErr'] == gone || j['bkErr'] == failed ? j['bkErr'] as String : '',
      ),
    ];
  }
}

/// Local calendar dates keep the target at 03:00 through DST and short
/// months. A manual backup before today's daily run does not skip that run.
DateTime nextBackupTime(DateTime last, int every) {
  if (every == Prefs.monthly) {
    final end = DateTime(last.year, last.month + 2, 0).day;
    return DateTime(last.year, last.month + 1, min(last.day, end), 3);
  }
  final days = every == Prefs.daily && last.hour < 3 ? 0 : every;
  return DateTime(last.year, last.month, last.day + days, 3);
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

  /// The chats on screen, one on top of the other: from a group's page to a
  /// chat with one of its members, and back.
  final _openChats = <String>[];
  String? get _openChat => _openChats.lastOrNull;
  final _notifyTimers = <String, Timer>{};
  final _notified = <String>{};

  AnyCall? _call;
  String _phase = '';
  bool _callShown = false;

  /// What Android was told last about the call: whether its microphone, and its
  /// camera, are in use; whether the caller's phone makes the ringing sound;
  /// and whether the screen stays on.
  bool _holdsMic = false, _holdsCamera = false, _ringsBack = false, _bright = false;

  AppState._(this.node) {
    node.events.listen(_onEvent);
    native.links.listen(_onLink);
    native.networkChanges.listen(_onNetworkChange);
    native.opens.listen(_onOpen);
    native.callActions.listen(_onCallAction);
    native.replies.listen(_onReply);
    native.reads.listen(_onRead);
    native.wakes.listen((_) => unawaited(_onWake()));
    native.permissionChanges.listen((_) => unawaited(refreshPermissions()));
    native.backupWakes.listen((id) async {
      try {
        if (rtc != null) await autoBackup(reconnected: id == 0);
      } finally {
        if (id != 0) {
          await native.backupFinished(id);
          _planBackups();
        }
      }
    });
  }

  /// An app around [node] and [rtc] that are already running.
  @visibleForTesting
  factory AppState.running(SkiboNode node, Rtc rtc, {GoogleDrive Function(AppState app)? drive}) {
    final app = AppState._(node)..rtc = rtc;
    app._wireRtc(rtc);
    if (drive != null) app._startMailbox(drive(app));
    return app;
  }

  void _wireRtc(Rtc r) {
    r.call.addListener(_onCallChanged);
    r.callAllowed = (cid) => prefs.callsFrom == Prefs.everyone || (node.contacts[cid]?.known ?? false);
  }

  static Future<AppState> boot() async {
    final dir = Directory('${(await getApplicationSupportDirectory()).path}/skibo');
    final node = SkiboNode(Store(dir), SecureVault())..log = kReleaseMode ? null : (m) => debugPrint('skibo: $m');
    final app = AppState._(node);
    node.publishGallery = (a, source) => app.native.publish(a.kind.name, a.mime, a.label, source);
    node.validGallery = app.native.galleryValid;
    node.deleteGallery = app.native.galleryDelete;
    node.readGallery = (location) => app.native.mediaReader(location: location);
    await node.load();
    app.prefs = Prefs.fromJson(await node.store.readDoc('settings'));
    app.backupPasswordSet = await app.hasBackupPassword();
    if (node.hasIdentity) app.adoptGoogle();
    if (node.hasIdentity && app.prefs.terms == kTermsVersion) await app._startNetwork();
    // Before the first screen: without the background, there is only that page.
    await app.refreshPermissions();
    // Android holds back links and notification taps until now.
    await app.native.ready();
    return app;
  }

  /// On screen and in use. False while the engine runs in the background.
  bool get foreground => WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  /// The open chat can really be read: Skibo is on screen and no call covers
  /// it, nor the page that asks for the background. A call can also bring
  /// Skibo up over a locked phone.
  bool get _chatVisible => foreground && _call == null && !backgroundMissing;

  /// The chat on screen, if any.
  String? get openChat => _openChat;

  String _nameOf(String cid) => node.groups[cid]?.name ?? node.contacts[cid]?.name ?? 'Skibo contact';

  // ------------------------------------------------------------ links, opens

  void _onLink(String text) {
    if (!hasSkiboLink(text)) return;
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
    if (!node.contacts.containsKey(cid) && !node.groups.containsKey(cid)) return;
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
    await _settleIn();
  }

  /// There is an identity now, new or brought back: its first backup goes to
  /// the Google account at once, on any network, so that it is never only on
  /// this phone.
  Future<void> _settleIn() async {
    if (prefs.google.isNotEmpty) _useGoogle(prefs.google);
    prefs.askedPermissions = true; // or there was nothing to ask
    await _savePrefs();
    await _startNetwork();
    notifyListeners();
    unawaited(refreshPermissions());
    if (drivePlace case final place?) unawaited(backupNow(only: place.uri));
  }

  Future<void> rename(String name) async {
    await node.rename(name);
    notifyListeners();
  }

  Future<void> deleteContact(String cid) async {
    _notifyTimers.remove(cid)?.cancel();
    _notified.remove(cid);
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

  /// What I call this contact, on this phone only. Empty: their own name.
  Future<void> setAlias(String cid, String alias) async {
    final saved = node.setAlias(cid, alias);
    notifyListeners(); // shown at once
    await saved;
  }

  /// Someone who added me with my invite becomes a contact I chose.
  Future<void> accept(String cid) async {
    await node.accept(cid);
    notifyListeners();
  }

  /// Unknown contacts whose messages wait under Requests (with that setting).
  bool isRequest(Contact c) => !c.known && !c.blocked && !c.groupOnly && prefs.messagesFrom == Prefs.known;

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

  /// I looked at a strand.
  Future<void> viewStrand(String owner, String id) async {
    if (owner.isNotEmpty) await node.markStrandSeen(owner, id);
  }

  Future<void> _startNetwork() async {
    await native.multicastLock();
    node.link.helpContacts = prefs.helpContacts;
    await refreshPhone();
    await node.applyRule(currentRule, initial: true);
    // Load persisted Drive IDs and outstanding receipt cleanup with the
    // account already configured, before starting the link.
    _startMailbox(_drive ?? GoogleDrive(owner: node.me!.id, token: mailboxToken, onTrouble: mailboxTold));
    try {
      await node.start();
    } catch (e) {
      error = 'Skibo could not open its network port: $e';
    }
    if (rtc == null) {
      final r = rtc = Rtc(node);
      _wireRtc(r);
      r.start();
    }
    await node.link.setForeground(foreground);
    // How full the battery is: a phone running low helps nobody else.
    _phoneTimer ??= Timer.periodic(const Duration(minutes: 2), (_) => unawaited(refreshPhone()));
    await native.reachable();
    await native.setRingtone(prefs.ringtone);
    _mailboxTimer ??= Timer.periodic(const Duration(minutes: 30), (_) => unawaited(alignGoogle()));
    unawaited(alignGoogle());
    _scheduleLive = true;
    unawaited(autoBackup());
  }

  // ---------------------------------------------------------- Google account

  /// The backup in the user's Google Drive. Null without an account.
  BackupPlace? get drivePlace => prefs.backupPlaces.where((p) => p.driveAccount != null).firstOrNull;

  /// [account] is the one from now on: there is never a second one.
  void _useGoogle(String account) {
    prefs.google = account;
    prefs.googleLeft.remove(account);
    final had = prefs.backupPlaces.where((p) => p.driveAccount == account).firstOrNull;
    prefs
      ..backupPlaces.removeWhere((p) => p.driveAccount != null)
      ..backupPlaces.insert(0, had ?? BackupPlace.drive(account))
      ..backupAsked = true;
  }

  /// Up to 1.3.3 the backup and the mailbox each had an account of their own.
  /// The one with the backup stays.
  @visibleForTesting
  void adoptGoogle() {
    final account = prefs.google.isNotEmpty ? prefs.google : drivePlace?.driveAccount ?? prefs.mailboxAccount;
    if (account.isNotEmpty) _useGoogle(account);
  }

  /// The first step of setup: Google asks which account, and for both its uses.
  Future<void> chooseGoogle() async {
    final drive = backupDrive(ask: true);
    try {
      prefs.google = await drive.account();
      await _savePrefs();
      notifyListeners();
    } finally {
      drive.close();
    }
  }

  /// Back to the choice of account, during setup only.
  Future<void> forgetGoogle() async {
    if (node.hasIdentity) return;
    prefs.google = '';
    notifyListeners();
    await _savePrefs();
  }

  /// The Skibo accounts saved in the chosen Google account, the newest first.
  Future<List<DriveSnapshot>> findBackups() => _withDrive((d) => d.list());

  /// Downloads one of them. The caller deletes the file.
  Future<File> fetchBackup(DriveSnapshot backup) async {
    final stage = File(await native.backupStage());
    try {
      await _withDrive((d) => d.download(backup, stage));
      return stage;
    } catch (_) {
      if (await stage.exists()) await stage.delete();
      rethrow;
    }
  }

  /// Only after the user agreed: nobody can bring these back. The mailboxes
  /// of those accounts go too.
  Future<void> deleteBackups(List<DriveSnapshot> backups, {String? account}) async {
    await _withDrive(account: account, (d) async {
      for (final b in backups) {
        await d.delete(b);
      }
    });
    final box = mailboxIn(account ?? prefs.google);
    try {
      await box.clearOthers();
    } on DriveException catch (e) {
      // What waits in there opens for nobody else, so it can stay.
      node.log?.call('old mailboxes are still there: $e');
    } finally {
      box.close();
    }
  }

  Future<T> _withDrive<T>(Future<T> Function(DriveBackup d) act, {String? account}) async {
    final drive = backupDrive(account: account ?? prefs.google);
    try {
      return await act(drive);
    } finally {
      drive.close();
    }
  }

  /// Moves the backup and the mailbox to another Google account, which the
  /// user picks. [confirm] is asked before other people's Skibo backups there
  /// are deleted. What lies in the old account goes once the new backup is
  /// complete. With [renew], Google only asks for its permission again. False:
  /// they changed their mind.
  Future<bool> changeGoogle(
    Future<bool> Function(String account, List<DriveSnapshot> others) confirm, {
    bool renew = false,
  }) async {
    if (backingUp || mailboxBusy) throw const DriveBackupError('busy');
    final drive = backupDrive(account: renew && prefs.google.isNotEmpty ? prefs.google : null, ask: true);
    try {
      final account = await drive.account(), old = prefs.google;
      if (account != old) {
        final mine = DriveBackup.nameFor(node.me!.id);
        final others = [
          for (final b in await drive.list())
            if (b.name != mine) b,
        ];
        if (others.isNotEmpty && !await confirm(account, others)) return false;
        if (others.isNotEmpty) await deleteBackups(others, account: account);
        if (old.isNotEmpty) prefs.googleLeft.add(old);
      }
      _useGoogle(account);
      await _savePrefs();
      notifyListeners();
    } finally {
      drive.close();
    }
    await backupNow(only: drivePlace!.uri);
    await alignGoogle();
    return true;
  }

  /// Brings the mailbox to the chosen account, and removes what is left in
  /// others. Asks the user nothing; whatever fails is tried again later.
  Future<void> alignGoogle() async {
    await tidyMailbox();
    if (prefs.mailbox && prefs.google.isNotEmpty && prefs.mailboxAccount != prefs.google) {
      await turnOnMailbox(ask: false);
    }
    await _tidyGoogle();
  }

  bool _tidying = false;
  Future<void> _tidyGoogle() async {
    // First the new copy, then the old one goes.
    if (_tidying || prefs.googleLeft.isEmpty || (drivePlace?.last ?? 0) == 0) return;
    _tidying = true;
    try {
      for (final old in prefs.googleLeft.toList()) {
        if (old == prefs.mailboxAccount) continue; // its mailbox is still in use
        // Without the permission there is nothing more to be done there.
        var done = true;
        try {
          await _withDrive(account: old, (d) async {
            for (final b in await d.list(identity: node.me!.id)) {
              await d.delete(b);
            }
          });
        } on DriveBackupError catch (e) {
          done = e.reason == 'ask' || e.reason == 'denied';
        } on Exception {
          done = false;
        }
        final box = mailboxIn(old);
        try {
          await box.clear();
        } on DriveException catch (e) {
          if (e.why != DriveTrouble.signIn) done = false;
        } finally {
          box.close();
        }
        if (!done || old == prefs.google) continue;
        await native.driveRevoke(old);
        prefs.googleLeft.remove(old);
        await _savePrefs();
      }
    } finally {
      _tidying = false;
    }
  }

  /// The mailbox that lies in [account], whichever is in use now.
  @visibleForTesting
  late GoogleDrive Function(String account) mailboxIn = (account) => GoogleDrive(
    owner: node.me?.id ?? '',
    token: ({bad}) async {
      final r = await native.driveToken(account: account, bad: bad);
      if (r.token == null && r.error != 'ask') throw DriveException(_troubleOf(r.error), r.error);
      return r.token;
    },
  );

  // ----------------------------------------------------------------- mailbox

  GoogleDrive? _drive;

  /// Why my Google Drive takes nothing at the moment. Null: it works.
  DriveTrouble? mailboxTrouble;

  /// It is being turned on or off.
  bool mailboxBusy = false;
  String? mailboxSetupError;
  ({String package, String sha1})? mailboxRegistration;
  String? _connectingAccount;

  /// Contacts' files are read in any case: that needs no Google account.
  void _startMailbox(GoogleDrive drive) {
    _drive = drive;
    node.link.useDrive(drive, on: prefs.mailbox && prefs.mailboxAccount.isNotEmpty);
  }

  String? _token;
  DateTime _tokenAt = DateTime(0);

  /// What [GoogleDrive] signs its requests with. Asks the user nothing.
  @visibleForTesting
  Future<String?> mailboxToken({String? bad}) async {
    final had = _token;
    if (had != null && bad != had && DateTime.now().difference(_tokenAt) < const Duration(minutes: 50)) return had;
    final account = _connectingAccount ?? prefs.mailboxAccount;
    final r = await native.driveToken(account: account.isEmpty ? null : account, bad: bad);
    _token = r.token;
    _tokenAt = DateTime.now();
    if (r.token == null && r.error != 'ask') throw DriveException(_troubleOf(r.error), r.error);
    return r.token;
  }

  static DriveTrouble _troubleOf(String error) => switch (error) {
    'unregistered' => DriveTrouble.setup,
    'offline' || 'failed' => DriveTrouble.unreachable,
    _ => DriveTrouble.signIn,
  };

  @visibleForTesting
  void mailboxTold(DriveTrouble? why) {
    if (why == mailboxTrouble) return;
    mailboxTrouble = why;
    notifyListeners();
  }

  /// Lets messages wait in the user's Google Drive, or signs in again. Null
  /// once it works, else why not, in words for the user ('' if they only
  /// changed their mind). It is always the account with the backup. Without
  /// [ask], Google shows nothing, and what passes by itself is not mentioned.
  Future<String?> turnOnMailbox({bool ask = true}) async {
    final d = _drive;
    if (d == null || mailboxBusy) return '';
    mailboxBusy = true;
    mailboxSetupError = null;
    mailboxRegistration = null;
    notifyListeners();
    final want = prefs.google.isNotEmpty ? prefs.google : prefs.mailboxAccount;
    final again = prefs.mailbox && want.isNotEmpty && prefs.mailboxAccount == want;
    var connected = false;
    try {
      final r = await native.driveToken(ask: ask, account: want.isEmpty ? null : want, both: ask);
      if (r.token == null) {
        if (r.error == 'cancelled') return '';
        if (!ask && _troubleOf(r.error) == DriveTrouble.unreachable) return '';
        if (r.package.isNotEmpty) mailboxRegistration = (package: r.package, sha1: r.sha1);
        return mailboxSetupError = _whyNoMailbox(r.error, r.code);
      }
      if (prefs.mailboxAccount.isNotEmpty && !again) {
        // Another account from now on. Contacts hear that the old files are
        // gone, and get new ones below.
        node.link.useDrive(d, on: false);
        if (!prefs.googleLeft.contains(prefs.mailboxAccount)) prefs.googleLeft.add(prefs.mailboxAccount);
        prefs.mailboxAccount = '';
      }
      _token = r.token;
      _tokenAt = DateTime.now();
      // Do not save an unverified account or delete its existing mail while
      // the permission, write and independent link-read checks are pending.
      if (!again) d.forgetFolder();
      final account = again ? prefs.mailboxAccount : (await d.account())?.trim() ?? '';
      if (account.isEmpty) {
        return mailboxSetupError = 'Google didn’t return an account. Choose your Google account again.';
      }
      _connectingAccount = account;
      await d.check();
      prefs
        ..mailboxAccount = account
        ..mailbox = true
        ..mailboxLeft = false;
      _useGoogle(prefs.google.isEmpty ? account : prefs.google);
      await _savePrefs();
      connected = true;
      mailboxTrouble = null;
      node.link.useDrive(d, on: true);
      return null;
    } on DriveException catch (e) {
      node.log?.call('$e');
      if (!ask && e.why == DriveTrouble.unreachable) return '';
      return mailboxSetupError = _whyNoMailbox(e.why.name);
    } finally {
      _connectingAccount = null;
      if (!connected && !again) {
        _token = null;
        d.forgetFolder();
      }
      mailboxBusy = false;
      notifyListeners();
    }
  }

  static String _whyNoMailbox(String why, [String code = '']) => switch (why) {
    'cancelled' => '',
    'unregistered' => 'Google doesn’t recognize this Android app. Check the Android OAuth client for this build.',
    'setup' => 'The Google Drive API is unavailable. Check that it is enabled in the app’s Google Cloud project.',
    'denied' => 'Allow access to Skibo’s files when Google asks, then try again.',
    'failed' when code == '8' || code == '8/8' =>
      'Google couldn’t authorize this app (code 8). Try again. If it continues, check the Android OAuth client.',
    'missing' => 'This needs Google Play services, which this phone doesn’t have.',
    'offline' || 'unreachable' => 'Google can’t be reached just now. Try again later.',
    'full' => 'This Google Drive is full.',
    'sharing' => 'This Google account can’t share files by link. Try another account.',
    'signIn' || 'ask' => 'Skibo needs your permission to keep its files in your Drive.',
    _ => 'Google said no${code.isEmpty ? '' : ' ($code)'}. Try again later.',
  };

  /// Nothing waits in Drive any more, and what lies there goes, along with
  /// Skibo's permission.
  Future<void> turnOffMailbox() async {
    if (mailboxBusy) return;
    mailboxSetupError = null;
    mailboxRegistration = null;
    mailboxTrouble = null;
    if (prefs.mailboxAccount.isEmpty && !prefs.mailboxLeft) {
      prefs.mailbox = false;
      node.link.useDrive(_drive, on: false);
      notifyListeners();
      return _savePrefs();
    }
    prefs
      ..mailbox = false
      ..mailboxLeft = true;
    node.link.useDrive(_drive, on: false);
    mailboxBusy = true;
    notifyListeners();
    await _savePrefs();
    await tidyMailbox();
    mailboxBusy = false;
    notifyListeners();
  }

  /// Removes the files of a mailbox that was turned off. Without a way to
  /// Google, again in half an hour.
  @visibleForTesting
  Future<void> tidyMailbox() async {
    final d = _drive;
    if (d == null || prefs.mailbox || !prefs.mailboxLeft) return;
    try {
      await d.clear();
    } on DriveException catch (e) {
      node.log?.call('the mailbox is still there: $e');
      // Without the permission there is nothing more to be done.
      if (e.why != DriveTrouble.signIn) return;
    }
    if (prefs.mailbox) return; // turned on again meanwhile
    // Revoking Google's app grant can also disconnect an active private backup.
    if (prefs.mailboxAccount.isNotEmpty && !prefs.backupPlaces.any((p) => p.driveAccount == prefs.mailboxAccount)) {
      await native.driveRevoke(prefs.mailboxAccount);
    }
    _token = null;
    prefs
      ..mailboxLeft = false
      ..mailboxAccount = '';
    mailboxTrouble = null;
    notifyListeners();
    await _savePrefs();
  }

  // ------------------------------------------------------------------ backup

  Timer? _backupTimer, _mailboxTimer;
  bool _scheduleLive = false;
  Future<void>? _automatic;
  bool _checkAgain = false;
  bool get _wifiRequired => prefs.backupWifiOnly || prefs.mediaBackup == MediaBackup.wifi;

  /// After a failed try, a place waits an hour for the next one.
  final _retryAfter = <String, int>{};

  /// The places being worked on now.
  List<BackupPlace> syncing = const [];
  bool get backingUp => syncing.isNotEmpty;

  /// The backup password is set. Every place but Google Drive needs it.
  bool backupPasswordSet = false;
  bool get waitingForBackupWifi => prefs.mediaBackup == MediaBackup.wifi && !onWifi;

  /// At least one place can get a backup.
  bool get backupOn => prefs.backupPlaces.any((p) => backupPasswordSet || p.driveAccount != null);

  /// A place could not be written the last time it was tried.
  bool get backupProblem => backupOn && prefs.backupPlaces.any((p) => p.error.isNotEmpty);

  /// Only an explicit account choice or reauthorization can display Google UI.
  /// It then asks for the mailbox as well, so that there is one question.
  @visibleForTesting
  late DriveBackup Function({String? account, bool ask}) backupDrive = ({account, ask = false}) {
    return DriveBackup((bad) async {
      final question = ask && bad == null;
      final r = await native.driveToken(account: account, bad: bad, ask: question, backup: true, both: question);
      if (r.token == null) throw DriveBackupError(r.error);
      return r.token!;
    });
  };

  /// Removes the backup from Google Drive. The account stays, but nothing goes
  /// there by itself any more: that is up to the user now.
  Future<void> deleteDriveBackup() async {
    final place = drivePlace;
    if (place == null || backingUp) throw const DriveBackupError('busy');
    syncing = [place];
    notifyListeners();
    try {
      await _withDrive((d) async {
        for (final b in await d.list(identity: node.me!.id)) {
          await d.delete(b);
        }
      });
      place
        ..last = 0
        ..error = '';
      prefs.backupEvery = Prefs.manual;
      _planBackups();
      await _savePrefs();
    } finally {
      syncing = const [];
      notifyListeners();
    }
  }

  /// Adds a place through Android's "save to" screen. The place is null if
  /// they backed out or chose somewhere on this phone ([onPhone]): Skibo
  /// keeps everything there already, so a copy beside it is no backup. A
  /// file chosen twice is the same place.
  Future<({BackupPlace? place, bool onPhone})> addBackupPlace({bool existing = false}) async {
    final r = await native.backupCreate(existing: existing);
    if (r == null) return (place: null, onPhone: false);
    if (r.kind == 'phone') {
      if (existing) {
        await native.backupForget(r.uri);
      } else {
        await native.backupDiscard(r.uri);
      }
      return (place: null, onPhone: true);
    }
    final had = prefs.backupPlaces.where((p) => p.uri == r.uri).firstOrNull;
    if (had != null) return (place: had, onPhone: false);
    // Two of a kind, say Drive in two Google accounts: "Google Drive 2".
    var name = r.place;
    for (var n = 2; prefs.backupPlaces.any((p) => p.name == name); n++) {
      name = '${r.place} $n';
    }
    final place = BackupPlace(uri: r.uri, name: name, card: r.kind == 'card', existing: existing);
    prefs
      ..backupPlaces.add(place)
      ..backupAsked = true;
    notifyListeners();
    await _savePrefs();
    return (place: place, onPhone: false);
  }

  /// Stops backing up to the file at [uri], which stays where it is.
  Future<void> removeBackupPlace(String uri) async {
    prefs.backupPlaces.removeWhere((p) => p.uri == uri);
    _retryAfter.remove(uri);
    _planBackups();
    await native.backupForget(uri);
    final old = await node.vault.read(_backupKeyName);
    if (old != null && old.isNotEmpty) {
      final keys = jsonDecode(old) as Map;
      final previous = keys['previous'] as Map?;
      if (previous != null && previous.remove(uri) != null) {
        await _saveBackupKeys(BackupKey.fromJson(keys), previous);
      }
    }
    notifyListeners();
    await _savePrefs();
  }

  /// The key made from the backup password stays on this phone, so backups
  /// need no password. The password itself is not kept.
  Future<void> setBackupPassword(String password) async {
    final k = await BackupKey.fromPassword(password);
    final old = await node.vault.read(_backupKeyName);
    final previous = <String, dynamic>{};
    if (old != null && old.isNotEmpty) {
      final prior = jsonDecode(old) as Map;
      final keys = prior['previous'] as Map? ?? const {};
      for (final place in prefs.backupPlaces) {
        previous[place.uri] = keys[place.uri] ?? BackupKey.fromJson(prior).toJson();
      }
    }
    // A place might be offline during rotation. Retain its old key in
    // the vault only until the file has been read and re-encrypted.
    await _saveBackupKeys(k, previous);
    backupPasswordSet = true;
    notifyListeners();
  }

  Future<void> _saveBackupKeys(BackupKey key, Map previous) =>
      node.vault.write(_backupKeyName, jsonEncode({...key.toJson(), if (previous.isNotEmpty) 'previous': previous}));

  static const _backupKeyName = 'backup_key';

  Future<bool> hasBackupPassword() async => (await node.vault.read(_backupKeyName) ?? '').isNotEmpty;

  ReceiveRule get currentRule => onWifi ? prefs.wifiMedia : prefs.cellularMedia;

  Future<void> setReceiveRule({required bool wifi, required ReceiveRule rule}) async {
    if (wifi) {
      prefs.wifiMedia = rule;
    } else {
      prefs.cellularMedia = rule;
    }
    notifyListeners();
    await node.applyRule(currentRule);
    await _savePrefs();
  }

  Future<void> setMediaBackup(MediaBackup value) async {
    final waitedForWifi = _wifiRequired;
    prefs.mediaBackup = value;
    notifyListeners();
    await _savePrefs();
    _planBackups();
    if (waitedForWifi && !_wifiRequired) unawaited(autoBackup(reconnected: true));
  }

  Future<void> setBackupWifiOnly(bool on) async {
    prefs.backupWifiOnly = on;
    notifyListeners();
    await _savePrefs();
    _planBackups();
    if (!on) unawaited(autoBackup(reconnected: true));
  }

  /// How often: [Prefs.daily], [Prefs.weekly], [Prefs.monthly] or [Prefs.manual].
  Future<void> setBackupEvery(int days) async {
    prefs.backupEvery = days;
    notifyListeners();
    await _savePrefs();
    _planBackups();
    unawaited(autoBackup());
  }

  String _backupError(Object e) {
    if (e is PlatformException && e.code == Prefs.gone) return Prefs.gone;
    if (e is DriveBackupError) {
      if (e.reason == 'missing-file') return Prefs.gone;
      if (e.reason == 'ask' || e.reason == 'denied') return 'auth';
    }
    return Prefs.failed;
  }

  /// Manual and scheduled backups use the same two-way merge.
  Future<bool> backupNow({String? only, Future<BackupKey?> Function(BackupPlace, BackupSource)? unlock}) => _backUpTo([
    for (final p in prefs.backupPlaces)
      if (only == null || p.uri == only) p,
  ], unlock: unlock);

  Future<bool> _backUpTo(
    List<BackupPlace> places, {
    bool automatic = false,
    Future<BackupKey?> Function(BackupPlace, BackupSource)? unlock,
  }) async {
    if (backingUp || places.isEmpty) return false;
    syncing = places;
    notifyListeners();
    final staged = <File>[];
    final ready = <BackupPlace>[];
    final archives = <SyncArchive>[];
    final clients = <BackupPlace, DriveBackup>{};
    final versions = <BackupPlace, DriveSnapshot?>{};
    var ok = true;
    try {
      final kj = await node.vault.read(_backupKeyName) ?? '';
      final saved = kj.isEmpty ? const {} : jsonDecode(kj) as Map;
      final key = kj.isEmpty ? null : BackupKey.fromJson(saved);
      final previous = Map<String, dynamic>.from(saved['previous'] as Map? ?? const {});
      final policy = prefs.mediaBackup;
      // A long merge may outlive the connection it started on. Check the
      // active transport again before sending the encrypted archive.
      Future<bool> allowed(BackupPlace p) async {
        if (!prefs.backupPlaces.contains(p) || prefs.mediaBackup != policy) return false;
        if (automatic && prefs.backupEvery == Prefs.manual) return false;
        if (p.card || (!automatic && policy != MediaBackup.wifi)) return true;
        final network = await native.phoneState();
        return automatic ? _canAutoSync(network) : network.wifi;
      }

      for (final p in places) {
        if ((key == null && p.driveAccount == null) || !await allowed(p)) {
          ok = false;
          continue;
        }
        try {
          // Never interpret a failed read, an unreadable backup or a
          // truncated existing file as permission to overwrite it.
          final File input;
          if (p.driveAccount case final email?) {
            final drive = clients[p] = backupDrive(account: email);
            final snapshot = versions[p] = await drive.find(node.me!.id);
            if (snapshot == null && p.last != 0) throw const DriveBackupError('missing-file');
            input = File(await native.backupStage());
            staged.add(input);
            if (snapshot != null) await drive.download(snapshot, input);
          } else {
            input = File(await native.backupRead(p.uri));
            staged.add(input);
          }
          if (p.existing || p.last != 0 || await input.length() > 0) {
            final source = await BackupSource.read(input);
            Map<String, dynamic> archive;
            try {
              archive = await openBackupWithKeys(source.metadata, [
                ?key,
                if (previous[p.uri] case final Map old) BackupKey.fromJson(old),
              ]);
            } on BackupError catch (e) {
              // A reconnected file can have a different salt even if the
              // same password was used. Only a manual sync can prompt.
              if (unlock == null || e.reason != BackupError.wrongPassword) rethrow;
              final other = await unlock(p, source);
              if (other == null) rethrow;
              archive = await openBackupWithKeys(source.metadata, [other]);
            }
            archives.add(await source.prepareSync(node, archive));
          }
          ready.add(p);
        } catch (e) {
          p.error = _backupError(e);
          ok = false;
        }
      }
      if (ready.isEmpty) return false;
      await node.mergeHistory(archives);
      for (final input in staged) {
        if (await input.exists()) await input.delete();
      }
      staged.clear();
      // A single snapshot goes to all successfully read destinations.
      // If a deletion races a long media export, discard the stale output.
      final revision = node.historyRevision;
      final archive = policy == MediaBackup.off ? await node.exportArchive() : null;
      Future<File> write(BackupKey key) async {
        final stage = File(await native.backupStage());
        staged.add(stage);
        if (archive == null) {
          await writeMediaBackup(node, key, stage);
        } else {
          await stage.writeAsBytes(await sealBackup(archive, key), flush: true);
        }
        return stage;
      }

      // One without a password for Google Drive, one with it for the others.
      final open = ready.any((p) => p.driveAccount != null) ? await write(BackupKey.open()) : null;
      Uint8List? file;
      File? stage;
      if (key != null && ready.any((p) => p.driveAccount == null)) {
        archive == null ? stage = await write(key) : file = await sealBackup(archive, key);
      }
      for (final p in ready) {
        if (!await allowed(p) ||
            revision != node.historyRevision ||
            (p.driveAccount == null && (await node.vault.read(_backupKeyName) ?? '') != kj)) {
          ok = false;
          continue;
        }
        String? error;
        try {
          if (clients[p] case final drive?) {
            await drive.save(
              node.me!.id,
              versions[p],
              open!,
              about: DriveBackup.aboutFile(node.me!.name, node.people.length),
              canUpload: () async => await allowed(p) && revision == node.historyRevision,
            );
          } else {
            error = await native.backupWrite(p.uri, file, path: file == null ? stage?.path : null);
          }
        } catch (e) {
          if (e is DriveBackupError && e.reason == 'paused') {
            ok = false;
            continue;
          }
          error = _backupError(e);
        }
        p.error = error ?? '';
        if (error == null && revision == node.historyRevision) {
          p.last = DateTime.now().millisecondsSinceEpoch;
          _retryAfter.remove(p.uri);
          previous.remove(p.uri);
        } else {
          ok = false;
        }
        notifyListeners();
      }
      if (key != null && saved.containsKey('previous') && await node.vault.read(_backupKeyName) == kj) {
        await _saveBackupKeys(key, previous);
      }
    } catch (_) {
      for (final p in ready) {
        p.error = Prefs.failed;
      }
      ok = false;
    } finally {
      for (final drive in clients.values) {
        drive.close();
      }
      for (final f in staged) {
        try {
          if (await f.exists()) await f.delete();
        } on FileSystemException {
          // Android also clears the encrypted staging directory on startup.
        }
      }
      syncing = const [];
      notifyListeners();
      await _savePrefs();
      if (!automatic) _planBackups();
    }
    return ok;
  }

  int _dueAt(BackupPlace p) {
    final due = p.last == 0
        ? 0
        : nextBackupTime(DateTime.fromMillisecondsSinceEpoch(p.last), prefs.backupEvery).millisecondsSinceEpoch;
    return max(due, _retryAfter[p.uri] ?? 0);
  }

  // The wall-clock timer covers a running app. Android also persists one
  // job per network policy so a missed run can start a stopped process.
  void _planBackups() {
    if (!_scheduleLive) return;
    _backupTimer?.cancel();
    int? local, cloud;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (backupOn && prefs.backupEvery != Prefs.manual) {
      for (final p in prefs.backupPlaces) {
        final at = _dueAt(p);
        if (p.card) {
          local = min(local ?? at, at);
        } else {
          cloud = min(cloud ?? at, at);
        }
      }
    }
    final targets = [local, cloud].nonNulls;
    if (targets.isNotEmpty) {
      // If the network is unsuitable, its callback retries immediately.
      final next = targets.map((t) => t <= now ? now + const Duration(minutes: 15).inMilliseconds : t).reduce(min);
      _backupTimer = Timer(Duration(milliseconds: next - now), () => unawaited(autoBackup()));
    }
    unawaited(native.backupPlan(card: local, cloud: cloud, wifi: _wifiRequired));
  }

  Future<void> autoBackup({bool reconnected = false}) {
    if (reconnected) {
      _checkAgain = _automatic != null;
      for (final p in prefs.backupPlaces.where((p) => !p.card)) {
        _retryAfter.remove(p.uri);
      }
    }
    return _automatic ??= _checkDueBackups().whenComplete(() {
      _automatic = null;
      _planBackups();
    });
  }

  Future<void> _checkDueBackups() async {
    do {
      _checkAgain = false;
      await _runAutomatic();
    } while (_checkAgain);
  }

  bool _canAutoSync(PhoneState net) => net.connected && (!_wifiRequired || net.wifi);

  Future<void> _runAutomatic() async {
    if (!backupOn || prefs.backupEvery == Prefs.manual || backingUp) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final due = prefs.backupPlaces.where((p) => now >= _dueAt(p)).toList();
    if (due.any((p) => !p.card)) {
      final net = await native.phoneState();
      if (!_canAutoSync(net)) due.removeWhere((p) => !p.card);
    }
    if (due.isEmpty || backingUp || prefs.backupEvery == Prefs.manual) return;
    await _backUpTo(due, automatic: true);
    for (final p in due) {
      if (p.last < now && p.error.isNotEmpty && (!_checkAgain || p.card)) {
        _retryAfter[p.uri] = DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch;
      }
    }
  }

  Future<void> backupAskedOnce() async {
    prefs.backupAsked = true;
    notifyListeners();
    await _savePrefs();
  }

  /// Setting up from a backup instead of a new identity: [from] the chosen
  /// Google account, or a file. Throws [BackupError] for a wrong password or
  /// a file that is not a Skibo backup.
  Future<void> restore(BackupSource file, {String? password, DriveSnapshot? from}) async {
    final key = password == null ? null : await backupKeyForFile(file.metadata, password);
    final archive = await openBackupWithKeys(file.metadata, [?key]);
    final place = prefs.google.isEmpty ? null : BackupPlace.drive(prefs.google);
    if (from != null) {
      final owner = Identity.fromJson(jsonDecode(archive['identity'] as String)).id;
      if (from.name != DriveBackup.nameFor(owner)) throw const BackupError(BackupError.notBackup);
      place!.last = archive['made'] as int;
    }
    final restored = await file.extract(node, archive);
    await node.importArchive(archive, restored: restored);
    // The old phone's settings, but not where its backups went: Android's
    // permission for that place stayed on the old phone.
    final docs = archive['docs'];
    prefs = Prefs.fromJson(docs is Map ? docs['settings'] : null)
      ..terms = prefs.terms
      ..google = prefs.google
      ..googleLeft = []
      ..mailboxAccount = ''
      ..mailboxLeft = false
      ..askedPermissions = prefs.askedPermissions
      ..backupPlaces = [?place]
      ..backupAsked = place != null;
    if (key != null && !key.isOpen) {
      // The same password for the files this phone will make. It also opens
      // the copy in Google Drive until that is saved again without one.
      await _saveBackupKeys(key, {});
      backupPasswordSet = true;
    }
    await _settleIn();
  }

  // ---------------------------------------------------------------- settings

  /// See [Prefs.helpContacts].
  Future<void> setHelpContacts(bool on) async {
    prefs.helpContacts = node.link.helpContacts = on;
    notifyListeners();
    await _savePrefs();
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
    if (mapEquals(p, permissions.value)) return;
    final covered = backgroundMissing, open = _openChat;
    permissions.value = p;
    if (covered && open != null && _chatVisible) _seen(open);
  }

  /// Android doesn't let Skibo run in the background. Then it can't be used:
  /// with no server to wake it, nothing would arrive while it is closed.
  bool get backgroundMissing => permissions.value['battery'] == false;

  /// Asks Android to let Skibo run in the background, then reads the answer.
  /// That is what lets it stay reachable while it is closed without showing
  /// any notification.
  Future<void> askBackground() async {
    await native.requestBattery();
    await refreshPermissions();
  }

  /// Android still keeps Skibo from something it needs to be reached, and the
  /// user has not been asked yet. Once: afterwards the switches under You ask,
  /// and for the background, which Skibo can't do without, a page of its own.
  bool get permissionsToAsk => !prefs.askedPermissions && permissionsMissing.isNotEmpty;

  Set<String> get permissionsMissing => {
    for (final p in const ['notifications', 'battery', 'fullScreen'])
      if (permissions.value[p] == false) p,
  };

  /// Asks for [which], one after the other. For calls over the lock screen
  /// Android has no question, only a page with a switch. The background comes
  /// first, and after a no to that, the rest can wait.
  Future<void> askPermissions(Set<String> which) async {
    if (which.contains('battery')) {
      await askBackground();
      if (backgroundMissing) return;
    }
    if (which.contains('notifications') && !await askNotifications()) return;
    if (which.contains('fullScreen')) await native.openFullScreenSettings();
    await refreshPermissions();
  }

  Future<void> permissionsAsked() async {
    prefs.askedPermissions = true;
    notifyListeners();
    await _savePrefs();
  }

  bool get ready => node.hasIdentity && prefs.terms == kTermsVersion && rtc != null;

  /// Returning users keep their identity. The network stays closed until
  /// the updated terms have been saved, including background launches.
  bool _accepting = false;
  Future<void> acceptTerms(String version) async {
    if (_accepting || version != kTermsVersion) return;
    _accepting = true;
    try {
      await node.store.writeDoc('settings', {...prefs.toJson(), 'terms': version});
      if (node.hasIdentity && rtc == null) await _startNetwork();
      prefs.terms = version;
      notifyListeners();
    } finally {
      _accepting = false;
    }
  }

  /// Asks Android for notifications. Once someone has said no twice, Android
  /// stops asking and answers at once: then open Skibo's notification settings.
  /// False if they are open now, to be changed there.
  Future<bool> askNotifications() async {
    final asked = DateTime.now();
    final ok = await native.requestNotifications();
    final settings = !ok && DateTime.now().difference(asked) < const Duration(milliseconds: 600);
    if (settings) await native.openNotificationSettings();
    await refreshPermissions();
    return !settings;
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
        if (_phase == 'ringing') unawaited(_preview());
        unawaited(refreshPermissions());
        unawaited(_inFront(true));
      case AppLifecycleState.hidden || AppLifecycleState.paused:
        unawaited(_inFront(false));
        final s = _call;
        // Android takes the camera from apps out of sight.
        if (s != null && _phase == 'ringing') unawaited(rtc?.stopPreview());
        if (s != null && _phase == 'ringing' && !_callShown) {
          _callShown = true;
          unawaited(_notifyCall(s, wake: false));
        }
      default:
        break;
    }
  }

  /// On screen, Skibo looks for contacts more often, and keeps more links open.
  Future<void> _inFront(bool on) async {
    if (rtc == null) return;
    if (on) {
      await refreshPhone();
      unawaited(autoBackup());
    }
    await node.link.setForeground(on);
  }

  /// The phone woke up for a moment: did someone ring?
  Future<void> _onWake() async {
    try {
      if (rtc != null) await node.link.wake().timeout(const Duration(seconds: 20));
    } catch (_) {
      // No network just now. There is a next time.
    } finally {
      await native.awake();
    }
  }

  /// Looks now whether someone rang, whatever the rhythm (the refresh button).
  Future<void> lookAround() async {
    if (rtc == null) return;
    await refreshPhone();
    await node.link.look();
  }

  /// How this network carries IPv6: see [PhoneState.v6].
  String ipv6 = 'unknown';

  /// This phone is on Wi-Fi, not on mobile data.
  bool onWifi = false;

  /// Android switched IPv6 off on this Wi-Fi after a router hiccup, and keeps
  /// it off until Wi-Fi reconnects. Phones on other networks can't reach this
  /// one meanwhile: it can't send IPv6, and IPv4 can't get past both routers.
  bool get ipv6Lost => ipv6 == 'lost';

  Timer? _phoneTimer;

  /// Tells the links which network this phone is on and how its battery is.
  /// [moved]: it is another network than before, or connected anew.
  Future<void> refreshPhone({bool moved = false}) async {
    final s = await native.phoneState();
    node.link.setPower(percent: s.battery, charging: s.charging);
    if (s.v6 != ipv6 || s.wifi != onWifi) {
      ipv6 = s.v6;
      onWifi = s.wifi;
      node.log?.call('this network: ${s.wifi ? 'Wi-Fi' : 'mobile data'}, IPv6 ${s.v6}');
      notifyListeners();
    }
    await node.applyRule(currentRule);
    await node.link.setNetwork(
      LinkNetwork(wifi: s.wifi, interface: s.interface, stable: s.stable, ipv6Route: s.v6 != 'lost' && s.v6 != 'none'),
      changed: moved,
    );
  }

  /// Opens the Wi-Fi switch: turning Wi-Fi off and on brings IPv6 back.
  Future<void> openWifi() => native.openWifi();

  Timer? _netSettle;
  NetworkChange? _pendingChange;

  /// Android may announce the interface, routes and addresses separately.
  /// A passive address update must never replace a pending full rejoin.
  void _onNetworkChange(NetworkChange change) {
    if (rtc == null) return;
    if (change == NetworkChange.route) {
      node.link.suspendHelping();
      // Do not request another automatic window under a stale Wi-Fi rule.
      unawaited(node.applyRule(ReceiveRule.ask));
    }
    if (_pendingChange == NetworkChange.route && change == NetworkChange.addresses) return;
    _pendingChange = change;
    _netSettle?.cancel();
    final route = change == NetworkChange.route;
    _netSettle = Timer(Duration(milliseconds: route ? 1000 : 250), () async {
      _pendingChange = null;
      if (route) node.log?.call('network changed');
      await refreshPhone(moved: route);
      if (route) {
        unawaited(autoBackup(reconnected: true));
        unawaited(alignGoogle());
      }
    });
  }

  // ------------------------------------------------------------------ messages

  /// ChatScreen reports itself, so the chat on screen does not also notify.
  /// Its contact comes first for a link, too.
  void enterChat(String cid) {
    _openChats.add(cid);
    _nowOpen();
    if (_chatVisible) _seen(cid);
  }

  void leaveChat(String cid) {
    final i = _openChats.lastIndexOf(cid), top = i == _openChats.length - 1;
    if (i < 0) return;
    _openChats.removeAt(i);
    if (!top) return;
    _nowOpen();
    // Back in the chat under it, with what came meanwhile. The screen that
    // closes is still being taken down.
    scheduleMicrotask(() {
      final open = _openChat;
      if (open != null && _chatVisible) _seen(open);
    });
  }

  void _nowOpen() {
    final cid = _openChat, group = node.groups.containsKey(cid);
    node.link.openChat = group ? null : cid;
    // Nobody of it linked for a while: someone may have what I missed.
    if (group) node.catchUp(gid: cid);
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
    if (e.type == 'media-ready' && cid != null) chatUpdated(cid);
    if ((e.type == 'deleted' || e.type == 'cleared') && cid != null) {
      _notifyTimers.remove(cid)?.cancel();
      _notified.remove(cid);
      unawaited(native.cancelMessages(cid));
      if ((node.chat(cid)?.unread ?? 0) > 0) _messageArrived(cid);
    }
    if (e.type == 'groups' && cid != null && !node.groups.containsKey(cid)) {
      _notifyTimers.remove(cid)?.cancel();
      _notified.remove(cid);
      unawaited(native.forget(cid));
    }
    if (e.type == 'message' && m is Msg && !m.out && cid != null && (m.kind != 'news' || Groups.newsCounts(m))) {
      _messageArrived(cid);
    }
  }

  void _messageArrived(String cid) {
    // In Skibo, the chat list or the chat itself already shows it. Another
    // chat on screen gets the notification, as does a closed Skibo.
    if (foreground && (_openChat == null || _openChat == cid)) return;
    // A request waits quietly until it is opened.
    final c = node.contacts[cid];
    if (!node.groups.containsKey(cid) && (c == null || c.blocked || isRequest(c))) return;
    // Waiting messages arrive in a burst when a contact comes back: one alert.
    _notifyTimers[cid]?.cancel();
    _notifyTimers[cid] = Timer(const Duration(milliseconds: 400), () => _postChat(cid));
  }

  Future<void> _postChat(String cid) async {
    _notifyTimers.remove(cid);
    final g = node.groups[cid], unread = g?.unread ?? node.contacts[cid]?.unread ?? 0;
    if (unread == 0 || (foreground && _openChat == cid)) return;
    final incoming = [
      for (final m in await node.messages(cid))
        if (!m.out && (m.kind != 'news' || Groups.newsCounts(m))) m,
    ];
    final shown = incoming.sublist(max(0, incoming.length - min(unread, 8)));
    if (shown.isEmpty) return;
    String text(Msg m) => g == null
        ? m.preview
        : m.kind == 'news'
        ? node.newsText(g, m)
        : '${node.nameIn(g, g.at(m.by))}: ${m.preview}';
    _notified.add(cid);
    await native.notifyMessage(
      cid: cid,
      name: _nameOf(cid),
      texts: [for (final m in shown) text(m)],
      times: [for (final m in shown) m.ts],
      private: !prefs.previews,
      photo: node.photos[cid],
      reply: g == null || g.active,
    );
  }

  /// Typed into a message notification.
  Future<void> _onReply((String, String) r) async {
    if (rtc == null) return;
    final (cid, text) = r;
    final t = text.trim();
    final g = node.groups[cid];
    if (t.isEmpty || (g == null ? node.contacts[cid]?.blocked ?? true : !g.active)) return;
    _notified.remove(cid);
    await node.sendText(cid, t);
    await node.markRead(cid);
  }

  void _onRead(String cid) {
    if (rtc == null) return;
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
            unawaited(_preview());
          } else {
            _callShown = true;
            unawaited(_notifyCall(s));
          }
        case 'connecting' || 'active':
          if (was == 'ringing') unawaited(native.cancelCall());
        case 'ended':
          if (was == 'ringing') {
            unawaited(native.cancelCall());
            if (!s.declined) {
              // Opening the chat clears it, as it does a message notification.
              _notified.add(s.cid);
              unawaited(native.missedCall(cid: s.cid, name: _nameOf(s.cid), video: s.video, photo: node.photos[s.cid]));
            }
          }
          _sound(false);
          _light(false);
          _holdsMic = _holdsCamera = false;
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
    // The caller hears it ring once it does ring there, and not before.
    _sound(now == 'calling' && s.rings);
    _light(s.watched);
    // Once the call has the microphone, keep it when Skibo leaves the screen;
    // and so with the camera, which can come and go in a group's call.
    if (s.local != null && (!_holdsMic || _holdsCamera != s.films)) {
      _holdsMic = true;
      _holdsCamera = s.films;
      unawaited(native.callActive(active: true, video: s.films, name: _nameOf(s.cid), cid: s.cid));
    }
  }

  void _sound(bool on) {
    if (on != _ringsBack) unawaited(native.ringback(_ringsBack = on));
  }

  /// With pictures to look at, the screen does not go dark.
  void _light(bool on) {
    if (on != _bright) unawaited(native.keepScreenOn(_bright = on));
  }

  Future<void> _notifyCall(AnyCall s, {bool wake = true}) => native.notifyCall(
    cid: s.cid,
    name: _nameOf(s.cid),
    video: s.video,
    wake: wake,
    photo: node.photos[s.cid],
    text: callerOf(s),
  );

  /// Who calls the group, in words. Null for a call with one contact.
  String? callerOf(AnyCall s) {
    final g = node.groups[s.cid];
    if (s is! RoomCall || s.by == null || g == null) return null;
    return '${node.nameIn(g, s.by)} is ${s.video ? 'video calling' : 'calling'} the group';
  }

  /// A video call rings on screen: the one called sees their own camera
  /// behind it, if Skibo may use it already. It never asks while it rings.
  Future<void> _preview() async {
    final s = _call;
    if (s == null || !s.video || s.phase != 'ringing' || !foreground) return;
    if (!await native.callAccess()) return;
    if (identical(_call, s) && s.phase == 'ringing' && foreground) await rtc?.preview();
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
