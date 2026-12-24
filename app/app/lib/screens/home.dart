import 'dart:async';
import 'dart:io';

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
import 'community.dart';
import 'configs.dart';
import 'manage.dart';
import 'options.dart';
import 'settings.dart' show updateNow;

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  int _lastUp = 0, _lastDown = 0;
  double _upRate = 0, _downRate = 0;
  DateTime _lastAt = DateTime.now();
  Timer? _tick;
  bool _captive = false;
  int _ticks = 0;
  bool _foreground = true;

  int _filter = 0;
  String? _countryFilter;
  String? _focus; // wide screens: config shown in the side inspector

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startTick();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _tick?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final on = state == AppLifecycleState.resumed || state == AppLifecycleState.inactive;
    if (_foreground == on) return;
    _foreground = on;
    if (on) {
      _startTick();
    } else {
      _tick?.cancel();
      _tick = null;
    }
  }

  void _startTick() {
    _tick?.cancel();
    if (!_foreground) return;
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => _rates());
  }

  void _rates() {
    if (!mounted || !_foreground) return;
    if (!TickerMode.valuesOf(context).enabled) return;
    final s = AppScope.of(context, listen: false);
    if (_ticks++ % 5 == 0 && !s.connected) {
      s.captivePortal().then((v) {
        if (mounted && v != _captive) setState(() => _captive = v);
      });
    }
    final st = s.status;
    final up = (st['up'] as num?)?.toInt() ?? 0, down = (st['down'] as num?)?.toInt() ?? 0;
    final now = DateTime.now();
    final secs = now.difference(_lastAt).inMilliseconds / 1000;
    var upRate = _upRate, downRate = _downRate;
    if (secs > 0 && up >= _lastUp && down >= _lastDown) {
      upRate = (up - _lastUp) / secs;
      downRate = (down - _lastDown) / secs;
    }
    _lastUp = up;
    _lastDown = down;
    _lastAt = now;
    if ((upRate - _upRate).abs() < 0.5 && (downRate - _downRate).abs() < 0.5) return;
    setState(() {
      _upRate = upRate;
      _downRate = downRate;
    });
  }

  void _pickCountry(AppState s, String cc) {
    final loc = locationsOf(s).where((l) => l.cc == cc).firstOrNull;
    if (loc == null) return;
    if (_countryFilter == cc) {
      setState(() => _countryFilter = null);
    } else {
      setState(() => _countryFilter = cc);
    }
    if (loc.pickId != null) s.select(loc.pickId);
  }

  void _selectAuto(AppState s) {
    setState(() => _countryFilter = null);
    s.select(null);
  }

  @override
  Widget build(BuildContext context) {
    final s = AppScope.of(context);
    final sub = s.sub;
    final wide = twoPane(context);
    final all = sub?.allConfigs ?? [];
    // Clear stale country filter if subscription switched and no longer has that country.
    if (_countryFilter != null && !locationsOf(s).any((l) => l.cc == _countryFilter)) {
      _countryFilter = null;
    }
    final shown = !wide
        ? null
        : all.where((c) => c.id == _focus).firstOrNull ?? s.activeConfig ?? all.where((c) => c.id == s.settings.selected).firstOrNull;
    final mapHeight = wide ? 290.0 : 256.0;
    final rows = sub == null ? const <ConfigRowData>[] : buildConfigRows(s, filter: _filter, countryFilter: _countryFilter);

    return XPage(
      title: 'xtune',
      leading: Text('xtune', style: Type.wordmark),
      onRefresh: sub == null || sub.local ? null : () => refreshSubNow(context, s, sub),
      actions: [
        if (sub != null) ...[
          SubChip(state: s),
          if (!sub.local) RefreshSub(state: s, sub: sub),
        ] else ...[
          RoundIconButton(icon: Icons.public_rounded, tooltip: T.s('communityBrowse'), onPressed: () => openCommunity(context)),
          RoundIconButton(icon: Icons.add_rounded, tooltip: T.s('addSub'), filled: true, onPressed: () => showAddSub(context)),
        ],
      ],
      itemCount: sub == null ? 0 : rows.length,
      itemBuilder: sub == null
          ? null
          : (context, i) => configRowCard(
                context,
                s,
                rows[i],
                onFocusConfig: (id) => setState(() => _focus = id),
              ),
      side: [
        if (wide)
          shown == null
              ? Glass(child: Text(T.s('pickToSee'), style: Type.secondary))
              : Glass(
                  child: StatefulBuilder(
                    builder: (ctx, setPane) => Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(shown.name, style: Type.title),
                        const SizedBox(height: Space.s),
                        configDetails(context, shown, setPane, close: () => setState(() => _focus = null), alive: () => mounted),
                      ],
                    ),
                  ),
                ),
      ],
      children: [
        if (sub == null) ...[
          const SizedBox(height: 48),
          HomeEmptyState(onAdd: () => showAddSub(context)),
          ..._homeAlerts(context, s, captive: _captive, first: true),
        ] else ...[
          // 1. Realistic interactive vector map with country borders & connect animations.
          RepaintBoundary(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(Radii.card),
              child: Stack(
                children: [
                  RouteMap(
                    state: s,
                    framed: false,
                    showRoutes: false,
                    height: mapHeight,
                    selectedCountry: _countryFilter,
                    onPickCountry: (cc) => _pickCountry(s, cc),
                  ),
                  PositionedDirectional(start: Space.m, top: Space.m, child: _StatusPill(state: s)),
                ],
              ),
            ),
          ),
          const SizedBox(height: Space.m),

          // 2. Compact dashboard strip: connect button, live stats, ISP/ASN, and usage.
          _DashboardCard(state: s, sub: sub, downRate: _downRate, upRate: _upRate),

          // Most urgent alert banner (if any).
          ..._homeAlerts(context, s, captive: _captive, first: true),

          // 3. Inline horizontal country list (no popup sheet).
          const SizedBox(height: Space.m),
          CountryStrip(
            state: s,
            countryFilter: _countryFilter,
            onSelectAuto: () => _selectAuto(s),
            onSelectCountry: (loc) => _pickCountry(s, loc.cc),
          ),

          // 4. Vertical list of all available configs (filtered by country chip when active).
          ConfigListSection(
            state: s,
            filter: _filter,
            countryFilter: _countryFilter,
            rows: rows,
            showRows: false,
            onFilterChanged: (i) => setState(() => _filter = i),
            onClearCountry: () => setState(() => _countryFilter = null),
            onFocusConfig: (id) => setState(() => _focus = id),
          ),
        ],
      ],
    );
  }
}

