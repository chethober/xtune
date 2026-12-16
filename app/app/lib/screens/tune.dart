import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../core/core_client.dart';
import '../main.dart';
import '../state/app_state.dart';
import '../state/models.dart';
import '../ui/glass.dart';
import '../ui/i18n.dart';
import 'check.dart';

/// The protocols a tune can add, as xtune names them (--protocols), with the kinds that show one
/// is deployed. Plain Xray configs are always tuned.
const tuneProtocols = <String, List<String>>{
  'ssh': ['ssh', 'ssh-tls', 'cdn-ssh'],
  'dnstt': ['dnstt'],
  'mtproto': ['mtproto'],
  'awg': ['amneziawg'],
  'trojan': ['trojan-reality'],
  'worker': ['worker-ws'],
};

const _icons = <String, IconData>{
  'ssh': Icons.terminal_rounded,
  'dnstt': Icons.dns_rounded,
  'mtproto': Icons.send_rounded,
  'awg': Icons.vpn_lock_rounded,
  'trojan': Icons.shield_moon_outlined,
  'worker': Icons.cloud_outlined,
};

/// Tune a server from this device: the server starts test configs, this device measures each from
/// its own network, and the best are deployed. Users and their links are kept.
class TunePage extends StatefulWidget {
  const TunePage({super.key, required this.server, required this.overview, this.zone = '', this.firstRun = false});
  final ServerEntry server;
  final Map<String, dynamic> overview;

  /// A Cloudflare zone (from the domains wizard): the tune names its direct and CDN domains there.
  final String zone;

  /// The first connection: after the deploy, add this device's subscription.
  final bool firstRun;
  @override
  State<TunePage> createState() => _TunePageState();
}

