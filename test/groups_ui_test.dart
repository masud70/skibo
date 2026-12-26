// What a group looks like, and what Android is told about it. The engine is
// the real one; only the way to other phones is missing.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show RTCVideoView;
import 'package:material_ui/material_ui.dart'
    show
        Brightness,
        CheckboxListTile,
        FilledButton,
        IconButton,
        Icons,
        MaterialApp,
        SwitchListTile,
        TextField,
        ThemeData;
import 'package:skibo/app_state.dart';
import 'package:skibo/core/invite.dart';
import 'package:skibo/core/node.dart';
import 'package:skibo/core/store.dart';
import 'package:skibo/rtc/rtc.dart';
import 'package:skibo/ui/call.dart';
import 'package:skibo/ui/chat.dart';
import 'package:skibo/ui/contacts.dart' show AddContactScreen;
import 'package:skibo/ui/home.dart';
import 'package:skibo/ui/widgets.dart' show Avatar, nameColor, theirColors;
import 'package:skibo_link/skibo_link.dart';

import '../packages/skibo_link/test/fake_media.dart';

const _channel = MethodChannel('skibo/platform');

class _Link extends SkiboLink {
  _Link(super.host) : super(port: 0, lan: false);

  /// Rings and messages on their way: to whom, what kind, what it says.
  final out = <(String, String, Map<String, dynamic>)>[];
  final chats = <String?>[];

  /// Whose phone can be reached.
  final near = <String>{};
  void found() => notifyListeners();
  @override
  LinkStatus status(String id) => LinkStatus(near.contains(id) ? LinkPhase.active : LinkPhase.offline);
  @override
  Future<void> sendRing(String to, String type, Map<String, dynamic> body, {String? id, bool quiet = false}) async =>
      out.add((to, type, body));
  @override
  Future<void> sendMessage(String to, String id, Map<String, dynamic> body, {bool quiet = false}) async =>
      out.add((to, 'message', body));
  @override
  void cancelMessage(String to, String id) {}
  @override
  Future<void> bellChanged() async {}
  @override
  set openChat(String? id) => chats.add(id);
  @override
  void retry(String id) {}
  @override
  void forget(String id) {}
}

class _Node extends SkiboNode {
  _Node(Directory dir) : super(Store(dir), MemoryVault());

  /// Where what arrives goes in.
  late final SkiboLink arriving;
  late final links = _Link(this);
  @override
  SkiboLink get link => links;
  @override
  set link(SkiboLink l) => arriving = l;
  @override
  Future<void> start() async {}
}

/// Someone with another phone.
class _Person {
  final Identity me;
  _Person(this.me);
  String get id => me.id;
  String get name => me.name;
  PeerCard get card => PeerCard(name, me.ed, me.x, me.doorbell, const [], bellAt: me.bellAt);
  Future<GroupMember> joins(String gid) => GroupMember.sign(me.edSeed, gid, card);
}

