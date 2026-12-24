import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

import '../state/app_state.dart';
import '../state/models.dart';
import 'glass.dart';
import 'i18n.dart';
import 'world.dart';

/// The home screen's interactive vector world map: country polygons with crisp border lines,
/// origin/relay/exit country highlighting, smooth camera framing, connect draw-in & glowing
/// packet animations, radar ripples, and user pan / pinch-to-zoom.
///
/// Where a config goes comes from its name (servers put the flags of both ends in it, relay
/// first: "🇮🇷→🇳🇱"). The first hop's delay is a TCP handshake to the address the config connects
/// to; the rest is the config's whole delay less that, so it is an estimate (≈).
class RouteMap extends StatefulWidget {
  const RouteMap({
    super.key,
    required this.state,
    this.height = 250,
    this.framed = false,
    this.showRoutes = false,
    this.onPickCountry,
    this.selectedCountry,
  });
  final AppState state;

  /// The canvas's height.
  final double height;

  /// In a card with a title; false: bare map, for a page or container that frames it.
  final bool framed;

  /// The rows under the map, one per route; false: the map alone.
  final bool showRoutes;

  /// Called with a country code when a place or country polygon on the map is tapped.
  final ValueChanged<String>? onPickCountry;

  /// An explicitly filtered/selected exit country to highlight and frame.
  final String? selectedCountry;

  @override
  State<RouteMap> createState() => _RouteMapState();
}

/// One way out: the countries it passes (entry first), the address it connects to, and the
/// configs that take it.
class MapRoute {
  MapRoute(this.countries, this.host);
  final List<String> countries;
  final String host;
  final List<Config> configs = [];
  int? total; // the best delay of its configs; -1: none works
  Config? best;

  String get key => '${countries.join('>')}@$host';
  bool get relay => countries.length > 1;
}

const _ri0 = 0x1F1E6, _ri1 = 0x1F1FF;

/// The countries a config's name names, in order: flag emoji, or codes around an arrow ("IR→NL").
List<String> countriesIn(String name) {
  final out = <String>[];
  final r = name.runes.toList();
  for (var i = 0; i + 1 < r.length; i++) {
    if (r[i] >= _ri0 && r[i] <= _ri1 && r[i + 1] >= _ri0 && r[i + 1] <= _ri1) {
      out.add(String.fromCharCodes([r[i] - _ri0 + 65, r[i + 1] - _ri0 + 65]));
      i++;
    }
  }
  if (out.isEmpty) {
    for (final m in RegExp(r'(?<![A-Za-z])([A-Z]{2})\s*(?:→|->)\s*([A-Z]{2})(?![A-Za-z])').allMatches(name)) {
      out.addAll([m[1]!, m[2]!]);
    }
  }
  final known = <String>[];
  for (final c in out) {
    if (countryPlaces.containsKey(c) && (known.isEmpty || known.last != c)) known.add(c);
  }
  return known;
}

/// The routes of a subscription's configs, the one in use first, then the fastest.
List<MapRoute> routesOf(AppState s) {
  final sub = s.sub;
  if (sub == null) return [];
  final byKey = <String, MapRoute>{};
  for (final c in sub.configs) {
    var cs = countriesIn(c.name);
    if (cs.isEmpty) cs = countriesIn(c.serverName);
    if (cs.isEmpty) continue;
    final host = c.j['server'] as String? ?? '';
    final r = byKey.putIfAbsent('${cs.join('>')}@$host', () => MapRoute(cs, host));
    r.configs.add(c);
    final d = s.delayFor(c.id);
    if (d != null && d > 0 && (r.total == null || r.total! <= 0 || d < r.total!)) {
      r.total = d;
      r.best = c;
    } else if (d == -1 && r.total == null) {
      r.total = -1;
    }
  }
  final active = s.connected ? s.activeConfig?.id : null;
  int rank(MapRoute r) => r.configs.any((c) => c.id == active) ? -1 : (r.total == null || r.total! <= 0 ? 1 << 30 : r.total!);
  return byKey.values.toList()..sort((a, b) => rank(a).compareTo(rank(b)));
}

// ------------------------------------------------------------------ projection & cached paths

/// Miller cylindrical projection (y inverted to point down like screen coordinates).
double _millerY(double latDeg) {
  final rad = latDeg.clamp(-82.0, 82.0) * math.pi / 180.0;
  return 1.25 * math.log(math.tan(math.pi / 4 + 0.4 * rad)) * 180.0 / math.pi;
}

Offset _proj(double lon, double lat) => Offset(lon, -_millerY(lat));

class _WorldPaths {
  _WorldPaths._(this.allLand, this.byCode);
  final ui.Path allLand;
  final Map<String, ui.Path> byCode;

