import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../main.dart';
import '../state/app_state.dart';
import '../state/models.dart';
import '../ui/glass.dart';
import '../ui/i18n.dart';
import '../ui/locations.dart';
import '../ui/power_button.dart';
import '../ui/route_map.dart';
import 'add_sub.dart';
import 'home.dart';
import 'options.dart' show UsagePage;
import 'settings.dart' show updateNow;

/// Three simpler takes on the home tab, built from the same pieces as [HomeScreen] (the power
/// button, the route map, the subscription chip, the usage numbers) and the same state.
///
/// All three drop the Auto / Pick switch, the "Using now" card and the stack of banners. Picking
/// where to exit is one place instead: a location row that opens a sheet with the map (tap a
/// place) and the places with their delays, and "All configs" for everything else.
///
///   A  one tap     the button, one location row, one banner. No map on the page.
///   B  map first   the map is the page; a smaller button sits on its corner.
///   C  list first  a compact button and the places listed right on the page.
///
/// Run one with `flutter run --dart-define=HOME_VARIANT=a` (or b, c); see main.dart.

// ------------------------------------------------------------------ shared

/// The live numbers every variant shows: transfer speeds, and whether a captive portal is in the
/// way. The same ticks as [HomeScreen]'s state.
mixin HomeTelemetry<T extends StatefulWidget> on State<T> {
  int _lastUp = 0, _lastDown = 0;
  double upRate = 0, downRate = 0;
  DateTime _lastAt = DateTime.now();
  Timer? _tick;
  bool captive = false;
  int _ticks = 0;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => _rates());
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  void _rates() {
    if (!mounted) return;
    if (_ticks++ % 5 == 0 && !AppScope.of(context).connected) {
      AppScope.of(context).captivePortal().then((v) {
        if (mounted && v != captive) setState(() => captive = v);
      });
    }
    final st = AppScope.of(context).status;
    final up = (st['up'] as num?)?.toInt() ?? 0, down = (st['down'] as num?)?.toInt() ?? 0;
    final now = DateTime.now();
    final secs = now.difference(_lastAt).inMilliseconds / 1000;
    if (secs > 0 && up >= _lastUp && down >= _lastDown) {
      setState(() {
        upRate = (up - _lastUp) / secs;
        downRate = (down - _lastDown) / secs;
      });
    }
    _lastUp = up;
    _lastDown = down;
    _lastAt = now;
  }
}

/// What needs attention, most urgent first: an error, a captive portal, nearly out of data or
/// time, an update. [first] keeps only the most urgent.
List<Widget> homeAlerts(BuildContext context, AppState s, {required bool captive, bool first = false}) {
  final sub = s.sub;
  final out = <Widget>[];
  if (s.error != null) out.add(Notice(s.error!));
  if (s.connected && (s.status['error'] as String?)?.isNotEmpty == true) {
    out.add(Notice(s.status['error'] as String, color: X.warn, icon: Icons.info_outline_rounded));
  }
  if (captive && !s.connected) {
    out.add(
      Glass(
        child: Row(
          children: [
            Icon(Icons.wifi_password_rounded, color: X.warn),
            const SizedBox(width: Space.m),
            Expanded(child: Text(T.s('captiveHint'), style: Type.secondary)),
            TextButton(
              onPressed: () => launchUrl(Uri.parse('http://neverssl.com'), mode: LaunchMode.externalApplication),
              child: Text(T.s('captiveSignIn')),
            ),
          ],
        ),
      ),
    );
  }
  final quota = sub == null ? null : quotaWarning(sub);
  if (quota != null) out.add(Notice(quota, color: X.warn, icon: Icons.data_usage_rounded));
  if (s.update != null && s.settings.updateMode != 'off') {
    out.add(
      Glass(
        child: Row(
          children: [
            Icon(Icons.system_update_rounded, color: X.accent),
            const SizedBox(width: Space.m),
            Expanded(child: Text(T.s('updateAvailable', {'v': s.update!['latest'] ?? ''}), style: Type.body)),
            TextButton(onPressed: () => updateNow(context), child: Text(T.s('updateShort'))),
          ],
        ),
      ),
    );
  }
  final shown = first ? out.take(1) : out;
  return [
    for (final w in shown) ...[const SizedBox(height: Space.m), w],
  ];
}

