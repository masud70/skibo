// Renders Skibo's screens with made-up people for the website, the README and
// posts, so no screenshot ever comes from a real phone:
//
//   flutter test tool/screenshots/screens_test.dart
//
// Writes site/assets/screens/*.png (784 × 1700). Real fonts: Roboto and the
// Material icons that come with the Flutter SDK. The call screen is a soft
// gradient, so it is published as a JPEG, a fifth of the size:
//
//   sips -s format jpeg -s formatOptions 88 call.png --out call.jpg && rm call.png

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
// The demo builds AppState the way the tests do.
// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:skibo/app_state.dart';
import 'package:skibo/core/dht.dart';
import 'package:skibo/core/invite.dart';
import 'package:skibo/core/node.dart';
import 'package:skibo/core/store.dart';
import 'package:skibo/rtc/rtc.dart';
import 'package:skibo/ui/backup.dart';
import 'package:skibo/ui/brand.dart';
import 'package:skibo/ui/call.dart';
import 'package:skibo/ui/chat.dart';
import 'package:skibo/ui/home.dart';
import 'package:skibo/ui/onboarding.dart';
import 'package:skibo/ui/terms.dart';

const _out = 'site/assets/screens';
const _logical = Size(392, 850);
const _ratio = 2.0;

// Chats as at 9:41 today, the time on the status bar. Strands say "5 h ago",
// so theirs count back from the real time.
final _nineFortyOne = () {
  final n = DateTime.now();
  return DateTime(n.year, n.month, n.day, 9, 41).millisecondsSinceEpoch;
}();
int _ago(int minutes) => _nineFortyOne - minutes * 60000;
int _real(int minutes) => DateTime.now().millisecondsSinceEpoch - minutes * 60000;

/// Other phones on the network, for the "connected" badge. Documentation
/// addresses: nothing real.
class _Dht extends Dht {
  @override
  List<Peer> get peers => [
    for (var i = 1; i <= 7; i++) Peer(Uint8List(20)..[0] = i, InternetAddress('192.0.2.$i'), 47801),
  ];
}

class _Node extends SkiboNode {
  _Node() : super(Store(Directory.systemTemp.createTempSync('skibo_shots')), MemoryVault());

  final _dht = _Dht();
  final msgs = <String, List<Msg>>{};
  final strands = <String, List<Strand>>{};
  final seen = <String>{};

  @override
  bool get started => true;
  @override
  Dht get dht => _dht;
  @override
  Stream<KEvent> get events => const Stream.empty();
  @override
  Future<List<Msg>> messages(String cid) async => msgs[cid] ?? [];
  @override
  Future<void> markRead(String cid) async {}
  @override
  List<Strand> strandsOf(String owner) => strands[owner] ?? [];
  @override
  List<String> get strandOwners => [
    for (final k in strands.keys)
      if (k.isNotEmpty) k,
  ];
  @override
  bool strandSeen(String owner, String id) => seen.contains('$owner/$id');

  var _n = 0;
  String add(String name, {String? last, int at = 0, int unread = 0}) {
    final key = Uint8List(32)..[0] = ++_n;
    final c = Contact(PeerCard(name, key, key, key, const []), const [], lastText: last, lastTs: at, unread: unread);
    contacts[c.id] = c;
    return c.id;
  }
}

class _Rtc extends Rtc {
  _Rtc(super.node);
  final online = <String>{};
  @override
  LinkState stateOf(String cid) => online.contains(cid) ? LinkState.online : LinkState.offline;
  @override
  Future<void> connect(String cid, {bool retry = false}) async {}
}

Future<void> _fonts() async {
  final sdk =
      Platform.environment['FLUTTER_ROOT'] ??
      File(Platform.resolvedExecutable).parent.parent.parent.parent.parent.parent.path;
  final dir = '$sdk/bin/cache/artifacts/material_fonts';
  ByteData font(String f) => ByteData.sublistView(File('$dir/$f').readAsBytesSync());
  await (FontLoader('Roboto')
        ..addFont(Future.value(font('Roboto-Regular.ttf')))
        ..addFont(Future.value(font('Roboto-Medium.ttf')))
        ..addFont(Future.value(font('Roboto-Bold.ttf')))
        ..addFont(Future.value(font('Roboto-Black.ttf'))))
      .load();
  await (FontLoader('MaterialIcons')..addFont(Future.value(font('MaterialIcons-Regular.otf')))).load();
}

/// A phone's status bar, drawn over the screen.
class _StatusBar extends StatelessWidget {
  final Color color;
  const _StatusBar({required this.color});

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 32,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 22),
      child: Row(
        children: [
          Text(
            '9:41',
            style: TextStyle(color: color, fontSize: 14, fontWeight: FontWeight.w600, fontFamily: 'Roboto'),
          ),
          const Spacer(),
          Icon(Icons.signal_cellular_alt, size: 16, color: color),
          const SizedBox(width: 4),
          Icon(Icons.wifi, size: 16, color: color),
          const SizedBox(width: 4),
          Icon(Icons.battery_full, size: 16, color: color),
        ],
      ),
    ),
  );
}