  static _WorldPaths? _cached;
  static _WorldPaths get instance => _cached ??= _build();

  static _WorldPaths _build() {
    final all = ui.Path();
    final map = <String, ui.Path>{};
    for (final c in worldCountries) {
      final p = ui.Path();
      for (final ring in c.rings) {
        if (ring.length < 6) continue;
        final p0 = _proj(ring[0], ring[1]);
        p.moveTo(p0.dx, p0.dy);
        for (var i = 2; i < ring.length; i += 2) {
          final pt = _proj(ring[i], ring[i + 1]);
          p.lineTo(pt.dx, pt.dy);
        }
        p.close();
      }
      map[c.cc] = p;
      all.addPath(p, Offset.zero);
    }
    return _WorldPaths._(all, map);
  }
}

class _RouteMapState extends State<RouteMap> with TickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _flow = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800));
  late final AnimationController _connectCtl = AnimationController(vsync: this, duration: const Duration(milliseconds: 900));
  late final AnimationController _camCtl = AnimationController(vsync: this, duration: const Duration(milliseconds: 650));

  Timer? _timer;
  Map<String, int> _rtt = {};
  Set<String> _measured = {};
  bool _measuring = false;

  // Camera state in projected world coordinates (Rect.fromLTRB(minX, minY, maxX, maxY)).
  Rect? _fromCam;
  Rect? _toCam;
  String? _lastFocusKey;
  bool _wasConnected = false;
  String? _lastActiveKey;

  // User pan & zoom overrides.
  double _userZoom = 1.0;
  Offset _userPan = Offset.zero; // in projected world units
  double _scaleStartZoom = 1.0;
  Offset _scaleStartFocal = Offset.zero;
  Offset _scaleStartPan = Offset.zero;
  bool _foreground = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _timer = Timer.periodic(const Duration(seconds: 30), (_) => _measure(force: true));
    WidgetsBinding.instance.addPostFrameCallback((_) => _measure());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _flow.dispose();
    _connectCtl.dispose();
    _camCtl.dispose();
    _LandCache.clear();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed || state == AppLifecycleState.inactive;
    if (!_foreground) {
      _flow.stop();
    } else if (mounted) {
      setState(() {});
    }
  }

  /// Times the first hop of every route (again every 30 seconds, or when the routes change).
  Future<void> _measure({bool force = false}) async {
    if (!mounted || _measuring || !_foreground || !TickerMode.valuesOf(context).enabled) return;
    final hosts = routesOf(widget.state).map((r) => r.host).where((h) => h.isNotEmpty).toSet();
    if (hosts.isEmpty || (!force && hosts.difference(_measured).isEmpty)) return;
    _measuring = true;
    try {
      final r = await widget.state.hostRtts(hosts.take(24).toList());
      if (mounted) setState(() => _rtt = r);
      _measured = hosts;
    } catch (_) {
    } finally {
      _measuring = false;
    }
  }

  Rect _currentBaseCam(Rect target) {
    if (_fromCam == null || _toCam == null) return target;
    final t = Curves.easeInOutCubic.transform(_camCtl.value);
    return Rect.lerp(_fromCam, _toCam, t) ?? target;
  }

  void _syncCamera(Rect target, String focusKey) {
    if (_toCam == null) {
      _fromCam = target;
      _toCam = target;
      _lastFocusKey = focusKey;
      _camCtl.value = 1.0;
      return;
    }
    if (_lastFocusKey != focusKey) {
      _fromCam = _currentBaseCam(_toCam!);
      _toCam = target;
      _lastFocusKey = focusKey;
      _userZoom = 1.0;
      _userPan = Offset.zero;
      _camCtl.forward(from: 0);
    }
  }

  void _resetUserView() {
    setState(() {
      _userZoom = 1.0;
      _userPan = Offset.zero;
    });
  }

  bool get _hasUserTransform => (_userZoom - 1.0).abs() > 0.02 || _userPan.distance > 0.25;

  List<MapRoute>? _cachedRoutes;

  /// Reuse the previous list when the routes themselves have not changed, so the painter
  /// can skip a full redraw on the status poll.
  List<MapRoute> _stableRoutes(List<MapRoute> next) {
    final prev = _cachedRoutes;
    if (prev != null && _sameRouteList(prev, next)) return prev;
    _cachedRoutes = next;
    return next;
  }

  /// A tap on the map: first check exit markers within 30px, then check country polygons.
  void _tap(Offset p, Size size, List<MapRoute> routes, MapRoute? active, String? home, Rect cam) {
    final onPick = widget.onPickCountry;
    if (onPick == null) return;
    final v = _layout(routes, active, home, size, cam);
    String? best;
    var bestDistance = 30.0;
    v.at.forEach((id, o) {
      if (!id.startsWith('node:')) return;
      final d = (o - p).distance;
      if (d < bestDistance) {
        bestDistance = d;
        best = id.substring('node:'.length);
      }
    });
    if (best != null) {
      onPick(best!);
      return;
    }
    // Polygon hit-test for available exit countries.
    final worldPt = v.toWorld(p);
    final availableExits = {for (final r in routes) if (r.countries.isNotEmpty) r.countries.last};
    final paths = _WorldPaths.instance.byCode;
    for (final cc in availableExits) {
      final path = paths[cc];
      if (path != null && path.contains(worldPt)) {
        onPick(cc);
        return;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    if (s.sub == null) return const SizedBox.shrink();
    final routes = routesOf(s);
    if (routes.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _measure());
    }

    final activeId = s.connected ? s.activeConfig?.id : null;
    final active = activeId == null ? null : routes.where((r) => r.configs.any((c) => c.id == activeId)).firstOrNull;
    final pickedId = s.settings.selected;
    final chosen = active != null || pickedId == null ? null : routes.where((r) => r.configs.any((c) => c.id == pickedId)).firstOrNull;
    final mapRoutes = _stableRoutes(routes.take(16).toList());
    final home = (s.sub?.profile['country'] as String? ?? '').toUpperCase();
    final homeCc = countryPlaces.containsKey(home) ? home : null;

    // Flow animation runs while connected or connecting, and only while this map is on screen.
    final animateFlow = (active != null || s.busy) && _foreground && TickerMode.valuesOf(context).enabled;
    if (animateFlow && !_flow.isAnimating) {
      _flow.repeat();
    } else if (!animateFlow && _flow.isAnimating) {
      _flow.stop();
    }

    // Connect draw-in animation fires when becoming connected or switching active route.
    final activeKey = active?.key;
    if (s.connected && (!_wasConnected || activeKey != _lastActiveKey)) {
      _connectCtl.forward(from: 0);
    } else if (!s.connected) {
      _connectCtl.value = 1.0;
    }
    _wasConnected = s.connected;
    _lastActiveKey = activeKey;

    final targetBounds = _targetBounds(mapRoutes, active, chosen, homeCc, widget.selectedCountry);
    final focusKey = '${active?.key ?? ''}|${chosen?.key ?? ''}|${widget.selectedCountry ?? ''}|${homeCc ?? ''}|${mapRoutes.length}';
    _syncCamera(targetBounds, focusKey);

    final availableExits = {for (final r in mapRoutes) if (r.countries.isNotEmpty) r.countries.last};
    final repaint = Listenable.merge([_flow, _connectCtl, _camCtl]);

    final canvas = SizedBox(
      height: widget.height,
      child: LayoutBuilder(
        builder: (context, box) {
          final size = Size(box.maxWidth, widget.height);
          Rect effectiveCam() {
            final base = _currentBaseCam(targetBounds);
            final zoomedW = base.width / _userZoom;
            final zoomedH = base.height / _userZoom;
            final cx = (base.center.dx + _userPan.dx).clamp(-175.0, 175.0);
            final cy = (base.center.dy + _userPan.dy).clamp(-95.0, 95.0);
            return Rect.fromCenter(center: Offset(cx, cy), width: zoomedW, height: zoomedH);
          }

          return Listener(
            onPointerSignal: (event) {
              if (event is PointerScrollEvent) {
                final factor = event.scrollDelta.dy > 0 ? 0.88 : 1.14;
                setState(() => _userZoom = (_userZoom * factor).clamp(0.75, 6.0));
              }
            },
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: widget.onPickCountry == null ? null : (d) => _tap(d.localPosition, size, mapRoutes, active, homeCc, effectiveCam()),
              onDoubleTap: _resetUserView,
              onScaleStart: (d) {
                _scaleStartZoom = _userZoom;
                _scaleStartFocal = d.localFocalPoint;
                _scaleStartPan = _userPan;
              },
              onScaleUpdate: (d) {
                final cam = effectiveCam();
                final k = _scaleFor(cam, size);
                final delta = d.localFocalPoint - _scaleStartFocal;
                setState(() {
                  _userZoom = (_scaleStartZoom * d.scale).clamp(0.75, 6.0);
                  _userPan = _scaleStartPan - Offset(delta.dx / k, delta.dy / k);
                });
              },
              child: Stack(
                children: [
                  Positioned.fill(
                    child: RepaintBoundary(
                      child: AnimatedBuilder(
                        animation: repaint,
                        builder: (context, _) => CustomPaint(
                          painter: _MapPainter(
                            routes: mapRoutes,
                            active: active,
                            chosen: chosen,
                            selectedCountry: widget.selectedCountry,
                            availableExits: availableExits,
                            home: homeCc,
                            rtt: _rtt,
                            cam: effectiveCam(),
                            flow: _flow.value,
                            connectProgress: s.connected ? Curves.easeOutCubic.transform(_connectCtl.value) : 1.0,
                            busy: s.busy,
                            palette: X.p,
                            labelStyle: Type.badge,
                            you: T.s('you'),
                          ),
                          size: Size.infinite,
                        ),
                      ),
                    ),
                  ),
                  if (_hasUserTransform)
                    PositionedDirectional(
                      end: Space.s,
                      top: Space.s,
                      child: Glass(
                        radius: Radii.bar,
                        padding: const EdgeInsets.all(6),
                        onTap: _resetUserView,
                        child: Icon(Icons.my_location_rounded, size: 16, color: X.text),
                      ),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );

    final shown = routes.take(4).toList();
    final rows = [
      for (final r in shown)
        _RouteRow(
          route: r,
          active: identical(r, active),
          rtt: _rtt[r.host],
          onTap: r.best == null && r.configs.isEmpty ? null : () => s.select((r.best ?? r.configs.first).id),
        ),
    ];

    if (!widget.framed) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(Radii.card),
            child: ColoredBox(color: X.glass, child: canvas),
          ),
          if (widget.showRoutes && rows.isNotEmpty) ...rows,
        ],
      );
    }
    return Glass(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(Space.l, Space.l, Space.l, Space.s),
            child: Text(T.s('routeMap').toUpperCase(), style: Type.overline),
          ),
          ClipRRect(child: canvas),
          if (widget.showRoutes && rows.isNotEmpty) ...[const SizedBox(height: Space.xs), ...rows],
          const SizedBox(height: Space.s),
        ],
      ),
    );
  }
}

