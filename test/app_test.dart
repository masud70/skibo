import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderAnimatedOpacity, RenderParagraph, RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:material_ui/material_ui.dart'
    show
        AppBar,
        BottomSheet,
        CheckboxListTile,
        CircularProgressIndicator,
        Icon,
        IconButton,
        Icons,
        InkWell,
        ListTile,
        Material,
        MaterialApp,
        MaterialPageRoute,
        NavigationBar,
        Scaffold,
        Slider,
        SnackBar,
        SwitchListTile,
        TextField,
        Theme;
import 'package:skibo/app_state.dart';
import 'package:skibo/core/backup.dart';
import 'package:skibo/core/drive_backup.dart';
import 'package:skibo/core/invite.dart';
import 'package:skibo/core/node.dart';
import 'package:skibo/core/store.dart';
import 'package:skibo/main.dart';
import 'package:skibo/rtc/rtc.dart';
import 'package:skibo/ui/audio_list.dart';
import 'package:skibo/ui/backup.dart';
import 'package:skibo/ui/call.dart';
import 'package:skibo/ui/calls.dart' show CallsTab;
import 'package:skibo/ui/chat.dart';
import 'package:skibo/ui/chat_media.dart' show ChatAttachment;
import 'package:skibo/ui/contacts.dart';
import 'package:skibo/ui/home.dart';
import 'package:skibo/ui/network.dart';
import 'package:skibo/ui/onboarding.dart';
import 'package:skibo/ui/photos.dart';
import 'package:skibo/ui/scan.dart';
import 'package:skibo/ui/settings.dart' show SettingsScreen, kVersion;
import 'package:skibo/ui/skibo_logo_paths.dart';
import 'package:skibo/ui/status.dart' show LinkLine, NameLine;
import 'package:skibo/ui/strands.dart';
import 'package:skibo/ui/widgets.dart';

import '../packages/skibo_link/test/fake_media.dart' show FakeMedia, FakeStream, FakeTrack;

import 'package:qr_flutter/qr_flutter.dart' show QrErrorCorrectLevel, QrImageView;
import 'package:skibo_link/google_drive.dart';
import 'package:skibo_link/skibo_link.dart' show LinkNetwork, SkiboLink;

// AppState between the engine and Android: what it tells Android to show,
// ring and hold, and what it does with notification buttons. Android is the
// 'skibo/platform' channel, recorded here.

const _channel = MethodChannel('skibo/platform');

/// The links as the app sees them. How they come about is not its concern:
/// the tests say how things stand with each contact.
class _Link extends SkiboLink {
  _Link(super.host) : super(port: 0, lan: false);
  final states = <String, LinkStatus>{};
  final networks = <(LinkNetwork, bool)>[];
  final retried = <String>[], opened = <String?>[];
  final front = <bool>[];
  int looks = 0, wakes = 0;
  bool? driveOn;

  /// Everyone else is offline.
  @override
  LinkStatus status(String id) => states[id] ?? const LinkStatus(LinkPhase.offline);

  void set(String id, LinkPhase phase, {PathKind? kind, String? via, Duration? next}) {
    states[id] = LinkStatus(phase, kind: kind, via: via, nextTry: next == null ? null : DateTime.now().add(next));
    notifyListeners();
  }

  @override
  Future<void> setNetwork(LinkNetwork net, {bool changed = false}) async => networks.add((net, changed));
  @override
  Future<void> setForeground(bool on) async => front.add(on);
  @override
  Future<void> look() async => looks++;
  @override
  Future<void> wake() async => wakes++;
  @override
  void retry(String id) => retried.add(id);
  @override
  set openChat(String? id) => opened.add(id);
  @override
  void useDrive(LinkDrive? drive, {required bool on}) => driveOn = on;
}

/// A Google Drive that does as it is told.
class _Drive extends GoogleDrive {
  _Drive(AppState app) : super(owner: 'me', token: app.mailboxToken, onTrouble: app.mailboxTold);
  final done = <String>[];
  DriveTrouble? trouble, checkTrouble;
  String? accountName = 'me@example.com';

  Future<T> _do<T>(String what, T answer) async {
    final why = await token() == null ? DriveTrouble.signIn : trouble;
    onTrouble!(why);
    if (why != null) throw DriveException(why, what);
    done.add(what);
    return answer;
  }

  @override
  Future<String?> account() => _do('account', accountName);
  @override
  Future<void> clear() => _do('clear', null);
  @override
  Future<void> clearOthers() => _do('clear others', null);
  @override
  Future<void> check() async {
    if (checkTrouble case final why?) throw DriveException(why, 'probe');
    await _do('check', null);
  }
}

/// Google's side of the hidden backups: what lies in each account, and which
/// one the user picks.
class _Google {
  final files = <String, List<(Map<String, Object?>, Uint8List)>>{};
  String picks = 'me@example.com';
  String? error;

  /// Google takes its time: a backup is saved once this is complete.
  Completer<void>? hold;
  int asked = 0, _n = 0;

  List<(Map<String, Object?>, Uint8List)> of(String account) => files[account] ??= [];

  /// A file as Skibo 1.3.3 left it when [about] is empty.
  void put(String account, String name, Uint8List bytes, [Map<String, String> about = const {}, String? id]) =>
      of(account).add((
        {
          'id': id ?? 'file${++_n}',
          'name': name,
          'version': '${++_n}',
          'size': '${bytes.length}',
          'modifiedTime': DateTime.now().toUtc().toIso8601String(),
          if (about.isNotEmpty) 'appProperties': about,
        },
        bytes,
      ));

  DriveBackup open({String? account, bool ask = false}) => _Hidden(this, account, ask);
}

class _Hidden implements DriveBackup {
  final _Google google;
  String? at;
  final bool ask;
  _Hidden(this.google, this.at, this.ask);

  List<(Map<String, Object?>, Uint8List)> get _files {
    if (google.error case final why?) throw DriveBackupError(why);
    if (at == null && !ask) throw const DriveBackupError('ask');
    return google.of(at ??= google.picks);
  }

  @override
  Future<String> account() async {
    google.asked++;
    _files;
    return at!;
  }

  @override
  Future<List<DriveSnapshot>> list({String? identity}) async => [
    for (final (j, _) in _files)
      if (identity == null || j['name'] == DriveBackup.nameFor(identity)) DriveSnapshot.fromJson(j),
  ];
  @override
  Future<DriveSnapshot?> find(String identity) async => (await list(identity: identity)).singleOrNull;
  @override
  Future<void> download(DriveSnapshot file, File to) =>
      to.writeAsBytes(_files.firstWhere((f) => f.$1['id'] == file.id).$2);
  @override
  Future<void> save(
    String identity,
    DriveSnapshot? before,
    File encrypted, {
    Map<String, String> about = const {},
    Future<bool> Function()? canUpload,
  }) async {
    await google.hold?.future;
    _files.removeWhere((f) => f.$1['id'] == before?.id);
    google.put(at!, DriveBackup.nameFor(identity), await encrypted.readAsBytes(), about, before?.id);
  }

  @override
  Future<void> delete(DriveSnapshot file) async => _files.removeWhere((f) => f.$1['id'] == file.id);
  @override
  void close() {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Node extends SkiboNode {
  @override
  Future<void> start() async {} // no network here
  _Node() : super(Store(Directory.systemTemp.createTempSync('skibo_app_test')), MemoryVault()) {
    _folders.add(store.dir);
  }

  /// Deleted after the last test: the app may still be saving something when a
  /// test ends, above all on a slow computer.
  static final _folders = <Directory>[];

  late final links = _Link(this);
  @override
  SkiboLink get link => links;
  @override
  set link(SkiboLink l) {} // the real ones stay out of this

  final incoming = StreamController<KEvent>.broadcast();
  final _msgs = <String, List<Msg>>{};
  final sent = <(String, String)>[];
  final attachments = <(String, MediaKind, int, String)>[];

  /// What each message sent answered, in order: text and media alike.
  final replies = <ReplyRef?>[];

  /// Attachments sent from a file on the phone, as described.
  final described = <Attachment>[];

  @override
  Future<Msg> sendMedia(String cid, MediaKind kind, Uint8List bytes, {String caption = '', ReplyRef? reply}) =>
      _media(cid, Attachment.create(kind, bytes), caption, reply);

  @override
  Future<Msg> sendFile(String cid, Attachment media, Stream<Uint8List> input, {String caption = '', ReplyRef? reply}) {
    described.add(media);
    return _media(cid, media, caption, reply);
  }

  Future<Msg> _media(String cid, Attachment a, String caption, ReplyRef? reply) async {
    attachments.add((cid, a.kind, a.size, caption));
    replies.add(reply);
    final m = Msg(
      'media${_n++}',
      true,
      DateTime.now().millisecondsSinceEpoch,
      caption,
      'media',
      'pending',
      media: a,
      reply: reply,
    );
    (await messages(cid)).add(m);
    incoming.add(KEvent('message', cid, m));
    return m;
  }

  final read = <String>[];
  var _n = 0;

  @override
  Stream<KEvent> get events => incoming.stream;

  @override
  Future<List<Msg>> messages(String cid) async => _msgs[cid] ??= [];

  @override
  Future<List<(String, Msg)>> calls() async => [
    for (final e in _msgs.entries)
      for (final m in e.value.reversed)
        if (m.kind == 'call') (e.key, m),
  ];

  @override
  Future<Msg> sendText(String cid, String text, {ReplyRef? reply}) async {
    sent.add((cid, text));
    replies.add(reply);
    return Msg('s${_n++}', true, DateTime.now().millisecondsSinceEpoch, text, 'text', 'pending', reply: reply);
  }

  @override
  Future<void> markRead(String cid) async {
    read.add(cid);
    contacts[cid]?.unread = 0;
  }

  final logged = <String>[];

  @override
  Future<void> logCall(
    String cid, {
    required bool out,
    required bool video,
    required String result,
    int secs = 0,
  }) async => logged.add(Msg.callText(out: out, video: video, result: result, secs: secs));

  String add(String name, int n) {
    final key = Uint8List(32)..[0] = n;
    final c = Contact(PeerCard(name, key, key, key, const []), const []);
    contacts[c.id] = c;
    return c.id;
  }

  void wrote(String cid, String text, {String st = 'delivered'}) =>
      (_msgs[cid] ??= []).add(Msg('w${_n++}', true, DateTime.now().millisecondsSinceEpoch, text, 'text', st));

  void called(String cid, {required bool out, String result = CallResult.ok, int secs = 0}) => (_msgs[cid] ??= []).add(
    Msg(
      'c${_n++}',
      out,
      DateTime.now().millisecondsSinceEpoch,
      Msg.callText(out: out, video: false, result: result, secs: secs),
      'call',
      'delivered',
      result: result,
      secs: secs,
    ),
  );

  /// What [SkiboNode.receive] does: count it, store it, announce it.
  void say(String cid, String text) {
    contacts[cid]!.unread++;
    final m = Msg('r${_n++}', false, DateTime.now().millisecondsSinceEpoch, text, 'text', 'received');
    (_msgs[cid] ??= []).add(m);
    incoming.add(KEvent('message', cid, m));
  }
}

class _Rtc extends Rtc {
  _Rtc(super.node);
  final actions = <String>[];

  @override
  Future<void> accept({required bool withVideo}) async {
    actions.add('accept video=$withVideo');
    call.value!.set('connecting');
  }

  @override
  Future<void> decline() async {
    actions.add('decline');
    final s = call.value!..declined = true;
    s.set('ended');
    call.value = null;
  }

  @override
  Future<void> hangup() async {
    actions.add('hangup');
    end(call.value!);
  }

  void end(AnyCall s) {
    s.set('ended');
    call.value = null;
  }
}

class _Track implements MediaStreamTrack {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Stream implements MediaStream {
  final bool video;
  _Stream({required this.video});

  @override
  List<MediaStreamTrack> getVideoTracks() => video ? [_Track()] : [];

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// How well one colour stands out on another, as WCAG counts it: 1 to 21.
double contrast(Color a, Color b) {
  final x = a.computeLuminance(), y = b.computeLuminance();
  return (max(x, y) + 0.05) / (min(x, y) + 0.05);
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  late _Node node;
  late _Rtc rtc;
  late AppState app;
  late String rosa, sam;

  void go(AppLifecycleState state) {
    binding.handleAppLifecycleStateChanged(state);
    app.onLifecycle(state);
  }

  // Message notifications wait 400 ms to gather a burst.
  Future<void> settle([int ms = 500]) => Future<void>.delayed(Duration(milliseconds: ms));

  Future<void> fromAndroid(String method, [Object? args]) async {
    await messenger.handlePlatformMessage(
      _channel.name,
      const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
      (_) {},
    );
    await settle(20);
  }

  List<MethodCall> named(String method) => [
    for (final c in calls)
      if (c.method == method) c,
  ];
  List<String> methods() => [for (final c in calls) c.method];

  setUp(() async {
    calls.clear();
    messenger.setMockMethodCallHandler(_channel, (c) async {
      calls.add(c);
      return c.method == 'status' ? {'notifications': true} : null;
    });
    node = _Node();
    await node.store.open(node.vault);
    rosa = node.add('Rosa', 1);
    sam = node.add('Sam', 2);
    rtc = _Rtc(node);
    app = AppState.running(node, rtc);
    go(AppLifecycleState.resumed);
    calls.clear();
  });

  tearDown(() => messenger.setMockMethodCallHandler(_channel, null));

  tearDownAll(() async {
    await settle();
    for (final folder in _Node._folders) {
      folder.deleteSync(recursive: true);
    }
  });

  group('messages', () {
    test('arriving in the background, a burst becomes one notification', () async {
      go(AppLifecycleState.paused);
      node.say(rosa, 'Hi');
      node.say(rosa, 'Are you there?');
      await settle();
      final n = named('notifyMessage');
      expect(n, hasLength(1));
      expect(n.single.arguments, {
        'cid': rosa,
        'name': 'Rosa',
        'texts': ['Hi', 'Are you there?'],
        'times': isA<List>(),
        'private': false,
        'photo': null,
        'reply': true,
      });
    });

    test('only the unread messages are shown', () async {
      go(AppLifecycleState.paused);
      node.say(rosa, 'old');
      await settle();
      await node.markRead(rosa);
      node.say(rosa, 'new');
      await settle();
      expect(named('notifyMessage').last.arguments['texts'], ['new']);
    });

    test('in Skibo, only a different chat on screen notifies', () async {
      node.say(rosa, 'on the chat list');
      await settle();
      expect(named('notifyMessage'), isEmpty);

      app.enterChat(rosa);
      node.say(rosa, 'in this chat');
      node.say(sam, 'in another chat');
      await settle();
      expect([for (final c in named('notifyMessage')) c.arguments['cid']], [sam]);
    });

    test('a chat left open in the background still notifies, and is read on return', () async {
      app.enterChat(rosa);
      go(AppLifecycleState.paused);
      node.say(rosa, 'ping');
      app.chatUpdated(rosa); // what ChatScreen does with each message
      await settle();
      expect(named('notifyMessage'), hasLength(1));
      expect(node.contacts[rosa]!.unread, 1);

      go(AppLifecycleState.resumed);
      expect(node.contacts[rosa]!.unread, 0);
      expect(named('cancelMessages').single.arguments, rosa);
    });

    test('with previews off, the text stays out of the notification', () async {
      await app.setPreviews(false);
      go(AppLifecycleState.paused);
      node.say(rosa, 'secret');
      await settle();
      expect(named('notifyMessage').single.arguments['private'], isTrue);
    });

    test('a reply typed in the notification is sent and the chat is read', () async {
      go(AppLifecycleState.paused);
      node.say(rosa, 'Coming?');
      await settle();
      await fromAndroid('reply', {'cid': rosa, 'text': '  On my way  '});
      expect(node.sent, [(rosa, 'On my way')]);
      expect(node.contacts[rosa]!.unread, 0);
    });

    test('"Mark as read" and taps on notifications', () async {
      node.say(rosa, 'x');
      await fromAndroid('read', rosa);
      expect(node.read, [rosa]);

      await fromAndroid('open', sam);
      expect(app.takeOpen(), sam);
      await fromAndroid('open', 'not-a-contact');
      expect(app.pendingOpen, isNull);
    });
  });

  test('deleting a contact clears their notifications and chat shortcut', () async {
    go(AppLifecycleState.paused);
    node.say(rosa, 'Hi');
    await app.deleteContact(rosa);
    await settle();
    expect(named('notifyMessage'), isEmpty, reason: 'a pending alert is dropped');
    expect(named('forget').single.arguments, rosa);
    expect(node.contacts.containsKey(rosa), isFalse);
  });

  group('privacy', () {
    test('messages from someone not yet accepted notify, unless only contacts may message', () async {
      node.contacts[sam]!.known = false;
      go(AppLifecycleState.paused);
      node.say(sam, 'Hi, I added you');
      await settle();
      expect(named('notifyMessage'), hasLength(1));

      await app.setMessagesFrom(Prefs.known);
      calls.clear();
      node.say(sam, 'Hello?');
      await settle();
      expect(named('notifyMessage'), isEmpty, reason: 'a request waits quietly');
      expect(app.isRequest(node.contacts[sam]!), isTrue);
      expect(app.isRequest(node.contacts[rosa]!), isFalse);

      await app.accept(sam);
      node.say(sam, 'Thanks');
      await settle();
      expect(named('notifyMessage'), hasLength(1));
    });

    test('calls from someone not yet accepted ring, unless only contacts may call', () async {
      node.contacts[sam]!.known = false;
      expect(rtc.callAllowed(sam), isTrue);
      await app.setCallsFrom(Prefs.known);
      expect(rtc.callAllowed(sam), isFalse);
      expect(rtc.callAllowed(rosa), isTrue);
      await app.accept(sam);
      expect(rtc.callAllowed(sam), isTrue);
    });

    test('blocking someone takes their notifications away', () async {
      go(AppLifecycleState.paused);
      node.say(rosa, 'Hi');
      await settle();
      await app.setBlocked(rosa, true);
      expect(named('cancelMessages').single.arguments, rosa);
      expect(node.contacts[rosa]!.blocked, isTrue);
      node.say(rosa, 'Still blocked?');
      await settle();
      expect(named('notifyMessage'), hasLength(1), reason: 'nothing new from a blocked contact');
    });

    test('settings are kept, and anything unknown reads as the default', () async {
      await app.setMessagesFrom(Prefs.known);
      expect(app.prefs.theme, Prefs.midnight, reason: 'Midnight is the default look');
      await app.setTheme(Prefs.clearSky);
      final p = Prefs.fromJson(await node.store.readDoc('settings'));
      expect((p.messagesFrom, p.callsFrom, p.theme), (Prefs.known, Prefs.everyone, Prefs.clearSky));
      final odd = Prefs.fromJson({'reachable': true, 'previews': false, 'theme': 'purple'});
      expect(
        (odd.messagesFrom, odd.callsFrom, odd.theme, odd.previews),
        (Prefs.everyone, Prefs.everyone, Prefs.midnight, false),
      );
    });
  });

  group('network changes', () {
    Map<String, Object?> phone = {};
    setUp(() async {
      await settle(20); // what coming to the front started
      phone = {
        'v6': 'ok', 'wifi': true, 'interface': 'wlan0', 'stable': ['2001:db8::5'], 'battery': 80, 'charging': false, //
      };
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        return c.method == 'phoneState' ? phone : null;
      });
      node.links
        ..networks.clear()
        ..front.clear();
    });

    test('new addresses are told to the links, and no connection starts over', () async {
      await fromAndroid('addresses', null);
      await fromAndroid('addresses', null);
      await settle(350);
      final (net, changed) = node.links.networks.single;
      expect(changed, isFalse);
      expect((net.wifi, net.interface, net.stable.single), (true, 'wlan0', '2001:db8::5'));
    });

    test('each route change asks Android about the network it uses now', () async {
      phone['v6'] = 'lost';
      await fromAndroid('network', null);
      await settle(1100);
      expect((app.ipv6Lost, app.onWifi), (true, true));
      phone.addAll({'v6': 'ok', 'wifi': false, 'interface': 'rmnet0'}); // out of the house
      await fromAndroid('network', null);
      await settle(1100);
      expect((app.ipv6Lost, app.onWifi), (false, false));
      expect(
        [for (final (n, changed) in node.links.networks) (n.wifi, n.interface, changed)],
        [(true, 'wlan0', true), (false, 'rmnet0', true)],
      );
    });

    test('what Android says in several pieces about one change is one change', () async {
      await fromAndroid('addresses', null);
      await fromAndroid('network', null);
      await fromAndroid('network', null);
      await fromAndroid('addresses', null);
      await settle(1100);
      expect([for (final (_, changed) in node.links.networks) changed], [true]);
    });

    test('a phone low on battery helps nobody else, unless it is charging', () async {
      expect(node.link.helpContacts, isFalse);
      app.prefs.terms = kTermsVersion;
      await app.setHelpContacts(true);
      expect(Prefs.fromJson(await node.store.readDoc('settings')).helpContacts, isTrue);
      for (final (battery, charging) in [(20, false), (20, true), (80, false)]) {
        phone.addAll({'battery': battery, 'charging': charging});
        await app.refreshPhone();
        expect(node.link.helping, battery > 30 || charging, reason: '$battery %, charging: $charging');
      }
      await app.setHelpContacts(false);
      expect(node.link.helping, isFalse);
      expect(Prefs.fromJson(await node.store.readDoc('settings')).helpContacts, isFalse);
      expect(Prefs.fromJson({'reachable': true}).helpContacts, isTrue);
      expect(Prefs.fromJson({'help': true, 'terms': 'old'}).helpContacts, isTrue);
    });

    test('woken up for a moment, it looks for rings and lets the phone sleep again', () async {
      go(AppLifecycleState.paused);
      calls.clear();
      await fromAndroid('wake');
      expect(node.links.wakes, 1);
      expect(methods(), ['awake']);
    });

    test('the links know what is on screen: Skibo or another app, and whose chat', () async {
      app.enterChat(rosa);
      go(AppLifecycleState.paused);
      await settle(20);
      go(AppLifecycleState.resumed);
      await settle(20);
      app.leaveChat(rosa);
      expect(node.links.front, [false, true]);
      expect(node.links.opened, [rosa, null]);
      expect(node.links.networks, hasLength(1), reason: 'back on screen, it asks which network this is');
    });
  });

  group('background', () {
    testWidgets('after an update, what Android must allow is asked once', (tester) async {
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        return c.method == 'status' ? {'notifications': true, 'battery': true, 'fullScreen': false} : null;
      });
      await tester.runAsync(() async {
        await node.createIdentity('Me');
        app.prefs.terms = kTermsVersion;
        await app.refreshPermissions();
      });
      expect(app.ready, isTrue);
      await tester.pumpWidget(SkiboApp(app: app));
      await tester.pump();
      expect(find.byType(HomeScreen), findsNothing);
      expect(find.text('Never miss a call'), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.text('Not now'));
        await settle(50);
      });
      await tester.pump();
      expect(find.byType(HomeScreen), findsOneWidget);
      expect(named('openFullScreenSettings'), isEmpty);
      final saved = await tester.runAsync(() async {
        for (var i = 0; i < 200; i++) {
          if (Prefs.fromJson(await node.store.readDoc('settings')).askedPermissions) return true;
          await settle(25);
        }
        return false;
      });
      expect(saved, isTrue);
    });

