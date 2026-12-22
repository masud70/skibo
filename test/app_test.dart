import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:material_ui/material_ui.dart' show InkWell, MaterialApp, NavigationBar;
import 'package:skibo/app_state.dart';
import 'package:skibo/core/backup.dart';
import 'package:skibo/core/invite.dart';
import 'package:skibo/core/node.dart';
import 'package:skibo/core/store.dart';
import 'package:skibo/rtc/rtc.dart';
import 'package:skibo/ui/backup.dart';
import 'package:skibo/ui/call.dart';
import 'package:skibo/ui/chat.dart';
import 'package:skibo/ui/contacts.dart';
import 'package:skibo/ui/home.dart';
import 'package:skibo/ui/onboarding.dart';
import 'package:skibo/ui/photos.dart';
import 'package:skibo/ui/settings.dart' show kVersion;
import 'package:skibo/ui/skibo_logo_paths.dart';
import 'package:skibo/ui/strands.dart';
import 'package:skibo/ui/terms.dart';
import 'package:skibo/ui/widgets.dart';

// AppState between the engine and Android: what it tells Android to show,
// ring and hold, and what it does with notification buttons. Android is the
// 'skibo/platform' channel, recorded here.

const _channel = MethodChannel('skibo/platform');

class _Node extends SkiboNode {
  _Node() : super(Store(Directory.systemTemp.createTempSync('skibo_app_test')), MemoryVault());

  final incoming = StreamController<KEvent>.broadcast();
  final _msgs = <String, List<Msg>>{};
  final sent = <(String, String)>[];
  final read = <String>[];
  var _n = 0;

  @override
  Stream<KEvent> get events => incoming.stream;

  @override
  Future<List<Msg>> messages(String cid) async => _msgs[cid] ??= [];

  @override
  Future<Msg> sendText(String cid, String text) async {
    sent.add((cid, text));
    return Msg('s${_n++}', true, DateTime.now().millisecondsSinceEpoch, text, 'text', 'pending');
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
  final connects = <String>[];
  final actions = <String>[];

  @override
  Future<void> connect(String cid, {bool retry = false}) async => connects.add(cid);

  @override
  bool isOnline(String cid) => false;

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
  Future<void> hangup({bool timedOut = false}) async {
    actions.add('hangup');
    end(call.value!);
  }

  void end(CallSession s) {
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

  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
    node.store.dir.deleteSync(recursive: true);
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
      expect(rtc.connects, [rosa]);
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

  group('background', () {
    test('Android is asked once, on screen, to let Skibo run in the background without a notification', () async {
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        return c.method == 'status' ? {'notifications': true, 'battery': false} : null;
      });
      await app.refreshPermissions();
      expect(named('requestBattery'), isEmpty, reason: 'not before setup');
      await node.createIdentity('Me');
      go(AppLifecycleState.paused);
      await app.refreshPermissions();
      expect(named('requestBattery'), isEmpty, reason: 'not while in the background');
      go(AppLifecycleState.resumed);
      await settle(50);
      await app.refreshPermissions();
      expect(named('requestBattery'), hasLength(1));
      expect(app.prefs.askedBackground, isTrue);
      expect(Prefs.fromJson(await node.store.readDoc('settings')).askedBackground, isTrue);
    });
  });

  group('calls', () {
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

    test('calling out plays the ringback until answered and holds the microphone', () async {
      final s = CallSession(sam, 'c5', false, true, 'calling');
      rtc.call.value = s;
      expect(named('ringback').single.arguments, isTrue);

      s.local = _Stream(video: false);
      s.changed();
      s.changed(); // more updates (mute, speaker) change nothing
      expect(named('callActive').single.arguments, {'active': true, 'video': false, 'name': 'Sam', 'cid': sam});

      s.set('connecting');
      expect(named('ringback').last.arguments, isFalse);
      s.set('active');

      calls.clear();
      await fromAndroid('call', 'hangup');
      expect(rtc.actions, ['hangup']);
      expect(methods(), ['callActive']);
      expect(named('callActive').single.arguments['active'], isFalse);
    });

    test('a call that is not ringing ignores call buttons', () async {
      await fromAndroid('call', 'accept');
      await fromAndroid('call', 'decline');
      expect(rtc.actions, isEmpty);
    });
  });

