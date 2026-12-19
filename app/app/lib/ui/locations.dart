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

/// Inline horizontal strip of exit locations: Auto plus every country available in the
/// subscription, with no popup sheet. Tapping Auto picks Auto and shows all configs; tapping a
/// country picks its fastest config and filters the vertical config list below to that country.
class CountryStrip extends StatelessWidget {
  const CountryStrip({
    super.key,
    required this.state,
    required this.countryFilter,
    required this.onSelectAuto,
    required this.onSelectCountry,
  });

  final AppState state;
  final String? countryFilter;
  final VoidCallback onSelectAuto;
  final ValueChanged<Location> onSelectCountry;

  @override
  Widget build(BuildContext context) {
    final s = state;
    final places = locationsOf(s);
    final activeId = s.connected ? s.activeConfig?.id : null;
    final autoSelected = s.settings.selected == null && countryFilter == null;
    final here = currentLocation(s);

    final autoMeta = s.settings.selected == null && s.connected && here != null
        ? [
            here.cc,
            if (here.ms != null && here.ms! > 0) '${here.ms} ms',
          ].join(' · ')
        : '';

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          _CountryChip(
            leading: '✨',
            label: T.s('auto'),
            meta: autoMeta,
            dot: autoSelected && s.connected ? X.accent : null,
            selected: autoSelected,
            blocked: false,
            onTap: onSelectAuto,
          ),
          for (final l in places) ...[
            const SizedBox(width: Space.s),
            _CountryChip(
              leading: flagEmoji(l.cc),
              label: l.cc,
              meta: switch (l.ms) {
                int m when m > 0 => '$m ms',
                int m when m < 0 => '—',
                _ => '${l.configCount}',
              },
              dot: l.holds(activeId) ? X.accent : (l.relay ? X.blue : null),
              selected: countryFilter == l.cc || (countryFilter == null && l.holds(s.settings.selected)),
              blocked: l.ms != null && l.ms! < 0,
              onTap: l.pickId == null ? null : () => onSelectCountry(l),
            ),
          ],
        ],
      ),
    );
  }
}

class _CountryChip extends StatelessWidget {
  const _CountryChip({
    required this.leading,
    required this.label,
    required this.meta,
    required this.dot,
    required this.selected,
    required this.blocked,
    required this.onTap,
  });

  final String leading, label, meta;
  final Color? dot;
  final bool selected, blocked;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      selected: selected,
      button: true,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(Radii.l),
          onTap: onTap,
          child: AnimatedContainer(
            duration: Motion.fast,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: selected ? X.accent.withValues(alpha: 0.16) : X.glass,
              borderRadius: BorderRadius.circular(Radii.l),
              border: Border.all(color: selected ? X.accent.withValues(alpha: 0.65) : X.edge),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(leading, style: const TextStyle(fontSize: 16)),
                const SizedBox(width: 6),
                Text(
                  label,
                  style: Type.bodyStrong.copyWith(fontSize: 14, color: selected ? X.accent : X.text),
                ),
                if (meta.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  Text(
                    meta,
                    style: Type.number.copyWith(
                      fontSize: 12,
                      color: blocked ? X.bad : (selected ? X.accent : X.muted),
                    ),
                  ),
                ],
                if (dot != null) ...[
                  const SizedBox(width: 6),
                  Dot(dot!, size: 7),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