/// The delays of a route's hops: the first measured, the rest the remainder of the whole.
(int?, int?) hopDelays(MapRoute r, int? rtt) {
  final first = rtt != null && rtt > 0 ? rtt : null;
  final total = r.total != null && r.total! > 0 ? r.total : null;
  final rest = first != null && total != null && total > first ? total - first : null;
  return (first, rest);
}

class _RouteRow extends StatelessWidget {
  const _RouteRow({required this.route, required this.active, required this.rtt, required this.onTap});
  final MapRoute route;
  final bool active;
  final int? rtt;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final (first, rest) = hopDelays(route, rtt);
    final dead = route.total == -1;
    final color = active ? X.accent : (dead ? X.bad : X.muted);
    final hops = route.countries.join(' → ');
    final parts = [if (first != null) '$first', if (rest != null) '≈$rest'];
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: Space.l, vertical: 7),
        child: Row(
          children: [
            Dot(color, size: 8),
            const SizedBox(width: Space.s),
            Expanded(
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: '${T.s('you')} → $hops',
                      style: Type.body.copyWith(fontSize: 14, color: active ? X.accent : X.text),
                    ),
                    if (route.relay) TextSpan(text: '  ${T.s('relayHop')}', style: Type.caption),
                  ],
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (dead)
              Text('—', style: Type.number.copyWith(color: X.bad))
            else if (parts.isNotEmpty || route.total != null)
              Text(
                [if (parts.isNotEmpty) parts.join(' + '), if (route.total != null && route.total! > 0) '${route.total} ms'].join(' = '),
                style: Type.number.copyWith(fontSize: 13, color: active ? X.accent : X.muted),
              ),
          ],
        ),
      ),
    );
  }
}