  group('chat screen', () {
    // A phone-sized screen: 400 × 860 logical pixels, bubbles up to 312 wide.
    Future<void> open(WidgetTester tester, {bool h24 = true}) async {
      tester.view.physicalSize = const Size(1000, 2150);
      tester.view.devicePixelRatio = 2.5;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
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
      await open(tester);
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

    testWidgets('setup starts with the terms; accepting them leads to the identity', (tester) async {
      await show(
        tester,
        ListenableBuilder(
          listenable: app,
          builder: (_, _) => OnboardingScreen(app: app),
        ),
      );
      expect(find.text('Terms'), findsOneWidget);
      expect(find.text('Decline'), findsOneWidget);
      expect(find.text('Start'), findsNothing);
      await tester.tap(find.text('Accept'));
      await tester.pumpAndSettle();
      expect(app.prefs.terms, kTermsVersion);
      expect(find.text('Start'), findsOneWidget);
      expect(find.text('No servers'), findsOneWidget);
      // Accepted once, it is not asked again.
      await show(tester, OnboardingScreen(app: app));
      expect(find.text('Start'), findsOneWidget);
    });

    testWidgets('the call screen: name on top and nothing moves as the call connects', (tester) async {
      await tester.runAsync(() => node.createIdentity('Me'));
      final s = CallSession(rosa, 'c1', false, true, 'calling');
      await show(tester, CallScreen(app: app, s: s));
      Offset nameAt() => tester.getCenter(find.text('Rosa'));
      Offset photoAt() => tester.getCenter(find.byType(Avatar));
      final name = nameAt(), photo = photoAt();
      expect(name.dy, lessThan(photo.dy - 100), reason: 'the name comes first, then the picture');

      s.path = 'Direct connection';
      s.started = DateTime.now();
      s.set('active');
      await tester.pump();
      expect(find.text('Direct connection'), findsOneWidget);
      expect(find.text('0:00'), findsOneWidget);
      expect(nameAt(), name);
      expect(photoAt(), photo);
      expect(tester.getTopLeft(find.text('Direct connection')).dy, greaterThan(photo.dy + 68));
      // Each button carries its name for screen readers.
      final handle = tester.ensureSemantics();
      expect(tester.getSemantics(find.text('End')), matchesSemantics(label: 'End', isButton: true, hasTapAction: true,
          isFocusable: true, hasFocusAction: true));
      handle.dispose();

      // Ringing: Decline and Accept at the two sides.
      await show(tester, CallScreen(app: app, s: CallSession(sam, 'c2', false, false, 'ringing')));
      final gap = tester.getCenter(find.text('Accept')).dx - tester.getCenter(find.text('Decline')).dx;
      expect(gap, greaterThan(200), reason: 'on a 400 wide screen (side by side in the middle, it was 150)');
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
      expect(kVersion, '1.0.0');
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
      await tester.pump(const Duration(milliseconds: 400));
      await tester.ensureVisible(find.text('Clear sky'));
      await tester.pump();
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

  group('backup', () {
    // Android's side: where the file goes, what was written there, and
    // whether the phone is on Wi-Fi.
    var wifi = false;
    String? writeError;
    var place = {'uri': 'content://drive/backup', 'place': 'Google Drive', 'local': false};
    final written = <Uint8List>[];

    setUp(() {
      wifi = false;
      writeError = null;
      place = {'uri': 'content://drive/backup', 'place': 'Google Drive', 'local': false};
      written.clear();
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        switch (c.method) {
          case 'status':
            return {'notifications': true};
          case 'backupCreate':
            return place;
          case 'unmetered':
            return wifi;
          case 'backupWrite':
            if (writeError == null) written.add((c.arguments as Map)['data'] as Uint8List);
            return writeError;
        }
        return null;
      });
    });

    test('is off until a place is chosen: everything stays on this phone', () async {
      expect(app.backupOn, isFalse);
      await app.setBackupPassword('long enough');
      wifi = true;
      await app.dailyBackup();
      expect(named('backupWrite'), isEmpty);
      expect(await app.backupNow(), isFalse);
    });

    test('once a day, on Wi-Fi only, sealed with the backup password', () async {
      await app.setBackupPassword('long enough');
      expect(await app.chooseBackupPlace(), isTrue);
      expect((app.backupOn, app.prefs.backupPlace, app.prefs.backupWifiOnly), (true, 'Google Drive', true));

      await app.dailyBackup(); // on mobile data: waits
      expect(written, isEmpty);

      wifi = true;
      await app.dailyBackup();
      expect(written, hasLength(1));
      expect((named('backupWrite').single.arguments as Map)['uri'], 'content://drive/backup');
      expect(app.prefs.lastBackup, greaterThan(0));
      final archive = await openBackup(written.single, 'long enough');
      expect((archive['docs'] as Map).containsKey('settings'), isTrue);
      await expectLater(openBackup(written.single, 'wrong guess'), throwsA(isA<BackupError>()));

      await app.dailyBackup(); // the same day: nothing more
      expect(written, hasLength(1));

      // A day later on mobile data, once they allow it.
      app.prefs.lastBackup -= const Duration(hours: 25).inMilliseconds;
      wifi = false;
      await app.dailyBackup();
      expect(written, hasLength(1));
      await app.setBackupWifiOnly(false);
      await settle(50);
      expect(written, hasLength(2));
    });

    test('a place on the phone itself does not wait for Wi-Fi', () async {
      place = {'uri': 'content://downloads/backup', 'place': 'Downloads', 'local': true};
      await app.setBackupPassword('long enough');
      await app.chooseBackupPlace();
      await app.dailyBackup();
      expect(written, hasLength(1));
    });

    test('says so when the place is gone, and turning off forgets it', () async {
      await app.setBackupPassword('long enough');
      await app.chooseBackupPlace();
      writeError = 'gone';
      expect(await app.backupNow(), isFalse);
      expect((app.prefs.backupError, app.prefs.lastBackup), (Prefs.gone, 0));

      await app.turnOffBackup();
      expect(app.backupOn, isFalse);
      expect(named('backupForget').single.arguments, 'content://drive/backup');
      expect(await app.hasBackupPassword(), isFalse);
    });

    test('settings survive a restart', () {
      final p = Prefs.fromJson(
        (Prefs()
              ..ringtone = Prefs.phone
              ..backupUri = 'content://x'
              ..backupPlace = 'OneDrive'
              ..backupWifiOnly = false
              ..lastBackup = 42
              ..backupError = Prefs.failed
              ..backupAsked = true)
            .toJson(),
      );
      expect(
        (p.ringtone, p.backupUri, p.backupPlace, p.backupWifiOnly, p.lastBackup, p.backupError, p.backupAsked),
        (Prefs.phone, 'content://x', 'OneDrive', false, 42, Prefs.failed, true),
      );
      final fresh = Prefs.fromJson(null);
      expect((fresh.ringtone, fresh.backupWifiOnly, fresh.backupUri), (Prefs.skibo, true, ''));
    });

    testWidgets('the Backup page: on this phone only, then where it goes', (tester) async {
      await tester.pumpWidget(MaterialApp(home: BackupScreen(app: app)));
      expect(find.text('On this phone only'), findsOneWidget);
      expect(find.text('Set up backup'), findsOneWidget);
      expect(find.text('Wi-Fi only'), findsNothing);

      await tester.runAsync(() => app.chooseBackupPlace());
      await tester.pump();
      expect(find.text('Google Drive'), findsWidgets);
      expect(find.text('Not yet'), findsOneWidget);
      expect(find.text('Back up now'), findsOneWidget);
      expect(find.text('Wi-Fi only'), findsOneWidget);
    });

    test('when the last backup was, in words', () {
      expect(whenText(DateTime(2026, 5, 4, 9, 7).millisecondsSinceEpoch, now: DateTime(2026, 5, 4, 20)), 'today 09:07');
      expect(whenText(DateTime(2026, 5, 3, 23).millisecondsSinceEpoch, now: DateTime(2026, 5, 4, 1)), 'yesterday');
      expect(whenText(DateTime(2026, 5, 1).millisecondsSinceEpoch, now: DateTime(2026, 5, 4)), '3 days ago');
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