/// Connected or not, and for how long, as a compact pill over the map.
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
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Dot(on ? X.accent : (state.busy ? X.warn : X.muted)),
          const SizedBox(width: 8),
          Text(text, style: Type.secondary.copyWith(color: X.text, fontFeatures: const [FontFeature.tabularFigures()])),
        ],
      ),
    );
  }
}

/// Single compact dashboard card below the map:
/// - Top row: Connect button + status/active target + live download/upload speeds & ping.
/// - Bottom row: ISP / ASN + subscription usage & expiry bar (tap to open UsagePage).
class _DashboardCard extends StatelessWidget {
  const _DashboardCard({required this.state, required this.sub, required this.downRate, required this.upRate});
  final AppState state;
  final Sub sub;
  final double downRate, upRate;

  @override
  Widget build(BuildContext context) {
    final s = state;
    final on = s.connected;
    final active = s.activeConfig;
    final delay = active == null ? null : s.delayOf(active.id);
    final here = currentLocation(s);
    final target = s.settings.selected == null
        ? (on && here != null ? '${T.s('auto')} · ${flagEmoji(here.cc)} ${here.cc}' : T.s('auto'))
        : (active?.name ?? sub.configs.where((c) => c.id == s.settings.selected).firstOrNull?.name ?? T.s('pick'));

    final n = s.network;
    final netText = n != null
        ? [if ((n['name'] as String?)?.isNotEmpty == true) n['name'], if ((n['asn'] as String?)?.isNotEmpty == true) n['asn']].join(' · ')
        : (sub.network ?? '');

    final u = sub.usage;
    final days = u.daysLeft;
    final usageColor = u.fraction >= 1 ? X.bad : (u.fraction >= 0.85 ? X.warn : X.accent);
    final usageText = [
      u.quota > 0 ? T.s('ofQuota', {'used': fmtBytes(u.used), 'quota': fmtBytes(u.quota)}) : T.s('used', {'used': fmtBytes(u.used)}),
      if (days != null) (days < 0 ? T.s('expired') : T.s('expiresIn', {'n': days})),
    ].join(' · ');

    return Glass(
      padding: const EdgeInsets.all(Space.m),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              RepaintBoundary(
                child: SizedBox(
                  width: 68,
                  height: 68,
                  child: FittedBox(
                    child: PowerButton(
                      on: on,
                      busy: s.busy,
                      label: on ? T.s('disconnect') : T.s('connect'),
                      onTap: s.busy ? null : s.toggle,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: Space.m),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.busy ? T.s('connecting') : (on ? T.s('connected') : T.s('notConnected')),
                      style: Type.headline.copyWith(color: on ? X.accent : X.text),
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      on
                          ? [target, if (delay != null && delay > 0) '$delay ms'].join(' · ')
                          : s.pausedUntil > DateTime.now().millisecondsSinceEpoch
                          ? T.s('pausedUntil', {'t': TimeOfDay.fromDateTime(DateTime.fromMillisecondsSinceEpoch(s.pausedUntil)).format(context)})
                          : target,
                      style: Type.secondary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: Space.s),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.arrow_downward_rounded, size: 13, color: on ? X.accent : X.muted),
                      const SizedBox(width: 2),
                      Text(
                        on ? '${fmtBytes(downRate)}/s' : '0 B/s',
                        style: Type.number.copyWith(fontSize: 12.5, color: on ? X.text : X.muted),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.arrow_upward_rounded, size: 13, color: on ? X.blue : X.muted),
                      const SizedBox(width: 2),
                      Text(
                        on ? '${fmtBytes(upRate)}/s' : '0 B/s',
                        style: Type.number.copyWith(fontSize: 12.5, color: on ? X.text : X.muted),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: Space.m),
          const Divider(),
          const SizedBox(height: Space.s),
          InkWell(
            borderRadius: BorderRadius.circular(Radii.s),
            onTap: () => pushPage(context, AppScope(state: s, child: const UsagePage())),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      if (netText.isNotEmpty) ...[
                        Icon(Icons.wifi_rounded, size: 13, color: X.muted),
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text(netText, style: Type.caption, overflow: TextOverflow.ellipsis),
                        ),
                        const SizedBox(width: Space.m),
                      ],
                      Expanded(
                        child: Text(
                          usageText,
                          textAlign: netText.isEmpty ? TextAlign.start : TextAlign.end,
                          style: Type.caption.copyWith(color: days != null && days < 3 ? X.warn : X.muted),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                  if (u.quota > 0) ...[
                    const SizedBox(height: 6),
                    Bar(fraction: u.fraction, color: usageColor, height: 4),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// What needs attention, most urgent first: an error, a captive portal, nearly out of data or
/// time, an update. [first] keeps only the most urgent.
List<Widget> _homeAlerts(BuildContext context, AppState s, {required bool captive, bool first = false}) {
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

/// Nearly out of data or time on the subscription.
String? quotaWarning(Sub sub) {
  final u = sub.usage;
  if (u.quota > 0 && u.fraction >= 0.9) {
    return T.s('quotaNearly', {'left': fmtBytes((u.quota - u.used).clamp(0, u.quota))});
  }
  final d = u.daysLeft;
  if (d != null && d <= 3) return d < 0 ? T.s('subExpired') : T.s('daysLeftWarn', {'n': d});
  return null;
}

class SubChip extends StatelessWidget {
  const SubChip({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    return Glass(
      radius: Radii.card,
      padding: EdgeInsets.zero,
      onTap: () => _pickSub(context, state),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 190),
              child: Text(state.sub!.name, overflow: TextOverflow.ellipsis, style: Type.body.copyWith(fontSize: 14)),
            ),
            const SizedBox(width: 6),
            const Icon(Icons.expand_more_rounded, size: 18),
          ],
        ),
      ),
    );
  }
}

/// Refreshes the subscription now, saying how it went.
Future<void> refreshSubNow(BuildContext context, AppState state, Sub sub) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    await state.refreshSub(sub);
    messenger?.showSnackBar(SnackBar(content: Text(T.s('subUpdated', {'name': sub.name}))));
  } catch (e) {
    messenger?.showSnackBar(SnackBar(content: Text('$e')));
  }
}

/// Asks, then removes the subscription (disconnecting first when it is the one in use).
Future<bool> removeSubAsk(BuildContext context, AppState state, Sub sub) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      content: Text(T.s('confirmRemoveSub', {'name': sub.name})),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: Text(T.s('cancel'))),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: X.bad),
          onPressed: () => Navigator.pop(c, true),
          child: Text(T.s('remove')),
        ),
      ],
    ),
  );
  if (ok != true) return false;
  await state.removeSub(sub);
  return true;
}