/// Picks the best config that exits in [cc] (a tap on the map).
void pickLocation(AppState s, String cc) {
  final id = locationsOf(s).where((l) => l.cc == cc).firstOrNull?.pickId;
  if (id != null) s.select(id);
}

/// The button at another size: the same widget, drawn smaller.
Widget compactPower(AppState s, double size) => SizedBox(
  width: size,
  height: size,
  child: FittedBox(
    child: PowerButton(
      on: s.connected,
      busy: s.busy,
      label: s.connected ? T.s('disconnect') : T.s('connect'),
      onTap: s.busy ? null : s.toggle,
    ),
  ),
);

/// The network the device is on, as a quiet line.
class NetworkLine extends StatelessWidget {
  const NetworkLine({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final n = state.network;
    if (n == null) return const SizedBox.shrink();
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(Icons.wifi_rounded, size: 14, color: X.muted),
        const SizedBox(width: 6),
        Flexible(
          child: Text('${n['name'] ?? ''} · ${n['asn'] ?? ''}', style: Type.secondary, overflow: TextOverflow.ellipsis),
        ),
      ],
    );
  }
}

/// Download and upload speed on one line.
class SpeedLine extends StatelessWidget {
  const SpeedLine({super.key, required this.down, required this.up});
  final double down, up;

  @override
  Widget build(BuildContext context) {
    final style = Type.number.copyWith(fontSize: 13);
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(Icons.arrow_downward_rounded, size: 16, color: X.muted),
        const SizedBox(width: 4),
        Text('${fmtBytes(down)}/s', style: style),
        const SizedBox(width: Space.xl),
        Icon(Icons.arrow_upward_rounded, size: 16, color: X.muted),
        const SizedBox(width: 4),
        Text('${fmtBytes(up)}/s', style: style),
      ],
    );
  }
}

/// The subscription's usage as a thin bar and one line; a tap opens the usage page.
class UsageLine extends StatelessWidget {
  const UsageLine({super.key, required this.state, required this.sub});
  final AppState state;
  final Sub sub;

  @override
  Widget build(BuildContext context) {
    final u = sub.usage;
    final days = u.daysLeft;
    final color = u.fraction >= 1 ? X.bad : (u.fraction >= 0.85 ? X.warn : X.accent);
    final text = [
      u.quota > 0 ? T.s('ofQuota', {'used': fmtBytes(u.used), 'quota': fmtBytes(u.quota)}) : T.s('used', {'used': fmtBytes(u.used)}),
      if (days != null) (days < 0 ? T.s('expired') : T.s('expiresIn', {'n': days})),
    ].join(' · ');
    return InkWell(
      borderRadius: BorderRadius.circular(Radii.m),
      onTap: () => pushPage(context, AppScope(state: state, child: const UsagePage())),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: Space.s),
        child: Column(
          children: [
            if (u.quota > 0) ...[Bar(fraction: u.fraction, color: color, height: 4), const SizedBox(height: 6)],
            Text(text, style: Type.caption.copyWith(color: days != null && days < 3 ? X.warn : X.muted), textAlign: TextAlign.center),
          ],
        ),
      ),
    );
  }
}

/// The page's header actions: the subscription chip and its refresh button.
List<Widget> _headerActions(AppState s) {
  final sub = s.sub;
  if (sub == null) return const [];
  return [SubChip(state: s), if (!sub.local) RefreshSub(state: s, sub: sub)];
}

