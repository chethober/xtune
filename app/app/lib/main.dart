import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'core/core_client.dart';
import 'core/desktop_tray.dart';
import 'screens/add_sub.dart';
import 'screens/check.dart';
import 'screens/home.dart';
import 'screens/lock.dart';
import 'screens/onboarding.dart';
import 'screens/manage.dart';
import 'screens/settings.dart';
import 'state/app_state.dart';
import 'ui/glass.dart';
import 'ui/i18n.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  LicenseRegistry.addLicense(() async* {
    for (final f in ['Inter', 'Vazirmatn', 'JetBrainsMono']) {
      yield LicenseEntryWithLineBreaks([f], await rootBundle.loadString('assets/fonts/$f-OFL.txt'));
    }
  });
  final state = AppState(CoreClient.instance);
  // errors the app carries on after go to the crash log (Settings → Diagnostics)
  // keep the previous handler so integration tests can still finish after a failure
  final previousOnError = FlutterError.onError;
  FlutterError.onError = (d) {
    if (previousOnError != null) {
      previousOnError(d);
    } else {
      FlutterError.presentError(d);
    }
    unawaited(state.recordError('flutter${d.context != null ? ': ${d.context}' : ''}', d.exception, d.stack));
  };
  PlatformDispatcher.instance.onError = (e, st) {
    unawaited(state.recordError('dart', e, st));
    return true;
  };
  await state.init();
  runApp(XtuneApp(state: state));
  // the desktop integration test needs the process to exit when the window closes
  if (Platform.environment['XTUNE_INTEGRATION_TEST'] != '1') DesktopTray.init(state);
}

String? _look;