class _TunePageState extends State<TunePage> {
  late final Set<String> deployed = {
    for (final e in (widget.overview['entries'] as List? ?? []))
      for (final p in tuneProtocols.entries)
        if (p.value.contains((e as Map)['kind'])) p.key,
  };
  late final Set<String> chosen = {...deployed};
  late final dnsZone = TextEditingController(text: widget.overview['dnsDomain'] as String? ?? '');
  late final bool handoffDeployed = (widget.overview['entries'] as List? ?? []).any(
    (e) => ['openvpn-udp', 'openvpn-tcp', 'ikev2'].contains((e as Map)['kind']),
  );
  String depth = 'smart';
  Map<String, dynamic>? job;
  Map<String, dynamic>? waiting;
  String? error;
  Timer? poll;
  bool resumeVpn = false;
  bool _told = false;
  bool _claiming = false;
  AppState? _app;
  final Set<String> selected = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _app = AppScope.of(context);
      _resume();
      _lookForTune();
    });
  }

  @override
  void dispose() {
    poll?.cancel();
    _awake(false);
    if (resumeVpn) _app?.connect();
    super.dispose();
  }

  String get phase => job?['phase'] as String? ?? '';
  bool get running => const ['preparing', 'measuring', 'deploying'].contains(phase);

  List<Map<String, dynamic>> get _results =>
      ((job?['results'] as List?) ?? []).map((e) => Map<String, dynamic>.from(e as Map)).toList();

  /// A tune started earlier (the page was closed while it ran) is picked up again.
  Future<void> _resume() async {
    try {
      final j = await AppScope.of(context).core.call('manage.tune.status', {'host': widget.server.host});
      final m = Map<String, dynamic>.from(j as Map);
      if ((m['phase'] as String? ?? '').isNotEmpty && m['phase'] != 'cancelled' && mounted) {
        setState(() {
          job = m;
          if (phase == 'measured' && selected.isEmpty) _selectRecommended();
        });
        if (running) {
          _watch();
        } else {
          _onSettled();
        }
      }
    } catch (_) {}
  }

  void _watch() {
    poll?.cancel();
    if (!running) return;
    poll = Timer.periodic(const Duration(milliseconds: 700), (_) async {
      final id = job?['id'];
      if (id == null || !mounted) return;
      try {
        final j = await AppScope.of(context).core.call('manage.tune.status', {'id': id});
        if (!mounted) return;
        setState(() {
          job = Map<String, dynamic>.from(j as Map);
          if (phase == 'measured' && selected.isEmpty) _selectRecommended();
        });
        if (!running) {
          poll?.cancel();
          _onSettled();
        }
      } catch (_) {}
    });
  }

  /// A tune already waiting on the server (started here, or on another phone) can be joined.
  Future<void> _lookForTune() async {
    if (job != null || !mounted) return;
    try {
      final w = await AppScope.of(context).manage('manage.tune.waiting', widget.server);
      if (w is Map && (w['id'] as String? ?? '').isNotEmpty && mounted) setState(() => waiting = Map<String, dynamic>.from(w));
    } catch (_) {}
  }

  Future<void> _pauseVpn() async {
    final s = AppScope.of(context);
    if (!Platform.isAndroid && s.connected && s.settings.mode == 'vpn') {
      await s.disconnect();
      resumeVpn = true;
    }
  }

  Future<void> _awake(bool on) async {
    if (!Platform.isAndroid) return;
    final c = CoreClient.instance;
    if (c is AndroidCore) {
      try {
        await c.native('stayAwake', {'on': on});
      } catch (_) {}
    }
  }

  Future<void> _notify(String body) async {
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;
    try {
      if (Platform.isAndroid) {
        final c = CoreClient.instance;
        if (c is AndroidCore) await c.native('notify', {'title': 'xtune', 'body': body});
        return;
      }
      if (Platform.isLinux) {
        await Process.run('notify-send', ['xtune', body]);
      } else if (Platform.isMacOS) {
        final b = body.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
        await Process.run('osascript', ['-e', 'display notification "$b" with title "xtune"']);
      } else if (Platform.isWindows) {
        final b = body.replaceAll("'", "''");
        await Process.run('powershell', [
          '-NoProfile',
          '-Command',
          "Add-Type -AssemblyName System.Windows.Forms; Add-Type -AssemblyName System.Drawing; "
              "\$n = New-Object System.Windows.Forms.NotifyIcon; \$n.Icon = [System.Drawing.SystemIcons]::Information; "
              "\$n.Visible = \$true; \$n.ShowBalloonTip(8000, 'xtune', '$b', 'Info'); Start-Sleep -Seconds 8; \$n.Dispose()",
        ]);
      }
    } catch (_) {}
  }

  void _onSettled() {
    _awake(false);
    if (phase == 'measured' && !_told) {
      _told = true;
      final results = _results;
      final working = results.where((r) => ((r['ok'] as num?) ?? 0) > 0).length;
      _notify(T.s('tuneReady', {'n': working, 'total': results.length}));
    }
    if (phase == 'done' && resumeVpn) {
      resumeVpn = false;
      _app?.connect();
    }
    if (phase == 'failed' && resumeVpn) {
      resumeVpn = false;
      _app?.connect();
    }
  }

  void _selectRecommended() {
    selected.clear();
    for (final p in _picks()) {
      if (p['on'] == true) selected.add(p['label'] as String);
    }
  }

  /// The core's picks, or the same choice made here when a test job has none.
  List<Map<String, dynamic>> _picks() {
    final given = job?['picks'];
    if (given is List && given.isNotEmpty) {
      return given.map((e) => Map<String, dynamic>.from(e as Map)).toList();
    }
    final results = _results;
    final scores = ((job?['scores'] as List?) ?? []).map((e) => (e as num).toDouble()).toList();
    final grouped = <String, List<int>>{};
    for (var i = 0; i < results.length; i++) {
      final sc = i < scores.length ? scores[i] : 0.0;
      if (sc <= 0) continue;
      final id = entryOf(results[i]['id'] as String? ?? '');
      grouped.putIfAbsent(id, () => []).add(i);
    }
    final picks = <Map<String, dynamic>>[];
    for (final e in grouped.entries) {
      final best = e.value.map((i) => i < scores.length ? scores[i] : 0.0).reduce((a, b) => a > b ? a : b);
      var choice = e.value.first;
      var simple = 1 << 20;
      for (final i in e.value) {
        final sc = i < scores.length ? scores[i] : 0.0;
        if (sc < best * 0.9) continue;
        final s = labelSimple(results[i]['key'] as String? ?? '');
        if (s < simple || (s == simple && sc > (choice < scores.length ? scores[choice] : 0))) {
          choice = i;
          simple = s;
        }
      }
      final r = results[choice];
      picks.add({
        'id': e.key,
        'label': r['key'],
        'name': friendly(r),
        'family': familyOf(e.key, ''),
        'state': r['state'],
        'score': choice < scores.length ? scores[choice] : 0,
        'on': true,
      });
    }
    picks.sort((a, b) => ((b['score'] as num?) ?? 0).compareTo((a['score'] as num?) ?? 0));
    final seen = <String>{};
    for (var i = 0; i < picks.length; i++) {
      final f = picks[i]['family'] as String;
      picks[i]['on'] = i < 3 || !seen.contains(f) || f == 'cdn';
      seen.add(f);
    }
    return picks;
  }

  Future<void> _claim() async {
    final s = AppScope.of(context);
    try {
      Future<List<Map<String, dynamic>>> users() async {
        final u = await s.manage('manage.users', widget.server);
        if (u is! List) return [];
        return u.map((e) => Map<String, dynamic>.from(e as Map)).toList();
      }

      var list = await users();
      if (list.isEmpty) {
        await s.manage('manage.xtune', widget.server, {
          'args': ['users', 'add', 'owner'],
        });
        list = await users();
      }
      for (final u in list) {
        final url = u['subscription'] as String? ?? '';
        if (url.isNotEmpty) {
          await s.addSub(url);
          return;
        }
      }
      if (mounted) setState(() => error = T.s('tuneNoSub'));
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    }
  }

  Future<void> _start({bool join = false}) async {
    if (chosen.contains('dnstt') && dnsZone.text.trim().isEmpty) {
      setState(() => error = T.s('tuneDnsZoneNeeded'));
      return;
    }
    setState(() {
      error = null;
      selected.clear();
      _told = false;
    });
    final s = AppScope.of(context);
    try {
      await _pauseVpn();
      await _awake(true);
      final j = await s.manage('manage.tune.start', widget.server, {
        'options': {
          'protocols': chosen.toList(),
          'depth': depth,
          'join': join,
          if (chosen.contains('dnstt')) 'dnsDomain': dnsZone.text.trim(),
          if (widget.zone.isNotEmpty) 'zone': widget.zone,
          'network': (s.network?['name'] as String?) ?? '',
        },
      });
      setState(() => job = Map<String, dynamic>.from(j as Map));
      _watch();
    } catch (e) {
      setState(() => error = '$e');
    }
  }

  Future<void> _deploy() async {
    final keep = selected.toList();
    final scope = AppScope.of(context);
    try {
      await _awake(true);
      final j = await scope.manage('manage.tune.deploy', widget.server, {
        'id': job!['id'],
        'n': keep.isEmpty ? 3 : keep.length,
        'keep': keep,
      });
      setState(() => job = Map<String, dynamic>.from(j as Map));
      _watch();
    } catch (e) {
      setState(() => error = '$e');
    }
  }

  Future<void> _cancel() async {
    try {
      await AppScope.of(context).core.call('manage.tune.cancel', {'id': job!['id']});
    } catch (_) {}
    poll?.cancel();
    await _awake(false);
    if (resumeVpn) {
      resumeVpn = false;
      await _app?.connect();
    }
    setState(() => job = null);
  }

  @override
  Widget build(BuildContext context) {
    return XPage(
      title: T.s('tune'),
      subtitle: widget.server.name.isNotEmpty ? widget.server.name : widget.server.host,
      children: [
        if (error != null && job != null) Notice(error!),
        if (resumeVpn) Notice(T.s('tunePausedVpn'), color: X.blue, icon: Icons.pause_circle_outline_rounded),
        if (job == null || phase == 'cancelled') ..._setup(context) else ..._progress(context),
      ],
    );
  }

  List<Widget> _setup(BuildContext context) => [
    if (waiting != null) ...[
      Notice(T.s('tuneJoin', {'left': _left(waiting!['expires'])}), color: X.blue, icon: Icons.group_outlined),
      const SizedBox(height: Space.s),
      Text(_nets(waiting!['networks']), style: Type.caption),
      const SizedBox(height: Space.m),
      FilledButton.icon(
        style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52), backgroundColor: X.accent, foregroundColor: X.onAccent),
        onPressed: () => _start(join: true),
        icon: const Icon(Icons.add_link_rounded),
        label: Text(T.s('tuneJoinGo')),
      ),
      const SizedBox(height: Space.l),
    ],
    if (widget.zone.isNotEmpty) ...[
      Notice(T.s('tuneWithZone', {'zone': widget.zone}), color: X.blue, icon: Icons.cloud_outlined),
      const SizedBox(height: Space.m),
    ],
    Glass(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.auto_fix_high_rounded, color: X.accent),
          const SizedBox(width: Space.m),
          Expanded(child: Text(T.s('tuneHow'), style: Type.secondary)),
        ],
      ),
    ),
    SectionLabel(T.s('protocols')),
    Group(
      children: [
        ListTile(
          leading: const Icon(Icons.bolt_rounded),
          title: const Text('Xray'),
          subtitle: Text(T.s('tuneXray')),
          trailing: Icon(Icons.check_rounded, color: X.accent),
        ),
        for (final p in tuneProtocols.keys)
          SwitchListTile(
            secondary: Icon(_icons[p]),
            title: Text(T.s('proto_$p')),
            subtitle: Text(deployed.contains(p) ? T.s('tuneDeployedNow') : T.s('proto_${p}_hint')),
            value: chosen.contains(p),
            onChanged: (v) => setState(() => v ? chosen.add(p) : chosen.remove(p)),
          ),
      ],
    ),
    if (chosen.contains('dnstt')) ...[
      const SizedBox(height: Space.m),
      TextField(
        controller: dnsZone,
        textDirection: TextDirection.ltr,
        keyboardType: TextInputType.url,
        decoration: InputDecoration(labelText: T.s('tuneDnsZone'), hintText: 't.example.com', helperText: T.s('tuneDnsZoneHint'), helperMaxLines: 3),
      ),
    ],
    if (handoffDeployed) ...[const SizedBox(height: Space.m), Notice(T.s('tuneHandoffWarn'), color: X.warn, icon: Icons.info_outline_rounded)],
    SectionLabel(T.s('tuneDepth')),
    Segmented(
      labels: [T.s('tuneSmart'), T.s('tuneDeep')],
      selected: depth == 'deep' ? 1 : 0,
      onSelect: (i) => setState(() => depth = i == 1 ? 'deep' : 'smart'),
    ),
    Padding(
      padding: const EdgeInsets.fromLTRB(Space.xs, Space.s, Space.xs, 0),
      child: Text(depth == 'deep' ? T.s('tuneDeepHint') : T.s('tuneSmartHint'), style: Type.caption),
    ),
    const SizedBox(height: Space.xl),
    if (error != null) ...[Notice(error!), const SizedBox(height: Space.m)],
    FilledButton.icon(
      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52), backgroundColor: X.accent, foregroundColor: X.onAccent),
      onPressed: _start,
      icon: const Icon(Icons.play_arrow_rounded),
      label: Text(T.s('tuneStart')),
    ),
  ];

  List<Widget> _progress(BuildContext context) {
    final j = job!;
    final results = ((j['results'] as List?) ?? []).map((e) => Map<String, dynamic>.from(e as Map)).toList();
    final scores = ((j['scores'] as List?) ?? []).map((e) => (e as num).toDouble()).toList();
    final total = (j['total'] as num?)?.toInt() ?? 0;
    final done = (j['done'] as num?)?.toInt() ?? 0;
    final working = results.where((r) => (r['ok'] as num? ?? 0) > 0).length;
    final steps = ['preparing', 'measuring', 'measured', 'deploying', 'done'];
    final step = steps.indexOf(phase);
    return [
      Glass(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var i = 0; i < 3; i++)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(
                  children: [
                    _StepDot(state: _rowState(i)),
                    const SizedBox(width: Space.m),
                    Expanded(child: Text(T.s(['tuneStep1', 'tuneStep2', 'tuneStep3'][i]), style: Type.body)),
                    if (i == 1 && total > 0) Text('$done / $total', style: Type.caption),
                  ],
                ),
              ),
            if (phase == 'measuring' && total > 0) ...[
              const SizedBox(height: Space.s),
              Bar(fraction: done / total),
              const SizedBox(height: Space.s),
              Text(_stageLine(), style: Type.caption),
            ],
            if (phase == 'preparing') ...[const SizedBox(height: Space.s), Text(T.s('tunePreparingHint'), style: Type.caption)],
          ],
        ),
      ),
      if (phase == 'failed') ...[const SizedBox(height: Space.m), Notice(j['error'] as String? ?? 'failed')],
      if ((j['skipped'] as List?)?.isNotEmpty == true && step >= 1) ...[
        const SizedBox(height: Space.s),
        Text(T.s('tuneSkipped', {'n': (j['skipped'] as List).length}), style: Type.caption),
      ],
      if (results.isNotEmpty) ...[
        SectionLabel(phase == 'measuring' ? T.s('tuneMeasuring') : T.s('tuneResults', {'n': working, 'total': results.length})),
        for (final g in _groups(results, scores)) ...[
          Padding(
            padding: const EdgeInsets.only(top: Space.s, bottom: 2),
            child: Text(g.$1, style: Type.caption),
          ),
          Group(
            children: [
              for (final i in g.$2)
                _ResultRow(r: results[i], score: i < scores.length ? scores[i] : null, top: selected.contains(results[i]['key'])),
            ],
          ),
        ],
      ],
      if ((j['networks'] as List?)?.isNotEmpty == true && phase == 'measured') ...[
        const SizedBox(height: Space.s),
        Text(_nets(j['networks']), style: Type.caption),
        if (j['expires'] != null) Text(T.s('tuneJoin', {'left': _left(j['expires'])}), style: Type.caption),
      ],
      if (phase == 'measured' && working > 0) ...[
        SectionLabel(T.s('tunePick')),
        Group(
          children: [
            for (final p in _picks())
              SwitchListTile(
                title: Text(p['name'] as String? ?? ''),
                subtitle: Text(p['label'] as String? ?? '', style: Type.mono.copyWith(fontSize: 12), maxLines: 1, overflow: TextOverflow.ellipsis),
                value: selected.contains(p['label']),
                onChanged: (v) => setState(() => v ? selected.add(p['label'] as String) : selected.remove(p['label'])),
              ),
          ],
        ),
        if (_diff().isNotEmpty) ...[const SizedBox(height: Space.s), Text(_diff(), style: Type.caption)],
        const SizedBox(height: Space.xl),
        FilledButton.icon(
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52), backgroundColor: X.accent, foregroundColor: X.onAccent),
          onPressed: selected.isEmpty ? null : _deploy,
          icon: const Icon(Icons.rocket_launch_rounded),
          label: Text(T.s('tuneDeploy')),
        ),
      ],
      if (phase == 'measured' && working == 0) ...[
        const SizedBox(height: Space.m),
        Notice(T.s('tuneNothingNext'), color: X.warn, icon: Icons.wifi_off_rounded),
        const SizedBox(height: Space.m),
        FilledButton.icon(
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52), backgroundColor: X.accent, foregroundColor: X.onAccent),
          onPressed: () => setState(() {
            chosen.add('worker');
            job = null;
          }),
          icon: const Icon(Icons.cloud_outlined),
          label: Text(T.s('tuneTryCdn')),
        ),
        const SizedBox(height: Space.m),
        Glass(
          padding: const EdgeInsets.all(Space.m),
          child: Text(T.s('tuneMoveHint', {'host': widget.server.host}), style: Type.mono.copyWith(fontSize: 12.5)),
        ),
      ],
      if (phase == 'done' && (j['output'] as String? ?? '').isNotEmpty) ...[
        SectionLabel(T.s('tuneDeployed')),
        Glass(
          padding: const EdgeInsets.all(Space.m),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: SelectableText((j['output'] as String).trim(), style: Type.mono.copyWith(fontSize: 12)),
          ),
        ),
      ],
      const SizedBox(height: Space.l),
      if (phase == 'done' && widget.firstRun)
        FilledButton.icon(
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52), backgroundColor: X.accent, foregroundColor: X.onAccent),
          onPressed: _claiming
              ? null
              : () async {
                  final nav = Navigator.of(context);
                  setState(() => _claiming = true);
                  await _claim();
                  if (mounted) setState(() => _claiming = false);
                  if (mounted && error == null) nav.pop(true);
                },
          icon: const Icon(Icons.power_settings_new_rounded),
          label: Text(T.s('tuneFirstDone')),
        )
      else if (phase == 'done' || phase == 'failed')
        OutlinedButton(
          style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
          onPressed: () => setState(() => job = null),
          child: Text(T.s('tuneAgain')),
        )
      else if (phase != 'deploying')
        TextButton(onPressed: _cancel, child: Text(T.s('tuneCancel'))),
    ];
  }

  String _stageLine() {
    final stage = job?['stage'] as String? ?? '';
    final est = (job?['estimateSec'] as num?)?.toInt() ?? 0;
    final total = (job?['total'] as num?)?.toInt() ?? 0;
    final min = est <= 0 ? 1 : (est / 60).ceil();
    return switch (stage) {
      'scanning' => T.s('tuneStageScan'),
      'benchmark' => T.s('tuneBench'),
      _ => T.s('tuneEstimate', {'n': total, 'min': min}),
    };
  }

  String _left(Object? expires) {
    final e = (expires as num?)?.toInt() ?? 0;
    if (e <= 0) return '';
    final d = DateTime.fromMillisecondsSinceEpoch(e * 1000).difference(DateTime.now());
    if (d.isNegative) return T.s('tuneExpired');
    final h = d.inHours;
    final m = d.inMinutes.remainder(60);
    return h > 0 ? '${h}h ${m}m' : '${m}m';
  }

  String _nets(Object? raw) {
    if (raw is! List || raw.isEmpty) return '';
    final names = [for (final n in raw) (n as Map)['name'] as String? ?? ''].where((s) => s.isNotEmpty);
    return names.isEmpty ? '' : T.s('tuneNets', {'nets': names.join(', ')});
  }

  /// Families, each with the indexes of its rows, best score first. While measuring, the rows
  /// that are still running stay at the top of their family.
  List<(String, List<int>)> _groups(List<Map<String, dynamic>> results, List<double> scores) {
    final order = <String>[];
    final groups = <String, List<int>>{};
    for (var i = 0; i < results.length; i++) {
      if (phase != 'measuring' && i >= 24) break;
      final f = familyOf(entryOf(results[i]['id'] as String? ?? ''), '');
      if (!groups.containsKey(f)) order.add(f);
      groups.putIfAbsent(f, () => []).add(i);
    }
    int rank(int i) {
      final st = results[i]['state'];
      if (st == 'testing') return 0;
      final sc = i < scores.length ? scores[i] : 0.0;
      if (sc <= 0) return 2;
      return 1;
    }

    for (final f in order) {
      groups[f]!.sort((a, b) {
        final c = rank(a).compareTo(rank(b));
        if (c != 0) return c;
        return (b < scores.length ? scores[b] : 0).compareTo(a < scores.length ? scores[a] : 0);
      });
    }
    return [for (final f in order) (familyTitle(f), groups[f]!)];
  }

  String _diff() {
    final current = {
      for (final e in (widget.overview['entries'] as List? ?? []))
        if (e is Map) e['id'] as String? ?? '',
    }..remove('');
    final chosenIds = {for (final p in _picks()) if (selected.contains(p['label'])) p['id'] as String};
    final replacing = current.difference(chosenIds);
    final keeping = current.intersection(chosenIds);
    final adding = chosenIds.difference(current);
    final parts = [
      if (replacing.isNotEmpty) T.s('tuneReplacing', {'ids': replacing.join(', ')}),
      if (keeping.isNotEmpty) T.s('tuneKeeping', {'ids': keeping.join(', ')}),
      if (adding.isNotEmpty) T.s('tuneAdding', {'ids': adding.join(', ')}),
    ];
    return parts.join('  ');
  }

  /// Row i (prepare, measure, deploy): 1 done, 0 running, 2 waiting, -1 failed.
  int _rowState(int i) {
    const runs = ['preparing', 'measuring', 'deploying'];
    const order = ['preparing', 'measuring', 'measured', 'deploying', 'done'];
    if (phase == 'failed') {
      final at = runs.indexOf(job?['failed'] as String? ?? 'preparing');
      return i < at ? 1 : (i == at ? -1 : 2);
    }
    if (phase == runs[i]) return 0;
    final step = order.indexOf(phase);
    return step > order.indexOf(runs[i]) ? 1 : 2;
  }
}