// ------------------------------------------------------------------ camera & layout

Offset _placeProj(String cc) {
  final (lat, lon) = countryPlaces[cc]!;
  return _proj(lon, lat);
}

/// Target camera bounds in projected world coordinates.
Rect _targetBounds(List<MapRoute> routes, MapRoute? active, MapRoute? chosen, String? home, String? selectedCountry) {
  final pts = <Offset>[];
  Offset? youAt;
  if (home != null && countryPlaces.containsKey(home)) {
    youAt = _placeProj(home);
  } else if (routes.isNotEmpty) {
    youAt = _placeProj((active ?? routes.first).countries.first) + const Offset(-14, 4);
  }

  final focus = active ?? chosen;
  if (focus != null) {
    if (youAt != null) pts.add(youAt);
    for (final cc in focus.countries) {
      if (countryPlaces.containsKey(cc)) pts.add(_placeProj(cc));
    }
  } else if (selectedCountry != null && countryPlaces.containsKey(selectedCountry)) {
    if (youAt != null) pts.add(youAt);
    pts.add(_placeProj(selectedCountry));
  } else if (routes.isNotEmpty) {
    if (youAt != null) pts.add(youAt);
    for (final r in routes) {
      for (final cc in r.countries) {
        if (countryPlaces.containsKey(cc)) pts.add(_placeProj(cc));
      }
    }
  } else if (youAt != null) {
    pts.add(youAt);
  }

  if (pts.isEmpty) {
    // Default Eurasia / Atlantic overview when configs have no country flags.
    final tl = _proj(-15, 62);
    final br = _proj(75, 10);
    return Rect.fromLTRB(tl.dx, tl.dy, br.dx, br.dy);
  }

  var minX = pts.map((o) => o.dx).reduce(math.min);
  var maxX = pts.map((o) => o.dx).reduce(math.max);
  var minY = pts.map((o) => o.dy).reduce(math.min);
  var maxY = pts.map((o) => o.dy).reduce(math.max);

  final focused = focus != null || selectedCountry != null;
  final padX = math.max(focused ? 12.0 : 16.0, (maxX - minX) * 0.24);
  final padY = math.max(focused ? 8.0 : 10.0, (maxY - minY) * 0.28);
  minX -= padX;
  maxX += padX;
  minY -= padY;
  maxY += padY;

  final w = math.max(maxX - minX, focused ? 38.0 : 52.0);
  final h = math.max(maxY - minY, focused ? 20.0 : 26.0);
  final cx = (minX + maxX) / 2;
  final cy = (minY + maxY) / 2;
  return Rect.fromCenter(center: Offset(cx, cy), width: w, height: h);
}