/// The big button and everything under it, for variant A (and B when no config says where it goes).
List<Widget> _bigButtonBody(BuildContext context, AppState s, {required VoidCallback onAllConfigs, required double up, required double down}) {
  return [
    const SizedBox(height: Space.xl),
    Center(
      child: PowerButton(
        on: s.connected,
        busy: s.busy,
        label: s.connected ? T.s('disconnect') : T.s('connect'),
        onTap: s.busy ? null : s.toggle,
      ),
    ),
    const SizedBox(height: Space.s),
    HomeStatusText(state: s),
    const SizedBox(height: Space.xl),
    LocationBar(state: s, onAllConfigs: onAllConfigs),
    if (s.connected) ...[const SizedBox(height: Space.m), SpeedLine(down: down, up: up)],
  ];
}

/// What goes beside the column on wide screens and under it on phones: usage, the network if
/// [network], and the most urgent banner. Giving the page a side also gives it the same wide frame
/// as every other tab (without one it would be a narrow column in the middle).
List<Widget> _sidePane(BuildContext context, AppState s, {required bool captive, bool network = false}) {
  final sub = s.sub;
  if (sub == null) return const [];
  return [
    const SizedBox(height: Space.s),
    UsageLine(state: s, sub: sub),
    if (network) NetworkLine(state: s),
    ...homeAlerts(context, s, captive: captive, first: true),
  ];
}

// ------------------------------------------------------------------ A: one tap

class HomeScreenA extends StatefulWidget {
  const HomeScreenA({super.key, required this.onOpenConfigs});
  final VoidCallback onOpenConfigs;
  @override
  State<HomeScreenA> createState() => _HomeScreenAState();
}

class _HomeScreenAState extends State<HomeScreenA> with HomeTelemetry<HomeScreenA> {
  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final sub = s.sub;
    return XPage(
      title: 'xtune',
      leading: Text('xtune', style: Type.wordmark),
      actions: _headerActions(s),
      side: _sidePane(context, s, captive: captive),
      children: [
        NetworkLine(state: s),
        if (sub == null) ...[const SizedBox(height: 48), HomeEmptyState(onAdd: () => showAddSub(context))] else
          ..._bigButtonBody(context, s, onAllConfigs: widget.onOpenConfigs, up: upRate, down: downRate),
      ],
    );
  }
}

// ------------------------------------------------------------------ B: map first

class HomeScreenB extends StatefulWidget {
  const HomeScreenB({super.key, required this.onOpenConfigs});
  final VoidCallback onOpenConfigs;
  @override
  State<HomeScreenB> createState() => _HomeScreenBState();
}

class _HomeScreenBState extends State<HomeScreenB> with HomeTelemetry<HomeScreenB> {
  static const _mapHeight = 270.0, _button = 96.0;

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final sub = s.sub;
    // no config says where it goes (no flags in the names): nothing to draw, so the plain layout
    final hasMap = sub != null && routesOf(s).isNotEmpty;
    return XPage(
      title: 'xtune',
      leading: Text('xtune', style: Type.wordmark),
      actions: _headerActions(s),
      side: _sidePane(context, s, captive: captive, network: true),
      children: [
        if (sub == null) ...[const SizedBox(height: 48), HomeEmptyState(onAdd: () => showAddSub(context))]
        else if (!hasMap)
          ..._bigButtonBody(context, s, onAllConfigs: widget.onOpenConfigs, up: upRate, down: downRate)
        else ...[
          // the map is the page; the button sits on its lower corner (the box is as tall as both,
          // so the part of the button below the map still takes taps)
          SizedBox(
            height: _mapHeight + _button / 2,
            child: Stack(
              children: [
                Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  height: _mapHeight,
                  child: RouteMap(state: s, framed: false, showRoutes: false, height: _mapHeight, onPickCountry: (cc) => pickLocation(s, cc)),
                ),
                PositionedDirectional(start: Space.m, top: Space.m, child: _StatusPill(state: s)),
                PositionedDirectional(end: Space.l, bottom: 0, child: compactPower(s, _button)),
              ],
            ),
          ),
          const SizedBox(height: Space.m),
          LocationBar(state: s, onAllConfigs: widget.onOpenConfigs),
          if (s.connected) ...[const SizedBox(height: Space.m), SpeedLine(down: downRate, up: upRate)],
        ],
      ],
    );
  }
}