/// A step's mark: 1 done, 0 running, 2 waiting, -1 failed.
class _StepDot extends StatelessWidget {
  const _StepDot({required this.state});
  final int state;
  @override
  Widget build(BuildContext context) => SizedBox(
    width: 22,
    height: 22,
    child: switch (state) {
      1 => Icon(Icons.check_circle_rounded, color: X.accent, size: 22),
      0 => Padding(
        padding: const EdgeInsets.all(3),
        child: CircularProgressIndicator(strokeWidth: 2.2, color: X.accent),
      ),
      -1 => Icon(Icons.error_rounded, color: X.bad, size: 22),
      _ => Icon(Icons.radio_button_unchecked_rounded, color: X.muted, size: 22),
    },
  );
}

class _ResultRow extends StatelessWidget {
  const _ResultRow({required this.r, required this.score, required this.top});
  final Map<String, dynamic> r;
  final double? score;
  final bool top;

  @override
  Widget build(BuildContext context) {
    final st = r['state'] as String? ?? 'testing';
    final color = switch (st) {
      'ok' => X.accent,
      'testing' => X.muted,
      'skipped' => X.muted,
      'blocked' => X.bad,
      _ => X.warn,
    };
    final down = (r['downMbps'] as num? ?? 0).toDouble();
    final warm = (r['warmMs'] as num? ?? -1).toInt();
    return ListTile(
      dense: true,
      leading: st == 'testing' ? SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: X.muted)) : Dot(color),
      minLeadingWidth: 16,
      title: Text(friendly(r), maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        st == 'testing'
            ? T.s('testing')
            : st == 'blocked' || st == 'skipped'
            ? (r['detail'] as String? ?? st)
            : [if (warm >= 0) '$warm ms', if (down > 0) '${down.toStringAsFixed(1)} Mbps', st].join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: score == null
          ? null
          : FittedBox(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (top) ...[Badge2(T.s('tuneTop'), X.accent), const SizedBox(width: Space.s)],
                  if (st != 'testing') ...[
                    Badge2(CheckScreen.badge(st).$1, CheckScreen.badge(st).$2),
                    const SizedBox(width: Space.s),
                  ],
                  SizedBox(
                    width: 36,
                    child: Text(score!.toStringAsFixed(1), style: Type.caption, textAlign: TextAlign.end),
                  ),
                ],
              ),
            ),
    );
  }
}

