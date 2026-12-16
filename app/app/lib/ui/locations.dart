import 'package:material_ui/material_ui.dart';

import '../state/app_state.dart';
import 'glass.dart';
import 'i18n.dart';
import 'route_map.dart';

/// Where the traffic comes out, as one thing to pick: a country, with every route that ends there.
///
/// The subscription's configs already say where they go (their names carry the flags, see
/// [countriesIn]) and [routesOf] groups them into routes. A location groups those by the country
/// the route exits in, so "pick a config" becomes "pick a place", and the best route there is used.
class Location {
  Location(this.cc);
  final String cc;
  final List<MapRoute> routes = [];

  /// The fastest known delay of its routes: null when none is measured, -1 when all are blocked.
  int? get ms {
    int? best;
    var dead = false;
    for (final r in routes) {
      final t = r.total;
      if (t == null) continue;
      if (t == -1) {
        dead = true;
      } else if (t > 0 && (best == null || t < best)) {
        best = t;
      }
    }
    return best ?? (dead ? -1 : null);
  }

  bool get relay => routes.any((r) => r.relay);
  int get configCount => routes.fold(0, (n, r) => n + r.configs.length);

  /// The config to use for this place: the fastest route's best config.
  String? get pickId {
    final ranked = [...routes]..sort((a, b) => _rank(a).compareTo(_rank(b)));
    for (final r in ranked) {
      final c = r.best ?? (r.configs.isEmpty ? null : r.configs.first);
      if (c != null) return c.id;
    }
    return null;
  }

  static int _rank(MapRoute r) => r.total == null || r.total! <= 0 ? 1 << 30 : r.total!;

  bool holds(String? configId) => configId != null && routes.any((r) => r.configs.any((c) => c.id == configId));
}

/// A country's flag emoji from its two-letter code.
String flagEmoji(String cc) {
  if (cc.length != 2) return '🌐';
  return String.fromCharCodes(cc.toUpperCase().codeUnits.map((u) => 0x1F1E6 + u - 65));
}

/// The places a subscription's configs exit in: the one in use first, then the fastest, the
/// unmeasured next, the blocked last.
List<Location> locationsOf(AppState s) {
  final byCc = <String, Location>{};
  for (final r in routesOf(s)) {
    if (r.countries.isEmpty) continue;
    byCc.putIfAbsent(r.countries.last, () => Location(r.countries.last)).routes.add(r);
  }
  final active = s.connected ? s.activeConfig?.id : null;
  int rank(Location l) {
    if (l.holds(active)) return -1;
    final m = l.ms;
    if (m == null) return 1 << 29;
    if (m < 0) return 1 << 30;
    return m;
  }

  return byCc.values.toList()..sort((a, b) => rank(a).compareTo(rank(b)));
}

/// The place the user picked, or the one in use under Auto: null when there is none to show.
Location? currentLocation(AppState s) {
  final all = locationsOf(s);
  final id = s.connected && s.settings.selected == null ? s.activeConfig?.id : s.settings.selected;
  return all.where((l) => l.holds(id)).firstOrNull;
}

/// One row that says where you exit and opens the picker. Replaces the Auto / Pick switch and the
/// trip to the Configs tab for the common case.
class LocationBar extends StatelessWidget {
  const LocationBar({super.key, required this.state, required this.onAllConfigs});
  final AppState state;
  final VoidCallback onAllConfigs;

  @override
  Widget build(BuildContext context) {
    final s = state;
    final auto = s.settings.selected == null;
    final here = currentLocation(s);
    final ms = here?.ms;
    final title = auto ? T.s('auto') : (here != null ? here.cc : (s.activeConfig?.label ?? T.s('pick')));
    final subtitle = auto
        ? (s.connected && here != null ? '${flagEmoji(here.cc)} ${here.cc}' : T.s('bestHere'))
        : (here != null ? T.s('nRoutes', {'n': here.configCount}) : '');
    return Glass(
      radius: Radii.l,
      padding: const EdgeInsets.symmetric(horizontal: Space.l, vertical: Space.m),
      onTap: () => showLocationSheet(context, s, onAllConfigs: onAllConfigs),
      child: Row(
        children: [
          Text(auto ? '✨' : (here != null ? flagEmoji(here.cc) : '🌐'), style: const TextStyle(fontSize: 26)),
          const SizedBox(width: Space.m),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(T.s('location').toUpperCase(), style: Type.overline),
                const SizedBox(height: 2),
                Text(title, style: Type.headline, overflow: TextOverflow.ellipsis),
                if (subtitle.isNotEmpty) Text(subtitle, style: Type.caption, overflow: TextOverflow.ellipsis),
              ],
            ),
          ),
          if (s.connected && ms != null && ms > 0) ...[Text('$ms ms', style: Type.number.copyWith(color: X.accent)), const SizedBox(width: Space.s)],
          Icon(Icons.expand_more_rounded, color: X.muted),
        ],
      ),
    );
  }
}

