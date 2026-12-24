import 'package:material_ui/material_ui.dart';

import 'app_state.dart';
import 'ui/call.dart';
import 'ui/chat.dart';
import 'ui/contacts.dart';
import 'ui/home.dart';
import 'ui/onboarding.dart';
import 'ui/widgets.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final app = await AppState.boot();
  runApp(SkiboApp(app: app));
}

class SkiboApp extends StatefulWidget {
  final AppState app;
  const SkiboApp({super.key, required this.app});
  @override
  State<SkiboApp> createState() => _SkiboAppState();
}

class _SkiboAppState extends State<SkiboApp> with WidgetsBindingObserver {
  final _nav = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.app.addListener(_openPending);
    WidgetsBinding.instance.addPostFrameCallback((_) => _openPending());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.app.removeListener(_openPending);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => widget.app.onLifecycle(state);

  /// A tapped notification opens its chat; a link opens Add contact.
  void _openPending() {
    final app = widget.app;
    final nav = _nav.currentState;
    if (!app.ready || nav == null) return;
    final open = app.takeOpen();
    if (open != null && app.openChat != open) {
      nav.popUntil((r) => r.isFirst);
      nav.push(MaterialPageRoute(builder: (_) => ChatScreen(app: app, cid: open)));
    }
    if (app.pendingLink != null) {
      final link = app.takeLink();
      nav.push(MaterialPageRoute(builder: (_) => AddContactScreen(app: app, initial: link)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    return ListenableBuilder(
      listenable: Listenable.merge([app, app.permissions]),
      builder: (context, _) => MaterialApp(
        navigatorKey: _nav,
        title: 'Skibo',
        debugShowCheckedModeBanner: false,
        // One of two looks, whatever the phone's dark mode: Midnight unless
        // Clear sky is chosen in Settings.
        theme: skiboTheme(app.prefs.theme),
        home: !app.ready
            ? OnboardingScreen(app: app)
            : app.permissionsToAsk
            ? PermissionsScreen(app: app)
            : HomeScreen(app: app),
        builder: (context, child) =>
            !app.ready ? child! : CallLayer(app: app, child: child!),
      ),
    );
  }
}