String entryOf(String id) {
  final hash = id.split('#').first;
  return hash.split('@').first;
}

String familyOf(String id, String kind) {
  if (kind.startsWith('cdn') || id.startsWith('cdn')) return 'cdn';
  if (kind.startsWith('worker') || id.startsWith('worker')) return 'worker';
  if (kind.startsWith('reality') || id.startsWith('r-')) return 'reality';
  if (kind.startsWith('ssh') || id.startsWith('ssh')) return 'ssh';
  if (kind == 'hysteria2' || id.startsWith('hy2')) return 'hysteria2';
  if (kind.isNotEmpty) return kind;
  return id;
}

String familyTitle(String f) => switch (f) {
  'reality' => 'REALITY',
  'cdn' => 'CDN',
  'worker' => 'Worker',
  'ssh' => 'SSH',
  'hysteria2' => 'Hysteria2',
  'wireguard' => 'WireGuard',
  'amneziawg' => 'AmneziaWG',
  'dnstt' => 'DNS',
  'mtproto' => 'MTProto',
  'trojan' => 'Trojan',
  _ => f,
};

int labelSimple(String label) {
  var s = 0;
  if (label.contains('frag-')) s += 8;
  if (label.contains('fp=') && !label.contains('fp=chrome')) s += 4;
  if (label.contains('mode=') && !label.contains('mode=auto')) s += 2;
  if (label.contains('split=')) s += 8;
  if (label.contains('mtu=') && !label.contains('mtu=1420')) s += 2;
  if (label.contains(' ip=')) s += 4;
  if (label.contains(' h3') || label.endsWith('h3')) s += 2;
  return s;
}

/// A variant label as a person reads it: "REALITY · google · Chrome, fragmented".
String friendly(Map<String, dynamic> r) {
  final key = (r['key'] as String?) ?? (r['name'] as String?) ?? '';
  final id = entryOf(r['id'] as String? ?? key);
  final family = familyTitle(familyOf(id, ''));
  String? field(String name) {
    final i = key.indexOf('$name=');
    if (i < 0) return null;
    final rest = key.substring(i + name.length + 1);
    return rest.split(' ').first;
  }

  final sni = field('sni');
  final fp = field('fp');
  final bits = <String>[
    family,
    ?sni,
    ?fp,
    if (key.contains('frag-')) T.s('tuneFrag'),
    if (key.contains(' ip=')) field('ip') ?? '',
  ].where((s) => s.isNotEmpty);
  final text = bits.join(' · ');
  return text.isEmpty ? key : text;
}