double _scaleFor(Rect cam, Size size) {
  final sx = size.width / math.max(1.0, cam.width);
  final sy = size.height / math.max(1.0, cam.height);
  return math.min(sx, sy);
}

class _View {
  _View(this.nodes, this.at, this.k, this.left, this.top);
  final Map<String, Offset> nodes;
  final Map<String, Offset> at;
  final double k, left, top;

  Offset px(Offset world) => Offset((world.dx - left) * k, (world.dy - top) * k);
  Offset toWorld(Offset screen) => Offset(screen.dx / k + left, screen.dy / k + top);
}

_View _layout(List<MapRoute> routes, MapRoute? active, String? home, Size size, Rect cam) {
  final k = _scaleFor(cam, size);
  final w = size.width / k;
  final h = size.height / k;
  final left = cam.center.dx - w / 2;
  final top = cam.center.dy - h / 2;
  Offset px(Offset world) => Offset((world.dx - left) * k, (world.dy - top) * k);

  final nodes = <String, Offset>{};
  final at = <String, Offset>{};
  final placed = <Offset>[];

  Offset apart(Offset p) {
    var q = p;
    for (var i = 0; i < 16 && placed.any((t) => (t - q).distance < 28); i++) {
      final a = 0.5 + i * 0.85;
      q = p + Offset(math.cos(a), math.sin(a)) * (30.0 + 10 * (i ~/ 7));
    }
    placed.add(q);
    return q;
  }

  if (home != null && countryPlaces.containsKey(home)) {
    at['you'] = apart(px(_placeProj(home)));
  } else if (routes.isNotEmpty) {
    final firstEntry = (active ?? routes.first).countries.first;
    at['you'] = apart(px(_placeProj(firstEntry) + const Offset(-14, 4)));
  }

  for (final r in routes) {
    for (var i = 0; i < r.countries.length; i++) {
      final cc = r.countries[i];
      if (!countryPlaces.containsKey(cc)) continue;
      final id = i == 0 && r.relay ? 'relay:$cc' : 'node:$cc';
      nodes.putIfAbsent(id, () => _placeProj(cc));
    }
  }
  nodes.forEach((id, g) => at[id] = apart(px(g)));
  return _View(nodes, at, k, left, top);
}

// ------------------------------------------------------------------ painter

class _MapPainter extends CustomPainter {
  _MapPainter({
    required this.routes,
    required this.active,
    required this.chosen,
    required this.selectedCountry,
    required this.availableExits,
    required this.home,
    required this.rtt,
    required this.cam,
    required this.flow,
    required this.connectProgress,
    required this.busy,
    required this.palette,
    required this.labelStyle,
    required this.you,
  });

  final List<MapRoute> routes;
  final MapRoute? active;
  final MapRoute? chosen;
  final String? selectedCountry;
  final Set<String> availableExits;
  final String? home;
  final Map<String, int> rtt;
  final Rect cam;
  final double flow;
  final double connectProgress;
  final bool busy;
  final Palette palette;
  final TextStyle labelStyle;
  final String you;