double _contrast(Color a, Color b) {
  final x = a.computeLuminance(), y = b.computeLuminance();
  return ((x > y ? x : y) + 0.05) / ((x > y ? y : x) + 0.05);
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized(), messenger = binding.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  final folders = <Directory>[];
  late _Node node;
  late AppState app;
  late _Person maya, sam, kai;

  void go(AppLifecycleState state) {
    binding.handleAppLifecycleStateChanged(state);
    app.onLifecycle(state);
  }

  Future<void> settle([int ms = 60]) => Future<void>.delayed(Duration(milliseconds: ms));

  /// [p] is a contact of mine, whose Skibo knows groups or not.
  void contact(_Person p, {bool groups = true}) => node.contacts[p.id] = Contact(p.card, const [], groups: groups);

  setUp(() async {
    calls.clear();
    messenger.setMockMethodCallHandler(_channel, (c) async {
      calls.add(c);
      return c.method == 'status' ? {'notifications': true} : null;
    });
    folders.add(Directory.systemTemp.createTempSync('skibo_groups_ui'));
    node = _Node(folders.last);
    await node.load();
    await node.createIdentity('Me Myself');
    [maya, sam, kai] = [
      for (final n in const ['Maya', 'Sam', 'Kai']) _Person(await Identity.create(n)),
    ];
    contact(maya);
    contact(sam);
    app = AppState.running(node, Rtc(node));
    go(AppLifecycleState.resumed);
    calls.clear();
  });
  tearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  tearDownAll(() async {
    await settle(500);
    for (final f in folders) {
      f.deleteSync(recursive: true);
    }
  });

  Future<void> ring(_Person from, String type, Map<String, dynamic> body) async {
    await node.arriving.onRing!(from.id, type, body);
    await settle(20);
  }

  /// Maya's group, with me in it, as her phone and mine agreed on it.
  late String nonce;
  Future<GroupState> page(
    int version,
    List<GroupMember> members, {
    List<Notice> out = const [],
    bool approval = false,
  }) => GroupState.sign(
    maya.me.edSeed,
    nonce: nonce,
    creator: maya.me.ed,
    version: version,
    name: 'Hiking trip',
    approval: approval,
    members: members,
    out: out,
  );
  Future<String> invited({bool asksAdmin = false}) async {
    nonce = newId(16);
    final gid = GroupState.idFor(maya.me.ed, nonce);
    await ring(maya, 'group-invite', {
      'g': gid, 'n': 'Hiking trip', 'c': 2, 'an': 'Maya', 'aa': asksAdmin, 'at': 1000, //
    });
    return gid;
  }

  Future<(String, List<GroupMember>)> joined() async {
    final gid = await invited();
    await node.joinGroup(gid);
    final mine = GroupMember.tryParse(node.links.out.lastWhere((o) => o.$2 == 'group-join').$3['m'])!;
    final all = [
      for (final m in [await maya.joins(gid), await kai.joins(gid), mine]) m.admitted(2000, maya.id),
    ];
    await ring(maya, 'group-state', {'g': gid, ...(await page(3, all)).toJson()});
    expect(node.groups[gid]!.standing, Standing.member);
    return (gid, all);
  }

  /// Someone wrote; sealed letters are the engine's business (groups_test.dart).
  Future<Msg> wrote(String gid, String who, String text, {ReplyRef? reply}) async {
    final g = node.groups[gid]!;
    final m = Msg(
      newId(),
      false,
      DateTime.now().millisecondsSinceEpoch,
      text,
      'text',
      'received',
      by: g.place(who),
      reply: reply,
    );
    (await node.messages(gid)).add(m);
    g
      ..unread += 1
      ..lastText = text
      ..lastBy = m.by
      ..lastTs = m.ts;
    return m;
  }

  /// Someone's photo or file, as far as it has got here.
  Future<Msg> sent(String gid, String who, Attachment a, String st, {String text = ''}) async {
    final g = node.groups[gid]!, ts = DateTime.now().millisecondsSinceEpoch;
    final m = Msg(newId(), false, ts, text, 'media', st, by: g.place(who), media: a);
    (await node.messages(gid)).add(m);
    g
      ..waitingMedia = true
      ..lastText = m.preview
      ..lastTs = ts;
    return m;
  }

  /// Lets work go on that needs real time in between: keys, files.
  Future<void> work(WidgetTester tester) async {
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(milliseconds: 20));
      await tester.runAsync(() => settle(5));
    }
    await tester.pumpAndSettle();
  }

  /// Something that happens while a screen is up. The screen's own work waits for
  /// the next frame, and this may have to wait for that.
  Future<void> live(WidgetTester tester, Future<void> Function() what) async {
    var done = false;
    await tester.runAsync(() async => unawaited(what().whenComplete(() => done = true)));
    for (var i = 0; i < 400 && !done; i++) {
      await tester.pump(const Duration(milliseconds: 20));
      await tester.runAsync(() => settle(5));
    }
    expect(done, isTrue);
    await work(tester);
  }

  Future<void> show(WidgetTester tester, Widget screen, {Brightness brightness = Brightness.light}) async {
    tester.view
      ..physicalSize = const Size(360 * 3, 780 * 3)
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(brightness: brightness),
        home: screen,
      ),
    );
    await work(tester);
  }

  /// A tap, and what comes of it.
  Future<void> tap(WidgetTester tester, Finder f) async {
    if (f.hitTestable().evaluate().isEmpty) await tester.ensureVisible(f);
    await tester.tap(f);
    await work(tester);
  }

  IconButton callButton(WidgetTester tester, [String what = 'Voice call']) =>
      tester.widget<IconButton>(find.ancestor(of: find.byTooltip(what), matching: find.byType(IconButton)));

  testWidgets('a group is made: a name, contacts whose Skibo can, and approval', (tester) async {
    contact(kai, groups: false);
    await show(tester, HomeScreen(app: app));
    await tap(tester, find.byTooltip('New group'));
    final create = find.widgetWithText(FilledButton, 'Create group');
    expect(tester.widget<FilledButton>(create).onPressed, isNull);
    await tester.enterText(find.byType(TextField), 'Hiking trip');
    await tester.pump();
    expect(tester.widget<FilledButton>(create).onPressed, isNotNull);
    expect(tester.widget<CheckboxListTile>(find.widgetWithText(CheckboxListTile, 'Kai')).onChanged, isNull);
    expect(find.textContaining('Needs the newest Skibo'), findsOneWidget);
    await tap(tester, find.text('Maya'));
    expect(find.text('1 of 31'), findsOneWidget);
    await tap(tester, find.text('Approve new members'));
    await tap(tester, create);

    final g = node.groups.values.single;
    expect((g.name, g.state!.approval, g.members.length), ('Hiking trip', true, 1));
    expect(node.links.out.where((o) => o.$2 == 'group-invite').map((o) => o.$1), [maya.id]);
    // In its chat now, where a message can be written, and nothing else yet.
    expect(find.text('You created the group'), findsOneWidget);
    expect(find.text('You invited Maya'), findsOneWidget);
    expect(find.text('Only you'), findsOneWidget);
    expect(find.byTooltip('Attach media'), findsOneWidget);
    expect(find.byTooltip('Record a voice note'), findsOneWidget);
    expect(find.byTooltip('Voice call').hitTestable(), findsOneWidget);
    expect(callButton(tester).onPressed, isNull); // nobody is there
    expect(node.links.chats.last, isNull);
    await tester.enterText(find.byType(TextField), 'Is anyone here?');
    await tester.pump();
    await tap(tester, find.byTooltip('Send'));
    expect(find.textContaining('Is anyone here?', findRichText: true), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('You: Is anyone here?'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('invited: what joining means, then waiting, then in', (tester) async {
    late String gid;
    await tester.runAsync(() async => gid = await invited(asksAdmin: true));
    await show(tester, HomeScreen(app: app));
    expect(find.text('Maya invited you to join'), findsOneWidget);
    await tap(tester, find.text('Hiking trip'));
    expect(find.text('Maya invited you to “Hiking trip”'), findsOneWidget);
    expect(find.textContaining('IP address'), findsOneWidget);
    expect(find.textContaining('has to let you in first'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    expect(node.groups[gid]!.unread, 0);

    await tap(tester, find.text('Join'));
    expect(find.text('Waiting to join'), findsOneWidget);
    expect(node.links.out.last.$2, 'group-join');
    final tag = node.groups[gid]!.tag;
    await live(tester, () => ring(maya, 'group-denied', {'g': gid, 'of': tag}));
    await tester.pumpAndSettle();
    expect(find.text('Not let in'), findsOneWidget);
    await tap(tester, find.text('Ask again'));
    await live(tester, () async {
      final mine = GroupMember.tryParse(node.links.out.last.$3['m'])!;
      final all = [
        for (final m in [await maya.joins(gid), mine]) m.admitted(2000, maya.id),
      ];
      await ring(maya, 'group-state', {'g': gid, ...(await page(3, all, approval: true)).toJson()});
    });
    await tester.pumpAndSettle();
    expect(find.text('You joined the group'), findsOneWidget);
    expect(find.text('Maya, You'), findsOneWidget);
    expect(find.byType(TextField), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('no, thank you: it is gone, and the one who asked hears it', (tester) async {
    await tester.runAsync(invited);
    await show(tester, HomeScreen(app: app));
    await tap(tester, find.text('Hiking trip'));
    await tap(tester, find.text('Decline'));
    expect(find.text('Hiking trip'), findsNothing);
    expect(node.groups, isEmpty);
    expect((node.links.out.last.$1, node.links.out.last.$2), (maya.id, 'group-no'));
    expect(calls.where((c) => c.method == 'forget'), hasLength(1));
  });

  testWidgets('who wrote what: names above bubbles, in quotes and in the list', (tester) async {
    late String gid;
    await tester.runAsync(() async {
      (gid, _) = await joined();
      await wrote(gid, maya.id, 'Who drives?');
      await wrote(gid, maya.id, 'I can take three');
      final q = ReplyRef('x' * 16, 'Who drives?', mine: false, by: node.groups[gid]!.place(maya.id));
      await wrote(gid, kai.id, 'I do', reply: q);
    });
    await show(tester, HomeScreen(app: app));
    expect(find.text('Kai: I do'), findsOneWidget);
    await tap(tester, find.text('Hiking trip'));
    // Once above both of Maya's, once in the quote.
    expect(find.text('Maya'), findsNWidgets(2));
    expect(find.text('Kai'), findsOneWidget);
    expect(find.text('Maya, Kai, You'), findsOneWidget);
    expect(find.textContaining('only the members of this group'), findsOneWidget);
    // A swipe answers, and says whom.
    await tester.drag(find.textContaining('I do', findRichText: true).last, const Offset(150, 0));
    await tester.pumpAndSettle();
    expect(find.text('Replying to Kai'), findsOneWidget);
    expect(node.contacts[kai.id]!.groupOnly, isTrue);
    expect(tester.takeException(), isNull);
    await tester.pageBack();
    await tester.pumpAndSettle();
    // Kai is in no list of mine.
    expect(find.text('Kai'), findsNothing);
  });

  testWidgets('my message: who has it and who read it', (tester) async {
    late String gid;
    late Msg m;
    await tester.runAsync(() async {
      (gid, _) = await joined();
      m = await node.sendText(gid, 'See you at 8');
      await node.ack(maya.id, m.id);
      await ring(maya, 'group-seen', {
        'g': gid,
        'ids': [m.id],
      });
    });
    expect((m.st, m.got.length, m.saw.length), ('sent', 1, 1));
    await show(tester, ChatScreen(app: app, cid: gid));
    await tester.longPress(find.textContaining('See you at 8', findRichText: true));
    await tester.pumpAndSettle();
    expect(find.text('Seen by'), findsOneWidget);
    expect(find.text('Waiting for'), findsOneWidget);
    expect(find.text('Delivered to'), findsNothing);

    // Deleted for everyone: both are told, with my signature.
    node.links.out.clear();
    await tap(tester, find.text('Delete'));
    expect(find.text('Delete message?'), findsOneWidget);
    await tap(tester, find.text('Delete for everyone'));
    expect(find.textContaining('See you at 8', findRichText: true), findsNothing);
    final gone = [
      for (final (to, type, body) in node.links.out)
        if (type == 'group-gone') (to, body),
    ];
    expect({for (final (to, _) in gone) to}, {maya.id, kai.id});
    final l = GroupLetter.tryParse(gone.first.$2)!;
    expect((l.id, l.isGone, l.words), (m.id, true, ''));
    expect(tester.takeException(), isNull);
  });

  testWidgets('what others wrote, and mine once I am out, is deleted here only', (tester) async {
    late String gid;
    late List<GroupMember> all;
    await tester.runAsync(() async {
      (gid, all) = await joined();
      await wrote(gid, kai.id, 'By the river');
      await node.sendText(gid, 'On my way');
    });
    await show(tester, ChatScreen(app: app, cid: gid));
    await tester.longPress(find.textContaining('By the river', findRichText: true));
    await tester.pumpAndSettle();
    await tap(tester, find.text('Delete'));
    expect(find.text('This removes your copy only.'), findsOneWidget);
    expect(find.text('Delete for everyone'), findsNothing);
    node.links.out.clear();
    await tap(tester, find.text('Delete for me'));
    expect(find.textContaining('By the river', findRichText: true), findsNothing);
    expect(node.links.out, isEmpty);

    await live(tester, () async {
      final n = await Notice.sign(maya.me.edSeed, gid, node.me!.id, 4, left: false);
      await ring(maya, 'group-out', (await page(4, all.sublist(0, 2), out: [n])).noticeFor(node.me!.id)!);
    });
    await tester.longPress(find.textContaining('On my way', findRichText: true));
    await tester.pumpAndSettle();
    await tap(tester, find.text('Delete'));
    expect(find.text('Delete for everyone'), findsNothing);
    await tap(tester, find.text('Cancel'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('clearing a chat asks first, and then it is empty here: with a person, and in a group', (tester) async {
    late String gid;
    Future<void> hear(String text, {String st = 'received'}) async {
      final m = Msg(newId(), st != 'received', DateTime.now().millisecondsSinceEpoch, text, 'text', st);
      (await node.messages(maya.id)).add(m);
      node.contacts[maya.id]!
        ..lastText = text
        ..lastTs = m.ts
        ..unread = 1;
    }

    await tester.runAsync(() async {
      (gid, _) = await joined();
      await wrote(gid, kai.id, 'By the river');
      await hear('See you at the gate');
      await ring(maya, 'group-rang', {'g': gid, 'id': 'call-1', 'at': 5000});
    });
    Finder says(String text) => find.textContaining(text, findRichText: true);
    final item = find.text('Clear conversation'), empty = find.text('No messages');
    Future<void> menu() async {
      await tap(tester, find.byTooltip('More'));
      expect(item, findsOneWidget);
    }

    for (final (cid, text, others) in [
      (maya.id, 'See you at the gate', 'Maya keeps theirs and is not told.'),
      (gid, 'By the river', 'The others keep theirs and are not told.'),
    ]) {
      await show(tester, HomeScreen(app: app));
      expect(says(text), findsOneWidget);
      await tap(tester, find.text(cid == gid ? 'Hiking trip' : 'Maya'));
      expect(says(text), findsOneWidget);
      await menu();
      await tap(tester, item);
      expect(says(others), findsOneWidget);
      expect(says('are still sent'), findsNothing);
      await tap(tester, find.text('Cancel'));
      expect(says(text), findsOneWidget);
      node.links.out.clear();
      await menu();
      await tap(tester, item);
      await tap(tester, find.text('Clear'));
      expect(says(text), findsNothing);
      expect(await tester.runAsync(() => node.messages(cid)), isEmpty);
      expect(node.links.out, isEmpty);
      // Nothing left to clear, and room for what comes next.
      await menu();
      await tap(tester, item);
      expect(find.text('Clear this conversation?'), findsNothing);
      await tester.tapAt(const Offset(20, 700));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Attach media'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(empty, findsNWidgets(cid == gid ? 2 : 1));
      expect(says(text), findsNothing);
    }
    // Its place in the list, without a time. The call I missed is not written
    // down a second time, and stays in the list of calls.
    final c = node.contacts[maya.id]!;
    expect((c.unread, c.lastText, c.lastTs > 0), (0, null, true));
    await tester.runAsync(() => ring(maya, 'group-rang', {'g': gid, 'id': 'call-1', 'at': 5000}));
    expect(await tester.runAsync(() => node.messages(gid)), isEmpty);
    expect(await tester.runAsync(node.calls), hasLength(1));

    // Something I wrote is not with her yet: that it still goes is said.
    await tester.runAsync(() => hear('Wait for me', st: 'pending'));
    await show(tester, ChatScreen(app: app, cid: maya.id));
    await menu();
    await tap(tester, item);
    expect(says('Messages that are not delivered yet are still sent.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('what I answer, search and read goes with the chat that is cleared', (tester) async {
    late String gid;
    await tester.runAsync(() async {
      (gid, _) = await joined();
      for (var i = 0; i < 40; i++) {
        await wrote(gid, kai.id, 'Stop $i');
      }
    });
    await show(tester, ChatScreen(app: app, cid: gid));
    await tester.longPress(find.textContaining('Stop 39', findRichText: true));
    await tester.pumpAndSettle();
    await tap(tester, find.text('Reply'));
    expect(find.byTooltip('Cancel reply'), findsOneWidget);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 900));
    await tester.pumpAndSettle();
    await live(tester, () => node.clearChat(gid));
    expect(find.byTooltip('Cancel reply'), findsNothing);
    expect(find.textContaining('Stop', findRichText: true), findsNothing);
    await live(tester, () => wrote(gid, kai.id, 'On we go').then((_) => node.markRead(gid)));
    expect(find.textContaining('On we go', findRichText: true).hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the code of someone I blocked: a warning, and only a yes unblocks them', (tester) async {
    late String link, other;
    await tester.runAsync(() async {
      node.contacts[maya.id]!.alias = 'My sister';
      await node.setBlocked(maya.id, true);
      link = (await Invite.make(maya.me.edSeed, maya.card, maya.me.token)).toLink();
      other = (await Invite.make(kai.me.edSeed, kai.card, kai.me.token)).toLink();
    });
    const gallery = MethodChannel('plugins.flutter.io/image_picker');
    final file = File('${folders.last.path}/code.png')..writeAsBytesSync([1, 2, 3]);
    messenger
      ..setMockMethodCallHandler(gallery, (c) async => file.path)
      ..setMockMethodCallHandler(_channel, (c) async => c.method == 'readCode' ? link : null)
      ..setMockMethodCallHandler(
        SystemChannels.platform,
        (c) async => c.method == 'Clipboard.getData' ? {'text': link} : null,
      );
    addTearDown(() {
      messenger
        ..setMockMethodCallHandler(gallery, null)
        ..setMockMethodCallHandler(SystemChannels.platform, null);
    });
    final warning = find.text('You blocked My sister'), scan = find.text('Scan a QR code');
    Future<void> refuse() async {
      expect(warning, findsOneWidget);
      await tap(tester, find.text('Cancel'));
      expect(warning, findsNothing);
      expect(node.contacts[maya.id]!.blocked, isTrue);
      expect(scan, findsOneWidget); // back to the start
    }

    // From a link that was opened, a picture, and the clipboard.
    await show(tester, AddContactScreen(app: app, initial: link));
    await refuse();
    await tap(tester, find.text('Upload QR code'));
    await refuse();
    await tap(tester, find.byTooltip('Paste'));
    await refuse();
    // Nobody else is asked about.
    await tester.enterText(find.byType(TextField), other);
    await work(tester);
    expect(find.textContaining('You blocked'), findsNothing);
    expect(find.text('Add Kai'), findsOneWidget);
    // Blocked while the invite was on the screen.
    node.contacts[kai.id] = Contact(kai.card, const [], blocked: true);
    await tap(tester, find.text('Add Kai'));
    expect(find.text('You blocked Kai'), findsOneWidget);
    await tap(tester, find.text('Cancel'));
    expect(node.contacts[kai.id]!.blocked, isTrue);

    await tap(tester, find.byTooltip('Paste'));
    expect(warning, findsOneWidget);
    await tap(tester, find.text('Unblock'));
    final c = node.contacts[maya.id]!;
    expect((c.blocked, c.alias, c.unblockedAt >= c.blockedAt), (false, 'My sister', true));
    expect(find.byType(ChatScreen), findsOneWidget);
    expect(find.byTooltip('Attach media'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('photos, voice notes and files: whose they are, and where they come from', (tester) async {
    late String gid;
    late List<GroupMember> all;
    late Msg photo, doc, mine;
    await tester.runAsync(() async {
      (gid, all) = await joined();
      photo = await sent(gid, maya.id, Attachment.describe(MediaKind.photo, 300000), 'offered', text: 'The lake');
      await sent(gid, maya.id, Attachment.describe(MediaKind.voice, 48000, ms: 12400), 'received');
      doc = await sent(gid, kai.id, Attachment.describe(MediaKind.file, 50000, name: 'route.pdf'), 'waiting');
      mine = await node.sendFile(
        gid,
        Attachment.describe(MediaKind.file, 9000, name: 'list.txt'),
        Stream.value(Uint8List(9000)),
      );
    });
    expect((mine.st, mine.to.length), ('pending', 2));
    Finder says(String text) => find.textContaining(text, findRichText: true);
    await show(tester, ChatScreen(app: app, cid: gid));
    // Once above Maya's two, once above Kai's; a file of mine is nobody's to unsend.
    expect(find.text('Maya'), findsOneWidget);
    expect(find.text('Kai'), findsOneWidget);
    expect(find.text('list.txt'), findsOneWidget);
    expect(find.byTooltip('Unsend'), findsNothing);
    expect(says('Waiting for a member who has it'), findsOneWidget);
    await tap(tester, find.byTooltip('Download').last);
    expect((photo.st, photo.approved), ('waiting', true));
    expect(says('Waiting for a member who has it'), findsNWidgets(2));

    // Out of the group, nothing comes any more, and what is here stays.
    await live(tester, () async {
      final n = await Notice.sign(maya.me.edSeed, gid, node.me!.id, 4, left: false);
      await ring(maya, 'group-out', (await page(4, all.sublist(0, 2), out: [n])).noticeFor(node.me!.id)!);
    });
    expect(says('Not downloaded'), findsNWidgets(2));
    expect(find.text('list.txt'), findsOneWidget);
    expect(doc.st, 'waiting');
    expect(tester.takeException(), isNull);
  });

  testWidgets('the photo of a group: the admin chooses it, everyone sees it', (tester) async {
    // One white dot.
    final dot = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4////fwAJ+wP9BUNFygAAAABJRU5ErkJggg==',
    );
    late String own;
    await tester.runAsync(() async {
      await joined();
      own = (await node.createGroup('Book club', invite: [maya.id])).id;
      await node.setGroupPhoto(own, dot);
    });
    expect(node.photos[own], dot);
    Finder photoOf(String name) =>
        find.byWidgetPredicate((w) => w is Avatar && w.name == name && w.photo != null && w.group);
    await show(tester, HomeScreen(app: app));
    expect(photoOf('Book club'), findsOneWidget);
    expect(photoOf('Hiking trip'), findsNothing);
    await tap(tester, find.text('Hiking trip'));
    await tap(tester, find.text('Hiking trip'));
    expect(find.bySemanticsLabel('Change group photo'), findsNothing);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tap(tester, find.text('Book club'));
    expect(photoOf('Book club'), findsOneWidget);
    expect(find.text('You changed the group photo'), findsOneWidget);
    await tap(tester, find.text('Book club'));
    expect(photoOf('Book club'), findsOneWidget);
    await tap(tester, find.bySemanticsLabel('Change group photo'));
    expect(find.text('Group photo'), findsOneWidget);
    await tap(tester, find.text('Remove photo'));
    expect((node.photos[own], node.groups[own]!.state!.photo), (null, ''));
    expect(photoOf('Book club'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('from a group to a chat with a member, and back: it counts as read again', (tester) async {
    late String gid;
    await tester.runAsync(() async => (gid, _) = await joined());
    await show(tester, ChatScreen(app: app, cid: gid));
    expect((app.openChat, node.groups[gid]!.unread), (gid, 0));
    await tap(tester, find.text('Hiking trip'));
    await tap(tester, find.text('Maya'));
    await tap(tester, find.text('Message Maya'));
    expect((app.openChat, node.links.chats.last), (maya.id, maya.id));
    await tester.runAsync(() => wrote(gid, kai.id, 'Where are you?'));
    expect(node.groups[gid]!.unread, 1);
    await tester.pageBack();
    await work(tester);
    expect((app.openChat, node.links.chats.last), (gid, null));
    expect(node.groups[gid]!.unread, 0);
    await tester.pageBack();
    await work(tester);
    expect(app.openChat, gid);
    await tester.pumpWidget(const SizedBox());
    await work(tester);
    expect(app.openChat, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('taken out: nothing can be written any more', (tester) async {
    late String gid;
    late List<GroupMember> all;
    await tester.runAsync(() async {
      (gid, all) = await joined();
      await wrote(gid, kai.id, 'Hello');
    });
    await show(tester, ChatScreen(app: app, cid: gid));
    expect(find.byType(TextField), findsOneWidget);
    await live(tester, () async {
      final n = await Notice.sign(maya.me.edSeed, gid, node.me!.id, 4, left: false);
      await ring(maya, 'group-out', (await page(4, all.sublist(0, 2), out: [n])).noticeFor(node.me!.id)!);
    });
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(find.text('Maya removed you from the group'), findsOneWidget);
    expect(find.text('You were removed from this group. You can’t write here any more.'), findsOneWidget);
    expect(find.textContaining('Hello', findRichText: true), findsOneWidget);
    await tester.drag(find.textContaining('Hello', findRichText: true), const Offset(150, 0));
    await tester.pumpAndSettle();
    expect(find.textContaining('Replying'), findsNothing);
    await tap(tester, find.byTooltip('More'));
    expect(find.text('Leave group'), findsNothing);
    await tap(tester, find.text('Delete group'));
    await tap(tester, find.text('Delete'));
    expect(node.groups, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the admin: requests, approval, removing, handing over', (tester) async {
    late String gid;
    await tester.runAsync(() async {
      gid = (await node.createGroup('Book club', invite: [maya.id, sam.id], approval: true)).id;
      await ring(maya, 'group-join', {'g': gid, 'm': (await maya.joins(gid)).toJson()});
      await ring(sam, 'group-join', {'g': gid, 'm': (await sam.joins(gid)).toJson()});
      expect(node.groups[gid]!.members, hasLength(3));
      await ring(maya, 'group-ask', {'g': gid, 'm': (await kai.joins(gid)).toJson(), 'by': maya.id});
    });
    await show(tester, ChatScreen(app: app, cid: gid));
    expect(find.text('Kai wants to join. Maya invited them.'), findsOneWidget);
    await tap(tester, find.byTooltip('1 person wants to join'));
    expect(find.text('Want to join'), findsOneWidget);
    expect(find.text('Invited by Maya'), findsOneWidget);
    await tap(tester, find.byTooltip('Approve'));
    expect(node.groups[gid]!.has(kai.id), isTrue);
    expect(find.text('Want to join'), findsNothing);
    expect(find.text('4 of 32 members'), findsOneWidget);
    await tester.drag(find.byType(ListView).last, const Offset(0, -300));
    await tester.pumpAndSettle();
    expect(find.text('Not in your contacts'), findsOneWidget);

    await tap(tester, find.text('Kai'));
    await tap(tester, find.text('Remove from group'));
    await tap(tester, find.text('Remove'));
    expect(node.groups[gid]!.has(kai.id), isFalse);
    expect(node.links.out.reversed.take(3).map((o) => o.$2), contains('group-out'));

    // The only admin does not just leave.
    await tap(tester, find.text('Leave group'));
    expect(find.textContaining('Make someone else the admin first'), findsOneWidget);
    await tester.pumpAndSettle(const Duration(seconds: 5));
    await tap(tester, find.text('Sam'));
    await tap(tester, find.text('Make admin'));
    await tap(tester, find.text('Make admin').last);
    expect(node.groups[gid]!.admin, sam.id);
    expect(find.byType(SwitchListTile), findsNothing);
    expect(find.text('The admin approves new members'), findsOneWidget);
    expect(find.byTooltip('Rename group'), findsNothing);
    await tap(tester, find.text('Leave group'));
    await tap(tester, find.text('Leave'));
    expect(node.groups[gid]!.standing, Standing.left);
    expect(tester.takeException(), isNull);
  });

  group('voice calls:', () {
    setUp(FakeMedia.install);

    /// As Android does it, one step after the other.
    void pass(List<AppLifecycleState> steps) => steps.forEach(go);

    /// Time goes by. A call never settles: its picture keeps moving.
    Future<void> some(WidgetTester tester) async {
      for (var i = 0; i < 25; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        await tester.runAsync(() => settle(3));
      }
    }

    /// What [who]'s phone says about the group's call.
    Future<void> hear(
      WidgetTester tester,
      _Person who,
      String gid,
      String kind, [
      Map<String, Object> more = const {},
    ]) async {
      await tester.runAsync(() => node.links.rooms.onLink(who.id, {'k': kind, 'r': gid, ...more}));
      await some(tester);
    }

    Future<void> press(WidgetTester tester, Finder f) async {
      await tester.tap(f);
      await some(tester);
    }

    testWidgets('it rings: who calls which group; no, or too late', (tester) async {
      late String gid;
      await tester.runAsync(() async => (gid, _) = await joined());
      await tester.runAsync(() => node.markRead(gid));
      await show(
        tester,
        CallLayer(
          app: app,
          child: HomeScreen(app: app),
        ),
      );
      calls.clear();
      pass(const [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]);
      await tester.runAsync(() => node.links.rooms.onLink(maya.id, {'k': 'room-ring', 'r': gid, 'n': 'first'}));
      final n = calls.singleWhere((c) => c.method == 'notifyCall').arguments as Map;
      expect((n['cid'], n['name'], n['text'], n['video']), (gid, 'Hiking trip', 'Maya is calling the group', false));
      pass(const [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]);
      await some(tester);
      expect(find.text('Maya is calling the group'), findsOneWidget);
      expect(find.textContaining('Also in the call'), findsNothing);
      await hear(tester, kai, gid, 'room-in', {
        'in': [maya.id],
      });
      expect(find.text('Also in the call: Kai'), findsOneWidget);
      await press(tester, find.byIcon(Icons.call_end));
      expect(app.rtc!.call.value, isNull);
      expect(find.byType(GroupCallScreen), findsNothing);
      // Home says that it goes on, instead of the last line.
      expect(find.text('Voice call going on'), findsOneWidget);
      await hear(tester, maya, gid, 'room-out');
      await hear(tester, kai, gid, 'room-out');
      expect(find.text('Voice call going on'), findsNothing);
      expect(find.text('Maya: Declined voice call'), findsOneWidget);

      await hear(tester, maya, gid, 'room-ring', {'n': 'second'});
      expect(find.byType(GroupCallScreen), findsOneWidget);
      await hear(tester, maya, gid, 'room-out');
      expect(find.byType(GroupCallScreen), findsNothing);
      await tester.pumpAndSettle();
      expect(find.text('Maya: Missed voice call'), findsOneWidget);

      // Both are in the list of calls, under the group's name.
      await tester.tap(find.text('Calls'));
      await tester.pumpAndSettle();
      expect(find.text('Hiking trip'), findsNWidgets(2));
      expect(find.textContaining(' · Missed'), findsOneWidget);
      expect(find.textContaining(' · Declined'), findsOneWidget);
      expect(tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.call_outlined).first).onPressed, isNull);
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 20)); // who left is remembered for a while
    });

    testWidgets('I call: who comes, who does not, and once more', (tester) async {
      late String gid;
      await tester.runAsync(() async => (gid, _) = await joined());
      await show(
        tester,
        CallLayer(
          app: app,
          child: ChatScreen(app: app, cid: gid),
        ),
      );
      expect(callButton(tester).onPressed, isNull);
      expect(callButton(tester, 'Video call').onPressed, isNull);
      node.links.near.add(maya.id);
      node.links.found();
      await some(tester);
      await press(tester, find.byTooltip('Voice call'));
      final s = app.rtc!.call.value! as RoomCall;
      expect((s.outgoing, s.phase), (true, 'calling'));
      expect(find.text('Calling…'), findsNWidgets(3)); // the call, Maya and Kai
      expect(find.text('You'), findsOneWidget);
      List<Object?> sound() => [
        for (final c in calls)
          if (c.method == 'ringback') c.arguments,
      ];
      expect(sound(), isEmpty);
      await hear(tester, maya, gid, 'room-rings');
      expect(find.text('Ringing…'), findsNWidgets(2)); // the call, and Maya
      expect(sound(), [true]);
      await hear(tester, kai, gid, 'room-no', {'w': 'declined'});
      expect(find.text('Kai · Declined'), findsOneWidget);
      expect(find.text('Not in the call'), findsOneWidget);
      await hear(tester, maya, gid, 'room-in', {'in': <String>[]});
      expect(find.text('Connecting…'), findsOneWidget);

      // The sound is there: only the pretend phones of groups_test.dart have one.
      s.people[maya.id]!
        ..seat = Seat.talking
        ..speaking = true;
      s
        ..started = DateTime.now().subtract(const Duration(seconds: 65))
        ..set('active');
      await some(tester);
      expect(find.textContaining('2 people · 1:0'), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('speaking')), findsOneWidget);
      await hear(tester, maya, gid, 'room-in', {
        'in': [node.me!.id],
        'm': true,
      });
      expect(find.bySemanticsLabel(RegExp('muted')), findsOneWidget);
      await press(tester, find.byIcon(Icons.mic));
      expect((s.muted, find.text('Unmute').evaluate().length), (true, 1));
      expect(find.bySemanticsLabel(RegExp('muted')), findsNWidgets(2));

      await press(tester, find.text('Kai · Declined'));
      expect(s.people[kai.id]!.seat, Seat.away);
      expect(find.text('Calling…'), findsOneWidget);
      expect(find.text('Not in the call'), findsNothing);
      await press(tester, find.byIcon(Icons.call_end));
      await tester.pumpAndSettle();
      expect(find.byType(GroupCallScreen), findsNothing);
      expect(find.textContaining('1 min'), findsOneWidget);
      // Kai's phone never heard of it. Maya's did.
      expect(
        [
          for (final o in node.links.out)
            if (o.$2 == 'group-rang') o.$1,
        ],
        [kai.id],
      );
      await hear(tester, maya, gid, 'room-out');
      expect(FakeMedia.open, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 20)); // who left is remembered for a while
    });

    testWidgets('one is going on: the chat says so, and I can join', (tester) async {
      late String gid;
      await tester.runAsync(() async => (gid, _) = await joined());
      await show(
        tester,
        CallLayer(
          app: app,
          child: ChatScreen(app: app, cid: gid),
        ),
      );
      expect(find.text('Join'), findsNothing);
      await hear(tester, maya, gid, 'room-in', {
        'in': [kai.id],
      });
      expect(find.text('Voice call going on'), findsOneWidget);
      expect(find.text('Maya, Kai'), findsOneWidget);
      expect(callButton(tester).onPressed, isNotNull);
      await press(tester, find.text('Join'));
      final s = app.rtc!.call.value! as RoomCall;
      expect((s.outgoing, s.inside.length), (false, 2));
      expect(find.text('Connecting…'), findsNWidgets(3));
      expect(find.text('Not in the call'), findsNothing);

      // Taken out of the group: it is over here at once, and nothing is offered.
      await live(tester, () async {
        final all = node.groups[gid]!.members.toList();
        final out = await page(
          4,
          [all[0], all[1]],
          out: [await Notice.sign(maya.me.edSeed, gid, node.me!.id, 4, left: false)],
        );
        await ring(maya, 'group-out', out.noticeFor(node.me!.id)!);
      });
      expect(app.rtc!.call.value, isNull);
      expect(find.byType(GroupCallScreen), findsNothing);
      expect(find.text('Voice call going on'), findsNothing);
      expect(find.byTooltip('Voice call'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 20)); // who left is remembered for a while
    });

    /// On the call screen, not in the chat under it.
    Finder button(IconData icon) => find.descendant(of: find.byType(GroupCallScreen), matching: find.byIcon(icon));

    testWidgets('a video call: everyone has a tile, a tap makes one large, and cameras come and go', (tester) async {
      late String gid;
      await tester.runAsync(() async => (gid, _) = await joined());
      node.links.near.add(maya.id);
      await show(
        tester,
        CallLayer(
          app: app,
          child: ChatScreen(app: app, cid: gid),
        ),
      );
      calls.clear();
      List<Object?> told(String what, [String? of]) => [
        for (final c in calls)
          if (c.method == what) of == null ? c.arguments : (c.arguments as Map)[of],
      ];
      await press(tester, find.byTooltip('Video call'));
      final s = app.rtc!.call.value! as RoomCall;
      expect((s.video, s.films, s.outgoing), (true, true, true));
      expect(told('keepScreenOn'), [true]);
      expect(told('callActive', 'video').last, isTrue);

      // Alone in it: my picture has the whole room, and those who may come stand under it.
      Finder tile(String id) => find.byKey(ValueKey(id));
      Rect at(String id) => tester.getRect(tile(id));
      final me = node.me!.id, room = at(me);
      expect((room.left, room.width), (8.0, tester.getSize(find.byType(GroupCallScreen)).width - 16));
      expect(find.text('Calling…'), findsOneWidget);
      expect(find.text('Maya · Calling…'), findsOneWidget);
      final mine = tester.widget<RTCVideoView>(find.byType(RTCVideoView));
      expect((identical(mine.videoRenderer, s.picture), mine.mirror), (true, true));
      // Until the camera shows something, there is my photo.
      double seen() => tester
          .widget<Opacity>(find.ancestor(of: find.byType(RTCVideoView), matching: find.byType(Opacity)).first)
          .opacity;
      expect(seen(), 0);
      s.picture!.value = s.picture!.value.copyWith(width: 360, height: 640, renderVideo: true);
      await tester.pump();
      expect(seen(), 1);

      await hear(tester, maya, gid, 'room-in', {'in': <String>[], 'cam': true, 'v': true});
      await hear(tester, kai, gid, 'room-in', {
        'in': [maya.id],
        'm': true,
      });
      await tester.pump(const Duration(milliseconds: 400));
      // Three: two above, and mine alone in the middle under them. None covers another.
      expect((at(kai.id).top, at(maya.id).top, at(me).center.dx), (room.top, room.top, room.center.dx));
      expect(at(me).top, greaterThan(at(kai.id).bottom));
      expect(at(kai.id).right, lessThan(at(maya.id).left));
      expect((at(kai.id).size, at(me).size), (at(maya.id).size, at(maya.id).size));
      expect(find.text('Maya · Connecting…'), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('Kai, muted')), findsOneWidget);
      expect(find.text('Not in the call'), findsNothing);

      // A tap, and Maya is large; the others are small under her. Another brings them back.
      await press(tester, tile(maya.id));
      await tester.pump(const Duration(milliseconds: 400));
      expect((at(maya.id).topLeft, at(maya.id).width), (room.topLeft, room.width));
      for (final id in [me, kai.id]) {
        expect((at(id).width, at(id).top > at(maya.id).bottom), (84.0, true));
      }
      await press(tester, tile(maya.id));
      await tester.pump(const Duration(milliseconds: 400));
      expect(at(maya.id).size, at(me).size);

      // The front camera and the other one; and no camera, but the loudspeaker's button.
      expect((find.text('Flip').evaluate().length, find.text('Speaker').evaluate().length), (1, 0));
      await press(tester, button(Icons.cameraswitch_outlined));
      expect(FakeMedia.asked, contains('mediaStreamTrackSwitchCamera'));
      await press(tester, button(Icons.videocam));
      await some(tester);
      expect((s.films, s.camera, find.byType(RTCVideoView).evaluate().length), (false, false, 0));
      expect((find.text('Flip').evaluate().length, find.text('Speaker').evaluate().length), (0, 1));
      expect(told('callActive', 'video').last, isFalse);
      expect(told('keepScreenOn'), [true], reason: 'Maya can still be seen');

      // Her camera goes off as well: faces again, as in a voice call.
      await hear(tester, maya, gid, 'room-in', {
        'in': [me, kai.id],
      });
      expect(find.text('End-to-end encrypted · Skibo'), findsOneWidget);
      expect(told('keepScreenOn'), [true, false]);
      // Not allowed to use the camera: it says so, and the call goes on.
      FakeMedia.camera = false;
      await press(tester, button(Icons.videocam_off));
      expect(find.textContaining('can’t use the camera'), findsOneWidget);
      expect((s.phase == 'ended', s.camera), (false, false));

      await press(tester, button(Icons.call_end));
      for (final p in [maya, kai]) {
        await hear(tester, p, gid, 'room-out');
      }
      await tester.pumpAndSettle();
      expect(find.textContaining('Video call', findRichText: true), findsOneWidget);
      expect(FakeMedia.open, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 20)); // who left is remembered for a while
    });

    testWidgets('a video call rings: my own picture behind it, and three answers', (tester) async {
      late String gid;
      await tester.runAsync(() async => (gid, _) = await joined());
      messenger.setMockMethodCallHandler(_channel, (c) async {
        calls.add(c);
        return c.method == 'callAccess' ? true : null;
      });
      await show(
        tester,
        CallLayer(
          app: app,
          child: ChatScreen(app: app, cid: gid),
        ),
      );
      await hear(tester, maya, gid, 'room-ring', {'n': 'first', 'v': true});
      final s = app.rtc!.call.value! as RoomCall;
      expect(find.text('Maya is video calling the group'), findsOneWidget);
      expect((s.picture != null, find.byType(RTCVideoView).evaluate().length), (true, 1));
      for (final what in ['Decline', 'Voice only', 'Accept']) {
        expect(find.text(what), findsOneWidget);
      }
      // Out of sight, Android wants the camera back.
      pass(const [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]);
      await some(tester);
      expect(s.picture, isNull);
      expect((calls.lastWhere((c) => c.method == 'notifyCall').arguments as Map)['video'], isTrue);
      pass(const [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]);
      await some(tester);
      expect(s.picture, isNotNull);
      await press(tester, button(Icons.call));
      expect((s.phase, s.films, s.camera), ('connecting', false, false));
      await press(tester, button(Icons.call_end));

      // Not answered: the chat says that it goes on. Joining is without a camera.
      await hear(tester, maya, gid, 'room-in', {'in': <String>[], 'v': true});
      expect(find.text('Video call going on'), findsOneWidget);
      await press(tester, find.text('Join'));
      expect((app.rtc!.call.value! as RoomCall).films, isFalse);
      await press(tester, button(Icons.call_end));
      await hear(tester, maya, gid, 'room-ring', {'n': 'second', 'v': true});
      await press(tester, button(Icons.videocam));
      expect((app.rtc!.call.value! as RoomCall).films, isTrue);
      await press(tester, button(Icons.call_end));
      await hear(tester, maya, gid, 'room-out');
      expect(FakeMedia.open, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 20));
    });

    test('tiles: all inside the room, none over another, as large as can be', () {
      for (final room in const [Size(384, 600), Size(344, 420), Size(780, 200)]) {
        for (var n = 1; n <= 8; n++) {
          for (final large in [null, for (var i = 0; i < n && n > 1; i++) i]) {
            final all = tilesFor(n, room, large);
            expect(all.length, n);
            for (final (i, r) in all.indexed) {
              final why = '$n in $room, large: $large, tile $i: $r';
              expect(r.width > 20 && r.height > 20, isTrue, reason: why);
              expect(
                r.left > -.01 && r.top > -.01 && r.right < room.width + .01 && r.bottom < room.height + .01,
                isTrue,
                reason: why,
              );
              for (final o in all.skip(i + 1)) {
                expect(r.deflate(.01).overlaps(o.deflate(.01)), isFalse, reason: '$why over $o');
              }
            }
          }
        }
      }
      Set<double> columns(int n) => {for (final r in tilesFor(n, const Size(384, 600))) r.width.roundToDouble()};
      expect(
        [
          for (final n in [1, 2, 4, 6, 8]) columns(n).single,
        ],
        [384.0, 384.0, 188.0, 188.0, 123.0],
      );
    });

    testWidgets('no microphone: it says why', (tester) async {
      late String gid;
      await tester.runAsync(() async => (gid, _) = await joined());
      node.links.near.add(kai.id);
      FakeMedia.allowed = false;
      await show(
        tester,
        CallLayer(
          app: app,
          child: ChatScreen(app: app, cid: gid),
        ),
      );
      await press(tester, find.byTooltip('Voice call'));
      expect(find.text('Skibo needs microphone access for calls.'), findsOneWidget);
      expect(find.byType(GroupCallScreen), findsNothing);
      await tester.pumpAndSettle();
      expect(find.textContaining('Couldn’t connect', findRichText: true), findsOneWidget);
      await tester.pump(const Duration(seconds: 20));
    });
  });

  testWidgets('names stand out on their bubbles, light and dark, and long ones fit', (tester) async {
    for (final b in Brightness.values) {
      late BuildContext at;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: b),
          home: Builder(
            builder: (c) {
              at = c;
              return const SizedBox();
            },
          ),
        ),
      );
      final (bubble, _) = theirColors(at);
      for (var i = 0; i < 40; i++) {
        expect(_contrast(nameColor(at, 'someone $i'), bubble), greaterThan(4.5), reason: '$b, $i');
      }
    }
  });

  group('Android is told', () {
    List<MethodCall> notes() => [
      for (final c in calls)
        if (c.method == 'notifyMessage') c,
    ];

    test('of an invitation, and of messages with who wrote them', () async {
      // A second phone, and what lies between the two is carried by hand.
      folders.add(Directory.systemTemp.createTempSync('skibo_groups_ui'));
      final other = _Node(folders.last);
      await other.load();
      await other.createIdentity('Lena');
      final lena = _Person(other.me!), me = _Person(node.me!);
      contact(lena);
      other.contacts[me.id] = Contact(me.card, const [], groups: true);
      Future<void> carry() async {
        for (final (from, to) in [(other, node), (node, other), (other, node)]) {
          final all = [...from.links.out.where((o) => o.$1 == to.me!.id)];
          from.links.out.clear();
          for (final (_, type, body) in all) {
            if (type == 'message') {
              final id = await to.receive(from.me!.id, body);
              if (id != null) await from.ack(to.me!.id, id);
            } else {
              await to.arriving.onRing!(from.me!.id, type, body);
            }
          }
          await settle(20);
        }
      }

      go(AppLifecycleState.paused);
      final gid = (await other.createGroup('Book club', invite: [me.id])).id;
      await carry();
      await settle(500);
      var n = notes().single.arguments as Map;
      expect((n['cid'], n['name'], n['reply']), (gid, 'Book club', false));
      expect(n['texts'], ['Lena invited you to join']);

      await node.joinGroup(gid);
      await node.markRead(gid);
      await carry();
      calls.clear();
      final m = await other.sendText(gid, 'Which book?');
      await other.sendText(gid, 'Any ideas?');
      await carry();
      await settle(500);
      n = notes().single.arguments as Map;
      expect(n['texts'], ['You joined the group', 'Lena: Which book?', 'Lena: Any ideas?']);
      expect((m.st, n['reply']), ('delivered', true));

      // Answered from the notification.
      await messenger.handlePlatformMessage(
        _channel.name,
        const StandardMethodCodec().encodeMethodCall(MethodCall('reply', {'cid': gid, 'text': ' Dune '})),
        (_) {},
      );
      await settle(100);
      expect(node.groups[gid]!.unread, 0);
      await carry();
      expect([for (final m in await other.messages(gid)) m.text], ['', '', '', 'Which book?', 'Any ideas?', 'Dune']);
      expect(m.st, 'seen');
    });

    test('nothing of who comes and goes, but that I am out', () async {
      final (gid, all) = await joined();
      await node.markRead(gid);
      go(AppLifecycleState.paused);
      await settle(500);
      calls.clear();
      await ring(maya, 'group-state', {
        'g': gid,
        ...(await page(
          4,
          [all[0], all[2]],
          out: [await Notice.sign(maya.me.edSeed, gid, kai.id, 4, left: false)],
        )).toJson(),
      });
      await settle(500);
      expect(notes(), isEmpty);
      expect(node.newsText(node.groups[gid]!, (await node.messages(gid)).last), 'Maya removed Kai');
      final out = await page(5, [all[0]], out: [await Notice.sign(maya.me.edSeed, gid, node.me!.id, 5, left: false)]);
      await ring(maya, 'group-out', out.noticeFor(node.me!.id)!);
      await settle(500);
      final n = notes().single.arguments as Map;
      expect((n['texts'] as List).single, 'Maya removed you from the group');
      expect(n['reply'], isFalse);
      // A tap on it opens the group, and an answer goes nowhere.
      await messenger.handlePlatformMessage(
        _channel.name,
        const StandardMethodCodec().encodeMethodCall(MethodCall('open', gid)),
        (_) {},
      );
      await settle();
      expect(app.takeOpen(), gid);
    });
  });

  test('an invitation from someone who is not in my contacts goes unseen', () async {
    node.contacts[maya.id]!.known = false;
    await invited();
    expect(node.groups, isEmpty);
  });
}