    testWidgets('no longer allowed in the background: nothing can be used until it is again', (tester) async {
      tester.view.physicalSize = const Size(1000, 2150);
      tester.view.devicePixelRatio = 2.5;
      addTearDown(tester.view.reset);
      var battery = true, restricted = false, yes = false;
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        if (c.method == 'requestBattery') return battery = yes;
        return c.method == 'status'
            ? {'notifications': true, 'battery': battery, 'restricted': restricted, 'fullScreen': true}
            : null;
      });
      // Someone who had switched it off in 1.3.4 or before.
      app.prefs = Prefs.fromJson({'reachable': false, 'google': '', 'terms': kTermsVersion});
      await tester.runAsync(() async {
        await app.createIdentity('Me');
        await app.refreshPermissions();
      });
      expect(named('reachable').single.arguments, isTrue);
      expect(app.prefs.askedPermissions, isTrue);
      await tester.pumpWidget(SkiboApp(app: app));
      await tester.pump();
      final page = find.byType(BackgroundScreen);
      expect(find.byType(HomeScreen), findsOneWidget);
      expect(page, findsNothing);
      // Somewhere inside, typing, when Android's settings are changed.
      tester
          .state<NavigatorState>(find.byType(Navigator).first)
          .push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: TextField(autofocus: true))));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'half a message');
      await tester.runAsync(() async {
        battery = false;
        await fromAndroid('permissions');
        await settle(20);
      });
      await tester.pumpAndSettle();
      expect(page, findsOneWidget);
      expect(find.text('Not now'), findsNothing);
      expect(tester.testTextInput.isVisible, isFalse);
      expect(find.text('half a message').hitTestable(), findsNothing);
      // Back leaves Skibo and closes nothing behind the page.
      final left = <String>[];
      messenger.setMockMethodCallHandler(SystemChannels.platform, (c) async {
        left.add(c.method);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(left, contains('SystemNavigator.pop'));
      expect(find.byType(TextField), findsOneWidget);

      Future<void> allow() async {
        await tester.runAsync(() async {
          await tester.tap(find.text('Allow'));
          await settle(50);
        });
        await tester.pumpAndSettle();
      }

      await allow(); // and then no
      expect(page, findsOneWidget);
      expect(find.textContaining('can’t be used without'), findsOneWidget);
      restricted = true;
      await allow();
      expect(find.textContaining('choose Unrestricted'), findsOneWidget);
      restricted = false;
      yes = true;
      await allow();
      expect(named('requestBattery'), hasLength(3));
      expect(page, findsNothing);
      expect(find.text('half a message').hitTestable(), findsOneWidget, reason: 'on where it was left');
    });

    test('a chat behind the page that asks for the background is not read', () async {
      var battery = false;
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        return c.method == 'status' ? {'battery': battery} : null;
      });
      go(AppLifecycleState.resumed);
      await app.refreshPermissions();
      node.contacts[rosa]!.unread = 2;
      app.enterChat(rosa);
      expect(node.contacts[rosa]!.unread, 2);
      battery = true;
      await app.refreshPermissions();
      await settle(20);
      expect(node.contacts[rosa]!.unread, 0);
    });

    test('a new account is not asked again once it is set up', () async {
      app.prefs.google = '';
      await app.createIdentity('Me');
      app.permissions.value = {'notifications': false};
      expect(app.permissionsToAsk, isFalse);
    });
  });

  group('calls', () {
    test('a call and a message say the alias, on this phone', () async {
      go(AppLifecycleState.paused);
      node.contacts[rosa]!.alias = 'Mum';
      rtc.call.value = CallSession(rosa, 'c1', true, false, 'ringing');
      expect((named('notifyCall').single.arguments as Map)['name'], 'Mum');
    });

    test('an incoming call rings: a notification in the background, quiet while answered', () async {
      go(AppLifecycleState.paused);
      final s = CallSession(rosa, 'c1', true, false, 'ringing');
      rtc.call.value = s;
      expect(named('notifyCall').single.arguments, {
        'cid': rosa,
        'name': 'Rosa',
        'video': true,
        'wake': true,
        'photo': null,
      });

      // The full-screen intent brings Skibo up: its own call screen takes over.
      go(AppLifecycleState.resumed);
      expect(methods(), contains('hideCall'));

      await fromAndroid('call', 'accept');
      expect(rtc.actions, ['accept video=true']);
      expect(methods(), contains('cancelCall'));

      s.local = _Stream(video: true);
      s.changed();
      expect(named('callActive').single.arguments, {'active': true, 'video': true, 'name': 'Rosa', 'cid': rosa});

      calls.clear();
      rtc.end(s);
      expect(named('callActive').single.arguments['active'], isFalse);
      expect(named('missedCall'), isEmpty);
    });

    test('a call over the open chat does not count as reading it', () async {
      app.enterChat(rosa);
      node.read.clear();
      // The call rings over a locked phone and wakes Skibo up: the chat under
      // the call screen is not on view, and new messages stay unread.
      go(AppLifecycleState.paused);
      final s = CallSession(rosa, 'c9', false, false, 'ringing');
      rtc.call.value = s;
      go(AppLifecycleState.resumed);
      node.say(rosa, 'Pick up!');
      app.chatUpdated(rosa);
      expect(node.read, isEmpty);

      // Afterwards the chat is on view again, so it counts as read.
      rtc.end(s);
      expect(node.read, isEmpty);
      await settle(1100);
      expect(node.read, [rosa]);
    });

    test('ringing on screen uses the ringer; leaving Skibo posts the call quietly', () async {
      rtc.call.value = CallSession(rosa, 'c2', false, false, 'ringing');
      expect(methods(), ['ring']);
      expect(named('ring').single.arguments, isTrue);

      go(AppLifecycleState.paused);
      expect(named('notifyCall').single.arguments['wake'], isFalse);
      go(AppLifecycleState.hidden);
      expect(named('notifyCall'), hasLength(1));
    });

    test('an unanswered call is a missed call; a declined one is not', () async {
      go(AppLifecycleState.paused);
      final missed = CallSession(rosa, 'c3', false, false, 'ringing');
      rtc.call.value = missed;
      rtc.end(missed);
      expect(methods(), containsAllInOrder(['notifyCall', 'cancelCall', 'missedCall', 'callActive']));
      expect(named('missedCall').single.arguments, {'cid': rosa, 'name': 'Rosa', 'video': false, 'photo': null});

      calls.clear();
      rtc.call.value = CallSession(rosa, 'c4', false, false, 'ringing');
      await fromAndroid('call', 'decline');
      expect(rtc.actions, ['decline']);
      expect(methods(), contains('cancelCall'));
      expect(named('missedCall'), isEmpty);
    });

    test('calling out: heard ringing once it rings there, until answered; the microphone is held', () async {
      final s = CallSession(sam, 'c5', false, true, 'calling');
      rtc.call.value = s;
      s.local = _Stream(video: false);
      s.changed();
      s.changed(); // more updates (mute, speaker) change nothing
      expect(named('callActive').single.arguments, {'active': true, 'video': false, 'name': 'Sam', 'cid': sam});
      expect(named('ringback'), isEmpty, reason: 'their phone is still being reached');
      s
        ..rings = true
        ..changed()
        ..changed();
      expect(named('ringback').single.arguments, isTrue);

      s.set('connecting');
      expect(named('ringback').last.arguments, isFalse);
      s.set('active');

      calls.clear();
      await fromAndroid('call', 'hangup');
      expect(rtc.actions, ['hangup']);
      expect(methods(), ['callActive']);
      expect(named('callActive').single.arguments['active'], isFalse);

      // Hung up while it rings: the sound stops.
      final next = CallSession(sam, 'c6', false, true, 'calling');
      rtc.call.value = next;
      next
        ..rings = true
        ..changed();
      calls.clear();
      rtc.end(next);
      expect(named('ringback').single.arguments, isFalse);
    });

    test('with pictures to look at the screen stays on, in a voice call it does not', () async {
      List<Object?> light() => [for (final c in named('keepScreenOn')) c.arguments];
      final voice = CallSession(sam, 'c7', false, true, 'calling');
      rtc.call.value = voice;
      voice.set('active');
      rtc.end(voice);
      expect(light(), isEmpty);

      final video = CallSession(sam, 'c8', true, false, 'ringing');
      rtc.call.value = video;
      expect(light(), isEmpty); // ringing has its own way to light the screen
      video
        ..local = _Stream(video: true)
        ..set('connecting')
        ..set('active')
        ..changed();
      expect(light(), [true]);
      expect(named('callActive').last.arguments['video'], isTrue);
      rtc.end(video);
      expect(light(), [true, false]);
    });

    test('a call that is not ringing ignores call buttons', () async {
      await fromAndroid('call', 'accept');
      await fromAndroid('call', 'decline');
      expect(rtc.actions, isEmpty);
    });
  });

  group('chat screen', () {
    // A phone-sized screen: 400 × 860 logical pixels, bubbles up to 312 wide.
    Future<void> open(WidgetTester tester, {bool h24 = true, String look = Look.midnight}) async {
      tester.view.physicalSize = const Size(1000, 2150);
      tester.view.devicePixelRatio = 2.5;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: skiboTheme(look),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(alwaysUse24HourFormat: h24),
            child: child!,
          ),
          home: ChatScreen(app: app, cid: rosa),
        ),
      );
      await tester.pump();
    }

    Finder bubble(String text) =>
        find.ancestor(of: find.textContaining(text, findRichText: true), matching: find.byType(InkWell)).first;

    Future<void> choose(WidgetTester tester, String label) async {
      await tester.tap(find.byTooltip('Attach media'));
      await tester.pumpAndSettle();
      expect(find.text('Take a photo'), findsOneWidget);
      expect(find.text('Choose a photo'), findsOneWidget);
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }

    testWidgets('denied microphone permission cannot start recording', (tester) async {
      await open(tester);
      await tester.tap(find.byTooltip('Record a voice note'));
      await tester.pumpAndSettle();
      expect(named('voiceAccess'), hasLength(1));
      expect(named('voiceStart'), isEmpty);
      expect(find.textContaining('Microphone access is needed'), findsOneWidget);
    });

    testWidgets('recording requires microphone access; Review keeps it to look at, Cancel throws it away', (
      tester,
    ) async {
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        if (c.method == 'voiceAccess' || c.method == 'voiceStart') return true;
        if (c.method == 'voiceStop' && c.arguments == true) {
          return {'handle': 'recording', 'size': 4200, 'mime': 'audio/mp4', 'duration': 7400};
        }
        return null;
      });
      await open(tester);
      expect(named('voiceStart'), isEmpty);
      await tester.tap(find.byTooltip('Record a voice note'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(named('voiceAccess'), hasLength(1));
      expect(named('voiceStart'), hasLength(1));
      // The length so far, large, and the three ways out.
      expect(find.text('Recording'), findsOneWidget);
      expect(find.text('0:00'), findsOneWidget);
      for (final b in ['Cancel', 'Review', 'Send']) {
        expect(find.byTooltip(b), findsOneWidget);
        expect(find.text(b), findsOneWidget);
      }
      await tester.tap(find.byTooltip('Review'));
      await tester.pumpAndSettle();
      expect(find.text('Voice note · 5 KB'), findsOneWidget);
      // How long it is, as Android measured the file.
      expect(find.text('0:07 · Tap to listen'), findsOneWidget);
      expect(node.attachments, isEmpty);
      await tester.tap(find.byTooltip('Remove attachment'));
      await tester.pumpAndSettle();
      expect(named('discardDraft').single.arguments, 'recording');
      await tester.tap(find.byTooltip('Record a voice note'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(named('voiceStop').last.arguments, isFalse);
      expect(find.byTooltip('Remove attachment'), findsNothing);
      expect(node.attachments, isEmpty);
    });

    testWidgets('Send in the recorder sends the voice note at once, with its length and the reply', (tester) async {
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        if (c.method == 'voiceAccess' || c.method == 'voiceStart') return true;
        // Android could not tell the length: the recorder's own count is kept.
        if (c.method == 'voiceStop' && c.arguments == true) return {'handle': 'rec', 'size': 4200, 'mime': 'audio/mp4'};
        return null;
      });
      (await node.messages(rosa))
          .add(Msg('q1', false, DateTime.now().millisecondsSinceEpoch, 'Say it', 'text', 'received'));
      await open(tester);
      await tester.longPress(bubble('Say it'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Reply'));
      await tester.pumpAndSettle();
      expect(find.text('Replying to Rosa'), findsOneWidget);
      await tester.tap(find.byTooltip('Record a voice note'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      // The recorder counts real time.
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.tap(find.byTooltip('Send'));
      await tester.pumpAndSettle();
      expect(named('voiceStop').single.arguments, isTrue);
      expect(node.attachments, [(rosa, MediaKind.voice, 4200, '')]);
      expect(node.described.single.ms, greaterThan(0));
      expect(node.replies.single?.id, 'q1');
      // No draft left behind, and the reply is used up.
      expect(find.byTooltip('Remove attachment'), findsNothing);
      expect(find.text('Replying to Rosa'), findsNothing);
      expect(named('discardDraft').single.arguments, 'rec');
      expect(tester.takeException(), isNull);
    });

    testWidgets('a voice note shows how long it is before it is played or downloaded', (tester) async {
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        return c.method == 'galleryValid' ? true : null;
      });
      node.validGallery = app.native.galleryValid;
      final time = DateTime.now().millisecondsSinceEpoch;
      (await node.messages(rosa)).addAll([
        Msg(
          'v1',
          false,
          time,
          '',
          'media',
          'received',
          media: Attachment.describe(MediaKind.voice, 48000, ms: 12400),
          location: 'content://media/v1',
        ),
        Msg('v2', false, time, '', 'media', 'offered', media: Attachment.describe(MediaKind.voice, 96000, ms: 65000)),
      ]);
      await open(tester);
      await tester.pumpAndSettle();
      expect(find.text('0:12'), findsOneWidget);
      // Not downloaded yet: the button says so, and the time shares the line.
      expect(find.byTooltip('Download'), findsOneWidget);
      expect(find.textContaining('1:05 · 96 KB', findRichText: true), findsOneWidget);
      // Its length is known: it can be started part way.
      final slider = tester.widget<Slider>(find.byType(Slider));
      expect((slider.max, slider.onChanged != null), (12400.0, true));
    });

    testWidgets('swipe or long press to answer a message; the answer quotes it', (tester) async {
      final time = DateTime.now().millisecondsSinceEpoch;
      (await node.messages(rosa)).addAll([
        Msg('r1', false, time, 'Are you coming tonight?', 'text', 'received'),
        Msg('r2', true, time + 1, 'Let me check', 'text', 'seen'),
      ]);
      await open(tester);
      await tester.pumpAndSettle();
      // A short pull does nothing.
      await tester.drag(bubble('Are you coming'), const Offset(30, 0));
      await tester.pumpAndSettle();
      expect(find.text('Replying to Rosa'), findsNothing);
      await tester.drag(bubble('Are you coming'), const Offset(160, 0));
      await tester.pumpAndSettle();
      expect(find.text('Replying to Rosa'), findsOneWidget);
      expect(find.text('Are you coming tonight?'), findsOneWidget, reason: 'the bar shows what it answers');
      // The bubble came back to its place.
      expect(tester.getTopLeft(bubble('Are you coming')).dx, lessThan(20));
      await tester.enterText(find.byType(EditableText), 'Yes, at 8');
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      await tester.pumpAndSettle();
      expect(node.sent, [(rosa, 'Yes, at 8')]);
      final r = node.replies.single!;
      expect((r.id, r.text, r.mine), ('r1', 'Are you coming tonight?', false));
      expect(find.text('Replying to Rosa'), findsNothing);
      // Long press: my own message, and a way to change my mind.
      await tester.longPress(bubble('Let me check'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Reply'));
      await tester.pumpAndSettle();
      expect(find.text('Replying to yourself'), findsOneWidget);
      await tester.tap(find.byTooltip('Cancel reply'));
      await tester.pumpAndSettle();
      expect(find.text('Replying to yourself'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a quote leads to what it answers, and a button leads back to the newest', (tester) async {
      final time = DateTime.now().millisecondsSinceEpoch;
      final list = await node.messages(rosa);
      list.add(Msg('first', false, time, 'Are you coming tonight?', 'text', 'received'));
      for (var i = 0; i < 60; i++) {
        list.add(Msg('n$i', i.isEven, time + 1 + i, 'Note number $i', 'text', i.isEven ? 'seen' : 'received'));
      }
      list.add(
        Msg(
          'answer',
          true,
          time + 100,
          'Yes, at 8',
          'text',
          'seen',
          reply: const ReplyRef('first', 'Are you coming tonight?', mine: false),
        ),
      );
      await open(tester);
      await tester.pumpAndSettle();
      // The original bubble holds its time in its text: unlike the quote.
      final original = find.byWidgetPredicate(
        (w) => w is RichText && w.text.toPlainText().startsWith('Are you coming tonight?\uFFFC'),
      );
      expect(original, findsNothing);
      expect(
        find.descendant(of: find.byType(CustomScrollView), matching: find.text('Rosa')),
        findsOneWidget,
        reason: 'whose message it quotes',
      );
      expect(find.byTooltip('Jump to newest'), findsNothing);
      await tester.tap(find.text('Are you coming tonight?'));
      await tester.pumpAndSettle();
      expect(original, findsOneWidget);
      final y = tester.getCenter(original).dy;
      expect(y, inInclusiveRange(80, 760));
      expect(find.byTooltip('Jump to newest'), findsOneWidget);
      // Something arrives meanwhile: the button counts it.
      final late = Msg('late', false, time + 200, 'Bring snacks', 'text', 'received');
      list.add(late);
      node.incoming.add(KEvent('message', rosa, late));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Jump to newest, 1 new'), findsOneWidget);
      await tester.tap(find.byTooltip('Jump to newest, 1 new'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Bring snacks', findRichText: true), findsOneWidget);
      expect(find.byTooltip('Jump to newest'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    group('search', () {
      /// The bubble of a message: unlike a quote, its text has room for the time.
      Finder said(String text) => find.byWidgetPredicate(
        (w) => w is RichText && w.text.toPlainText().startsWith(text) && w.text.toPlainText().endsWith('\uFFFC'),
      );
      List<String> marks(WidgetTester tester, Finder f) {
        final out = <String>[];
        tester.widget<RichText>(f).text.visitChildren((span) {
          if (span is TextSpan && span.style?.backgroundColor != null) out.add(span.text!);
          return true;
        });
        return out;
      }

      Future<void> look(WidgetTester tester, String what) async {
        if (find.byTooltip('Close search').evaluate().isEmpty) {
          await tester.tap(find.byTooltip('More'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Search'));
          await tester.pumpAndSettle();
        }
        await tester.enterText(find.byType(TextField), what);
        await tester.pumpAndSettle();
      }

      void onScreen(WidgetTester tester, String text) {
        expect(said(text), findsOneWidget);
        expect(tester.getCenter(said(text)).dy, inInclusiveRange(60, 850), reason: text);
      }

      testWidgets('finds old messages in a long chat at once, and steps between them', (tester) async {
        final list = await node.messages(rosa), time = DateTime.now().millisecondsSinceEpoch - 90 * 86400000;
        for (var i = 0; i < 6000; i++) {
          final text = switch (i) {
            40 => 'The café on José’s street',
            3000 => 'Another CAFE, and a cafe again',
            5990 => 'No cafés today',
            _ => 'Note $i ${'and more ' * (i % 23)}',
          };
          list.add(Msg('n$i', i % 3 == 0, time + i * 60000, text, 'text', i % 3 == 0 ? 'seen' : 'received'));
        }
        final a = Attachment.describe(MediaKind.file, 5000, name: 'cafe.pdf');
        list
          ..add(Msg('gone', true, time + 6001 * 60000, 'cafe', 'media', 'cancelled', media: a))
          ..add(Msg('call', true, time + 6002 * 60000, 'cafe', 'call', 'delivered'));
        await open(tester);
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), 'half a message');
        await look(tester, 'cafe');
        expect(find.text('half a message'), findsNothing, reason: 'the message field is out of the way');
        expect(find.text('1 of 3'), findsOneWidget);
        onScreen(tester, 'No cafés today');
        expect(marks(tester, said('No cafés today')), ['café']);
        final watch = Stopwatch()..start();
        await tester.tap(find.byTooltip('Older match'));
        await tester.pumpAndSettle();
        expect(find.text('2 of 3'), findsOneWidget);
        onScreen(tester, 'Another CAFE');
        expect(marks(tester, said('Another CAFE')), ['CAFE', 'cafe']);
        await tester.tap(find.byTooltip('Older match'));
        await tester.pumpAndSettle();
        onScreen(tester, 'The café on');
        expect(watch.elapsedMilliseconds, lessThan(3000), reason: 'it does not build what lies between');
        await tester.tap(find.byTooltip('Older match')); // the last one: nothing more
        await tester.pumpAndSettle();
        expect(find.text('3 of 3'), findsOneWidget);
        await tester.tap(find.byTooltip('Newer match'));
        await tester.pumpAndSettle();
        onScreen(tester, 'Another CAFE');
        // More typed: the one it is at still fits, so it stays there.
        await look(tester, 'cafe a');
        expect(find.text('1 of 1'), findsOneWidget);
        onScreen(tester, 'Another CAFE');
        await look(tester, 'JOSE\'S  '.trim());
        onScreen(tester, 'The café on');
        await look(tester, 'nowhere');
        expect(find.text('No matches'), findsOneWidget);
        onScreen(tester, 'The café on');
        // Around the match, both ways, the chat is complete.
        await tester.drag(find.byType(CustomScrollView), const Offset(0, -500));
        await tester.pumpAndSettle();
        final shown = [
          for (final w in tester.widgetList<RichText>(find.byType(RichText)))
            if (RegExp(r'^Note (\d+) ').firstMatch(w.text.toPlainText()) case final m?) int.parse(m[1]!),
        ]..sort();
        expect(shown.length, greaterThan(2));
        expect([for (final n in shown) n - shown.first], [for (var i = 0; i < shown.length; i++) i]);
        // Back closes the search, and stays where it was.
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(find.byTooltip('Close search'), findsNothing);
        expect(find.text('half a message'), findsOneWidget);
        expect(find.textContaining('Note ${shown.last} ', findRichText: true), findsOneWidget);
        await tester.tap(find.byTooltip('Jump to newest'));
        await tester.pumpAndSettle();
        expect(find.textContaining('Note 5999', findRichText: true), findsOneWidget);
        expect(find.byTooltip('Jump to newest'), findsNothing);
        expect(tester.takeException(), isNull);
      });

      testWidgets('scrolled back down from a match, new messages come into view again', (tester) async {
        final list = await node.messages(rosa), time = DateTime.now().millisecondsSinceEpoch - 86400000;
        for (var i = 0; i < 60; i++) {
          list.add(Msg('n$i', false, time + i * 60000, i == 20 ? 'needle' : 'Note $i', 'text', 'received'));
        }
        await open(tester);
        await tester.pumpAndSettle();
        await look(tester, 'needle');
        onScreen(tester, 'needle');
        await tester.tap(find.byTooltip('Close search'));
        await tester.pumpAndSettle();
        expect(marks(tester, said('needle')), isEmpty);
        for (var i = 0; i < 12; i++) {
          await tester.fling(find.byType(CustomScrollView), const Offset(0, -500), 3000);
          await tester.pumpAndSettle();
        }
        expect(find.byTooltip('Jump to newest'), findsNothing);
        final late = Msg('late', false, time + 70 * 60000, 'Bring snacks', 'text', 'received');
        list.add(late);
        node.incoming.add(KEvent('message', rosa, late));
        await tester.pumpAndSettle();
        onScreen(tester, 'Bring snacks');
        // While a search is open, what comes in counts too.
        await look(tester, 'note 1');
        expect(find.text('1 of 11'), findsOneWidget);
        final more = Msg('more', false, time + 71 * 60000, 'Note 1 again', 'text', 'received');
        list.add(more);
        node.incoming.add(KEvent('message', rosa, more));
        await tester.pumpAndSettle();
        expect(find.text('2 of 12'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });

      testWidgets('captions are found and marked too', (tester) async {
        final time = DateTime.now().millisecondsSinceEpoch;
        final a = Attachment.describe(MediaKind.file, 5000, name: 'plan.pdf');
        (await node.messages(rosa)).add(Msg('f', true, time, 'The new plan', 'media', 'seen', media: a));
        await open(tester);
        await look(tester, 'new');
        expect(find.text('1 of 1'), findsOneWidget);
        expect(marks(tester, find.text('The new plan', findRichText: true)), ['new']);
        expect(tester.takeException(), isNull);
      });
    });

    testWidgets('after an alias, a chat shows the name they chose, on the same line', (tester) async {
      await open(tester);
      final bar = find.byType(AppBar), name = find.byType(NameLine), before = tester.getSize(name).height;
      final height = tester.getSize(bar).height;
      node.contacts[rosa]!.alias = 'Mum';
      for (final scale in [1.0, 2.0]) {
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await open(tester);
        expect(find.descendant(of: name, matching: find.text('Mum · Rosa')), findsOneWidget);
        if (scale == 1) expect((tester.getSize(name).height, tester.getSize(bar).height), (before, height));
        expect(tester.getBottomLeft(find.byType(LinkLine)).dy, lessThanOrEqualTo(tester.getBottomLeft(bar).dy));
        expect(find.textContaining('only you and Mum can read'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    });

    testWidgets('a permission prompt is inline and cancelled captions stay hidden', (tester) async {
      final a = Attachment.describe(MediaKind.file, 5000000, name: 'report.pdf');
      final time = DateTime.now().millisecondsSinceEpoch;
      (await node.messages(rosa)).addAll([
        Msg('one', false, time, '', 'media', 'offered', media: a),
        Msg('two', true, time, 'hidden caption', 'media', 'cancelled', media: a),
        Msg('three', true, time, '', 'media', 'sent', media: a, awaitingPermission: true),
      ]);
      await open(tester);
      await tester.pumpAndSettle();
      expect(find.byTooltip('Download'), findsOneWidget);
      expect(find.textContaining('5.0 MB · PDF', findRichText: true), findsOneWidget);
      expect(find.byTooltip('Unsend'), findsOneWidget);
      expect(find.textContaining('Waiting to be accepted', findRichText: true), findsOneWidget);
      expect(find.text('Attachment unsent'), findsOneWidget);
      expect(find.text('hidden caption'), findsNothing);
      // Nothing written: the button records.
      expect(find.byTooltip('Send'), findsNothing);
      expect(find.byTooltip('Record a voice note'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a received file opens with a tap, and neither side is offered another copy', (tester) async {
      var opens = true;
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        return switch (c.method) {
          'galleryValid' => true,
          'openFile' => opens,
          _ => null,
        };
      });
      node.validGallery = app.native.galleryValid;
      final time = DateTime.now().millisecondsSinceEpoch;
      Attachment file(String name) => Attachment.describe(MediaKind.file, 5000000, name: name);
      (await node.messages(rosa)).addAll([
        Msg('in', false, time, '', 'media', 'received', media: file('theirs.pdf'), location: 'content://media/f1'),
        Msg('out', true, time + 1, '', 'media', 'delivered', media: file('mine.pdf'), location: 'private:f2'),
      ]);
      await open(tester);
      await tester.pump(const Duration(milliseconds: 300));
      final tile = find.byType(ChatAttachment);
      expect(tile, findsNWidgets(2));
      // The only picture on them is the tick of the one I sent.
      final icons = tester.widgetList<Icon>(find.descendant(of: tile, matching: find.byType(Icon)));
      expect(icons.map((i) => i.semanticLabel), ['Delivered']);
      expect(find.byTooltip('Download'), findsNothing);
      await tester.tap(find.text('mine.pdf'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(named('openFile'), isEmpty);
      await tester.tap(find.text('theirs.pdf'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(named('openFile').single.arguments, 'content://media/f1');
      expect(find.byType(SnackBar), findsNothing);
      // No app for it: where to find it.
      opens = false;
      await tester.tap(find.text('theirs.pdf'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('Download/Skibo'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('the line under the name is the same on phones of any width', (tester) async {
      Future<String> line(double width, double text) async {
        await open(tester);
        tester.view.physicalSize = Size(width * 2.5, 2150);
        tester.platformDispatcher.textScaleFactorTestValue = text;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await tester.pump();
        final t = find.descendant(of: find.byType(LinkLine), matching: find.byType(RichText));
        return tester.widget<RichText>(t).text.toPlainText();
      }

      for (final (phase, kind, want) in [
        (LinkPhase.active, PathKind.sameWifi, 'Same Wi-Fi'),
        (LinkPhase.active, PathKind.ipv6, 'Direct, IPv6'),
        (LinkPhase.messagesOnly, null, 'Messages only'),
      ]) {
        node.links.set(rosa, phase, kind: kind, next: kind == null ? const Duration(minutes: 4) : null);
        for (final (width, text) in [(360.0, 1.0), (384.0, 1.0), (393.0, .92), (800.0, .85)]) {
          expect(await line(width, text), want, reason: '$width wide, text $text');
        }
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('the button records while nothing is written, and sends once something is', (tester) async {
      await open(tester);
      await tester.tap(find.byTooltip('Attach media'));
      await tester.pumpAndSettle();
      // Taking a photo comes first.
      expect(
        tester.getTopLeft(find.text('Take a photo')).dy,
        lessThan(tester.getTopLeft(find.text('Choose a photo')).dy),
      );
      // Only the choices, with nothing to read under them.
      final sheet = find.byType(BottomSheet);
      expect(find.descendant(of: sheet, matching: find.byType(ListTile)), findsNWidgets(6));
      expect(find.descendant(of: sheet, matching: find.byType(Text)), findsNWidgets(7));
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Record a voice note'), findsOneWidget);
      expect(find.byTooltip('Send'), findsNothing);
      await tester.enterText(find.byType(EditableText), '   ');
      await tester.pumpAndSettle();
      expect(find.byTooltip('Send'), findsNothing, reason: 'spaces are nothing to send');
      await tester.enterText(find.byType(EditableText), 'On my way');
      await tester.pumpAndSettle();
      expect(find.byTooltip('Record a voice note'), findsNothing);
      await tester.tap(find.byTooltip('Send'));
      await tester.pumpAndSettle();
      expect(node.sent, [(rosa, 'On my way')]);
      expect(find.byTooltip('Record a voice note'), findsOneWidget);
    });

    testWidgets('a voice note plays in the chat, and goes on while the user writes and sends', (tester) async {
      var playing = false, position = 0;
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        final a = c.arguments;
        return switch (c.method) {
          'galleryValid' => true,
          'prepareMedia' => {'duration': 12000, 'width': 0, 'height': 0, 'texture': null},
          'controlMedia' => switch ((a as Map)['action']) {
            'play' => {'playing': playing = true, 'position': position},
            'pause' => {'playing': playing = false, 'position': position},
            'close' => null,
            _ => {'playing': playing, 'position': position += playing ? 250 : 0},
          },
          _ => null,
        };
      });
      node.validGallery = app.native.galleryValid; // as the app does when it starts
      final time = DateTime.now().millisecondsSinceEpoch;
      (await node.messages(rosa)).add(
        Msg(
          'v1',
          false,
          time,
          '',
          'media',
          'received',
          media: Attachment.describe(MediaKind.voice, 48000),
          location: 'content://media/v1',
        ),
      );
      Future<void> wait(int ms) async {
        for (var i = 0; i < ms ~/ 50; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      List<String> actions() => [for (final c in named('controlMedia')) (c.arguments as Map)['action'] as String];

      await open(tester);
      await wait(200);
      // Its length is not known before it plays: its size instead, with a mic for what it is.
      expect(find.text('48 KB'), findsOneWidget);
      expect(find.byIcon(Icons.mic_rounded), findsWidgets);
      await tester.tap(find.byTooltip('Play'));
      await wait(600);
      // No new screen: it plays in the bubble, and the bar above says what plays.
      expect(find.byType(ChatScreen), findsOneWidget);
      expect(named('prepareMedia').single.arguments['location'], 'content://media/v1');
      expect(actions().first, 'play');
      expect(find.text('Voice note · Rosa'), findsOneWidget);
      expect(find.byTooltip('Pause'), findsNWidgets(2));
      expect(find.textContaining('/ 0:12'), findsWidgets);
      // Writing and sending go on beside it.
      await tester.enterText(find.byType(EditableText), 'Listening now');
      await wait(200);
      await tester.tap(find.byTooltip('Send'));
      await wait(300);
      expect(node.sent, [(rosa, 'Listening now')]);
      expect(actions(), isNot(contains('close')));
      expect(actions(), isNot(contains('pause')));
      expect(playing, isTrue);
      // Paused from the bar, then closed.
      await tester.tap(find.byTooltip('Pause').first);
      await wait(200);
      expect(playing, isFalse);
      await tester.tap(find.byTooltip('Stop'));
      await wait(200);
      expect(actions().last, 'close');
      expect(find.text('Voice note · Rosa'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a file is as tall as a voice note, with the time on its last line', (tester) async {
      messenger.setMockMethodCallHandler(_channel, (c) async => c.method == 'galleryValid' ? true : null);
      node.validGallery = app.native.galleryValid;
      final time = DateTime.now().millisecondsSinceEpoch;
      Msg sent(String id, Attachment a, {bool out = true, String text = ''}) =>
          Msg(id, out, time, text, 'media', out ? 'seen' : 'received', media: a, location: 'content://media/$id');
      const long = 'A very long name of a report about nothing much at all, the third and final version.pdf';
      (await node.messages(rosa)).addAll([
        sent('voice', Attachment.describe(MediaKind.voice, 48000, ms: 12400)),
        sent('pdf', Attachment.describe(MediaKind.file, 50000, name: 'report.pdf')),
        sent('long', Attachment.describe(MediaKind.file, 50000, name: long), out: false),
        sent('bare', Attachment.describe(MediaKind.file, 50000, name: 'notes')),
        Msg(
          'new',
          false,
          time,
          '',
          'media',
          'offered',
          media: Attachment.describe(MediaKind.file, 50000, name: 'b.pdf'),
        ),
        sent('said', Attachment.describe(MediaKind.file, 50000, name: 'c.pdf'), text: 'Here it is'),
      ]);
      await open(tester);
      await tester.pump(const Duration(milliseconds: 300));
      double height(String id) =>
          tester.getSize(find.ancestor(of: find.byKey(ValueKey(id)), matching: find.byType(Material)).first).height;
      final voice = height('voice');
      for (final id in ['pdf', 'long', 'bare', 'new']) {
        expect(height(id), moreOrLessEquals(voice, epsilon: 2), reason: id);
      }
      expect(height('said'), greaterThan(voice + 20), reason: 'a caption goes under it, and the time under that');
      expect(find.textContaining('50 KB · PDF', findRichText: true), findsNWidgets(4));
      expect(tester.takeException(), isNull);
    });

    testWidgets('photos and videos come from the gallery, audio from a list of what is on the phone', (tester) async {
      var allowed = true;
      List<Map> list = [
        {'id': 7, 'title': 'Morning rain', 'artist': 'Ana', 'ms': 65000, 'size': 1200000},
        {'id': 3, 'title': 'Lecture two', 'artist': '', 'ms': 0, 'size': 9000000},
      ];
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        return switch (c.method) {
          'galleryAccess' => true,
          'audioAccess' => allowed,
          'audioList' => list,
          'audioOpen' => {'handle': 'song', 'size': 9000000, 'name': 'lecture.mp3', 'mime': 'audio/mpeg'},
          _ => null,
        };
      });
      await open(tester);
      await choose(tester, 'Choose a photo');
      await choose(tester, 'Choose a video');
      expect(named('pickMedia').map((c) => c.arguments), ['photo', 'video']);
      expect(named('audioAccess'), isEmpty, reason: 'asked only when choosing audio');
      // The list, and what is typed narrows it.
      await choose(tester, 'Choose audio');
      expect(find.text('1:05 · 1.2 MB · Ana'), findsOneWidget);
      expect(find.text('9.0 MB'), findsOneWidget);
      await tester.enterText(find.byType(EditableText).last, 'rain ana');
      await tester.pumpAndSettle();
      expect(find.text('Lecture two'), findsNothing);
      expect(find.text('Morning rain'), findsOneWidget);
      await tester.enterText(find.byType(EditableText).last, 'zzz');
      await tester.pumpAndSettle();
      expect(find.text('Nothing found.'), findsOneWidget);
      await tester.enterText(find.byType(EditableText).last, '');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Lecture two'));
      await tester.pumpAndSettle();
      expect(named('audioOpen').single.arguments, 3);
      expect(find.text('Audio · 9.0 MB'), findsOneWidget, reason: 'in the composer, not sent yet');
      expect(node.attachments, isEmpty);
      await tester.tap(find.byTooltip('Remove attachment'));
      await tester.pumpAndSettle();
      // Going back chooses nothing. The folder opens the phone's own files.
      await choose(tester, 'Choose audio');
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(named('pickMedia'), hasLength(2));
      await choose(tester, 'Choose audio');
      await tester.tap(find.byTooltip('Look in files'));
      await tester.pumpAndSettle();
      expect(named('pickMedia').last.arguments, 'audio');
      // Nothing to list, or not allowed to: still a way to the files.
      list = [];
      await choose(tester, 'Choose audio');
      await tester.tap(find.text('Look in files'));
      await tester.pumpAndSettle();
      expect(named('pickMedia'), hasLength(4));
      allowed = false;
      await choose(tester, 'Choose audio');
      expect(find.byType(AudioList), findsNothing);
      expect(named('pickMedia'), hasLength(5));
      expect(tester.takeException(), isNull);
    });

    testWidgets('choosing a large general file makes a bounded draft without reading the original', (tester) async {
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        if (c.method == 'pickMedia') return {'handle': 'doc', 'size': 1 << 33, 'name': 'book.pdf'};
        return null;
      });
      await open(tester);
      await choose(tester, 'Choose a file');
      expect(find.textContaining('book.pdf'), findsOneWidget);
      expect(named('mediaRead'), isEmpty);
      await tester.tap(find.byTooltip('Remove attachment'));
      await tester.pumpAndSettle();
      expect(named('discardDraft').single.arguments, 'doc');
    });

    testWidgets('attach inside the composer, remove without losing text, then send with a caption', (tester) async {
      messenger.setMockMethodCallHandler(_channel, (c) async {
        if (c.method == 'pickMedia') return Uint8List(c.arguments == 'video' ? 1500 : 2300);
        return null;
      });
      await open(tester);
      await tester.enterText(find.byType(EditableText), 'A caption');
      await choose(tester, 'Choose a video');
      expect(find.text('Video · 2 KB'), findsOneWidget);
      expect(node.attachments, isEmpty);
      await tester.tap(find.byTooltip('Remove attachment'));
      await tester.pumpAndSettle();
      expect(find.text('A caption'), findsOneWidget);
      await choose(tester, 'Choose audio');
      expect(find.text('Audio · 3 KB'), findsOneWidget);
      await tester.tap(find.byTooltip('Send'));
      await tester.pumpAndSettle();
      expect(node.attachments, [(rosa, MediaKind.audio, 2300, 'A caption')]);
      expect(node.sent, isEmpty);
      expect(find.text('Waiting for connection'), findsOneWidget);
      expect(find.byTooltip('Remove attachment'), findsNothing);
      expect(find.text('Message'), findsOneWidget);
    });

    testWidgets('no caption needed, cancelled picker and unreadable media keep the draft', (tester) async {
      var mode = 'video';
      messenger.setMockMethodCallHandler(_channel, (c) async {
        if (c.method != 'pickMedia' || mode == 'cancel') return null;
        if (mode == 'large') throw PlatformException(code: 'large');
        return Uint8List(4000);
      });
      await open(tester, look: Look.clearSky);
      await choose(tester, 'Choose a video');
      mode = 'cancel';
      await choose(tester, 'Choose audio');
      mode = 'large';
      await choose(tester, 'Choose a video');
      expect(find.text('Couldn’t open that file. Try another one.'), findsOneWidget);
      expect(find.text('Video · 4 KB'), findsOneWidget);
      await tester.tap(find.byTooltip('Send'));
      await tester.pumpAndSettle();
      expect(node.attachments, [(rosa, MediaKind.video, 4000, '')]);
      expect(node.sent, isEmpty);
    });

    testWidgets('a blocked chat has no attachment or send controls', (tester) async {
      node.contacts[rosa]!.blocked = true;
      await open(tester);
      expect(find.byTooltip('Attach media'), findsNothing);
      expect(find.byTooltip('Send'), findsNothing);
    });

    testWidgets('a bubble is as wide as its text, with the time on its last line', (tester) async {
      node.wrote(rosa, 'Hi');
      node.wrote(rosa, 'This message is long enough to wrap onto a second line of the bubble.');
      await open(tester);
      final short = tester.getSize(bubble('Hi'));
      // The test font draws every letter as a square, so widths run large.
      expect(short.width, lessThan(170));
      expect(short.height, lessThan(44), reason: 'one line, time included');
      final long = tester.getSize(bubble('long enough'));
      expect(long.width, lessThanOrEqualTo(312));
      expect(long.height, greaterThan(short.height * 1.8));
    });

    testWidgets('times follow the phone: AM/PM', (tester) async {
      node.wrote(rosa, 'Hi');
      await open(tester, h24: false);
      expect(find.textContaining(RegExp(r'^\d{1,2}:\d\d (AM|PM)$')), findsOneWidget);
    });

    testWidgets('times follow the phone: 24-hour', (tester) async {
      node.wrote(rosa, 'Hi');
      await open(tester);
      expect(find.textContaining(RegExp(r'^\d\d:\d\d$')), findsOneWidget);
    });

    testWidgets('a call sits on the side of whoever made it, with how long it lasted', (tester) async {
      node.called(rosa, out: true, secs: 136);
      node.called(rosa, out: false, result: CallResult.missed);
      node.called(rosa, out: true, result: CallResult.declined);
      node.called(rosa, out: false, result: CallResult.declined);
      node.called(rosa, out: false, secs: 3725);
      node.called(rosa, out: true, result: CallResult.noAnswer);
      node.links.set(rosa, LinkPhase.active, kind: PathKind.ipv6);
      await open(tester);
      // Every call the same size, whatever happened to it.
      Set<Size> sizes() => {
        for (final e in find.descendant(of: find.byType(CallBubble), matching: find.byType(InkWell)).evaluate())
          tester.getSize(find.byWidget(e.widget)),
      };
      expect(find.byType(CallBubble), findsNWidgets(6));
      final one = sizes();
      expect(one, hasLength(1));
      expect(one.single.height, lessThan(72));
      final width = tester.getSize(find.byType(ChatScreen)).width;
      Rect edges(String text) =>
          tester.getRect(find.ancestor(of: find.text(text), matching: find.byType(InkWell)).first);
      // Mine against the right edge, theirs against the left.
      expect(edges('Voice call').right, greaterThan(width - 20));
      expect(edges('Voice call').left, greaterThan(40));
      expect(edges('Missed voice call').left, lessThan(20));
      expect(edges('Missed voice call').right, lessThan(width - 40));
      expect(find.text('2 min 16 sec'), findsOneWidget);
      expect(find.text('Tap to call back'), findsOneWidget);
      // Without a connection there is nothing to tap.
      node.links.set(rosa, LinkPhase.messagesOnly, next: const Duration(minutes: 2));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Tap to call back'), findsNothing);
      expect(find.text('Call back once connected'), findsOneWidget);
      final call = find.ancestor(of: find.text('Missed voice call'), matching: find.byType(InkWell)).first;
      expect(tester.widget<InkWell>(call).onTap, isNull);
      // The longer line stays on one line: nothing grows.
      expect(sizes(), one);
    });

    testWidgets('ticks: waiting, sent and delivered are grey, seen is blue; both easy to see', (tester) async {
      const all = ['pending', 'sent', 'delivered', 'seen'];
      for (final st in all) {
        node.wrote(rosa, 'This is $st', st: st);
      }
      for (final look in kLooks) {
        await open(tester, look: look.id);
        final ticks = [
          for (final st in all)
            tester.widget<Icon>(find.descendant(of: bubble('This is $st'), matching: find.byType(Icon))),
        ];
        expect([for (final t in ticks) t.icon], [Icons.schedule, Icons.done, Icons.done_all, Icons.done_all]);
        expect([for (final t in ticks) t.semanticLabel], ['Waiting to send', 'Sent', 'Delivered', 'Seen']);
        final grey = ticks[2].color!, blue = ticks[3].color!;
        expect({for (final t in ticks.take(3)) t.color}, {grey});
        expect(HSLColor.fromColor(grey).saturation, lessThan(0.15), reason: look.name);
        expect(HSLColor.fromColor(blue).saturation, greaterThan(0.6), reason: look.name);
        expect(HSLColor.fromColor(blue).hue, inInclusiveRange(190, 235), reason: look.name);
        final (mine, _) = mineColors(tester.element(bubble('This is seen')));
        for (final c in [grey, blue]) {
          expect(contrast(c, mine), greaterThan(3), reason: '${look.name}: $c on $mine');
        }
      }
    });

    testWidgets('no connection: call buttons are grey, and a line says why and what comes next', (tester) async {
      bool can(String tooltip) =>
          tester
              .widget<IconButton>(find.ancestor(of: find.byTooltip(tooltip), matching: find.byType(IconButton)))
              .onPressed !=
          null;
      Future<void> now(LinkPhase phase, {PathKind? kind, String? via, Duration? next}) async {
        node.links.set(rosa, phase, kind: kind, via: via, next: next);
        await tester.pump(const Duration(milliseconds: 100));
      }

      const soon = Duration(minutes: 2);
      await open(tester);
      for (final (phase, next, head, line) in [
        (LinkPhase.offline, soon, 'Offline', 'Not reachable now. Next try in 2 min.'),
        (LinkPhase.messagesOnly, soon, 'Messages only', 'Calls need a connection. Next try in 2 min.'),
        (LinkPhase.connecting, null, 'Connecting…', null),
        (LinkPhase.resting, null, 'Connects when you chat', null),
      ]) {
        await now(phase, next: next);
        expect((can('Voice call'), can('Video call')), (false, false), reason: '$phase');
        expect(find.textContaining(head, findRichText: true), findsWidgets, reason: '$phase');
        expect(find.text('Try now'), line == null ? findsNothing : findsOneWidget, reason: '$phase');
        if (line != null) expect(find.text(line), findsOneWidget);
      }
      await now(LinkPhase.offline, next: soon);
      await tester.tap(find.text('Try now'));
      expect(node.links.retried, [rosa]);

      for (final (kind, via, way) in [
        (PathKind.sameWifi, null, 'Same Wi-Fi'),
        (PathKind.ipv6, null, 'Direct, IPv6'),
        (PathKind.ipv4, null, 'Direct, IPv4'),
        (PathKind.contact, sam, 'Through Sam'),
      ]) {
        await now(LinkPhase.active, kind: kind, via: via);
        expect((can('Voice call'), can('Video call')), (true, true), reason: '$kind');
        expect(find.textContaining(way, findRichText: true), findsOneWidget, reason: '$kind');
        expect(find.text('Try now'), findsNothing);
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('delete confirmation shows the warning only for my messages and respects expiry', (tester) async {
      node.wrote(rosa, 'my message');
      final now = DateTime.now().millisecondsSinceEpoch;
      (await node.messages(rosa))
        ..add(Msg('incoming', false, now, 'received here', 'text', 'received'))
        ..add(Msg('expired', true, now - 601000, 'older message', 'text', 'delivered'));
      await open(tester);
      for (final text in ['my message', 'received here', 'older message']) {
        await tester.longPress(bubble(text));
        await tester.pumpAndSettle();
        if (text == 'older message') {
          expect(find.text('Delete'), findsNothing);
          break;
        }
        await tester.tap(find.text('Delete'));
        await tester.pumpAndSettle();
        expect(find.text('Delete for me'), findsOneWidget);
        expect(find.textContaining('next sync'), findsNothing);
        expect(find.text('Delete for everyone'), text == 'my message' ? findsOneWidget : findsNothing);
        expect(find.textContaining('isn’t guaranteed'), text == 'my message' ? findsOneWidget : findsNothing);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
      }
      expect(await node.messages(rosa), hasLength(3));
    });

    testWidgets('long press copies the text', (tester) async {
      String? copied;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (c) async {
        if (c.method == 'Clipboard.setData') copied = (c.arguments as Map)['text'] as String;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      node.wrote(rosa, 'Meet at 6');
      await open(tester);
      await tester.longPress(bubble('Meet at 6'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Copy text'));
      await tester.pumpAndSettle();
      expect(copied, 'Meet at 6');
      expect(find.text('Copied'), findsOneWidget);
    });
  });

  group('screens', () {
    Future<void> show(WidgetTester tester, Widget home, {String look = Look.midnight}) async {
      tester.view.physicalSize = const Size(1000, 2150);
      tester.view.devicePixelRatio = 2.5;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(theme: skiboTheme(look), home: home));
      await tester.pump();
    }

    testWidgets('the invite code has the bird in the middle, and can spare what it hides', (tester) async {
      await tester.runAsync(() => node.createIdentity('Me'));
      for (final look in kLooks) {
        await show(tester, InviteScreen(app: app), look: look.id);
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
        final code = find.byType(QrImageView), bird = find.byType(SkiboMark);
        expect(tester.getCenter(bird), offsetMoreOrLessEquals(tester.getCenter(code), epsilon: 1));
        final hidden = find.ancestor(of: bird, matching: find.byType(Container)).first;
        // Measured with a scanner: a fifth of the width, and not less than M.
        expect(tester.getSize(hidden).width / tester.getSize(code).width, lessThanOrEqualTo(.201));
        expect(tester.widget<QrImageView>(code).errorCorrectionLevel, QrErrorCorrectLevel.M);
        // On white in both looks, so never in the pale ink of Midnight.
        expect(tester.widget<SkiboMark>(bird).ink, kNavy);
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });

    group('the icon that moves', () {
      Future<List<int>> pixels(WidgetTester tester, Key key) async => (await tester.runAsync(() async {
        final picture = await tester.renderObject<RenderRepaintBoundary>(find.byKey(key)).toImage();
        return (await picture.toByteData())!.buffer.asUint8List();
      }))!;
      const live = Key('live'), drawn = Key('drawn');
      const both = Row(
        children: [
          RepaintBoundary(key: live, child: LiveMark(size: 80)),
          RepaintBoundary(key: drawn, child: SkiboMark(size: 80, tile: true)),
        ],
      );

      testWidgets('flies when it comes into view and when touched, then is the icon as drawn', (tester) async {
        await show(tester, const Scaffold(body: both));
        final icon = await pixels(tester, drawn);
        Future<void> fliesAndLands() async {
          expect(tester.hasRunningAnimations, isTrue);
          await tester.pump(const Duration(milliseconds: 700));
          expect(await pixels(tester, live), isNot(icon));
          await tester.pumpAndSettle();
          expect(await pixels(tester, live), icon);
          expect(tester.hasRunningAnimations, isFalse);
        }

        await fliesAndLands();
        await tester.tap(find.byType(LiveMark));
        await tester.pump();
        await fliesAndLands();

        // Under another screen it rests; when that one goes, it flies again.
        final nav = tester.state<NavigatorState>(find.byType(Navigator));
        unawaited(nav.push(MaterialPageRoute<void>(builder: (_) => const SizedBox())));
        await tester.pumpAndSettle();
        await tester.pump(const Duration(minutes: 1));
        expect(tester.hasRunningAnimations, isFalse);
        nav.pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 700));
        expect(await pixels(tester, live), isNot(icon));
        await tester.pumpAndSettle();
        expect(await pixels(tester, live), icon);

        // The same for another app in front.
        for (final s in const [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
          tester.binding.handleAppLifecycleStateChanged(s);
        }
        await tester.pump(const Duration(minutes: 1));
        expect(tester.hasRunningAnimations, isFalse);
        for (final s in const [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
          tester.binding.handleAppLifecycleStateChanged(s);
        }
        await tester.pump();
        await fliesAndLands();
      });

      testWidgets('flies every 15 seconds for as long as the screen stays', (tester) async {
        await show(tester, const Scaffold(body: both));
        final clock = tester.binding.clock, starts = <int>[];
        final from = clock.now();
        var flying = false;
        while (clock.now().difference(from) < const Duration(minutes: 5)) {
          final now = tester.hasRunningAnimations;
          if (now && !flying) starts.add(clock.now().difference(from).inSeconds);
          flying = now;
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(starts, [for (var s = 0; s < 300; s += 15) s]);
        // Touched in between: the next one is 15 seconds after that.
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 5));
        await tester.tap(find.byType(LiveMark));
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 12));
        expect(tester.hasRunningAnimations, isFalse);
        await tester.pump(const Duration(seconds: 2));
        expect(tester.hasRunningAnimations, isTrue);
        await tester.pumpAndSettle();
      });

      testWidgets('stays still when the phone removes animations', (tester) async {
        await show(
          tester,
          Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: const Scaffold(body: both),
            ),
          ),
        );
        expect(tester.hasRunningAnimations, isFalse);
        await tester.tap(find.byType(LiveMark));
        await tester.pump(const Duration(milliseconds: 700));
        expect(tester.hasRunningAnimations, isFalse);
        await tester.pump(const Duration(minutes: 1));
        expect(tester.hasRunningAnimations, isFalse);
        expect(await pixels(tester, live), await pixels(tester, drawn));
      });

      testWidgets('on Chats it flies again when the user comes back from another tab', (tester) async {
        await tester.runAsync(() => node.createIdentity('Me'));
        await show(tester, HomeScreen(app: app));
        await tester.pumpAndSettle();
        expect(find.descendant(of: find.byType(AppBar), matching: find.byType(LiveMark)), findsOneWidget);
        expect(tester.hasRunningAnimations, isFalse);
        await tester.tap(find.text('Calls'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Chats'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 1500)); // the tabs have long stopped
        expect(tester.hasRunningAnimations, isTrue);
        await tester.pumpAndSettle();
        expect(tester.hasRunningAnimations, isFalse);
        await tester.pumpWidget(const SizedBox());
      });

      test('the bird keeps inside the square and off the dot', () {
        final rest = svgPath(skiboSymbol.main).getBounds(), dot = svgPath(skiboSymbol.dot).getBounds();
        expect(bentBird(0).getBounds(), rectMoreOrLessEquals(rest, epsilon: .5));
        expect(BirdPose.at(0), BirdPose.still);
        expect(BirdPose.at(1), BirdPose.still);
        final square = Rect.fromCenter(
          center: Offset(skiboSymbol.left + skiboSymbol.width / 2, skiboSymbol.top + skiboSymbol.height / 2),
          width: skiboSymbol.width / .64,
          height: skiboSymbol.width / .64,
        ).deflate(400);
        for (var i = 0; i <= 200; i++) {
          final pose = BirdPose.at(i / 200);
          final bird = bentBird(pose.wings).getBounds().shift(Offset(0, -pose.lift));
          expect(square.expandToInclude(bird), square, reason: 'at $i of 200');
          final top = dot.bottom - pose.hop - dot.height * (1 - pose.squash);
          expect(top - bird.bottom, greaterThan(150), reason: 'at $i of 200');
          expect(pose.hop, greaterThanOrEqualTo(0));
        }
      });
    });

    testWidgets('the invite code goes out as a picture, and is read from one', (tester) async {
      await tester.runAsync(() => node.createIdentity('Me'));
      const gallery = MethodChannel('plugins.flutter.io/image_picker');
      final dir = Directory.systemTemp.createTempSync('skibo_code');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/code.png')..writeAsBytesSync([1, 2, 3]);
      String? chosen = file.path, code;
      messenger.setMockMethodCallHandler(gallery, (c) async {
        expect((c.arguments as Map)['maxWidth'], isNull, reason: 'as sharp as it is');
        return chosen;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(gallery, null));
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        return c.method == 'readCode' ? code : null;
      });
      Future<void> settle() async {
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
          await tester.pump(const Duration(milliseconds: 60));
        }
      }

      await show(tester, InviteScreen(app: app));
      await settle();
      await tester.ensureVisible(find.text('Share QR code'));
      await tester.tap(find.text('Share QR code'));
      await settle();
      final sent = calls.singleWhere((c) => c.method == 'sharePicture').arguments as Map;
      expect(sent['name'], 'Skibo invite.png');
      expect((sent['png'] as Uint8List).take(4), [0x89, 0x50, 0x4e, 0x47]);

      await show(tester, AddContactScreen(app: app));
      Future<void> upload() async {
        await tester.tap(find.text('Upload QR code'));
        await settle();
      }

      await upload();
      expect(calls.last.arguments, [1, 2, 3]);
      expect(find.textContaining('No QR code found'), findsOneWidget);
      code = 'https://example.com/menu';
      await upload();
      expect(find.textContaining('isn’t a Skibo code'), findsOneWidget);
      // Nothing chosen: nothing changes, and nothing is read.
      chosen = null;
      calls.clear();
      await upload();
      expect(calls, isEmpty);
      expect(find.text('Upload QR code'), findsOneWidget);
      chosen = file.path;
      code = Invite(PeerCard('Nadia', Uint8List(32), Uint8List(32), Uint8List(32), const []), 'tok').toLink();
      await upload();
      expect(find.text('Add Nadia'), findsOneWidget);
      expect(find.text('Upload QR code'), findsNothing);
      expect(find.textContaining('isn’t a Skibo code'), findsNothing);
      // A connection link comes as a code too.
      await show(tester, const SizedBox());
      await show(tester, AddContactScreen(app: app));
      code = webLink('connect', 'abc');
      await upload();
      expect(find.text('Reconnect'), findsWidgets);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('scanning a code: only a Skibo link counts, and the camera is given back', (tester) async {
      FakeMedia.install();
      await tester.runAsync(() => node.createIdentity('Me'));
      const wrong = 'https://example.com/menu';
      final link = Invite(PeerCard('Nadia', Uint8List(32), Uint8List(32), Uint8List(32), const []), 'tok').toLink();
      final asked = <Completer<String?>>[];
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        if (c.method == 'scanCode') return (asked..add(Completer())).last.future;
        if (c.method == 'scanStop' && asked.isNotEmpty && !asked.last.isCompleted) asked.last.complete();
        return null;
      });
      Future<void> settle() async {
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 60));
          // Closing the picture waits outside the test's own clock.
          await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        }
      }

      const leaving = [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused];
      void leave() => leaving.forEach(go);
      void comeBack() => [...leaving.reversed.skip(1), AppLifecycleState.resumed].forEach(go);

      await show(tester, AddContactScreen(app: app));
      await tester.tap(find.text('Scan a QR code'));
      await settle();
      expect(find.byType(ScanScreen), findsOneWidget);
      expect(FakeMedia.open, hasLength(2), reason: 'a camera and its picture');
      asked.single.complete(wrong);
      await settle();
      expect(find.textContaining('isn’t a Skibo code'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      expect(asked, hasLength(2), reason: 'it goes on looking');
      // Away from the screen the camera is off, and it comes back with it.
      leave();
      await settle();
      expect(FakeMedia.open.where((o) => o.startsWith('stream')), isEmpty);
      comeBack();
      await settle();
      expect(FakeMedia.open.where((o) => o.startsWith('stream')), hasLength(1));
      asked.last.complete('Join me: $link');
      await settle();
      expect(find.byType(ScanScreen), findsNothing);
      expect(FakeMedia.open, isEmpty);
      expect(find.text('Nadia'), findsOneWidget);
      expect(find.text('Add Nadia'), findsOneWidget);
      expect(find.text('Scan a QR code'), findsNothing);

      // Not allowed: how to allow it, and no asking over and over.
      FakeMedia.allowed = false;
      await tester.enterText(find.byType(EditableText), '');
      await tester.pump();
      await tester.tap(find.text('Scan a QR code'));
      await settle();
      go(AppLifecycleState.inactive);
      go(AppLifecycleState.resumed);
      await settle();
      expect(FakeMedia.asked.where((m) => m == 'getUserMedia'), hasLength(3));
      await tester.tap(find.text('Open settings'));
      expect(methods(), contains('openAppSettings'));
      FakeMedia.allowed = true;
      leave();
      comeBack();
      await settle();
      expect(find.text('Open settings'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await settle();
      expect(FakeMedia.open, isEmpty);
    });

    testWidgets('every tab opens, in both looks', (tester) async {
      await tester.runAsync(() => node.createIdentity('Me'));
      node.called(rosa, out: true, secs: 75);
      node.contacts[sam]!.known = false;
      for (final look in kLooks) {
        await show(tester, HomeScreen(app: app), look: look.id);
        for (final tab in ['Strands', 'Calls', 'You', 'Chats']) {
          await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text(tab)));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
        }
        expect(find.text('Rosa'), findsWidgets);
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('a swipe goes to the tab beside it, and back goes to Chats before it leaves Skibo', (tester) async {
      await tester.runAsync(() => node.createIdentity('Me'));
      final left = <String>[];
      messenger.setMockMethodCallHandler(SystemChannels.platform, (c) async {
        left.add(c.method);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      int closed() => left.where((m) => m == 'SystemNavigator.pop').length;
      await show(tester, HomeScreen(app: app));
      int tab() => tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex;
      const pages = [ChatsTab, StrandsTab, CallsTab, SettingsScreen];
      void at(int i) {
        expect(tab(), i);
        expect(tester.getTopLeft(find.byType(pages[i])), Offset.zero);
        for (final other in pages) {
          if (other != pages[i]) expect(find.byType(other), findsNothing, reason: '$other is out of sight');
        }
      }

      Future<void> swipe(double by) async {
        await tester.drag(find.byType(PageView), Offset(by, 0));
        await tester.pumpAndSettle();
      }

      Future<void> back() async {
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
      }

      at(0);
      await swipe(300); // nothing to the left of Chats
      at(0);
      for (final i in [1, 2, 3, 3]) {
        await swipe(-300);
        at(i);
      }
      await swipe(300);
      at(2);
      await swipe(60); // not far enough
      at(2);
      // Well under half the screen is, also when the finger stops before it lifts.
      await swipe(130);
      at(1);
      await swipe(-130);
      at(2);
      // A short flick is too.
      await tester.fling(find.byType(PageView), const Offset(50, 0), 1200);
      await tester.pumpAndSettle();
      at(1);
      await tester.fling(find.byType(PageView), const Offset(-50, 0), 1200);
      await tester.pumpAndSettle();
      at(2);
      expect(closed(), 0);
      await back();
      at(0);
      expect(closed(), 0);
      await back();
      expect(closed(), 1);
      // A tap goes past the tabs in between, without choosing them.
      await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text('You')));
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 10));
        expect(tab(), 3);
      }
      at(3);
      // Each tab stays as it was left.
      double scrolled() => tester
          .state<ScrollableState>(
            find.descendant(of: find.byType(SettingsScreen), matching: find.byType(Scrollable)).first,
          )
          .position
          .pixels;
      await tester.drag(find.byType(SettingsScreen), const Offset(0, -300));
      await tester.pumpAndSettle();
      final before = scrolled();
      expect(before, greaterThan(100));
      await swipe(300);
      await swipe(-300);
      expect(scrolled(), before);
      // A search ends when Chats is left, so back needs one step from there.
      await back();
      await tester.enterText(find.byType(TextField), 'nobody');
      await tester.pumpAndSettle();
      expect(find.byType(ChatTile), findsNothing);
      await swipe(-300);
      at(1);
      await back();
      at(0);
      expect(find.byType(ChatTile), findsWidgets);
      await back();
      expect(closed(), 2);
      expect(tester.takeException(), isNull);
    });

    testWidgets('chats are found by alias and by name, and back leaves the search first', (tester) async {
      await tester.runAsync(() => node.createIdentity('Me'));
      node.contacts[rosa]!.alias = 'Mum (home)';
      node.contacts[sam]!.known = false; // a request is found as well
      app.prefs.messagesFrom = Prefs.known;
      final jose = node.add('José Ortiz', 9), bo = node.add('Blocked Bo', 7);
      node.contacts[bo]!.blocked = true;
      node.wrote(rosa, 'See you');
      node.contacts[rosa]!.lastText = 'See you';
      await show(tester, HomeScreen(app: app));
      List<String> found() => [for (final t in tester.widgetList<ChatTile>(find.byType(ChatTile))) t.c.id];
      expect(found().toSet(), {rosa, jose});
      // The alias and their own name on one line: the row is as high as any other.
      expect(find.text('Mum (home) · Rosa'), findsOneWidget);
      double high(String id) => tester.getSize(find.byWidgetPredicate((w) => w is ChatTile && w.c.id == id)).height;
      expect(high(rosa), high(jose));
      // When the last message came, and how many are unread, also with a long alias.
      Finder inRow(String id, String text) =>
          find.descendant(of: find.byWidgetPredicate((w) => w is ChatTile && w.c.id == id), matching: find.text(text));
      node.contacts[rosa]!
        ..alias = 'My very old friend from school and from work'
        ..lastTs = DateTime.now().subtract(const Duration(days: 1)).millisecondsSinceEpoch
        ..unread = 3;
      app.changes.value++;
      await tester.pump();
      final time = inRow(rosa, 'Yesterday'), unread = inRow(rosa, '3');
      expect(time, findsOneWidget);
      expect(unread, findsOneWidget);
      final name = find.byWidgetPredicate((w) => w is NameLine && w.c.id == rosa);
      expect(tester.getTopRight(name).dx, lessThanOrEqualTo(tester.getTopLeft(time).dx));
      expect(high(rosa), high(jose));
      node.contacts[rosa]!
        ..alias = 'Mum (home)'
        ..unread = 0;
      app.changes.value++;
      await tester.pump();
      expect(time, findsOneWidget);
      expect(unread, findsNothing);
      final field = find.widgetWithText(TextField, 'Search chats');
      Future<void> look(String what) async {
        await tester.enterText(find.byType(TextField), what);
        await tester.pump();
      }

      expect(field, findsOneWidget);
      for (final (what, who) in [
        ('mum', [rosa]),
        ('ROS', [rosa]),
        ('home mum', [rosa]),
        ('jose', [jose]),
        ('sam', [sam]),
        ('blocked', <String>[]),
        ('see you', <String>[]),
      ]) {
        await look(what);
        expect(found(), who, reason: what);
      }
      expect(find.text('No chats found for “see you”'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(found().toSet(), {rosa, jose});
      await look('mum');
      await tester.tap(find.byTooltip('Clear search'));
      await tester.pump();
      expect(found().toSet(), {rosa, jose});
      expect(tester.takeException(), isNull);
    });

    testWidgets('an alias is set, changed and removed, and takes the place of the name', (tester) async {
      await tester.runAsync(() => node.createIdentity('Me'));
      Future<void> save(String? text, String button) async {
        if (text != null) await tester.enterText(find.byType(TextField), text);
        await tester.runAsync(() async {
          await tester.tap(find.text(button));
          await settle(50);
        });
        await tester.pumpAndSettle();
      }

      await show(tester, ContactScreen(app: app, cid: rosa));
      await tester.tap(find.text('Alias'));
      await tester.pumpAndSettle();
      expect(find.text('Alias for Rosa'), findsOneWidget);
      expect(find.text('Remove'), findsNothing);
      await save('  Mum ', 'Save');
      final c = node.contacts[rosa]!;
      expect((c.alias, c.name, c.ownName, c.card.name), ('Mum', 'Mum', 'Rosa', 'Rosa'));
      expect(find.text('Rosa'), findsOneWidget);
      expect(find.text('Mum'), findsNWidgets(2)); // the title and the row
      // The dialog closes in the test's time, the file is written in real time.
      String? saved;
      for (var i = 0; i < 200 && saved == null; i++) {
        await tester.pump();
        await tester.runAsync(() async {
          await settle(10);
          for (final j in await node.store.readDoc('contacts') as List? ?? const []) {
            if (j['al'] != null) saved = Contact.fromJson(j as Map).name;
          }
        });
      }
      expect(saved, 'Mum');
      // From the list, with a long press.
      await show(tester, HomeScreen(app: app));
      await tester.longPress(find.text('Mum · Rosa'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Change alias'));
      await tester.pumpAndSettle();
      await save(null, 'Remove');
      expect((c.alias, c.name, c.ownName), (null, 'Rosa', null));
      expect(find.textContaining('Mum'), findsNothing);
      expect(find.text('Rosa'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a contact, a request, and the strand composer', (tester) async {
      await tester.runAsync(() => node.createIdentity('Me'));
      node.contacts[sam]!.known = false;
      await show(tester, ContactScreen(app: app, cid: sam));
      expect(find.text('Sam added you with your invite link'), findsOneWidget);
      await tester.scrollUntilVisible(find.text('Block Sam'), 200, scrollable: find.byType(Scrollable).first);
      expect(find.text('Block Sam'), findsOneWidget);
      await show(tester, ChatScreen(app: app, cid: sam));
      expect(find.text('Accept'), findsOneWidget);
      await show(tester, TextStrandScreen(app: app));
      await tester.enterText(find.byType(EditableText), 'Hello from the test');
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('a chat says when Android switched IPv6 off on this Wi-Fi, and opens Wi-Fi', (tester) async {
      await tester.runAsync(() => node.createIdentity('Me'));
      app.ipv6 = 'lost';
      await show(tester, ChatScreen(app: app, cid: sam));
      expect(find.textContaining('Android switched off IPv6 on this Wi-Fi'), findsOneWidget);
      await tester.tap(find.text('Open Wi-Fi'));
      await tester.pump();
      expect(named('openWifi'), hasLength(1));
      // Wi-Fi off and on: the next look finds IPv6 working again.
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        return c.method == 'phoneState' ? {'v6': 'ok', 'wifi': true} : null;
      });
      await tester.runAsync(app.refreshPhone);
      await tester.pump();
      expect(find.textContaining('Android switched off IPv6'), findsNothing);
    });

    testWidgets('the network screen: each contact, connected or not and how; a tap opens the chat', (tester) async {
      await tester.runAsync(() => node.createIdentity('Me'));
      final blocked = node.add('Blocked Bo', 7), request = node.add('Request Ray', 8);
      final mina = node.add('Mina', 3), leo = node.add('Leo', 4), noor = node.add('Noor', 5), ivo = node.add('Ivo', 6);
      node.contacts[blocked]!.blocked = true;
      node.contacts[request]!.known = false;
      app.prefs.messagesFrom = Prefs.known;
      const soon = Duration(minutes: 4);
      node.links
        ..set(rosa, LinkPhase.active, kind: PathKind.contact, via: mina)
        ..set(sam, LinkPhase.connecting)
        ..set(mina, LinkPhase.active, kind: PathKind.sameWifi)
        ..set(leo, LinkPhase.messagesOnly, next: soon)
        ..set(noor, LinkPhase.offline, next: soon)
        ..set(ivo, LinkPhase.resting);
      for (final look in kLooks) {
        await show(tester, NetworkScreen(app: app), look: look.id);
        expect(find.text('Connected'), findsOneWidget);
        expect(find.text('contacts online'), findsOneWidget);
        expect(find.text('This phone is on mobile data'), findsOneWidget);
        expect(find.byType(ListTile), findsNWidgets(6));
        String line(String name) {
          final tile = find.ancestor(of: find.text(name), matching: find.byType(ListTile));
          return tester
              .widgetList<Text>(find.descendant(of: tile, matching: find.byType(Text)))
              .map((t) => t.data ?? t.textSpan!.toPlainText())
              .firstWhere((t) => t != name && t.length > 2);
        }

        expect(
          {
            for (final n in ['Mina', 'Rosa', 'Sam', 'Leo', 'Noor', 'Ivo']) n: line(n),
          },
          {
            'Mina': 'Active now · Same Wi-Fi',
            'Rosa': 'Active now · Through Mina',
            'Sam': 'Connecting…',
            'Leo': 'Messages only · Next try in 4 min',
            'Noor': 'Offline · Next try in 4 min',
            'Ivo': 'Connects when you chat',
          },
        );
        // In this order, too: the best connected first.
        final tops = [
          for (final n in ['Mina', 'Rosa', 'Sam', 'Leo', 'Noor', 'Ivo']) tester.getTopLeft(find.text(n)).dy,
        ];
        expect(tops, [...tops]..sort());
        for (final other in ['Blocked Bo', 'Request Ray', 'Skibo device']) {
          expect(find.textContaining(other), findsNothing);
        }
        final active =
            (tester.widget<Text>(find.text('Active now · Same Wi-Fi')).textSpan! as TextSpan).children!.first
                as TextSpan;
        final cs = Theme.of(tester.element(find.text('Rosa'))).colorScheme;
        expect(active.style!.color, isNot(cs.onSurfaceVariant));
        // Readable on the card in both looks (WCAG AA for small text).
        expect(contrast(active.style!.color!, cs.surfaceContainer), greaterThan(4.5));
      }
      await tester.ensureVisible(find.text('Look again'));
      await tester.tap(find.text('Look again'));
      await tester.pumpAndSettle();
      expect(node.links.looks, 1);
      expect(node.links.retried, unorderedEquals([sam, leo, noor, ivo]), reason: 'all who are not connected');
      await tester.ensureVisible(find.text('Rosa'));
      await tester.tap(find.text('Rosa'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.widget<ChatScreen>(find.byType(ChatScreen)).cid, rosa);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox()); // stops the screens' timers
    });

    testWidgets('calls start only where one can get through: in the list of calls and on a contact', (tester) async {
      await tester.runAsync(() => node.createIdentity('Me'));
      node.called(rosa, out: true, secs: 75);
      node.called(sam, out: false, result: CallResult.missed);
      node.links.set(rosa, LinkPhase.active, kind: PathKind.ipv4);
      await show(tester, HomeScreen(app: app));
      await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text('Calls')));
      await tester.pumpAndSettle();
      bool can(String who) =>
          tester
              .widget<IconButton>(find.ancestor(of: find.byTooltip('Call $who'), matching: find.byType(IconButton)))
              .onPressed !=
          null;
      expect((can('Rosa'), can('Sam')), (true, false));
      node.links.set(sam, LinkPhase.active, kind: PathKind.sameWifi);
      await tester.pumpAndSettle();
      expect(can('Sam'), isTrue);

      for (final phase in [LinkPhase.active, LinkPhase.messagesOnly]) {
        node.links.set(sam, phase);
        await show(tester, ContactScreen(app: app, cid: sam));
        for (final label in ['Voice', 'Video']) {
          final tap = find.ancestor(of: find.text(label), matching: find.byType(InkWell)).first;
          expect(tester.widget<InkWell>(tap).onTap != null, phase == LinkPhase.active, reason: '$label, $phase');
        }
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('under You: who is online, and the switch to help contacts', (tester) async {
      await tester.runAsync(() => node.createIdentity('Me'));
      node.links.set(rosa, LinkPhase.active, kind: PathKind.ipv6);
      await show(tester, HomeScreen(app: app));
      await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text('You')));
      await tester.pumpAndSettle();
      final help = find.widgetWithText(SwitchListTile, 'Help my contacts connect');
      await tester.scrollUntilVisible(help, 200, scrollable: find.byType(Scrollable).last);
      await Scrollable.ensureVisible(tester.element(help), alignment: 0.5);
      await tester.pumpAndSettle();
      expect(find.text('1 online'), findsOneWidget);
      expect(tester.widget<SwitchListTile>(help).value, isTrue);
      await tester.tap(help);
      await tester.pumpAndSettle();
      expect((app.prefs.helpContacts, node.link.helpContacts), (false, false));
      await tester.tap(help);
      await tester.pumpAndSettle();
      expect((app.prefs.helpContacts, node.link.helpContacts), (true, true));
      await tester.tap(help);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(help).value, isFalse);
      expect((app.prefs.helpContacts, node.link.helpContacts), (false, false));
    });

    testWidgets('a long account or file name never squeezes its row, and the names under You line up', (tester) async {
      const email = 'a.rather.long.address.for.a.person@example.com';
      await tester.runAsync(() async {
        await node.createIdentity('~Me~');
        await app.setBackupPassword('long enough');
      });
      for (final place in [
        BackupPlace.drive(email),
        BackupPlace(uri: 'content://x', name: 'A file with a very long name that goes on and on.skibo'),
      ]) {
        app.prefs.backupPlaces
          ..clear()
          ..add(place);
        await show(tester, SettingsScreen(app: app, key: ValueKey(place.uri)));
        final last = find.text(kVersion);
        await tester.scrollUntilVisible(last, 300, scrollable: find.byType(Scrollable).last);
        await tester.pumpAndSettle();
        final title = find.text('Storage and backup'), terms = find.text('Terms');
        // The test font is wide: a line for each of its three words, none of them broken.
        expect(tester.getSize(title).height, lessThanOrEqualTo(3 * tester.getSize(terms).height));
        expect(tester.getTopLeft(title).dx, tester.getTopLeft(terms).dx);
        expect(tester.getTopLeft(find.text('Skibo').last).dx, tester.getTopLeft(terms).dx);
        expect(find.textContaining(email), findsNothing);
        expect(find.text('Google Drive'), place.driveAccount == null ? findsNothing : findsOneWidget);

        await show(tester, BackupScreen(app: app, key: ValueKey('backup ${place.uri}')));
        await tester.scrollUntilVisible(find.text(place.title), 200, scrollable: find.byType(Scrollable).last);
        expect(find.text(email), place.driveAccount == null ? findsNothing : findsOneWidget);
        expect(find.text(place.title), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    });

    test('the letters in a picture leave out symbols', () {
      expect(['~Masud~', 'Rosa Vega', '~Ana~ (work)', 'Ben 🌸', '🌸', '', 'রোজা', '7 Up'].map(initialsOf), [
        'M',
        'RV',
        'AW',
        'B',
        '🌸',
        '?',
        'রো',
        '7U',
      ]);
    });

    testWidgets('an upgrade keeps the identity behind the current terms', (tester) async {
      await tester.runAsync(() => node.createIdentity('Me'));
      app.prefs.terms = 'older';
      final me = node.me!.id;
      await tester.pumpWidget(SkiboApp(app: app));
      await tester.pumpAndSettle();
      expect(find.text('Accept'), findsOneWidget);
      expect(find.byType(HomeScreen), findsNothing);
      expect(app.ready, isFalse);
      await tester.runAsync(() => app.acceptTerms(kTermsVersion));
      await tester.pumpAndSettle();
      expect(find.byType(HomeScreen), findsOneWidget);
      expect(node.me!.id, me);
      expect(app.ready, isTrue);
    });

    testWidgets('setup starts with the terms, and then asks for a Google account before anything else', (tester) async {
      await show(tester, OnboardingScreen(app: app));
      expect(find.text('Terms'), findsOneWidget);
      expect(find.text('Decline'), findsOneWidget);
      expect(find.text('Start'), findsNothing);
      await tester.runAsync(() async {
        await tester.tap(find.text('Accept'));
        await node.store.settle();
      });
      await tester.pumpAndSettle();
      expect(app.prefs.terms, kTermsVersion);
      expect(find.text('Continue with Google'), findsOneWidget);
      expect(find.text('Start'), findsNothing);
      expect(find.text('Continue without a backup'), findsNothing);
      // Accepted once, it is not asked again.
      await show(tester, OnboardingScreen(app: app));
      expect(find.text('Continue with Google'), findsOneWidget);
    });

    testWidgets('the call screen: name on top and nothing moves as the call connects', (tester) async {
      await tester.runAsync(() => node.createIdentity('Me'));
      final s = CallSession(rosa, 'c1', false, true, 'calling');
      await show(tester, CallScreen(app: app, s: s));
      Offset nameAt() => tester.getCenter(find.text('Rosa'));
      Offset photoAt() => tester.getCenter(find.byType(Avatar));
      final name = nameAt(), photo = photoAt();
      expect(name.dy, lessThan(photo.dy - 100), reason: 'the name comes first, then the picture');
      // Their phone is being reached; and then it rings there.
      expect((find.text('Calling…').evaluate().length, find.text('Ringing…').evaluate().length), (1, 0));
      s
        ..rings = true
        ..changed();
      await tester.pump();
      expect((find.text('Calling…').evaluate().length, find.text('Ringing…').evaluate().length), (0, 1));
      expect((nameAt(), photoAt()), (name, photo));

      s.kind = PathKind.ipv6;
      s.started = DateTime.now();
      s.set('active');
      await tester.pump();
      expect(find.text('Direct, IPv6'), findsOneWidget);
      expect(find.text('0:00'), findsOneWidget);
      expect(nameAt(), name);
      expect(photoAt(), photo);
      expect(tester.getTopLeft(find.text('Direct, IPv6')).dy, greaterThan(photo.dy + 68));
      // On the way to another network, the call goes on and says so.
      s
        ..reconnecting = true
        ..changed();
      await tester.pump();
      expect((find.text('Reconnecting…').evaluate().length, find.text('Direct, IPv6').evaluate().length), (1, 0));
      s
        ..reconnecting = false
        ..kind = PathKind.contact
        ..changed();
      node.links.set(rosa, LinkPhase.active, kind: PathKind.contact, via: sam);
      await tester.pump();
      expect(find.text('Through Sam'), findsOneWidget);
      expect(photoAt(), photo);
      // Each button carries its name for screen readers.
      final handle = tester.ensureSemantics();
      expect(
        tester.getSemantics(find.text('End')),
        matchesSemantics(label: 'End', isButton: true, hasTapAction: true, isFocusable: true, hasFocusAction: true),
      );
      handle.dispose();

      // Ringing: Decline and Accept at the two sides.
      await show(tester, CallScreen(app: app, s: CallSession(sam, 'c2', false, false, 'ringing')));
      final gap = tester.getCenter(find.text('Accept')).dx - tester.getCenter(find.text('Decline')).dx;
      expect(gap, greaterThan(200), reason: 'on a 400 wide screen (side by side in the middle, it was 150)');
      await show(tester, const SizedBox());
      expect(tester.takeException(), isNull);
    });

    testWidgets('a video call: my picture behind it while it rings, then small in a corner; tap swaps, drag moves', (
      tester,
    ) async {
      await tester.runAsync(() => node.createIdentity('Me'));
      final s = CallSession(rosa, 'v1', true, true, 'calling')
        ..local = FakeStream('mine', [FakeTrack('audio'), FakeTrack('video')]);
      await show(tester, CallScreen(app: app, s: s));
      Rect at(String which) => tester.getRect(find.byKey(ValueKey(which)));
      double dim() => tester
          .widget<AnimatedOpacity>(
            find.descendant(of: find.byKey(const ValueKey('dim')), matching: find.byType(AnimatedOpacity)),
          )
          .opacity;
      Future<void> wait(int ms) async {
        for (var i = 0; i < ms ~/ 50; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      // As a finger does: a frame between each move, and it follows at once.
      Future<void> drag(String which, Offset by) async {
        final finger = await tester.startGesture(at(which).center);
        for (var i = 0; i < 10; i++) {
          await finger.moveBy(by / 10);
          await tester.pump(const Duration(milliseconds: 16));
        }
        await finger.up();
        await tester.pump();
      }

      const screen = Rect.fromLTWH(0, 0, 400, 860);
      // The same size on every phone.
      const w = 130.0, h = 231.0, tile = Size(w, h);
      // To the hundredth of a pixel: the glide ends on a fraction.
      Matcher near(Object v) => predicate((Object? x) => '$x' == '$v', '$v');
      Matcher about(double v) => moreOrLessEquals(v, epsilon: 0.01);
      Size small(String which) => Size((at(which).width * 100).round() / 100, (at(which).height * 100).round() / 100);
      // The name: how big, how bold, and where.
      (double, FontWeight, double) name() {
        final style = tester.renderObject<RenderParagraph>(find.text('Rosa')).text.style!;
        return (style.fontSize!, style.fontWeight!, at('who').top);
      }

      double buttons() => tester
          .renderObject<RenderAnimatedOpacity>(
            find.descendant(of: find.byKey(const ValueKey('buttons')), matching: find.byType(AnimatedOpacity)),
          )
          .opacity
          .value;
      bool pressable() => !tester
          .widget<IgnorePointer>(
            find.descendant(of: find.byKey(const ValueKey('buttons')), matching: find.byType(IgnorePointer)).first,
          )
          .ignoring;
      // Calling: my own picture fills the screen, dimmed, with who I call over it.
      expect((at('mine'), dim()), (screen, 1.0));
      expect(find.byKey(const ValueKey('theirs')), findsNothing);
      expect(find.byType(Avatar), findsOneWidget);
      expect(name(), (30.0, FontWeight.w700, 64.0));
      // The name and the time in the theme's font, as the buttons are, and not underlined.
      final time = find.textContaining(RegExp(r'^(Calling…|\d+:\d\d)$'));
      void plain() {
        TextStyle style(Finder f) => tester.renderObject<RenderParagraph>(f).text.style!;
        final label = style(find.text('Mute'));
        for (final f in [find.text('Rosa'), time]) {
          expect((style(f).fontFamily, style(f).decoration), (label.fontFamily, label.decoration));
        }
      }

      plain();
      expect(find.text('End-to-end encrypted · Skibo'), findsOneWidget);
      // Answered: their video fills the screen, and mine glides to the bottom right.
      s
        ..remote = FakeStream('theirs', [FakeTrack('video')])
        ..started = DateTime.now()
        ..set('active');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 190));
      expect(at('mine').width, inExclusiveRange(w, 400), reason: 'on its way, not jumping');
      // The name shrinks and rises on its way to the top, in well under a second.
      expect(name().$1, inExclusiveRange(18, 30));
      expect(name().$3, inExclusiveRange(8, 64));
      await wait(500);
      // Just above the buttons, and clear of them.
      final over = at('buttons').top - 12;
      expect(at('mine'), Rect.fromLTWH(400 - w - 16, over - h, w, h));
      expect(w / h, moreOrLessEquals(9 / 16, epsilon: .001), reason: 'the camera’s shape: nothing is cut off');
      expect((at('theirs'), dim()), (screen, 0.0));
      expect(find.byType(Avatar), findsNothing);
      // Small, plain and at the very top, centred, with the time under it.
      expect(name(), (18.0, FontWeight.w400, 8.0));
      expect(tester.getCenter(find.text('Rosa')).dx, 200);
      plain();
      expect(tester.getCenter(time).dx, 200);
      expect(tester.getTopLeft(time).dy, lessThan(60));
      expect(find.text('End-to-end encrypted · Skibo'), findsNothing);
      // All of my picture shows: tall while the phone is upright, wide when it is turned.
      RTCVideoValue turned(int rotation, [double height = 720]) =>
          RTCVideoValue(width: 1280, height: height, rotation: rotation, renderVideo: true);
      s.localR.value = turned(270);
      await wait(500);
      expect(small('mine'), tile);
      s.localR.value = turned(0);
      await wait(500);
      expect(small('mine'), const Size(h, w));
      expect(at('mine').bottom, about(over));
      expect(at('mine').right, about(400 - 16));
      s.localR.value = turned(90, 960); // a 4:3 camera
      await wait(500);
      expect(small('mine'), const Size(w, 173.33));
      s.localR.value = turned(90);
      await wait(500);
      expect(at('mine'), near(Rect.fromLTWH(400 - w - 16, over - h, w, h)));
      // A tap on the picture fades the buttons out, and the small one moves down into their room.
      expect((buttons(), pressable()), (1.0, true));
      await tester.tapAt(const Offset(200, 300));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(buttons(), inExclusiveRange(0, 1), reason: 'fading, not jumping');
      expect(at('mine').bottom, inExclusiveRange(over, 852), reason: 'on its way down');
      await wait(400);
      expect((buttons(), pressable()), (0.0, false));
      expect(at('mine').left, 400 - w - 16);
      expect(at('mine').bottom, about(860 - 8));
      // Hidden, the place of Mute is only more picture: a tap there brings them back.
      await tester.tapAt(tester.getCenter(find.text('Mute')));
      await wait(500);
      expect((buttons(), pressable(), s.phase), (1.0, true, 'active'));
      expect(at('mine').bottom, about(over));
      // Untouched for 5 seconds, they go by themselves.
      await wait(4000);
      expect(buttons(), 1.0);
      await wait(1000);
      expect(buttons(), 0.0);
      expect(at('mine').bottom, about(852));
      // A touch on a button keeps them 5 seconds more.
      await tester.tapAt(const Offset(200, 300));
      await wait(3000);
      await tester.tap(find.text('Mute'));
      await wait(3000);
      expect(buttons(), 1.0);
      await wait(2500);
      expect(buttons(), 0.0);
      await tester.tapAt(const Offset(200, 300));
      await wait(500);
      // A tap on the small one swaps the two; another swaps them back.
      await tester.tapAt(at('mine').center);
      await wait(500);
      expect((at('mine'), small('theirs')), (screen, tile));
      await tester.tapAt(at('theirs').center);
      await wait(500);
      expect((at('theirs'), small('mine')), (screen, tile));
      // Dragged anywhere, it stays where it was put, also after a swap.
      final from = at('mine').topLeft;
      await drag('mine', const Offset(-200, -300));
      expect(at('mine').topLeft, near(from + const Offset(-200, -300)));
      await tester.tapAt(at('mine').center);
      await wait(500);
      expect(at('theirs').topLeft, near(from + const Offset(-200, -300)));
      // Far from the buttons, it stays put when they go.
      await tester.tapAt(const Offset(300, 120));
      await wait(500);
      expect(buttons(), 0.0);
      expect(at('theirs').topLeft, near(from + const Offset(-200, -300)));
      await tester.tapAt(const Offset(300, 120));
      await wait(500);
      // Pushed past the edges, it stays on the screen, and above the buttons.
      await drag('theirs', const Offset(-500, 900));
      expect(at('theirs').topLeft, near(Offset(8, over - h)));
      await tester.tapAt(const Offset(300, 120));
      await wait(500);
      expect(at('theirs').bottom, about(852));
      // Without the buttons it goes as low as the screen; when they come, it rises over them.
      await drag('theirs', const Offset(0, -400));
      await drag('theirs', const Offset(0, 600));
      expect(at('theirs').bottom, about(852));
      await tester.tapAt(const Offset(300, 120));
      await wait(500);
      expect(buttons(), 1.0);
      expect(at('theirs').bottom, about(over));
      // Their camera goes off: their photo is back, and mine stays small.
      s
        ..peerCamOff = true
        ..changed();
      await wait(500);
      expect(find.byKey(const ValueKey('theirs')), findsNothing);
      expect((small('mine'), find.byType(Avatar).evaluate().length), (tile, 1));

      // What there is to say stands under the time, with a little room, and moves nothing.
      final under = tester.getRect(time).bottom, called = tester.getRect(find.text('Rosa'));
      Rect note(String text) =>
          tester.getRect(find.ancestor(of: find.text(text), matching: find.byType(Container)).first);
      expect(note('Camera off').top - under, about(10));
      s
        ..peerCamOff = false
        ..reconnecting = true
        ..changed();
      await wait(500);
      expect(find.text('Camera off'), findsNothing);
      expect(note('Reconnecting…').top - under, about(10));
      expect(note('Reconnecting…').center.dx, 200);
      expect((tester.getRect(find.text('Rosa')), tester.getRect(time).bottom), (called, under));
      // The small one goes under the name, the time and that, and is still held there.
      for (final to in ['Rosa', 'Reconnecting…']) {
        await drag('mine', tester.getCenter(find.text(to)) - at('mine').center);
        expect(at('mine').overlaps(tester.getRect(find.text(to))), isTrue);
        final layers = tester.widget<Stack>(
          find.ancestor(of: find.byKey(const ValueKey('who')), matching: find.byType(Stack)).first,
        );
        final keys = [for (final l in layers.children) l.key];
        expect(keys.last, const ValueKey('who'));
        expect(keys.indexOf(const ValueKey('mine')), greaterThan(keys.indexOf(const ValueKey('buttons'))));
      }
      final held = at('mine');
      final finger = await tester.startGesture(tester.getCenter(find.text('Reconnecting…')));
      await finger.moveBy(const Offset(0, 150));
      await tester.pump();
      await finger.up();
      await tester.pump();
      expect(at('mine').top, greaterThan(held.top + 100));

      // On a phone on its side there is less room: the small one still clears the buttons.
      s
        ..reconnecting = false
        ..changed();
      tester.view.physicalSize = const Size(2150, 900);
      await wait(500);
      expect(at('mine').bottom, lessThanOrEqualTo(at('buttons').top));
      expect(at('mine').width / at('mine').height, moreOrLessEquals(w / h, epsilon: .01));
      tester.view.physicalSize = const Size(1000, 2150);
      await wait(500);

      // Ringing here, with my camera on already: the same backdrop behind Decline and Accept.
      final ringing = CallSession(sam, 'v2', true, false, 'ringing')
        ..preview = FakeStream('preview', [FakeTrack('audio'), FakeTrack('video')]);
      await show(tester, CallScreen(app: app, s: ringing));
      expect((at('mine'), dim()), (screen, 1.0));
      expect((find.text('Accept').evaluate().length, find.text('Decline').evaluate().length), (1, 1));
      // A voice call keeps its plain backdrop.
      await show(tester, CallScreen(app: app, s: CallSession(sam, 'v3', false, false, 'ringing')));
      expect((find.byKey(const ValueKey('mine')).evaluate().length, dim()), (0, 0.0));
      await show(tester, const SizedBox());
      expect(tester.takeException(), isNull);
    });

    testWidgets('a profile photo is cropped to what shows inside the circle', (tester) async {
      // 200 × 100: red on the left half, blue on the right.
      final photo = (await tester.runAsync(() {
        final r = ui.PictureRecorder();
        ui.Canvas(r)
          ..drawRect(const Rect.fromLTWH(0, 0, 100, 100), Paint()..color = const Color(0xFFFF0000))
          ..drawRect(const Rect.fromLTWH(100, 0, 100, 100), Paint()..color = const Color(0xFF0000FF));
        return r.endRecording().toImage(200, 100);
      }))!;
      Uint8List? got;
      await show(
        tester,
        Builder(
          builder: (context) => GestureDetector(
            onTap: () async =>
                got = await Navigator.of(context)
                    .push<Uint8List>(PageRouteBuilder(pageBuilder: (_, _, _) => CropScreen(image: photo, size: 64))),
            child: const Text('open'),
          ),
        ),
      );

      Future<List<String>> crop({Offset drag = Offset.zero}) async {
        got = null;
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        expect(find.text('Move and zoom'), findsOneWidget);
        if (drag != Offset.zero) {
          await tester.drag(find.byType(CropScreen), drag);
          await tester.pump();
        }
        await tester.runAsync(() async {
          await tester.tap(find.text('Done'));
          for (var i = 0; i < 100 && got == null; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        });
        await tester.pumpAndSettle();
        // The colour on the left and on the right of the result.
        return (await tester.runAsync(() async {
          final image = (await (await ui.instantiateImageCodec(got!)).getNextFrame()).image;
          expect((image.width, image.height), (64, 64));
          final px = (await image.toByteData())!;
          String at(int x) => px.getUint8((32 * 64 + x) * 4) > 200 ? 'red' : 'blue';
          return [at(8), at(56)];
        }))!;
      }

      // At first the photo fills the circle, centred: half red, half blue.
      expect(await crop(), ['red', 'blue']);
      // Pushed to the right as far as it goes: the red half fills the circle.
      expect(await crop(drag: const Offset(600, 0)), ['red', 'red']);
      // Cancel leaves no photo.
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(got, isNull);
      expect(tester.takeException(), isNull);
    });

    test('You shows the version in pubspec.yaml', () {
      expect(File('pubspec.yaml').readAsStringSync(), contains('\nversion: $kVersion+'));
      expect(kVersion, '1.4.1');
    });

    testWidgets('a chat has the birds behind it, in both looks', (tester) async {
      await tester.runAsync(() => node.createIdentity('Me'));
      for (final look in kLooks) {
        await show(
          tester,
          ChatScreen(app: app, cid: rosa),
          look: look.id,
        );
        expect(find.byType(ChatBackdrop), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('choosing Clear sky under You changes the look', (tester) async {
      await tester.runAsync(() => node.createIdentity('Me'));
      await show(tester, HomeScreen(app: app));
      await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text('You')));
      await tester.pumpAndSettle(); // the tab slides in
      await tester.scrollUntilVisible(find.text('Clear sky'), 200, scrollable: find.byType(Scrollable).last);
      await tester.ensureVisible(find.text('Clear sky'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Clear sky'));
      await tester.pump();
      expect(app.prefs.theme, Prefs.clearSky);
      await tester.tap(find.text('Midnight'));
      await tester.pump();
      expect(app.prefs.theme, Prefs.midnight);
    });
  });

  test('the logo is drawn from its SVG paths, inside each box', () {
    for (final a in [skiboSymbol, skiboWordmark, skiboHorizontal]) {
      final box = Rect.fromLTWH(a.left, a.top, a.width, a.height).inflate(a.height * 0.01);
      for (final d in [a.main, a.dot]) {
        final r = svgPath(d).getBounds();
        expect(r.isEmpty, isFalse);
        expect(box.contains(r.topLeft) && box.contains(r.bottomRight), isTrue, reason: '$r in $box');
      }
    }
  });

  group('Google Drive mailbox', () {
    late _Drive drive;
    late Map<String, String> answer; // what Google says
    setUp(() async {
      answer = {'token': 't1'};
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        return c.method == 'driveToken' ? answer : null;
      });
      app = AppState.running(node, rtc, drive: (a) => drive = _Drive(a));
    });

    Map asked(int i) => named('driveToken')[i].arguments as Map;

    test('turned on: Google asks the user, all is tried once, then mail may wait there', () async {
      expect(node.links.driveOn, isFalse, reason: 'contacts’ files are read, nothing of mine lies there');
      expect(await app.turnOnMailbox(), isNull);
      expect(asked(0), {'account': null, 'bad': null, 'ask': true, 'both': true});
      expect(named('driveToken'), hasLength(1), reason: 'that token is good for an hour');
      expect(drive.done, ['account', 'check'], reason: 'sign-in must not remove waiting mail');
      expect((node.links.driveOn, app.prefs.mailbox, app.prefs.mailboxAccount), (true, true, 'me@example.com'));
      final saved = Prefs.fromJson(app.prefs.toJson());
      expect((saved.mailbox, saved.mailboxAccount, saved.mailboxLeft), (true, 'me@example.com', false));
      // The backup goes to the same account from now on.
      expect((saved.google, saved.backupPlaces.single.driveAccount), ('me@example.com', 'me@example.com'));
      // Google no longer takes the token: a new one, without asking the user.
      answer = {'token': 't2'};
      expect(await app.mailboxToken(bad: 't1'), 't2');
      expect(asked(1), {'account': 'me@example.com', 'bad': 't1', 'ask': false});
      expect(await app.mailboxToken(bad: 't1'), 't2', reason: 'someone else already got the new one');
      expect(named('driveToken'), hasLength(2));
    });

    test('whatever goes wrong is said in words, and it stays off', () async {
      for (final (error, words) in [
        ('cancelled', ''),
        ('unregistered', 'Android OAuth client'),
        ('denied', 'Allow access'),
        ('missing', 'Google Play services'),
        ('offline', 'can’t be reached'),
        ('failed', 'Google said no (8/123)'),
      ]) {
        answer = {'error': error, if (error == 'failed') 'code': '8/123'};
        final why = await app.turnOnMailbox();
        words.isEmpty ? expect(why, '') : expect(why, contains(words));
        expect((app.prefs.mailbox, node.links.driveOn, app.mailboxBusy), (true, false, false), reason: error);
      }
      answer = {'token': 't1'};
      for (final (trouble, words) in [
        (DriveTrouble.full, 'Drive is full'),
        (DriveTrouble.sharing, 'Try another account'),
        (DriveTrouble.setup, 'Google Drive API'),
        (DriveTrouble.unreachable, 'can’t be reached'),
      ]) {
        drive.trouble = trouble;
        expect(await app.turnOnMailbox(), contains(words));
        expect((app.prefs.mailbox, node.links.driveOn), (true, false), reason: '$trouble');
      }
    });

    test('a failed probe does not store an unverified account or delete old mail', () async {
      app.prefs.mailbox = false;
      drive.checkTrouble = DriveTrouble.sharing;
      expect(await app.turnOnMailbox(), contains('share files'));
      expect(drive.done, ['account']);
      expect(app.prefs.mailboxAccount, isEmpty);
      expect(node.links.driveOn, isFalse);
      expect(app.mailboxSetupError, isNotNull);
      expect(app.mailboxBusy, isFalse);
      drive.checkTrouble = null;
      drive.accountName = 'second@example.com';
      answer = {'token': 't2'};
      expect(await app.turnOnMailbox(), isNull);
      expect(asked(1)['account'], isNull);
      expect(drive.done, ['account', 'account', 'check']);
      expect(app.mailboxSetupError, isNull);
      expect(node.links.driveOn, isTrue);
      expect(Prefs.fromJson(await node.store.readDoc('settings')).mailboxAccount, 'second@example.com');
    });

    test('a missing account cannot produce a success that vanishes after restart', () async {
      drive.accountName = null;
      expect(await app.turnOnMailbox(), contains('Choose your Google account'));
      expect(app.prefs.mailboxAccount, isEmpty);
      expect(node.links.driveOn, isFalse);
      expect(drive.done, ['account']);
    });

    test('code 8 without a registration reason remains a generic error and permits retry', () async {
      answer = {'error': 'failed', 'code': '8', 'package': 'app.skibo.messenger', 'sha1': '90:15'};
      expect(await app.turnOnMailbox(), contains('code 8'));
      expect(app.mailboxRegistration?.package, 'app.skibo.messenger');
      expect(app.mailboxRegistration?.sha1, '90:15');
      expect(node.links.driveOn, isFalse);
      expect(drive.done, isEmpty);
      answer = {'token': 'fresh'};
      expect(await app.turnOnMailbox(), isNull);
      expect(app.mailboxRegistration, isNull);
      expect(app.mailboxSetupError, isNull);
      expect(node.links.driveOn, isTrue);
    });

    testWidgets('a rejected Android client shows the actual installed package and certificate', (tester) async {
      await tester.runAsync(() => node.createIdentity('Me'));
      answer = {'error': 'unregistered', 'code': '8', 'package': 'app.skibo.messenger', 'sha1': '90:15:60:A9'};
      await tester.pumpWidget(MaterialApp(home: SettingsScreen(app: app)));
      final connect = find.widgetWithText(SwitchListTile, 'Google Drive mailbox');
      await tester.scrollUntilVisible(connect, 200, scrollable: find.byType(Scrollable).last);
      await Scrollable.ensureVisible(tester.element(connect), alignment: .5);
      await tester.pumpAndSettle();
      await tester.tap(connect);
      await tester.pumpAndSettle();
      expect(find.text('Google Drive setup'), findsOneWidget);
      expect(find.text('app.skibo.messenger', findRichText: true), findsOneWidget);
      expect(find.text('90:15:60:A9', findRichText: true), findsOneWidget);
      expect(find.text('The mailbox is ready'), findsNothing);
      expect(node.links.driveOn, isFalse);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Android OAuth client'), findsOneWidget);
    });

    test('it always goes to the account with the backup, and sets itself up without a question', () async {
      app.prefs
        ..google = 'me@example.com'
        ..backupPlaces.add(BackupPlace.drive('me@example.com'));
      await app.alignGoogle();
      expect(asked(0), {'account': 'me@example.com', 'bad': null, 'ask': false});
      expect((app.prefs.mailboxAccount, node.links.driveOn), ('me@example.com', true));
      await app.alignGoogle();
      expect(drive.done, ['account', 'check'], reason: 'nothing is left to do');

      // Google can't be reached: it tries again later, and complains to nobody.
      app.prefs.mailboxAccount = '';
      answer = {'error': 'offline'};
      await app.alignGoogle();
      expect((app.mailboxSetupError, app.prefs.mailbox), (null, true));
      // The box for it was left empty on Google's screen: the switch says so.
      answer = {'error': 'ask'};
      await app.alignGoogle();
      expect(app.mailboxSetupError, contains('needs your permission'));

      // Switched off, it stays off.
      app.prefs.mailbox = false;
      calls.clear();
      await app.alignGoogle();
      expect(named('driveToken'), isEmpty);
    });

    test('turned off: the files go, later if there is no network now; the backup keeps the account', () async {
      await app.turnOnMailbox();
      drive.done.clear();
      drive.trouble = DriveTrouble.unreachable;
      await app.turnOffMailbox();
      expect((app.prefs.mailbox, app.prefs.mailboxLeft, node.links.driveOn), (false, true, false));
      drive.trouble = null;
      await app.tidyMailbox();
      expect(drive.done, ['clear']);
      expect((app.prefs.mailboxLeft, app.prefs.mailboxAccount), (false, ''));
      expect(named('driveRevoke'), isEmpty);
      expect(app.drivePlace?.driveAccount, 'me@example.com');
      await app.tidyMailbox();
      expect(drive.done, ['clear'], reason: 'nothing is left to do');
    });

    testWidgets('the switch: on, the account, permission needed again, off', (tester) async {
      await tester.runAsync(() => node.createIdentity('Me'));
      tester.view.physicalSize = const Size(1000, 2150);
      tester.view.devicePixelRatio = 2.5;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(home: SettingsScreen(app: app)));
      final box = find.widgetWithText(SwitchListTile, 'Google Drive mailbox');
      await tester.scrollUntilVisible(box, 200, scrollable: find.byType(Scrollable).last);
      await Scrollable.ensureVisible(tester.element(box), alignment: 0.5);
      await tester.pumpAndSettle();
      Future<void> flip() async {
        await tester.runAsync(() async {
          await tester.tap(box);
          await settle(50);
          for (var i = 0; i < 200 && app.mailboxBusy; i++) {
            await settle(25);
          }
        });
        await tester.pumpAndSettle();
      }

      bool on() => tester.widget<SwitchListTile>(box).value;
      expect(on(), isFalse, reason: 'there is no Google account yet');
      expect(find.text('Connect Google Drive'), findsNothing);
      expect(find.text('Hold messages until your contacts are online'), findsOneWidget);
      expect(find.text('Pass on their encrypted messages and calls over Wi-Fi'), findsOneWidget);
      await flip();
      expect(on(), isTrue);
      expect(find.text('The mailbox is ready'), findsOneWidget);

      // Google stops taking the token, and wants the user to say yes again.
      app.mailboxTold(DriveTrouble.signIn);
      await tester.pumpAndSettle();
      expect(on(), isFalse);
      expect(find.text('Needs your permission again'), findsOneWidget);
      drive.done.clear();
      await flip();
      expect(on(), isTrue);
      expect(named('driveToken').last.arguments, {'account': 'me@example.com', 'bad': null, 'ask': true, 'both': true});
      expect(drive.done, ['check'], reason: 'the files contacts know of stay');

      app.mailboxTold(DriveTrouble.unreachable); // passes by itself
      await tester.pumpAndSettle();
      expect(on(), isTrue);
      await flip();
      expect(on(), isFalse);
      expect(app.prefs.mailbox, isFalse);
      expect(drive.done, ['check', 'clear']);
      expect(tester.takeException(), isNull);
    });
  });

  group('backup', () {
    test('the next sync targets 03:00 local time across day, year and short month boundaries', () {
      expect(nextBackupTime(DateTime(2026, 12, 31, 2, 59), Prefs.daily), DateTime(2026, 12, 31, 3));
      expect(nextBackupTime(DateTime(2026, 12, 31, 3), Prefs.daily), DateTime(2027, 1, 1, 3));
      expect(nextBackupTime(DateTime(2026, 12, 31, 23), Prefs.weekly), DateTime(2027, 1, 7, 3));
      expect(nextBackupTime(DateTime(2026, 1, 31, 19), Prefs.monthly), DateTime(2026, 2, 28, 3));
      expect(nextBackupTime(DateTime(2028, 1, 31, 3), Prefs.monthly), DateTime(2028, 2, 29, 3));
      expect(nextBackupTime(DateTime(2026, 3, 7, 23), Prefs.daily), DateTime(2026, 3, 8, 3));
    });

    // Android's side: the place chosen on the "save to" screen, what was
    // written where, whether the phone is on Wi-Fi.
    var wifi = false, connected = true;
    void Function()? afterRead;
    final writeErrors = <String, String>{};
    var pick = <String, Object?>{};
    final written = <String, List<Uint8List>>{};
    Map<String, Object?> drive([String uri = 'content://drive/a']) => {
      'uri': uri,
      'place': 'Google Drive',
      'kind': 'other',
    };
    const card = {'uri': 'content://card/backup', 'place': 'Memory card', 'kind': 'card'};
    const downloads = {'uri': 'content://downloads/backup', 'place': 'Downloads', 'kind': 'phone'};
    int count(String uri) => written[uri]?.length ?? 0;

    setUp(() async {
      await node.createIdentity('Me');
      wifi = false;
      connected = true;
      afterRead = null;
      writeErrors.clear();
      written.clear();
      pick = drive();
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        switch (c.method) {
          case 'status':
            return {'notifications': true};
          case 'backupConnect':
          case 'backupCreate':
            return pick;
          case 'phoneState':
            return {'wifi': wifi, 'connected': connected};
          case 'backupRead':
            final copy = File('${node.store.dir.path}/read.stage');
            await copy.writeAsBytes(written[c.arguments]?.last ?? const <int>[]);
            afterRead?.call();
            return copy.path;
          case 'backupStage':
            return (await File('${node.store.dir.path}/backup.stage').create()).path;
          case 'backupWrite':
            final a = c.arguments as Map;
            final error = writeErrors[a['uri']];
            if (error == null) {
              final bytes = a['path'] == null ? a['data'] as Uint8List : await File(a['path'] as String).readAsBytes();
              (written[a['uri'] as String] ??= []).add(bytes);
            }
            return error;
        }
        return null;
      });
    });

    test('nothing goes into a file until a password and a place are set', () async {
      expect((app.backupOn, app.backupPasswordSet), (false, false));
      await app.setBackupPassword('long enough');
      expect((app.backupOn, app.backupPasswordSet), (false, true));
      wifi = true;
      await app.autoBackup();
      expect(await app.backupNow(), isFalse);
      expect(named('backupWrite'), isEmpty);
    });

    test('Wi-Fi-only attachment backups wait without overwriting the last complete copy', () async {
      await app.setBackupPassword('long enough');
      final place = (await app.addBackupPlace()).place!;
      await app.setMediaBackup(MediaBackup.wifi);
      expect(await app.backupNow(), isFalse);
      expect(count(place.uri), 0);
      wifi = app.onWifi = true;
      expect(await app.backupNow(), isTrue);
      expect(count(place.uri), 1);
      expect(String.fromCharCodes(written[place.uri]!.single.take(13)), 'SKIBO-MEDIA-2');
      expect(await File('${node.store.dir.path}/backup.stage').exists(), isFalse);
      wifi = app.onWifi = false;
      expect(await app.backupNow(), isFalse);
      expect(count(place.uri), 1);
      await app.setMediaBackup(MediaBackup.any);
      expect(await app.backupNow(), isTrue);
      expect(count(place.uri), 2);
      await app.setMediaBackup(MediaBackup.off);
      expect(await app.backupNow(), isTrue);
      expect(isBackup(written[place.uri]!.last), isTrue);
    });

    test('manual and scheduled sync merge both ways and purge a deleted message from both files', () async {
      await app.setBackupPassword('first password');
      final drivePlace = (await app.addBackupPlace()).place!;
      pick = card;
      final sd = (await app.addBackupPlace()).place!;
      wifi = app.onWifi = true;
      node.wrote(rosa, 'remove this');
      node.wrote(rosa, 'recover this');
      node.wrote(rosa, 'discard');
      final all = await node.messages(rosa);
      // Committing a deletion writes the current chat and contact index.
      await node.deleteMessage(rosa, all.last, everyone: false);
      expect(await app.backupNow(), isTrue);
      await node.deleteMessage(rosa, all.first, everyone: false);
      all.clear();
      node.wrote(rosa, 'new here');
      drivePlace.last = sd.last = 1;
      await app.autoBackup();
      expect(all.map((m) => m.text), containsAll(['recover this', 'new here']));
      expect(all, hasLength(2));
      for (final place in [drivePlace, sd]) {
        final decoded = await openBackup(written[place.uri]!.last, 'first password');
        expect(jsonEncode(decoded), isNot(contains('remove this')));
        expect(node.archivedMessages(decoded, rosa), hasLength(2));
      }
      await app.setBackupPassword('new password');
      writeErrors[drivePlace.uri] = Prefs.failed;
      expect(await app.backupNow(), isFalse);
      writeErrors.clear();
      expect(await app.backupNow(), isTrue);
      for (final place in [drivePlace, sd]) {
        final copy = await openBackup(written[place.uri]!.last, 'new password');
        expect(node.archivedMessages(copy, rosa), hasLength(2));
      }
    });

    test('a reconnected backup uses its own password once and then the active backup key', () async {
      await app.setBackupPassword('old password');
      final place = (await app.addBackupPlace()).place!;
      expect(await app.backupNow(), isTrue);
      await app.removeBackupPlace(place.uri);
      await app.setBackupPassword('new password');
      await app.addBackupPlace(existing: true);
      expect(await app.backupNow(), isFalse);
      expect(count(place.uri), 1);
      expect(
        await app.backupNow(
          unlock: (p, source) async {
            expect(p.uri, place.uri);
            return backupKeyForFile(source.metadata, 'old password');
          },
        ),
        isTrue,
      );
      expect(await app.backupNow(), isTrue);
      expect(count(place.uri), 3);
      await openBackup(written[place.uri]!.last, 'new password');
    });

    test('malformed, empty and foreign backups are left untouched, including on reconnect', () async {
      await app.setBackupPassword('long enough');
      final place = (await app.addBackupPlace()).place!;
      expect(await app.backupNow(), isTrue);
      final good = written[place.uri]!.single;
      final key = BackupKey.fromJson(jsonDecode((await node.vault.read('backup_key'))!));
      final foreign = await sealBackup({
        ...await node.exportArchive(),
        'identity': jsonEncode((await Identity.create('Someone else')).toJson()),
      }, key);
      for (final invalid in [
        Uint8List(0),
        Uint8List.fromList([1, 2, 3]),
        foreign,
      ]) {
        written[place.uri] = [invalid];
        expect(await app.backupNow(), isFalse);
        expect(written[place.uri]!.single, same(invalid));
      }
      await app.removeBackupPlace(place.uri);
      await app.addBackupPlace(existing: true);
      written[place.uri] = [Uint8List(0)];
      expect(await app.backupNow(), isFalse);
      expect(count(place.uri), 1);
      written[place.uri] = [good];
      expect(await app.backupNow(), isTrue);
      expect(count(place.uri), 2);
    });

    test('a failed platform channel never records a successful backup', () async {
      await app.setBackupPassword('long enough');
      final place = (await app.addBackupPlace()).place!;
      for (final error in [PlatformException(code: 'io'), MissingPluginException()]) {
        messenger.setMockMethodCallHandler(_channel, (c) async => throw error);
        expect(await app.backupNow(), isFalse);
        expect((place.last, place.error), (0, Prefs.failed));
      }
    });

    test('a place on this phone is no backup: refused, and its empty file removed', () async {
      await app.setBackupPassword('long enough');
      pick = downloads;
      final r = await app.addBackupPlace();
      expect((r.place, r.onPhone), (null, true));
      expect(named('backupDiscard').single.arguments, 'content://downloads/backup');
      expect(app.prefs.backupPlaces, isEmpty);
    });

    test('a place gets everything as soon as it is connected, sealed with the password', () async {
      await app.setBackupPassword('long enough');
      final r = await app.addBackupPlace();
      expect((r.place!.name, r.place!.card, r.onPhone, app.backupOn), ('Google Drive', false, false, true));
      // Connecting is asking: no waiting for Wi-Fi or the day.
      expect(await app.backupNow(only: r.place!.uri), isTrue);
      expect((count('content://drive/a'), r.place!.last > 0), (1, true));
      final archive = await openBackup(written['content://drive/a']!.single, 'long enough');
      expect((archive['docs'] as Map).containsKey('settings'), isTrue);
      await expectLater(openBackup(written['content://drive/a']!.single, 'wrong guess'), throwsA(isA<BackupError>()));
    });

    test('a missed 3 AM backup runs once after the first allowed connection', () async {
      await app.setBackupPassword('long enough');
      final place = (await app.addBackupPlace()).place!;
      expect(await app.backupNow(), isTrue);
      place.last = DateTime.now().subtract(const Duration(days: 2)).millisecondsSinceEpoch;
      wifi = true;
      connected = false;
      await app.autoBackup();
      expect(count(place.uri), 1);
      wifi = false;
      connected = true;
      await app.autoBackup(reconnected: true);
      expect(count(place.uri), 1);
      wifi = true;
      await Future.wait([app.autoBackup(), app.autoBackup(reconnected: true), app.autoBackup()]);
      await app.autoBackup(reconnected: true);
      expect(count(place.uri), 2);
    });

    test('a scheduled backup that loses Wi-Fi while reading waits for Wi-Fi to return', () async {
      await app.setBackupPassword('long enough');
      final place = (await app.addBackupPlace()).place!;
      wifi = true;
      afterRead = () => wifi = false;
      await app.autoBackup();
      expect(count(place.uri), 0);
      expect(place.last, 0);
      afterRead = null;
      wifi = true;
      await app.autoBackup(reconnected: true);
      expect(count(place.uri), 1);
    });

    test('reconnecting retries a failed automatic backup even before the hourly retry', () async {
      await app.setBackupPassword('long enough');
      final place = (await app.addBackupPlace()).place!;
      app.prefs.backupWifiOnly = false;
      writeErrors[place.uri] = 'failed';
      await app.autoBackup();
      expect(place.error, 'failed');
      writeErrors.clear();
      await app.autoBackup();
      expect(count(place.uri), 0);
      await app.autoBackup(reconnected: true);
      expect(count(place.uri), 1);
    });

    test('several places, each when due; Wi-Fi only holds back all but a memory card', () async {
      await app.setBackupPassword('long enough');
      await app.addBackupPlace();
      pick = card;
      final sd = (await app.addBackupPlace()).place!;
      expect((sd.name, sd.card), ('Memory card', true));
      expect(app.prefs.backupPlaces.map((p) => p.name), ['Google Drive', 'Memory card']);

      await app.autoBackup(); // on mobile data: only the card
      expect((count('content://drive/a'), count('content://card/backup')), (0, 1));
      wifi = true;
      await app.autoBackup();
      expect((count('content://drive/a'), count('content://card/backup')), (1, 1));
      await app.autoBackup(); // the same day: nothing more
      expect((count('content://drive/a'), count('content://card/backup')), (1, 1));

      // A day later on mobile data, once it is allowed.
      for (final p in app.prefs.backupPlaces) {
        p.last -= const Duration(hours: 25).inMilliseconds;
      }
      wifi = false;
      await app.setBackupWifiOnly(false);
      await settle(50);
      expect((count('content://drive/a'), count('content://card/backup')), (2, 2));
    });

    test('how often: weekly waits a week, and "only when I tap" never goes by itself', () async {
      wifi = true;
      await app.setBackupPassword('long enough');
      final p = (await app.addBackupPlace()).place!;
      await app.setBackupEvery(Prefs.weekly);
      await settle(50);
      expect(count(p.uri), 1);
      p.last -= const Duration(days: 3).inMilliseconds;
      await app.autoBackup();
      expect(count(p.uri), 1);
      p.last -= const Duration(days: 5).inMilliseconds;
      await app.autoBackup();
      expect(count(p.uri), 2);

      await app.setBackupEvery(Prefs.manual);
      p.last = 0;
      await app.autoBackup();
      expect(count(p.uri), 2);
      expect(await app.backupNow(), isTrue);
      expect(count(p.uri), 3);
    });

    test('Drive in two accounts is told apart; the same file twice is one place', () async {
      await app.setBackupPassword('long enough');
      await app.addBackupPlace();
      pick = drive('content://drive/b');
      await app.addBackupPlace();
      pick = drive('content://drive/b');
      final again = (await app.addBackupPlace()).place!;
      expect(again.name, 'Google Drive 2');
      expect(app.prefs.backupPlaces.map((p) => p.name), ['Google Drive', 'Google Drive 2']);
    });

    test('a place that is gone says so, and can be removed', () async {
      wifi = true;
      await app.setBackupPassword('long enough');
      await app.addBackupPlace();
      pick = card;
      await app.addBackupPlace();
      writeErrors['content://drive/a'] = 'gone';
      expect(await app.backupNow(), isFalse);
      final [d, c] = app.prefs.backupPlaces;
      expect((d.error, d.last, c.error, c.last > 0, app.backupProblem), (Prefs.gone, 0, '', true, true));

      await app.removeBackupPlace(d.uri);
      expect(named('backupForget').single.arguments, 'content://drive/a');
      expect((app.prefs.backupPlaces.length, app.backupProblem), (1, false));

      await app.removeBackupPlace(c.uri);
      expect((app.backupOn, app.prefs.backupPlaces.length), (false, 0));
      expect(named('backupForget').last.arguments, 'content://card/backup');
    });

    test('settings survive a restart, and 1.0.0 settings carry on', () {
      final p = Prefs.fromJson(
        (Prefs()
              ..ringtone = Prefs.phone
              ..backupPlaces.add(BackupPlace(uri: 'content://x', name: 'OneDrive', last: 42, error: Prefs.failed))
              ..backupPlaces.add(BackupPlace(uri: 'content://sd', name: 'Memory card', card: true))
              ..backupWifiOnly = false
              ..backupEvery = Prefs.monthly
              ..backupAsked = true)
            .toJson(),
      );
      expect((p.ringtone, p.backupWifiOnly, p.backupEvery, p.backupAsked), (Prefs.phone, false, Prefs.monthly, true));
      expect(
        [for (final b in p.backupPlaces) (b.uri, b.name, b.card, b.last, b.error)],
        [('content://x', 'OneDrive', false, 42, Prefs.failed), ('content://sd', 'Memory card', true, 0, '')],
      );
      final fresh = Prefs.fromJson(null);
      expect(
        (fresh.ringtone, fresh.backupWifiOnly, fresh.backupEvery, fresh.backupPlaces.length),
        (Prefs.skibo, true, Prefs.daily, 0),
      );

      // 1.0.0 kept one place. Drive and a memory card carry on; a folder on
      // the phone itself was no backup and is left out.
      Prefs old(String place, bool local) =>
          Prefs.fromJson({'bkUri': 'content://old', 'bkPlace': place, 'bkLocal': local, 'bkLast': 7, 'bkWifi': false});
      expect(
        [for (final b in old('Google Drive', false).backupPlaces) (b.name, b.card, b.last)],
        [('Google Drive', false, 7)],
      );
      expect([for (final b in old('Memory card', true).backupPlaces) (b.name, b.card)], [('Memory card', true)]);
      expect(old('Downloads', true).backupPlaces, isEmpty);
      expect(old('Downloads', true).backupWifiOnly, isFalse);
    });

    testWidgets('the page: the Google account needs no password, a file somewhere else does', (tester) async {
      Future<void> see(Finder what) async {
        await tester.scrollUntilVisible(what, 200, scrollable: find.byType(Scrollable).first);
        await tester.pumpAndSettle();
      }

      await tester.pumpWidget(MaterialApp(home: BackupScreen(app: app)));
      await tester.pump();
      expect(find.text('Saved on this phone'), findsOneWidget);
      expect(find.text('Connect your Google account'), findsOneWidget);
      expect(find.text('Sync now'), findsNothing);

      app.prefs.backupPlaces.add(BackupPlace.drive('me@example.com'));
      await tester.pumpWidget(
        MaterialApp(
          home: BackupScreen(key: UniqueKey(), app: app),
        ),
      );
      await tester.pump();
      expect(find.text('me@example.com'), findsOneWidget);
      expect(find.text('No backup yet'), findsOneWidget);
      await see(find.text('Sync now'));
      await see(find.text('Back up attachments'));
      expect(find.text('Daily'), findsOneWidget);
      expect(find.textContaining('3 AM local time'), findsOneWidget);
      expect(find.text('Wi-Fi only'), findsOneWidget);
      await see(find.text('Add a backup file'));
      expect(find.text('Password'), findsNothing);
      expect(find.text('Turn off backup'), findsNothing);

      await tester.tap(find.text('Add a backup file'));
      await tester.pumpAndSettle();
      expect(find.text('Google Drive'), findsNothing, reason: 'there is only the one account');
      expect(find.text('No memory card in this phone.'), findsOneWidget);
      await tester.tap(find.text('Another app'));
      await tester.pumpAndSettle();
      expect(find.text('Backup password'), findsOneWidget);
      expect(app.prefs.backupPlaces, hasLength(1));
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(named('backupCreate'), isEmpty);
    });

    test('when the last backup was, and how much is stored, in words', () {
      expect(whenText(DateTime(2026, 5, 4, 9, 7).millisecondsSinceEpoch, now: DateTime(2026, 5, 4, 20)), 'today 09:07');
      expect(whenText(DateTime(2026, 5, 3, 23).millisecondsSinceEpoch, now: DateTime(2026, 5, 4, 1)), 'yesterday');
      expect(whenText(DateTime(2026, 5, 1).millisecondsSinceEpoch, now: DateTime(2026, 5, 4)), '3 days ago');
      expect([sizeText(1291), sizeText(2400000), sizeText(3100000000)], ['2 KB', '2.4 MB', '3.1 GB']);
    });
  });

  group('one Google account', () {
    late _Google google;
    late _Drive drive;
    var allowed = <String, bool>{};
    var grants = true, background = true;
    const mine = 'me@example.com', other = 'other@example.com';

    /// Skibo as on a phone where it was just installed.
    Future<void> install() async {
      node = _Node();
      await node.store.open(node.vault);
      rtc = _Rtc(node);
      app = AppState.running(node, rtc, drive: (a) => drive = _Drive(a))
        ..prefs.terms = kTermsVersion
        ..backupDrive = google.open
        ..mailboxIn = (account) => drive;
      go(AppLifecycleState.resumed);
    }

    setUp(() async {
      google = _Google();
      allowed = {'notifications': true};
      grants = background = true;
      var n = 0;
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        return switch (c.method) {
          'status' => allowed,
          'requestBattery' => (allowed = {...allowed, 'battery': background})['battery'],
          'requestNotifications' => (allowed = {...allowed, 'notifications': grants})['notifications'],
          'driveToken' => {'token': 't1'},
          'backupStage' => (await File('${node.store.dir.path}/stage${n++}').create()).path,
          'phoneState' => {'wifi': false, 'connected': true},
          _ => null,
        };
      });
      await install();
    });

    /// The first backup and the mailbox are through, however long they take.
    Future<void> started() async {
      bool done() {
        final place = app.drivePlace!, tried = place.last > 0 || place.error.isNotEmpty;
        return tried && !app.backingUp && app.prefs.mailboxAccount.isNotEmpty && !app.mailboxBusy;
      }

      for (var i = 0; i < 200 && !done(); i++) {
        await settle(25);
      }
      expect(done(), isTrue);
    }

    /// Setup as far as [step], in real time: files are read and written.
    Future<void> setUpTo(WidgetTester tester, Finder step) async {
      tester.view.physicalSize = const Size(1000, 2150);
      tester.view.devicePixelRatio = 2.5;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: OnboardingScreen(key: UniqueKey(), app: app),
        ),
      );
      await tester.runAsync(() async {
        await tester.tap(find.text('Continue with Google'));
        for (var i = 0; i < 40 && step.evaluate().isEmpty; i++) {
          await settle(25);
          await tester.pump();
        }
      });
      await tester.pump(const Duration(milliseconds: 300));
      expect(step, findsOneWidget);
    }

    Future<void> until(WidgetTester tester, bool Function() done) => tester.runAsync(() async {
      for (var i = 0; i < 200 && !done(); i++) {
        await settle(25);
        await tester.pump();
      }
      expect(done(), isTrue);
    });

    testWidgets('someone new: the account is saved there at once, without a password, and so is the mailbox', (
      tester,
    ) async {
      await setUpTo(tester, find.text('Create your account'));
      expect(find.text('Backed up to $mine'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'Masud');
      await tester.pump();
      await tester.runAsync(() => tester.tap(find.text('Start')));
      await until(tester, () => google.of(mine).isNotEmpty && app.prefs.mailboxAccount.isNotEmpty && !app.backingUp);
      final (about, bytes) = google.of(mine).single;
      expect(about['appProperties'], {'owner': 'Masud', 'contacts': '0', 'open': '1'});
      expect(backupNeedsPassword(bytes), isFalse);
      expect((app.prefs.google, app.prefs.mailboxAccount), (mine, mine));
      expect((app.backupOn, app.backupPasswordSet, app.drivePlace!.last > 0), (true, false, true));
      expect(google.asked, 1, reason: 'Google asks once, for both');
    });

    testWidgets('installed again: the account is found and comes back by itself, contacts and all', (tester) async {
      late String me;
      await tester.runAsync(() async {
        app.prefs.google = mine;
        await app.createIdentity('Masud');
        rosa = node.add('Rosa', 1);
        me = node.me!.id;
        await started();
        expect(await app.backupNow(), isTrue);
        await install();
      });
      expect(node.hasIdentity, isFalse);
      await setUpTo(tester, find.text('Welcome back, Masud'));
      expect(find.textContaining('1 contact · saved today'), findsOneWidget);
      expect(find.text('Continue (5)'), findsOneWidget);
      expect(find.text('Create a new account instead'), findsOneWidget);
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      await until(tester, () => node.hasIdentity && !app.backingUp && app.prefs.mailboxAccount.isNotEmpty);
      expect((node.me!.id, node.me!.name, node.contacts[rosa]?.name), (me, 'Masud', 'Rosa'));
      expect((app.prefs.google, app.drivePlace!.driveAccount, app.backupPasswordSet), (mine, mine, false));
      expect(google.of(mine), hasLength(1), reason: 'it goes on with the same backup');
    });

    testWidgets('a backup from 1.3.3 asks for its password once, and is then kept without one', (tester) async {
      late String me;
      await tester.runAsync(() async {
        await node.createIdentity('Masud');
        me = node.me!.id;
        final key = await BackupKey.fromPassword('long enough', memory: 8192, iterations: 1);
        google.put(mine, DriveBackup.nameFor(me), await sealBackup(await node.exportArchive(), key));
        await install();
      });
      await setUpTo(tester, find.text('Your Skibo account was found'));
      await tester.pump(const Duration(seconds: 10));
      expect(node.hasIdentity, isFalse, reason: 'it waits for the password');
      final field = find.byType(TextField);
      await tester.runAsync(() => tester.tap(find.text('Continue')));
      await until(tester, () => field.evaluate().isNotEmpty);
      expect(find.textContaining('only this once'), findsOneWidget);
      await tester.enterText(field, 'long enough');
      await tester.pump();
      await tester.runAsync(() => tester.tap(find.text('Restore').last));
      await until(tester, () => node.hasIdentity && !app.backingUp && !backupNeedsPassword(google.of(mine).single.$2));
      expect(node.me!.id, me);
      expect(google.of(mine).single.$1['appProperties'], containsPair('open', '1'));
    });

    testWidgets('a new account instead: only after a clear yes, and then the saved one is deleted', (tester) async {
      google.put(mine, DriveBackup.nameFor('someone'), Uint8List(9), DriveBackup.aboutFile('Old me', 3));
      await setUpTo(tester, find.text('Welcome back, Old me'));
      await tester.tap(find.text('Create a new account instead'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Old me (3 contacts'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(google.of(mine), hasLength(1));
      // Nothing goes on by itself while they are deciding.
      await tester.pump(const Duration(seconds: 10));
      expect(find.text('Continue'), findsOneWidget);
      expect(find.text('Create your account'), findsNothing);

      await tester.tap(find.text('Create a new account instead'));
      await tester.pumpAndSettle();
      await tester.runAsync(() => tester.tap(find.text('Delete backup')));
      await until(tester, () => find.text('Create your account').evaluate().isNotEmpty);
      expect(google.of(mine), isEmpty);
      expect(drive.done, contains('clear others'));
      expect(node.hasIdentity, isFalse);
    });

    testWidgets('several saved accounts are a choice, and nothing goes on by itself', (tester) async {
      google
        ..put(mine, DriveBackup.nameFor('a'), Uint8List(9), DriveBackup.aboutFile('Ana', 1))
        ..put(mine, DriveBackup.nameFor('b'), Uint8List(2400));
      await setUpTo(tester, find.text('Choose your account'));
      expect(find.text('Ana'), findsOneWidget);
      expect(find.text('Saved with a password'), findsOneWidget);
      expect(find.textContaining('3 KB · saved today'), findsOneWidget);
      await tester.pump(const Duration(seconds: 10));
      expect(find.text('Choose your account'), findsOneWidget);
    });

    testWidgets('Google must say yes; only a phone without Google can go on without it', (tester) async {
      google.error = 'denied';
      await setUpTo(tester, find.textContaining('Allow Skibo to keep'));
      expect(find.text('Continue without a backup'), findsNothing);
      expect(find.text('Create your account'), findsNothing);
      google.error = 'cancelled';
      await setUpTo(tester, find.text('Continue with Google'));
      expect(find.text('Create your account'), findsNothing);
      google.error = 'missing';
      await setUpTo(tester, find.text('Continue without a backup'));
      await tester.tap(find.text('Continue without a backup'));
      await tester.pumpAndSettle();
      expect(find.text('Create your account'), findsOneWidget);
    });

    test('another account: backup and mailbox move there, and then the old one is emptied', () async {
      app.prefs.google = mine;
      await app.createIdentity('Masud');
      await started();
      expect(google.of(mine), hasLength(1));
      drive.accountName = google.picks = other;
      google.put(other, DriveBackup.nameFor('someone'), Uint8List(9), DriveBackup.aboutFile('Ana', 1));

      // Someone else's Skibo account lies there: not without a yes.
      expect(await app.changeGoogle((account, others) async => false), isFalse);
      expect((app.prefs.google, google.of(mine).length, google.of(other).length), (mine, 1, 1));

      drive.done.clear();
      calls.clear();
      expect(
        await app.changeGoogle((account, others) async {
          expect((account, others.single.owner), (other, 'Ana'));
          return true;
        }),
        isTrue,
      );
      expect((app.prefs.google, app.prefs.mailboxAccount, app.drivePlace!.driveAccount), (other, other, other));
      expect(app.prefs.backupPlaces, hasLength(1));
      expect(google.of(mine), isEmpty);
      expect(google.of(other).single.$1['name'], DriveBackup.nameFor(node.me!.id));
      expect(drive.done, containsAll(['check', 'clear']));
      expect(named('driveRevoke').single.arguments, mine);
      expect(app.prefs.googleLeft, isEmpty);
    });

    test('the old copy stays until the new one is complete', () async {
      app.prefs.google = mine;
      await app.createIdentity('Masud');
      await started();
      app.prefs.mediaBackup = MediaBackup.wifi; // and this phone is not on Wi-Fi
      drive.accountName = google.picks = other;
      expect(await app.changeGoogle((_, _) async => true), isTrue);
      expect((google.of(mine).length, google.of(other).length), (1, 0));
      expect(Prefs.fromJson(app.prefs.toJson()).googleLeft, [mine]);
      app.prefs.mediaBackup = MediaBackup.off;
      expect(await app.backupNow(), isTrue);
      await app.alignGoogle();
      expect((google.of(mine).length, google.of(other).length, app.prefs.googleLeft.length), (0, 1, 0));
    });

    test('an update from 1.3.3 makes one account of two, and keeps the files elsewhere', () {
      final file = BackupPlace(uri: 'content://x', name: 'Google Drive');
      app.prefs
        ..mailboxAccount = other
        ..backupPlaces = [file, BackupPlace.drive(mine)..last = 7];
      app.adoptGoogle();
      expect((app.prefs.google, app.drivePlace!.driveAccount, app.drivePlace!.last), (mine, mine, 7));
      expect(app.prefs.backupPlaces, [app.drivePlace, file]);
      // Only the mailbox was in use: the backup joins it.
      app.prefs
        ..google = ''
        ..backupPlaces = [file];
      app.adoptGoogle();
      expect((app.prefs.google, app.drivePlace!.driveAccount, app.drivePlace!.last), (other, other, 0));
      // Neither: nothing goes to Google without the user.
      app.prefs
        ..google = app.prefs.mailboxAccount = ''
        ..backupPlaces = [file];
      app.adoptGoogle();
      expect((app.prefs.google, app.drivePlace), ('', null));
    });

    test('deleting the backup turns the automatic one off, so it does not come back by itself', () async {
      app.prefs.google = mine;
      await app.createIdentity('Masud');
      await started();
      await app.deleteDriveBackup();
      expect(google.of(mine), isEmpty);
      expect((app.prefs.backupEvery, app.drivePlace!.last), (Prefs.manual, 0));
      await app.autoBackup(reconnected: true);
      expect(google.of(mine), isEmpty);
      expect(await app.backupNow(), isTrue);
      expect(google.of(mine), hasLength(1));
    });

    test('Google Drive opens without a password, a file beside it does not', () async {
      final file = File('${node.store.dir.path}/file');
      messenger.setMockMethodCallHandler(_channel, (c) async {
        switch (c.method) {
          case 'driveToken':
            return {'token': 't1'};
          case 'backupStage':
            return (await File('${node.store.dir.path}/s${DateTime.now().microsecondsSinceEpoch}').create()).path;
          case 'backupRead':
            return (await File('${node.store.dir.path}/read').writeAsBytes(const [])).path;
          case 'backupWrite':
            await file.writeAsBytes((c.arguments as Map)['data'] as Uint8List);
        }
        return null;
      });
      app.prefs.google = mine;
      await app.createIdentity('Masud');
      await started();
      await app.setBackupPassword('long enough');
      app.prefs.backupPlaces.add(BackupPlace(uri: 'content://x', name: 'OneDrive'));
      expect(await app.backupNow(), isTrue);
      expect(backupNeedsPassword(google.of(mine).single.$2), isFalse);
      expect(backupNeedsPassword(await file.readAsBytes()), isTrue);
      await expectLater(openBackup(await file.readAsBytes(), 'wrong guess'), throwsA(isA<BackupError>()));
      expect((await openBackup(await file.readAsBytes(), 'long enough'))['identity'], isNotNull);
      // Damaged on the way: noticed, although there is no password.
      final broken = Uint8List.fromList(google.of(mine).single.$2)..last ^= 1;
      await expectLater(openBackup(broken, ''), throwsA(isA<BackupError>()));
    });

    testWidgets('what Android must allow is all selected, and only what stays selected is asked', (tester) async {
      await tester.runAsync(() async {
        allowed = {'notifications': false, 'battery': false, 'fullScreen': false};
        await app.refreshPermissions();
      });
      await tester.pumpWidget(MaterialApp(home: OnboardingScreen(app: app)));
      List<bool?> ticks() => [
        for (final t in tester.widgetList<CheckboxListTile>(find.byType(CheckboxListTile))) t.value,
      ];
      expect(ticks(), [true, true]);
      // The whole row can be tapped, and tapped back.
      await tester.tap(find.text('Lock-screen calls'));
      await tester.pump();
      expect(ticks(), [true, false]);
      await tester.tap(find.text('Lock-screen calls'));
      await tester.pump();
      expect(ticks(), [true, true]);
      await tester.tap(find.text('Lock-screen calls'));
      // The background can't be left out.
      expect(find.text('Required'), findsOneWidget);
      expect(find.text('Not now'), findsNothing);
      await tester.tap(find.text('Background'));
      await tester.pump();
      expect(ticks(), [true, false]);
      calls.clear();
      await tester.runAsync(() async {
        await tester.tap(find.text('Allow'));
        await settle(50);
      });
      await tester.pumpAndSettle();
      expect(methods().where((m) => m != 'status'), ['requestBattery', 'requestNotifications']);
      expect(find.text('Continue with Google'), findsOneWidget, reason: 'all that was selected is allowed');
    });

    testWidgets('notifications refused for good: Skibo’s notification settings open, and the page stays', (
      tester,
    ) async {
      grants = false;
      await tester.runAsync(() async {
        allowed = {'notifications': false, 'battery': true, 'fullScreen': true};
        await app.refreshPermissions();
      });
      await tester.pumpWidget(MaterialApp(home: OnboardingScreen(app: app)));
      calls.clear();
      await tester.runAsync(() async {
        await tester.tap(find.text('Allow'));
        await settle(50);
      });
      await tester.pumpAndSettle();
      expect(methods().where((m) => m != 'status'), ['requestNotifications', 'openNotificationSettings']);
      expect(find.text('Never miss a call'), findsOneWidget);
      // Taken out instead: on to the next step.
      await tester.tap(find.text('Notifications'));
      await tester.pump();
      await tester.runAsync(() async {
        await tester.tap(find.text('Continue'));
        await settle(50);
      });
      await tester.pumpAndSettle();
      expect(find.text('Continue with Google'), findsOneWidget);
    });

    testWidgets('no way on without the background, however often the answer is no', (tester) async {
      background = false;
      await tester.runAsync(() async {
        allowed = {'notifications': false, 'battery': false, 'fullScreen': true};
        await app.refreshPermissions();
      });
      await tester.pumpWidget(MaterialApp(home: OnboardingScreen(app: app)));
      await tester.tap(find.text('Notifications'));
      await tester.pump();
      calls.clear();
      Future<void> allow() async {
        await tester.runAsync(() async {
          await tester.tap(find.text('Allow'));
          await settle(50);
        });
        await tester.pumpAndSettle();
      }

      for (var i = 0; i < 2; i++) {
        await allow();
        expect(find.textContaining('can’t be used without'), findsOneWidget);
        expect(find.text('Not now'), findsNothing);
        expect(find.text('Continue with Google'), findsNothing);
      }
      expect(app.prefs.askedPermissions, isFalse);
      background = true;
      await allow();
      expect(methods().where((m) => m != 'status'), ['requestBattery', 'requestBattery', 'requestBattery']);
      expect(find.text('Continue with Google'), findsOneWidget);
    });

    testWidgets('with nothing selected, the permission page just goes on', (tester) async {
      await tester.runAsync(() async {
        allowed = {'notifications': false, 'battery': true, 'fullScreen': true};
        await app.refreshPermissions();
      });
      await tester.pumpWidget(MaterialApp(home: OnboardingScreen(app: app)));
      expect(find.text('Allowed'), findsNWidgets(2));
      await tester.tap(find.text('Notifications'));
      await tester.pump();
      expect(find.text('Allow'), findsNothing);
      calls.clear();
      await tester.runAsync(() async {
        await tester.tap(find.text('Continue'));
        await settle(50);
      });
      await tester.pumpAndSettle();
      expect(methods().where((m) => m != 'status'), isEmpty);
      expect(find.text('Continue with Google'), findsOneWidget);
    });

    testWidgets('what Android must allow is asked once, before the account', (tester) async {
      await tester.runAsync(() async {
        allowed = {'notifications': false, 'battery': false, 'fullScreen': false};
        await app.refreshPermissions();
      });
      await tester.pumpWidget(MaterialApp(home: OnboardingScreen(app: app)));
      expect(find.text('Lock-screen calls'), findsOneWidget);
      expect(find.text('Continue with Google'), findsNothing);
      calls.clear();
      await tester.runAsync(() async {
        await tester.tap(find.text('Allow'));
        await settle(50);
      });
      await tester.pump();
      expect(methods().where((m) => m != 'status'), [
        'requestBattery',
        'requestNotifications',
        'openFullScreenSettings',
      ]);
      expect(find.text('Lock-screen calls'), findsOneWidget, reason: 'Android’s page is still open');
      // Back from Android's page with everything on: the next step.
      await tester.runAsync(() async {
        allowed = {'notifications': true, 'battery': true, 'fullScreen': true};
        await app.refreshPermissions();
        await settle(50);
      });
      await tester.pumpAndSettle();
      expect(find.text('Continue with Google'), findsOneWidget);
      expect(Prefs.fromJson(app.prefs.toJson()).askedPermissions, isTrue);
    });

    testWidgets('during a sync, a spinner takes the place of the icon and nothing moves', (tester) async {
      tester.view.physicalSize = const Size(1000, 2150);
      tester.view.devicePixelRatio = 2.5;
      addTearDown(tester.view.reset);
      await tester.runAsync(() async {
        app.prefs.google = mine;
        await app.createIdentity('Masud');
        await started();
      });
      await tester.pumpWidget(MaterialApp(home: BackupScreen(app: app)));
      await tester.runAsync(() => settle(50));
      await tester.pumpAndSettle();
      final row = find.widgetWithText(ListTile, 'Google Drive'), button = find.text('Sync now');
      Finder inRow(Finder f) => find.descendant(of: row, matching: f);
      final spinner = find.byType(CircularProgressIndicator);
      final before = (tester.getRect(row), tester.getRect(button));
      expect(spinner, findsNothing);

      google.hold = Completer();
      await tester.runAsync(() async {
        await tester.tap(button);
        await settle(100);
      });
      await tester.pump();
      expect(app.syncing, [app.drivePlace]);
      expect(spinner, findsOneWidget);
      expect(inRow(spinner), findsOneWidget);
      expect(inRow(find.text('Syncing…')), findsOneWidget);
      expect(inRow(find.byIcon(Icons.add_to_drive)), findsNothing);
      expect((tester.getRect(row), tester.getRect(button)), before);

      google.hold!.complete();
      await until(tester, () => !app.backingUp);
      await tester.pumpAndSettle();
      expect(spinner, findsNothing);
      expect(inRow(find.byIcon(Icons.add_to_drive)), findsOneWidget);
      expect(inRow(find.textContaining('Last sync today')), findsOneWidget);
      expect(find.text('Syncing…'), findsNothing);
    });

    testWidgets('no longer allowed by Google: the chats page says so', (tester) async {
      await tester.runAsync(() async {
        app.prefs.google = mine;
        google.error = 'ask';
        await app.createIdentity('Masud');
        await started();
      });
      expect(app.drivePlace!.error, 'auth');
      await tester.pumpWidget(MaterialApp(home: HomeScreen(app: app)));
      await tester.pump();
      expect(find.textContaining('Google needs your permission'), findsOneWidget);
    });
  });

  test('the ringtone choice reaches Android', () async {
    await app.setRingtone(Prefs.phone);
    expect(named('setRingtone').last.arguments, 'phone');
    expect(app.prefs.ringtone, Prefs.phone);
    await app.setRingtone('anything else');
    expect(named('setRingtone').last.arguments, 'skibo');
  });
}