/// Sets the palette and the language from the settings. Screens read colors and strings from
/// statics (X, T), which no widget depends on, so on a change every element is rebuilt now,
/// not just the ones that happen to listen to the state (the rest would keep the old look until
/// something else rebuilt them, such as switching tabs).
void applyLook(AppState state, {bool rebuild = true}) {
  final st = state.settings;
  final system = WidgetsBinding.instance.platformDispatcher.platformBrightness;
  final look = '${st.theme}|${st.accent}|${st.lang}|$system';
  if (look == _look) return;
  final first = _look == null;
  _look = look;
  T.lang = st.lang;
  X.p = Palette.of(st.theme, st.accent, system);
  if (first || !rebuild) return;
  void mark(Element e) {
    e.markNeedsBuild();
    e.visitChildren(mark);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(mark);
}

/// Gives the screens the app state.
class AppScope extends InheritedNotifier<AppState> {
  const AppScope({super.key, required AppState state, required super.child}) : super(notifier: state);

  /// The app state. Hidden tabs skip the subscription so they do not rebuild on every poll.
  /// [listen] false reads the state without rebuilding when it changes.
  static AppState of(BuildContext context, {bool listen = true}) {
    if (!listen) return context.getInheritedWidgetOfExactType<AppScope>()!.notifier!;
    final tab = context.dependOnInheritedWidgetOfExactType<TabActive>();
    final scope = tab == null || tab.active
        ? context.dependOnInheritedWidgetOfExactType<AppScope>()!
        : context.getInheritedWidgetOfExactType<AppScope>()!;
    return scope.notifier!;
  }
}

/// Whether the surrounding shell tab is the one on screen.
class TabActive extends InheritedWidget {
  const TabActive({super.key, required this.active, required super.child});
  final bool active;

  @override
  bool updateShouldNotify(TabActive old) => active != old.active;
}

class XtuneApp extends StatefulWidget {
  const XtuneApp({super.key, required this.state});
  final AppState state;

  @override
  State<XtuneApp> createState() => _XtuneAppState();
}

class _XtuneAppState extends State<XtuneApp> {
  late bool _onboarded;
  late bool _empty;
  String? _themeKey;

  // Theme and language live in statics, so a look change rebuilds this root; other state
  // updates stay inside the screens that display them.
  void _changed() {
    applyLook(widget.state);
    final onboarded = widget.state.settings.onboarded;
    final empty = widget.state.subs.isEmpty;
    final themeKey = '${widget.state.settings.theme}|${widget.state.settings.accent}|${widget.state.settings.lang}';
    if (onboarded == _onboarded && empty == _empty && themeKey == _themeKey) return;
    _onboarded = onboarded;
    _empty = empty;
    _themeKey = themeKey;
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    applyLook(widget.state, rebuild: false);
    _onboarded = widget.state.settings.onboarded;
    _empty = widget.state.subs.isEmpty;
    _themeKey = '${widget.state.settings.theme}|${widget.state.settings.accent}|${widget.state.settings.lang}';
    widget.state.addListener(_changed);
  }

  @override
  void dispose() {
    widget.state.removeListener(_changed);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    applyLook(state, rebuild: false);
    return AppScope(
      state: state,
      child: MaterialApp(
        title: 'xtune',
        debugShowCheckedModeBanner: false,
        theme: appTheme(),
        builder: (context, child) => Directionality(textDirection: T.rtl ? TextDirection.rtl : TextDirection.ltr, child: child!),
        // the first run shows the guide; the app lock, when on, covers everything
        home: !_onboarded && _empty ? const Onboarding() : const LockGate(scope: 'app', child: Shell()),
      ),
    );
  }
}

class Shell extends StatefulWidget {
  const Shell({super.key});
  @override
  State<Shell> createState() => _ShellState();
}

class _ShellState extends State<Shell> with WidgetsBindingObserver {
  int index = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (Platform.isAndroid) {
      AndroidCore.channel.setMethodCallHandler((call) async {
        if (call.method == 'link' && mounted) await _openLink(call.arguments as String?);
      });
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        try {
          await _openLink(await AndroidCore.channel.invokeMethod<String>('initialLink'));
        } on PlatformException catch (_) {}
      });
    }
  }

  /// An xtune://import?url=… link: add the subscription it carries.
  Future<void> _openLink(String? link) async {
    if (link == null || !link.startsWith('xtune://') || !mounted) return;
    if (link.startsWith('xtune://manage')) {
      go(2); // the server widget
      return;
    }
    if (link.startsWith('xtune://connect')) {
      // the notification Android's background limits leave: connect now, from the foreground
      go(0);
      final s = AppScope.of(context, listen: false);
      if (!s.connected && !s.busy) await s.connect();
      return;
    }
    await showAddSub(context, initial: link);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangePlatformBrightness() => AppScope.of(context, listen: false).themeChanged(); // "system" theme follows it

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    Lock.lifecycle(s);
    final state = AppScope.of(context, listen: false);
    switch (s) {
      case AppLifecycleState.resumed:
      case AppLifecycleState.inactive:
        // inactive: a dialog or the notification shade; the window is still in use
        state.setForeground(true);
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        state.setForeground(false);
    }
    if (s == AppLifecycleState.detached && !Platform.isAndroid) {
      final core = CoreClient.instance;
      if (core is DesktopCore) core.shutdown();
    }
  }

  void go(int i) => setState(() => index = i);

  @override
  Widget build(BuildContext context) {
    final tabs = [
      TabItem(Icons.shield_outlined, T.s('home')),
      TabItem(Icons.monitor_heart_outlined, T.s('check')),
      TabItem(Icons.dns_outlined, T.s('manage')),
      TabItem(Icons.tune_rounded, T.s('settings')),
    ];
    // one tab bar at the bottom everywhere; each page lays itself out the same way (XPage): one
    // centred column, or on wide windows a column with a side pane beside it
    final body = IndexedStack(
      index: index,
      children: [
        TabActive(active: index == 0, child: TickerMode(enabled: index == 0, child: const HomeScreen())),
        TabActive(active: index == 1, child: TickerMode(enabled: index == 1, child: const CheckScreen())),
        TabActive(active: index == 2, child: TickerMode(enabled: index == 2, child: const LockGate(scope: 'manage', child: ManageScreen()))),
        TabActive(active: index == 3, child: TickerMode(enabled: index == 3, child: const SettingsScreen())),
      ],
    );
    return Scaffold(
      backgroundColor: Colors.transparent,
      extendBody: true,
      body: Backdrop(child: SafeArea(bottom: false, child: body)),
      bottomNavigationBar: SafeArea(
        top: false,
        child: Center(
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: FloatingTabBar(items: tabs, index: index, onTap: go),
          ),
        ),
      ),
    );
  }
}