/// The header's refresh button: fetches the subscription in use again.
class RefreshSub extends StatefulWidget {
  const RefreshSub({super.key, required this.state, required this.sub});
  final AppState state;
  final Sub sub;
  @override
  State<RefreshSub> createState() => _RefreshSubState();
}

class _RefreshSubState extends State<RefreshSub> {
  bool busy = false;

  @override
  Widget build(BuildContext context) => busy
      ? const Padding(
          padding: EdgeInsetsDirectional.only(start: Space.s),
          child: SizedBox(
            width: 44,
            height: 44,
            child: Padding(padding: EdgeInsets.all(12), child: CircularProgressIndicator(strokeWidth: 2)),
          ),
        )
      : RoundIconButton(
          icon: Icons.refresh_rounded,
          tooltip: T.s('refreshSub'),
          onPressed: () async {
            setState(() => busy = true);
            await refreshSubNow(context, widget.state, widget.sub);
            if (mounted) setState(() => busy = false);
          },
        );
}

void _pickSub(BuildContext context, AppState state) {
  final refreshing = <String>{};
  showXSheet<void>(
    context,
    title: T.s('subscriptions'),
    padded: false,
    builder: (ctx, setSheet) => Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final s in state.subs)
          ListTile(
            contentPadding: const EdgeInsetsDirectional.only(start: Space.l, end: Space.s),
            leading: Icon(
              s.id == state.sub?.id ? Icons.radio_button_checked : Icons.radio_button_off,
              color: s.id == state.sub?.id ? X.accent : X.muted,
            ),
            title: Text(s.name, overflow: TextOverflow.ellipsis),
            subtitle: Text(
              [
                if (s.user.isNotEmpty) s.user,
                T.s('nConfigs', {'n': s.allConfigs.length}),
              ].join(' · '),
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!s.local)
                  refreshing.contains(s.id)
                      ? const SizedBox(
                          width: 48,
                          child: Center(child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))),
                        )
                      : IconButton(
                          tooltip: T.s('refreshSub'),
                          icon: const Icon(Icons.refresh_rounded),
                          onPressed: () async {
                            setSheet(() => refreshing.add(s.id));
                            await refreshSubNow(context, state, s);
                            if (ctx.mounted) setSheet(() => refreshing.remove(s.id));
                          },
                        ),
                IconButton(
                  tooltip: T.s('removeSub'),
                  icon: Icon(Icons.delete_outline_rounded, color: X.bad),
                  onPressed: () async {
                    if (!await removeSubAsk(ctx, state, s) || !ctx.mounted) return;
                    if (state.subs.isEmpty) {
                      Navigator.pop(ctx);
                    } else {
                      setSheet(() {});
                    }
                  },
                ),
              ],
            ),
            onTap: () {
              Navigator.pop(ctx);
              state.selectSub(s);
            },
          ),
        ListTile(
          contentPadding: const EdgeInsetsDirectional.only(start: Space.l, end: Space.s),
          leading: const Icon(Icons.add_rounded),
          title: Text(T.s('addSub')),
          onTap: () {
            Navigator.pop(ctx);
            showAddSub(context);
          },
        ),
        ListTile(
          contentPadding: const EdgeInsetsDirectional.only(start: Space.l, end: Space.s),
          leading: Icon(Icons.public_rounded, color: X.accent),
          title: Text(T.s('communityBrowse')),
          subtitle: Text(T.s('communityBrowseHint')),
          onTap: () {
            Navigator.pop(ctx);
            openCommunity(context);
          },
        ),
      ],
    ),
  );
}