/// The location picker: the map on top (tap a place), then Auto and every place with its delay.
/// "All configs" goes to the Configs tab for the rest (hidden, handoff, per-config tweaks).
Future<void> showLocationSheet(BuildContext context, AppState s, {required VoidCallback onAllConfigs, bool withMap = true}) {
  var query = '';
  return showXSheet<void>(
    context,
    title: T.s('location'),
    padded: false,
    builder: (ctx, setSheet) {
      void pick(String? id) {
        Navigator.pop(ctx);
        s.select(id);
      }

      final all = locationsOf(s);
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (withMap && all.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(Space.m, 0, Space.m, Space.s),
              child: RouteMap(
                state: s,
                framed: false,
                showRoutes: false,
                height: 210,
                onPickCountry: (cc) {
                  final l = all.where((x) => x.cc == cc).firstOrNull;
                  final id = l?.pickId;
                  if (id != null) pick(id);
                },
              ),
            ),
          if (all.length > 8)
            Padding(
              padding: const EdgeInsets.fromLTRB(Space.l, Space.xs, Space.l, Space.s),
              child: TextField(
                decoration: InputDecoration(
                  hintText: T.s('searchLocations'),
                  prefixIcon: const Icon(Icons.search_rounded),
                  isDense: true,
                ),
                onChanged: (v) => setSheet(() => query = v),
              ),
            ),
          ...locationRows(s, onPick: pick, query: query),
          const SizedBox(height: Space.xs),
          ListTile(
            contentPadding: const EdgeInsetsDirectional.only(start: Space.l, end: Space.s),
            leading: const Icon(Icons.list_rounded),
            title: Text(T.s('allConfigs')),
            trailing: Icon(Icons.chevron_right_rounded, color: X.muted),
            onTap: () {
              Navigator.pop(ctx);
              onAllConfigs();
            },
          ),
        ],
      );
    },
  );
}

/// Auto, then the places: the rows the picker and the home screen's list share. [onPick] gets a
/// config's ID, or null for Auto. [limit] keeps the first few places; [query] filters them.
List<Widget> locationRows(AppState s, {required void Function(String? id) onPick, int? limit, String query = ''}) {
  final all = locationsOf(s);
  final q = query.trim().toLowerCase();
  var places = q.isEmpty ? all : all.where((l) => l.cc.toLowerCase().contains(q)).toList();
  if (limit != null && places.length > limit) places = places.take(limit).toList();
  final active = s.connected ? s.activeConfig?.id : null;
  return [
    if (q.isEmpty)
      LocationRow(
        leading: '✨',
        title: T.s('auto'),
        meta: s.settings.selected == null && s.connected ? T.s('bestHere') : T.s('autoPick'),
        trailing: '',
        dot: X.accent,
        selected: s.settings.selected == null,
        onTap: () => onPick(null),
      ),
    for (final l in places)
      LocationRow(
        leading: flagEmoji(l.cc),
        title: l.cc,
        meta: [
          T.s('nRoutes', {'n': l.configCount}),
          if (l.relay) T.s('relayHop'),
        ].join(' · '),
        trailing: switch (l.ms) {
          null => '',
          int m when m < 0 => '—',
          int m => '$m ms',
        },
        dot: l.holds(active)
            ? X.accent
            : switch (l.ms) {
                int m when m < 0 => X.bad,
                _ => X.muted,
              },
        selected: l.holds(s.settings.selected),
        onTap: l.pickId == null ? null : () => onPick(l.pickId),
      ),
  ];
}

/// One row of a place (or Auto): its flag, name, what it holds, its delay and whether it is picked.
class LocationRow extends StatelessWidget {
  const LocationRow({
    super.key,
    required this.leading,
    required this.title,
    required this.meta,
    required this.trailing,
    required this.dot,
    required this.selected,
    required this.onTap,
  });
  final String leading, title, meta, trailing;
  final Color dot;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      selected: selected,
      button: true,
      child: InkWell(
        onTap: onTap,
        child: Container(
          color: selected ? X.accent.withValues(alpha: 0.12) : null,
          padding: const EdgeInsets.symmetric(horizontal: Space.l, vertical: Space.m),
          child: Row(
            children: [
              Text(leading, style: const TextStyle(fontSize: 24)),
              const SizedBox(width: Space.m),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: Type.bodyStrong, overflow: TextOverflow.ellipsis),
                    if (meta.isNotEmpty) Text(meta, style: Type.caption, overflow: TextOverflow.ellipsis),
                  ],
                ),
              ),
              if (trailing.isNotEmpty) Text(trailing, style: Type.number.copyWith(color: trailing == '—' ? X.bad : X.text)),
              const SizedBox(width: Space.s),
              selected ? Icon(Icons.check_rounded, color: X.accent, size: 20) : Dot(dot, size: 8),
            ],
          ),
        ),
      ),
    );
  }
}