/// Connected or not, and for how long, as a pill over the map.
class _StatusPill extends StatelessWidget {
  const _StatusPill({required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final on = state.connected;
    final since = (state.status['since'] as num?)?.toInt() ?? 0;
    final elapsed = since > 0 ? DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(since * 1000)) : Duration.zero;
    final text = state.busy
        ? T.s('connecting')
        : on
        ? '${T.s('connected')} · ${fmtDuration(elapsed)}'
        : T.s('notConnected');
    return Glass(
      radius: Radii.bar,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Dot(on ? X.accent : X.muted),
          const SizedBox(width: 8),
          Text(text, style: Type.secondary.copyWith(color: X.text, fontFeatures: const [FontFeature.tabularFigures()])),
        ],
      ),
    );
  }
}

// ------------------------------------------------------------------ C: list first

class HomeScreenC extends StatefulWidget {
  const HomeScreenC({super.key, required this.onOpenConfigs});
  final VoidCallback onOpenConfigs;
  @override
  State<HomeScreenC> createState() => _HomeScreenCState();
}

class _HomeScreenCState extends State<HomeScreenC> with HomeTelemetry<HomeScreenC> {
  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final sub = s.sub;
    return XPage(
      title: 'xtune',
      leading: Text('xtune', style: Type.wordmark),
      actions: _headerActions(s),
      side: _sidePane(context, s, captive: captive),
      children: [
        NetworkLine(state: s),
        if (sub == null) ...[const SizedBox(height: 48), HomeEmptyState(onAdd: () => showAddSub(context))]
        else ...[
          const SizedBox(height: Space.m),
          // the button and how it is going, side by side
          Glass(
            child: Row(
              children: [
                compactPower(s, 112),
                const SizedBox(width: Space.m),
                Expanded(child: _StatusBlock(state: s, up: upRate, down: downRate)),
              ],
            ),
          ),
          SectionLabel(T.s('location')),
          Group(
            children: [
              ...locationRows(s, onPick: s.select, limit: 5),
              ListTile(
                contentPadding: const EdgeInsetsDirectional.only(start: Space.l, end: Space.s),
                leading: Icon(Icons.public_rounded, color: X.accent),
                title: Text(T.s('routeMap')),
                trailing: Icon(Icons.chevron_right_rounded, color: X.muted),
                onTap: () => showLocationSheet(context, s, onAllConfigs: widget.onOpenConfigs),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

/// Status, time and speed, left-aligned beside the compact button.
class _StatusBlock extends StatelessWidget {
  const _StatusBlock({required this.state, required this.up, required this.down});
  final AppState state;
  final double up, down;

  @override
  Widget build(BuildContext context) {
    final on = state.connected;
    final since = (state.status['since'] as num?)?.toInt() ?? 0;
    final elapsed = since > 0 ? DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(since * 1000)) : Duration.zero;
    final where = state.settings.selected == null ? T.s('auto') : (currentLocation(state)?.cc ?? (state.activeConfig?.name ?? ''));
    final sub = state.busy
        ? T.s('connecting')
        : on
        ? '${fmtDuration(elapsed)} · $where'
        : T.s('tapToConnect');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(on ? T.s('connected') : T.s('notConnected'), style: Type.title.copyWith(color: on ? X.accent : X.text)),
        const SizedBox(height: 2),
        Text(sub, style: Type.secondary.copyWith(fontFeatures: const [FontFeature.tabularFigures()])),
        if (on) ...[
          const SizedBox(height: Space.s),
          Text('↓ ${fmtBytes(down)}/s   ↑ ${fmtBytes(up)}/s', style: Type.number.copyWith(fontSize: 13)),
        ],
      ],
    );
  }
}