class HomeEmptyState extends StatelessWidget {
  const HomeEmptyState({super.key, required this.onAdd});
  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    return Glass(
      padding: const EdgeInsets.all(Space.xxl),
      child: Column(
        children: [
          Icon(Icons.link_rounded, size: 48, color: X.accent),
          const SizedBox(height: Space.m),
          Text(T.s('noSub'), style: Type.title),
          const SizedBox(height: Space.s),
          Text(T.s('noSubHint'), textAlign: TextAlign.center, style: Type.secondary),
          const SizedBox(height: Space.xl),
          FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size(200, 52)),
            onPressed: onAdd,
            icon: const Icon(Icons.add_rounded),
            label: Text(T.s('addSub')),
          ),
          const SizedBox(height: Space.s),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(minimumSize: const Size(200, 48)),
            onPressed: () => openCommunity(context),
            icon: const Icon(Icons.public_rounded),
            label: Text(T.s('communityBrowse')),
          ),
          const SizedBox(height: Space.s),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(minimumSize: const Size(200, 48)),
            onPressed: () async {
              if (await startFirstTune(context) && context.mounted) AppScope.of(context).connect();
            },
            icon: const Icon(Icons.dns_rounded),
            label: Text(T.s('setupServer')),
          ),
          if (Platform.isAndroid) ...[
            const SizedBox(height: Space.s),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(minimumSize: const Size(200, 48)),
              onPressed: () => showAddSub(context, scan: true),
              icon: const Icon(Icons.qr_code_scanner_rounded),
              label: Text(T.s('scanQr')),
            ),
          ],
        ],
      ),
    );
  }
}