void main() {
  late _Node node;
  late _Rtc rtc;
  late AppState app;
  late String amara, leo, mina, priya, kenji;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('skibo/platform'),
      (c) async => c.method == 'status' ? {'notifications': true, 'battery': true, 'fullScreen': true} : null,
    );
    await _fonts();
    Directory(_out).createSync(recursive: true);
  });

  setUp(() async {
    node = _Node();
    await node.store.open(node.vault);
    await node.createIdentity('Alex Rivera');
    amara = node.add('Amara Okafor', last: 'Love that. Call you tonight?', at: _ago(2), unread: 2);
    leo = node.add('Leo Martins', last: 'Voice call · 14 min', at: _ago(38));
    mina = node.add('Mina Park', last: 'See you at the station', at: _ago(71));
    node.add('Jonah Weiss', last: 'Thanks for the recipe!', at: _ago(160), unread: 1);
    priya = node.add('Priya Shah', last: 'Haha, exactly', at: _ago(60 * 20));
    node.add('Sofia Reyes', last: 'The photos came out great', at: _ago(60 * 27));
    kenji = node.add('Kenji Ito', last: 'Running 5 min late', at: _ago(60 * 50));
    node.strands[amara] = [Strand('a1b2c3d4', _real(50), 'text', 'Sunday hike, who is in?', 3)];
    node.strands[mina] = [Strand('m1n2o3p4', _real(130), 'text', 'First snow of the year', 6)];
    node.strands[kenji] = [Strand('k1e2n3j4', _real(300), 'text', 'New job, first day!', 9)];
    node.seen.add('$mina/m1n2o3p4');
    node.msgs[amara] = [
      Msg(
        '1',
        true,
        _ago(60 * 26),
        Msg.callText(out: true, video: false, result: CallResult.ok, secs: 754),
        'call',
        'delivered',
        secs: 754,
      ),
      Msg('2', false, _ago(9), 'Is it true there’s no server in between?', 'text', 'received'),
      Msg('3', true, _ago(8), 'None at all. Your phone talks straight to mine.', 'text', 'delivered'),
      Msg('4', false, _ago(6), 'So nobody else can read this?', 'text', 'received'),
      Msg('5', true, _ago(5), 'Only you and me. Not even Skibo.', 'text', 'delivered'),
      Msg('6', false, _ago(3), 'Love that', 'text', 'received'),
      Msg('7', false, _ago(2), 'Call you tonight?', 'text', 'received'),
    ];
    rtc = _Rtc(node)..online.addAll([amara, leo, priya]);
    app = AppState.running(node, rtc)
      ..prefs.backupAsked = true
      ..prefs.terms = kTermsVersion;
    app.permissions.value = const {'notifications': true, 'battery': true, 'fullScreen': true};
  });

  tearDown(() => node.store.dir.deleteSync(recursive: true));

  /// [pushed]: opened from another screen, so it has a back arrow. [tab]:
  /// the home screen's tab with that label.
  Future<void> shot(
    WidgetTester tester,
    String name,
    Widget screen, {
    String look = Look.midnight,
    bool pushed = false,
    String? tab,
  }) async {
    debugDisableShadows = false;
    tester.view.physicalSize = _logical * _ratio;
    tester.view.devicePixelRatio = _ratio;
    tester.view.padding = const FakeViewPadding(top: 32 * _ratio, bottom: 16 * _ratio);
    addTearDown(tester.view.reset);
    final key = GlobalKey();
    final theme = skiboTheme(look);
    await tester.pumpWidget(
      RepaintBoundary(
        key: key,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: theme,
          onGenerateRoute: (_) => MaterialPageRoute<void>(builder: (_) => screen),
          onGenerateInitialRoutes: (_) => [
            if (pushed) MaterialPageRoute<void>(builder: (_) => const SizedBox()),
            MaterialPageRoute<void>(builder: (_) => screen),
          ],
          builder: (context, child) => Stack(
            children: [
              child!,
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: Material(
                  type: MaterialType.transparency,
                  child: _StatusBar(color: theme.colorScheme.onSurface),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (tab != null) {
      await tester.tap(find.descendant(of: find.byType(NavigationBar), matching: find.text(tab)));
    }
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 300));
    }
    final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
    final bytes = await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: _ratio);
      return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    });
    File('$_out/$name.png').writeAsBytesSync(bytes!);
    await tester.pumpWidget(const SizedBox());
    debugDisableShadows = true;
  }

  testWidgets('chats', (tester) async {
    await shot(tester, 'chats', HomeScreen(app: app));
    await shot(tester, 'chats-clear-sky', HomeScreen(app: app), look: Look.clearSky);
  });

  testWidgets('chat', (tester) async {
    await shot(tester, 'chat', ChatScreen(app: app, cid: amara), pushed: true);
    await shot(
      tester,
      'chat-clear-sky',
      ChatScreen(app: app, cid: amara),
      look: Look.clearSky,
      pushed: true,
    );
  });

  testWidgets('call', (tester) async {
    final s = CallSession(leo, 'c1', false, true, 'calling')
      ..path = 'Direct connection'
      ..started = DateTime.now().subtract(const Duration(minutes: 4, seconds: 12));
    s.set('active');
    await shot(tester, 'call', CallScreen(app: app, s: s));
  });

  testWidgets('strands', (tester) async {
    await shot(tester, 'strands', HomeScreen(app: app), tab: 'Strands');
  });

  testWidgets('you', (tester) async {
    await shot(tester, 'you', HomeScreen(app: app), tab: 'You');
  });

  testWidgets('backup', (tester) async {
    app
      ..backupPasswordSet = true
      ..prefs.backupPlaces.addAll([
        BackupPlace(uri: 'content://demo/drive', name: 'Google Drive', last: _ago(95)),
        BackupPlace(uri: 'content://demo/card', name: 'Memory card', card: true, last: _ago(95)),
      ]);
    await shot(tester, 'backup', BackupScreen(app: app), pushed: true);
  });

  testWidgets('welcome', (tester) async {
    // Someone new, with no identity yet. Files are real: outside the fake clock.
    final fresh = _Node();
    await tester.runAsync(() => fresh.store.open(fresh.vault));
    final a = AppState.running(fresh, _Rtc(fresh))..prefs.terms = kTermsVersion;
    await shot(tester, 'welcome', OnboardingScreen(app: a));
    fresh.store.dir.deleteSync(recursive: true);
  });
}