  @override
  void paint(Canvas canvas, Size size) {
    final v = _layout(routes, active, home, size, cam);
    final light = palette.brightness == Brightness.light;
    final world = _WorldPaths.instance;

    canvas.save();
    canvas.clipRect(Offset.zero & size);

    canvas.drawPicture(_LandCache.picture(size, cam, v, palette, light));

    // World-space vector transform: screen = (world - (left, top)) * k.
    canvas.save();
    canvas.scale(v.k, v.k);
    canvas.translate(-v.left, -v.top);

    // Subtle elevation fill on countries available in the subscription.
    final availFill = Paint()
      ..color = palette.text.withValues(alpha: light ? 0.08 : 0.07)
      ..style = PaintingStyle.fill;
    for (final cc in availableExits) {
      final p = world.byCode[cc];
      if (p != null) canvas.drawPath(p, availFill);
    }

    // Highlight origin country (blue), relay country (blue), and active/selected exit country (accent).
    void highlightCountry(String? cc, Color color, double fillAlpha, double borderAlpha, double strokePx) {
      if (cc == null) return;
      final p = world.byCode[cc];
      if (p == null) return;
      canvas.drawPath(
        p,
        Paint()
          ..color = color.withValues(alpha: fillAlpha)
          ..style = PaintingStyle.fill,
      );
      canvas.drawPath(
        p,
        Paint()
          ..color = color.withValues(alpha: borderAlpha)
          ..style = PaintingStyle.stroke
          ..strokeWidth = strokePx / v.k
          ..strokeJoin = StrokeJoin.round,
      );
    }

    highlightCountry(home, palette.blue, light ? 0.14 : 0.18, 0.55, 1.2);

    final litRoute = active ?? chosen;
    if (litRoute != null && litRoute.relay) {
      for (var i = 0; i < litRoute.countries.length - 1; i++) {
        highlightCountry(litRoute.countries[i], palette.blue, light ? 0.14 : 0.16, 0.5, 1.2);
      }
    }
    final activeExitCc = litRoute?.countries.isNotEmpty == true ? litRoute!.countries.last : selectedCountry;
    if (activeExitCc != null) {
      final connected = active != null;
      highlightCountry(activeExitCc, palette.accent, connected ? 0.24 : 0.16, connected ? 0.8 : 0.55, connected ? 1.5 : 1.2);
    }

    canvas.restore(); // back to screen-pixel space

    // Draw routes & animated traffic in screen space.
    final at = v.at;
    String idOf(MapRoute r, int i) => i == 0 && r.relay ? 'relay:${r.countries[0]}' : 'node:${r.countries[i]}';
    final pills = <(Offset, String)>[];

    final ordered = [...routes.where((r) => !identical(r, active) && !identical(r, chosen)), ?chosen, ?active];
    final yp = at['you'];

    if (yp != null) {
      for (final r in ordered) {
        final on = identical(r, active);
        final lit = on || identical(r, chosen);
        final dead = r.total == -1;
        final color = lit ? palette.accent : (dead ? palette.bad.withValues(alpha: 0.45) : palette.muted.withValues(alpha: 0.35));
        final pts = [yp, for (var i = 0; i < r.countries.length; i++) ?at[idOf(r, i)]];
        if (pts.length < 2) continue;

        final segCount = pts.length - 1;
        final (first, rest) = hopDelays(r, rtt[r.host]);

        for (var i = 0; i < segCount; i++) {
          final fullPath = _arc(pts[i], pts[i + 1]);
          final m = fullPath.computeMetrics().firstOrNull;
          if (m == null || m.length <= 0) continue;

          // Progressive draw-in along hops when connecting.
          final segFrac = on
              ? ((connectProgress * segCount) - i).clamp(0.0, 1.0)
              : 1.0;
          if (segFrac <= 0) continue;

          final drawnPath = segFrac >= 0.999 ? fullPath : m.extractPath(0, m.length * segFrac);

          if (lit) {
            // Soft outer glow under active/chosen arc.
            canvas.drawPath(
              drawnPath,
              Paint()
                ..color = palette.accent.withValues(alpha: on ? 0.22 : 0.12)
                ..style = PaintingStyle.stroke
                ..strokeWidth = on ? 6.5 : 4.5
                ..strokeCap = StrokeCap.round,
            );
          }

          canvas.drawPath(
            drawnPath,
            Paint()
              ..color = color
              ..style = PaintingStyle.stroke
              ..strokeWidth = lit ? (on ? 2.4 : 2.0) : 1.15
              ..strokeCap = StrokeCap.round,
          );

          // Connecting pulse when busy (not yet connected) on the chosen/first route.
          if (busy && !on && identical(r, chosen ?? ordered.lastOrNull)) {
            final t = flow;
            final pos = m.getTangentForOffset(m.length * t)?.position;
            if (pos != null) {
              canvas.drawCircle(pos, 6, Paint()..color = palette.accent.withValues(alpha: 0.3));
              canvas.drawCircle(pos, 2.6, Paint()..color = palette.accent);
            }
          }

          if (!on || segFrac < 0.98) continue;

          // Glowing packet comets moving along the connected route.
          for (final phase in [0.0, 0.5]) {
            final head = (flow + phase) % 1.0;
            final tailStart = math.max(0.0, head - 0.16);
            if (head > tailStart) {
              final tailPath = m.extractPath(m.length * tailStart, m.length * head);
              canvas.drawPath(
                tailPath,
                Paint()
                  ..color = palette.accent.withValues(alpha: 0.45)
                  ..style = PaintingStyle.stroke
                  ..strokeWidth = 3.6
                  ..strokeCap = StrokeCap.round,
              );
            }
            final pos = m.getTangentForOffset(m.length * head)?.position;
            if (pos != null) {
              canvas.drawCircle(pos, 6.5, Paint()..color = palette.accent.withValues(alpha: 0.26));
              canvas.drawCircle(pos, 2.8, Paint()..color = palette.onAccent);
              canvas.drawCircle(pos, 2.0, Paint()..color = palette.accent);
            }
          }

          // Hop delay pill at midpoint.
          final ms = i == 0 ? first : (i == segCount - 1 ? rest : null);
          if (ms != null) {
            var mid = m.getTangentForOffset(m.length / 2)?.position ?? (pts[i] + pts[i + 1]) / 2;
            if ((pts[i + 1] - pts[i]).distance < 85) mid += const Offset(0, 20);
            pills.add((mid, i == 0 ? '$ms ms' : '≈$ms ms'));
          }
        }
        if (on && r.countries.length == 1 && rest != null && connectProgress >= 0.98) {
          pills.add((pts.last + const Offset(0, 22), '+≈$rest ms'));
        }
      }
    }

    // Draw nodes & radar ripples.
    void node(Offset p, String label, {required Color color, bool square = false, bool big = false, bool lit = false}) {
      if (p.dx < -20 || p.dx > size.width + 20 || p.dy < -20 || p.dy > size.height + 20) return;
      final r = big ? 6.0 : (lit ? 5.2 : 4.2);
      canvas.drawCircle(p, r + 4.5, Paint()..color = color.withValues(alpha: lit || big ? 0.22 : 0.14));
      final fill = Paint()..color = color;
      if (square) {
        canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromCircle(center: p, radius: r), const Radius.circular(2)), fill);
      } else {
        canvas.drawCircle(p, r, fill);
      }
      canvas.drawCircle(
        p,
        r,
        Paint()
          ..color = palette.bg
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5,
      );
      _label(canvas, p + Offset(0, -r - 14), label, color == palette.muted ? palette.text.withValues(alpha: 0.78) : color, size);
    }

    void radar(Offset p, Color color) {
      for (final phase in [0.0, 0.5]) {
        final t = (flow + phase) % 1.0;
        final radius = 6.0 + 18.0 * t;
        canvas.drawCircle(
          p,
          radius,
          Paint()
            ..color = color.withValues(alpha: 0.36 * (1 - t))
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.5,
        );
      }
    }

    final onNodes = <String>{
      if (litRoute != null)
        for (var i = 0; i < litRoute.countries.length; i++) idOf(litRoute, i),
      if (litRoute == null && selectedCountry != null) 'node:$selectedCountry',
    };

    v.nodes.forEach((id, _) {
      final p = at[id];
      if (p == null) return;
      final relay = id.startsWith('relay:');
      final cc = id.substring(id.indexOf(':') + 1);
      final isOn = onNodes.contains(id);
      if (active != null && isOn && !relay) radar(p, palette.accent);
      node(p, cc, color: isOn ? (relay ? palette.blue : palette.accent) : palette.muted, square: relay, lit: isOn);
    });

    if (yp != null) {
      if (active != null || busy) radar(yp, palette.blue);
      node(yp, you, color: palette.blue, big: true, lit: true);
    }

    for (final (p, text) in pills) {
      _pill(canvas, p, text, size);
    }

    canvas.restore();
  }

  /// A gentle arc from a to b, bowed upwards.
  Path _arc(Offset a, Offset b) {
    final mid = (a + b) / 2;
    final d = b - a;
    var n = Offset(-d.dy, d.dx) * 0.22;
    if (n.dy > 0) n = -n;
    return Path()
      ..moveTo(a.dx, a.dy)
      ..quadraticBezierTo(mid.dx + n.dx, mid.dy + n.dy, b.dx, b.dy);
  }

  void _label(Canvas canvas, Offset at, String text, Color color, Size size) {
    final tp = _LabelCache.painter(text, labelStyle.copyWith(color: color));
    final o = Offset((at.dx - tp.width / 2).clamp(2, size.width - tp.width - 2), at.dy.clamp(2, size.height - tp.height - 2));
    tp.paint(canvas, o);
  }

  void _pill(Canvas canvas, Offset at, String text, Size size) {
    final tp = _LabelCache.painter(text, labelStyle.copyWith(color: palette.text, fontSize: 10.5));
    final w = tp.width + 12, h = tp.height + 6;
    final c = Offset(at.dx.clamp(w / 2 + 2, size.width - w / 2 - 2), at.dy.clamp(h / 2 + 2, size.height - h / 2 - 2));
    final rect = RRect.fromRectAndRadius(Rect.fromCenter(center: c, width: w, height: h), Radius.circular(h / 2));
    canvas.drawRRect(rect, Paint()..color = palette.surface.withValues(alpha: 0.92));
    canvas.drawRRect(
      rect,
      Paint()
        ..color = palette.accent.withValues(alpha: 0.6)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
    );
    tp.paint(canvas, c - Offset(tp.width / 2, tp.height / 2));
  }

  @override
  bool shouldRepaint(_MapPainter old) =>
      !_sameRouteList(old.routes, routes) ||
      old.active?.key != active?.key ||
      old.chosen?.key != chosen?.key ||
      old.selectedCountry != selectedCountry ||
      !_sameExits(old.availableExits, availableExits) ||
      !_sameRtt(old.rtt, rtt) ||
      old.cam != cam ||
      old.flow != flow ||
      old.connectProgress != connectProgress ||
      old.busy != busy ||
      old.palette != palette ||
      old.home != home ||
      old.you != you;
}

bool _sameRouteList(List<MapRoute> a, List<MapRoute> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i].key != b[i].key || a[i].total != b[i].total) return false;
  }
  return true;
}

bool _sameExits(Set<String> a, Set<String> b) => a.length == b.length && a.containsAll(b);

bool _sameRtt(Map<String, int> a, Map<String, int> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (final e in a.entries) {
    if (b[e.key] != e.value) return false;
  }
  return true;
}

/// Cached land, ocean and grid for one camera, size and palette. Flow animation then only
/// redraws routes, packets and labels on top.
class _LandCache {
  static ui.Picture? _pic;
  static String? _key;

  static ui.Picture picture(Size size, Rect cam, _View v, Palette palette, bool light) {
    final key = '${size.width}x${size.height}|${cam.left},${cam.top},${cam.width},${cam.height}|${identityHashCode(palette)}|$light';
    if (_pic != null && _key == key) return _pic!;
    _pic?.dispose();
    final rec = ui.PictureRecorder();
    final canvas = Canvas(rec);
    final world = _WorldPaths.instance;
    final ocean = Paint()
      ..shader = ui.Gradient.linear(
        Offset.zero,
        Offset(0, size.height),
        [
          (light ? palette.blue : palette.glowBlue).withValues(alpha: light ? 0.06 : 0.16),
          Colors.transparent,
        ],
      );
    canvas.drawRect(Offset.zero & size, ocean);
    canvas.save();
    canvas.scale(v.k, v.k);
    canvas.translate(-v.left, -v.top);
    final gridPaint = Paint()
      ..color = palette.text.withValues(alpha: light ? 0.045 : 0.04)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.7 / v.k;
    for (var lon = -180.0; lon <= 180.0; lon += 30.0) {
      canvas.drawLine(_proj(lon, 82), _proj(lon, -60), gridPaint);
    }
    for (var lat = -60.0; lat <= 75.0; lat += 15.0) {
      final y = -_millerY(lat);
      canvas.drawLine(Offset(-180, y), Offset(180, y), gridPaint);
    }
    canvas.drawPath(
      world.allLand,
      Paint()
        ..color = palette.text.withValues(alpha: light ? 0.08 : 0.095)
        ..style = PaintingStyle.fill,
    );
    canvas.drawPath(
      world.allLand,
      Paint()
        ..color = palette.text.withValues(alpha: light ? 0.22 : 0.22)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.8 / v.k
        ..strokeJoin = StrokeJoin.round,
    );
    canvas.restore();
    _pic = rec.endRecording();
    _key = key;
    return _pic!;
  }

  static void clear() {
    _pic?.dispose();
    _pic = null;
    _key = null;
  }
}

class _LabelCache {
  static final _painters = <String, TextPainter>{};

  static TextPainter painter(String text, TextStyle style) {
    final key = '$text|${style.color}|${style.fontSize}|${style.fontWeight}|${style.fontFamily}';
    final hit = _painters[key];
    if (hit != null) return hit;
    if (_painters.length > 64) _painters.clear();
    final tp = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
    )..layout();
    _painters[key] = tp;
    return tp;
  }
}
