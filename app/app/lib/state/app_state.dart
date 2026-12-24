import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../core/core_client.dart';
import 'models.dart';
import 'store.dart';
import '../ui/i18n.dart';

/// How often the app asks the core for connection status while it is in the foreground.
const statusPollInterval = Duration(seconds: 2);

/// Deep equality for JSON-like maps and lists (status, check results, …).
bool jsonEquals(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final k in a.keys) {
      if (!b.containsKey(k) || !jsonEquals(a[k], b[k])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!jsonEquals(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

/// Everything the screens show and do.
class AppState extends ChangeNotifier {
  AppState(this.core);
  final CoreClient core;
  late Prefs _prefs;

  List<Sub> subs = [];
  String? activeSubId;
  Settings settings = Settings();
  List<ServerEntry> servers = [];
  String? activeServerId;

  Map<String, dynamic> status = {};
  Map<String, dynamic>? network; // {asn, name}
  bool busy = false;
  String? error;
  Timer? _poll;
  bool _foreground = true;

  // the on-device check
  Map<String, dynamic>? check; // {id, done, results}
  String? checkSubId;
  String? reportMessage;
  Timer? _checkPoll;
  Timer? _personalPoll;

  /// Single-config speed tests, by config ID: a result (state, warmMs, downMbps…) or testing.
  final Map<String, Map<String, dynamic>> speed = {};

  /// Traffic this device moved: day (yyyy-mm-dd) -> subscription ID -> config ID -> bytes.
  Map<String, Map<String, Map<String, int>>> history = {};
  int _lastUp = 0, _lastDown = 0, _lastSince = 0, _profileRev = 0, _selRev = -1;

  /// App updates: the newer release (null when this is the latest), the download, and when it
  /// was last checked.
  Map<String, dynamic>? update;
  Map<String, dynamic>? updateJob;
  String? updateError;
  DateTime? _updateChecked;
  Timer? _updatePoll;

  /// Android: paused from the notification until then (ms since the epoch); 0 when not paused.
  int pausedUntil = 0;
  bool _historyDirty = false;
  Timer? _maintain;

  Sub? get sub => subs.where((s) => s.id == activeSubId).firstOrNull ?? subs.firstOrNull;
  ServerEntry? get server => servers.where((s) => s.id == activeServerId).firstOrNull ?? servers.firstOrNull;
  bool get connected => status['running'] == true;

  static String newId() => '${DateTime.now().millisecondsSinceEpoch}${Random().nextInt(1 << 20)}';

  /// Tests: the settings store without the rest of init (no core, no timers).
  @visibleForTesting
  Future<void> openPrefsForTest() async => _prefs = await Prefs.open();

  Future<void> init() async {
    _prefs = await Prefs.open();
    settings = Settings.fromJson((_prefs.getJson('settings') as Map?)?.cast<String, dynamic>());
    subs = ((_prefs.getJson('subs') as List?) ?? []).map((j) => Sub.fromJson(Map<String, dynamic>.from(j as Map))).toList();
    activeSubId = _prefs.getJson('activeSub') as String?;
    servers = ((_prefs.getJson('servers') as List?) ?? []).map((j) => ServerEntry.fromJson(Map<String, dynamic>.from(j as Map))).toList();
    activeServerId = _prefs.getJson('activeServer') as String?;
    history = ((_prefs.getJson('history') as Map?) ?? {}).map(
      (d, subs) => MapEntry(
        d as String,
        (subs as Map).map((k, v) => MapEntry(k as String, (v as Map).map((c, b) => MapEntry(c as String, (b as num).toInt())))),
      ),
    );
    notifyListeners();
    unawaited(_afterStart());
  }

  Future<void> _afterStart() async {
    try {
      final dir = await getApplicationSupportDirectory();
      // Android: the same folder the VPN service gives the core (files/core), so the log and the
      // crash log are in one place whichever side set it up last
      await core.call('setup', {'dataDir': Platform.isAndroid ? '${dir.path}/core' : dir.path});
    } catch (_) {}
    await refreshStatus();
    _lastSince = (status['since'] as num?)?.toInt() ?? 0;
    _lastUp = (status['up'] as num?)?.toInt() ?? 0;
    _lastDown = (status['down'] as num?)?.toInt() ?? 0;
    await refreshNetwork();
    if (Platform.isAndroid) {
      try {
        await (core as AndroidCore).native('setAuto', {
          'boot': settings.autoConnectBoot,
          'wifi': settings.autoConnectWifi,
          'trusted': settings.trustedWifi,
        });
      } catch (_) {}
      await _syncLang();
    }
    _startPoll();
    _maintain = Timer.periodic(const Duration(minutes: 10), (_) => _maintenance());
    if (settings.autoConnectLaunch && !connected && sub != null) unawaited(connect());
    if (!Platform.isAndroid) {
      // files an update moved aside are free now that this version runs
      unawaited(
        Process.run(DesktopCore.coreExe, [
          '--cleanup',
          Platform.isMacOS ? Directory(File(Platform.resolvedExecutable).parent.path).parent.parent.path : File(Platform.resolvedExecutable).parent.path,
        ]).catchError((_) => ProcessResult(0, 0, '', '')),
      );
    }
    unawaited(refreshCrashCount());
    await _maintenance();
  }

  /// Every few minutes: subscriptions due for an update, and the traffic history to disk.
  Future<void> _maintenance() async {
    if (settings.updateMode != 'off' && (_updateChecked == null || DateTime.now().difference(_updateChecked!) > const Duration(hours: 12))) {
      unawaited(checkUpdate());
    }
    if (settings.autoUpdateHours > 0) {
      final now = DateTime.now();
      for (final s in List.of(subs)) {
        if (!s.local && now.difference(s.fetched) > Duration(hours: settings.autoUpdateHours)) {
          try {
            await refreshSub(s);
          } catch (_) {}
        }
      }
    }
    await _saveHistory();
  }

  Future<void> _saveHistory() async {
    if (!_historyDirty) return;
    _historyDirty = false;
    final cutoff = _day(DateTime.now().subtract(const Duration(days: 92)));
    history.removeWhere((d, _) => d.compareTo(cutoff) < 0);
    await _prefs.setJson('history', history);
  }

  static String _day(DateTime t) => '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';

  @override
  void dispose() {
    _poll?.cancel();
    _checkPoll?.cancel();
    _personalPoll?.cancel();
    _maintain?.cancel();
    super.dispose();
  }

  /// Pause status and check polling while the app is hidden; resume and refresh on return.
  void setForeground(bool on) {
    if (_foreground == on) return;
    _foreground = on;
    if (on) {
      _startPoll();
      unawaited(refreshStatus());
      if (check != null && check!['done'] != true) _listenCheck();
      if (personalRunning) _listenPersonal();
    } else {
      _poll?.cancel();
      _poll = null;
      _checkPoll?.cancel();
      _personalPoll?.cancel();
    }
  }

  void _startPoll() {
    _poll?.cancel();
    if (!_foreground) return;
    _poll = Timer.periodic(statusPollInterval, (_) => refreshStatus());
  }

  Future<void> _save() async {
    await _prefs.setJson('settings', settings.toJson());
    await _prefs.setJson('subs', subs.map((s) => s.toJson()).toList());
    await _prefs.setJson('activeSub', activeSubId);
    await _prefs.setJson('servers', servers.map((s) => s.toJson()).toList());
    await _prefs.setJson('activeServer', activeServerId);
  }

  /// The system switched between light and dark.
  void themeChanged() => notifyListeners();

  Future<void> updateSettings(void Function(Settings s) f) async {
    f(settings);
    notifyListeners();
    await _save();
    await _syncLang();
  }

  /// The connection's notification speaks the app's language, not the phone's.
  Future<void> _syncLang() async {
    if (!Platform.isAndroid) return;
    try {
      await (core as AndroidCore).native('setLang', {'lang': settings.lang});
    } catch (_) {}
  }

  // ------------------------------------------------------------ network and subscriptions

  Future<void> refreshNetwork() async {
    if (connected && settings.mode == 'vpn' && !Platform.isAndroid) return; // would see the server's network
    try {
      network = Map<String, dynamic>.from(await core.call('network.current') as Map);
      notifyListeners();
    } catch (_) {}
  }

  String get _asn => (network?['asn'] as String?) ?? '';

  /// Adds what the user pasted or scanned: an xtune subscription, another provider's, or links.
  /// Returns the subscription and how many lines were skipped.
  Future<(Sub, int)> addSub(String text) async {
    final r = Map<String, dynamic>.from(await core.call('profile.import', {'text': text, 'asn': _asn}) as Map);
    final url = r['url'] as String? ?? '';
    final profile = Map<String, dynamic>.from(r['profile'] as Map);
    final existing = url.isEmpty ? null : subs.where((s) => s.url == url).firstOrNull;
    final s = existing ?? Sub(id: newId(), url: url, profile: profile, fetched: DateTime.now());
    s.profile = profile;
    s.fetched = DateTime.now();
    if (existing == null) subs.add(s);
    activeSubId = s.id;
    notifyListeners();
    await _save();
    return (s, (r['skipped'] as num?)?.toInt() ?? 0);
  }

  Future<void> refreshSub(Sub s) async {
    if (s.local) return; // pasted links: nothing to refresh from
    final profile = Map<String, dynamic>.from(await core.call('profile.fetch', {'url': s.url, 'asn': _asn}) as Map);
    s.profile = profile;
    s.fetched = DateTime.now();
    notifyListeners();
    await _save();
  }

  Future<void> removeSub(Sub s) async {
    final active = sub?.id == s.id; // the one in use, picked or not
    // its configs are what the connection runs on: stop it rather than leave it running on them
    if (active && connected) await disconnect();
    subs.remove(s);
    if (active) {
      activeSubId = subs.firstOrNull?.id;
      settings.selected = null;
    }
    notifyListeners();
    await _save();
  }

  Future<void> selectSub(Sub s) async {
    activeSubId = s.id;
    settings.selected = null;
    notifyListeners();
    await _save();
    if (connected) await connect();
  }

  // ------------------------------------------------------------ connection

  Map<String, dynamic> _options() {
    final st = settings, s = sub;
    final configTweaks = <String, dynamic>{};
    s?.meta.forEach((id, m) {
      if (m.tweaks.isNotEmpty) configTweaks[id] = m.tweaks;
    });
    return {
      'mode': st.mode == 'vpn' ? 'tun' : 'proxy',
      'selected': st.selected ?? '',
      'pool': s?.pool ?? [],
      'shareLan': st.shareLan,
      'blockAds': st.blockAds,
      'domestic': st.domestic,
      'includeDnstt': st.includeDnstt,
      'dns': st.dns,
      'domesticDns': st.domesticDns,
      'fakeDns': st.fakeDns,
      'ipv6': st.ipv6,
      'blockQuic': st.blockQuic,
      'proxyLan': st.proxyLan,
      'bypassPush': st.bypassPush,
      'bypassDomains': st.bypassDomains,
      'rules': st.rules.map((r) => r.toJson()).toList(),
      'tweaks': st.tweaks,
      'configTweaks': configTweaks,
      'killSwitch': st.killSwitch,
      'smartUrl': st.smartReconnect && s != null && !s.local ? s.url : '',
      'asn': _asn,
      'socksPort': st.socksPort,
      'httpPort': st.httpPort,
      'autoMode': st.autoMode,
      'logLevel': st.logLevel,
    };
  }

  Future<void> refreshStatus() async {
    try {
      final s = await core.call('vpn.status');
      final next = Map<String, dynamic>.from(s as Map);
      final statusChanged = !jsonEquals(status, next);
      status = next;
      _countTraffic();
      // the notification's Next config switched: keep that choice for the next connect
      final sel = (status['selRev'] as num?)?.toInt() ?? 0;
      var selectedChanged = false;
      if (_selRev >= 0 && sel != _selRev && connected) {
        final id = status['selected'] as String? ?? '';
        settings.selected = id.isEmpty ? null : id;
        selectedChanged = true;
        unawaited(_save());
      }
      _selRev = sel;
      var pausedChanged = false;
      if (Platform.isAndroid) {
        try {
          final paused = connected ? 0 : ((await (core as AndroidCore).native('paused')) as num?)?.toInt() ?? 0;
          pausedChanged = paused != pausedUntil;
          pausedUntil = paused;
        } catch (_) {}
      }
      final rev = (status['profileRev'] as num?)?.toInt() ?? 0;
      if (rev != _profileRev) {
        _profileRev = rev;
        unawaited(_adoptProfile());
      }
      if (statusChanged || selectedChanged || pausedChanged) notifyListeners();
    } catch (_) {}
  }

  /// Smart reconnect swapped the profile (the device moved networks): keep the new one.
  Future<void> _adoptProfile() async {
    try {
      final r = Map<String, dynamic>.from(await core.call('vpn.profile') as Map);
      final p = r['profile'];
      final s = sub;
      if (p is Map && s != null && !s.local) {
        s.profile = Map<String, dynamic>.from(p);
        s.fetched = DateTime.now();
        await refreshNetwork();
        await _save();
        notifyListeners();
      }
    } catch (_) {}
  }

  /// Adds what moved since the last status to today's history, on the config carrying it.
  void _countTraffic() {
    final since = (status['since'] as num?)?.toInt() ?? 0;
    final up = (status['up'] as num?)?.toInt() ?? 0, down = (status['down'] as num?)?.toInt() ?? 0;
    if (status['running'] != true) {
      _lastSince = 0;
      return;
    }
    if (since != _lastSince || up < _lastUp || down < _lastDown) {
      // a new connection: its counters start from zero
      _lastSince = since;
      _lastUp = 0;
      _lastDown = 0;
    }
    final delta = (up - _lastUp) + (down - _lastDown);
    _lastUp = up;
    _lastDown = down;
    final s = sub;
    if (delta <= 0 || s == null) return;
    final cfg = (status['active'] as String?) ?? '?';
    final day = history.putIfAbsent(_day(DateTime.now()), () => {});
    final perSub = day.putIfAbsent(s.id, () => {});
    perSub[cfg] = (perSub[cfg] ?? 0) + delta;
    _historyDirty = true;
  }

  /// Bytes per day for the last [days] days, oldest first; only subscription subId when given.
  List<(DateTime, int)> dailyTraffic(int days, {String? subId}) {
    final now = DateTime.now();
    return [
      for (var i = days - 1; i >= 0; i--)
        () {
          final d = DateTime(now.year, now.month, now.day).subtract(Duration(days: i));
          final day = history[_day(d)] ?? {};
          var sum = 0;
          day.forEach((sid, cfgs) {
            if (subId == null || sid == subId) sum += cfgs.values.fold(0, (a, b) => a + b);
          });
          return (d, sum);
        }(),
    ];
  }

  /// Bytes per config over the last [days] days, largest first.
  List<(String, int)> trafficByConfig(int days, {String? subId}) {
    final cutoff = _day(DateTime.now().subtract(Duration(days: days - 1)));
    final sums = <String, int>{};
    history.forEach((d, subs) {
      if (d.compareTo(cutoff) < 0) return;
      subs.forEach((sid, cfgs) {
        if (subId != null && sid != subId) return;
        cfgs.forEach((c, b) => sums[c] = (sums[c] ?? 0) + b);
      });
    });
    final out = sums.entries.map((e) => (e.key, e.value)).toList()..sort((a, b) => b.$2.compareTo(a.$2));
    return out;
  }

  Future<void> connect() async {
    final s = sub;
    if (s == null) {
      error = 'Add a subscription first';
      notifyListeners();
      return;
    }
    busy = true;
    error = null;
    notifyListeners();
    try {
      await refreshNetwork();
      try {
        await refreshSub(s); // ordered for this network
      } catch (_) {} // offline from here is fine: the saved profile works
      final opts = _options();
      if (Platform.isAndroid && settings.mode == 'vpn') {
        opts['ipv6'] = settings.ipv6;
        await (core as AndroidCore).startVpn(s.profile, opts, settings.perAppMode, settings.apps);
      } else {
        if (settings.mode == 'vpn' || Platform.isMacOS) {
          await core.ensureElevated();
        }
        if (settings.mode == 'vpn') {
          opts['routes'] = true;
        } else {
          opts['systemProxy'] = !Platform.isAndroid;
        }
        await core.call('vpn.start', {'profile': s.profile, 'options': opts});
      }
      await refreshStatus();
    } catch (e) {
      error = e.toString();
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> disconnect() async {
    busy = true;
    notifyListeners();
    try {
      if (Platform.isAndroid && settings.mode == 'vpn') {
        await (core as AndroidCore).stopVpn();
      }
      await core.call('vpn.stop');
    } catch (e) {
      error = e.toString();
    } finally {
      busy = false;
      await refreshStatus();
    }
  }

  Future<void> toggle() => connected ? disconnect() : connect();

  Future<void> select(String? id) async {
    settings.selected = id;
    notifyListeners();
    await _save();
    if (connected) await connect();
  }

  /// The config carrying traffic now.
  Config? get activeConfig {
    final id = status['active'] as String?;
    return sub?.configs.where((c) => c.id == id).firstOrNull;
  }

  int? delayOf(String id) {
    for (final o in (status['outbounds'] as List?) ?? []) {
      final m = o as Map;
      if (m['id'] == id) return m['alive'] == true ? (m['delayMs'] as num?)?.toInt() : -1;
    }
    return null;
  }

  // ------------------------------------------------------------ on-device check

  Future<void> startCheck() async {
    final s = sub;
    if (s == null) return;
    reportMessage = null;
    await refreshNetwork();
    // on mobile data with the data saver on: reachability and latency only, no downloads
    final saving = await savingData();
    final j = await core.call('probe.start', {
      'profile': s.profile,
      // the network: the results join this device's ranking for it at this time of day
      'options': {if (saving) 'seconds': -1, 'asn': _asn},
    });
    check = Map<String, dynamic>.from(j as Map);
    checkSubId = s.id;
    notifyListeners();
    _listenCheck();
  }

  void _listenCheck() {
    _checkPoll?.cancel();
    if (!_foreground || check == null) return;
    _checkPoll = Timer.periodic(const Duration(milliseconds: 700), (_) async {
      try {
        final v = Map<String, dynamic>.from(await core.call('probe.status', {'id': check!['id']}) as Map);
        final changed = !jsonEquals(check, v);
        check = v;
        if (changed) notifyListeners();
        if (v['done'] == true) {
          _checkPoll?.cancel();
          if (settings.shareResults) await sendReport();
        }
      } catch (_) {
        _checkPoll?.cancel();
      }
    });
  }

  Future<void> stopCheck() async {
    _checkPoll?.cancel();
    if (check != null) await core.call('probe.stop', {'id': check!['id']});
    check = {...?check, 'done': true};
    notifyListeners();
  }

  Future<void> sendReport() async {
    final s = subs.where((x) => x.id == checkSubId).firstOrNull;
    if (s == null || check == null || network == null) return;
    try {
      await core.call('report.send', {'url': s.url, 'network': network, 'results': check!['results']});
      reportMessage = 'Results shared with the server';
    } catch (e) {
      reportMessage = 'Not shared: $e';
    }
    notifyListeners();
  }

  // ------------------------------------------------------------ the user's own tuning (Check tab)

  /// The server's view of this user's tuning (xtune's userTuneView): what their admin set, their
  /// own choices and their configs. Null: not loaded, or not an xtune subscription.
  Map<String, dynamic>? prefs;
  String? prefsSubId;
  String? prefsError;

  /// A personal tune: the check job measuring the variants, then 'chosen' (config ID -> settings).
  Map<String, dynamic>? personal;
  String? personalMessage;

  Future<void> loadPrefs() async {
    final s = sub;
    if (s == null || s.local) {
      prefs = null;
      prefsError = null;
      notifyListeners();
      return;
    }
    try {
      prefs = Map<String, dynamic>.from(await core.call('prefs.get', {'url': s.url}) as Map);
      prefsSubId = s.id;
      prefsError = null;
    } catch (e) {
      prefs = null;
      prefsError = '$e';
    }
    notifyListeners();
  }

  /// Saves the user's own choices (null: as they are); an error message, or null.
  Future<String?> savePrefs({List<String>? pin, List<String>? hide, bool? auto}) async {
    final s = sub;
    final p = prefs;
    if (s == null || p == null || prefsSubId != s.id) return null;
    final cur = Map<String, dynamic>.from((p['prefs'] as Map?) ?? {});
    final body = {
      'pin': pin ?? List<String>.from((cur['pin'] as List?) ?? []),
      'hide': hide ?? List<String>.from((cur['hide'] as List?) ?? []),
      'knobs': cur['knobs'] ?? {},
      'auto': ?(auto ?? cur['auto']),
    };
    try {
      prefs = Map<String, dynamic>.from(await core.call('prefs.set', {'url': s.url, 'prefs': body}) as Map);
      notifyListeners();
      await refreshSub(s); // the subscription now lists them their way
      return null;
    } catch (e) {
      return '$e';
    }
  }

  bool get personalRunning => personal != null && personal!['done'] != true;

  /// Tunes this user's configs from here: the server sends variants of them, this device measures
  /// them like a check, and the server keeps the best settings of each.
  Future<void> startPersonalTune() async {
    final s = sub;
    if (s == null || s.local || personalRunning) return;
    personalMessage = null;
    personal = {'results': [], 'done': false};
    notifyListeners();
    await refreshNetwork();
    try {
      final pt = Map<String, dynamic>.from(await core.call('personal.fetch', {'url': s.url, 'asn': _asn}) as Map);
      final saving = await savingData();
      final j = await core.call('probe.start', {
        'profile': pt['profile'],
        'options': {'probes': 3, 'seconds': saving ? -1 : 3, 'parallel': 4, 'asn': _asn},
      });
      personal = Map<String, dynamic>.from(j as Map);
      notifyListeners();
      _listenPersonal();
    } catch (e) {
      personal = null;
      personalMessage = '$e';
      notifyListeners();
    }
  }

  void _listenPersonal() {
    _personalPoll?.cancel();
    if (!_foreground || personal?['id'] == null) return;
    final s = sub;
    if (s == null) return;
    _personalPoll = Timer.periodic(const Duration(milliseconds: 700), (_) async {
      try {
        final v = Map<String, dynamic>.from(await core.call('probe.status', {'id': personal!['id']}) as Map);
        final changed = !jsonEquals(personal, v);
        personal = v;
        if (changed) notifyListeners();
        if (v['done'] == true) {
          _personalPoll?.cancel();
          await _sendPersonal(s, v);
        }
      } catch (_) {
        _personalPoll?.cancel();
      }
    });
  }

  Future<void> stopPersonalTune() async {
    _personalPoll?.cancel();
    if (personal?['id'] != null) await core.call('probe.stop', {'id': personal!['id']});
    personal = null;
    notifyListeners();
  }

  Future<void> _sendPersonal(Sub s, Map<String, dynamic> v) async {
    try {
      final r = Map<String, dynamic>.from(await core.call('personal.send', {'url': s.url, 'network': network, 'results': v['results']}) as Map);
      personal = {...v, 'chosen': r['chosen'] ?? {}};
      if (r['view'] is Map) prefs = Map<String, dynamic>.from(r['view'] as Map);
      personalMessage = null;
      await refreshSub(s);
    } catch (e) {
      personalMessage = '$e';
    }
    notifyListeners();
  }

  // ------------------------------------------------------------ one config: speed test, marks, pool, tweaks

  /// Measures one config now, without the whole check.
  Future<void> speedTest(String id) async {
    final s = sub;
    if (s == null) return;
    speed[id] = {'state': 'testing'};
    notifyListeners();
    try {
      final j = Map<String, dynamic>.from(
        await core.call('probe.start', {
          'profile': s.profile,
          'options': {
            'ids': [id],
            'probes': 3,
            'seconds': await savingData() ? 2 : 5,
            'asn': _asn,
          },
        }) as Map,
      );
      for (var i = 0; i < 120; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        final v = Map<String, dynamic>.from(await core.call('probe.status', {'id': j['id']}) as Map);
        final r = ((v['results'] as List?) ?? []).cast<Map>().where((r) => r['id'] == id).firstOrNull;
        if (r != null) speed[id] = Map<String, dynamic>.from(r);
        notifyListeners();
        if (v['done'] == true) break;
      }
    } catch (e) {
      speed[id] = {'state': 'blocked', 'detail': '$e'};
      notifyListeners();
    }
  }

  Future<void> markConfig(String id, void Function(ConfigMeta m) f) async {
    final s = sub;
    if (s == null) return;
    f(s.metaOf(id));
    s.meta.removeWhere((_, m) => m.empty);
    notifyListeners();
    await _save();
  }

  Future<void> setPool(List<String> ids) async {
    final s = sub;
    if (s == null) return;
    s.pool = ids;
    notifyListeners();
    await _save();
    if (connected && settings.selected == null) await connect();
  }

  Future<void> setConfigTweaks(String id, Map<String, dynamic> t) async {
    await markConfig(id, (m) => m.tweaks = t);
    if (connected) await connect();
  }

  // ------------------------------------------------------------ diagnostics

  Future<String> logTail() async => ((await core.call('logs.tail', {'bytes': 64 * 1024})) as Map)['log'] as String? ?? '';

  /// A bug report: the core's diagnostics with the app's settings (no secrets; the core redacts).
  Future<String> diagnostics() async {
    final st = settings.toJson()..remove('trustedWifi');
    final app = {
      'platform': Platform.operatingSystem,
      'os': Platform.operatingSystemVersion,
      'settings': st,
      'subscriptions': subs.map((s) => {'configs': s.allConfigs.length, 'local': s.local, 'fetched': s.fetched.toIso8601String()}).toList(),
    };
    return ((await core.call('diag.bundle', {'app': app})) as Map)['text'] as String? ?? '';
  }

  // ------------------------------------------------------------ app updates

  /// The end of this device's file name in a release: android-arm64-v8a.apk, linux-x64.tar.gz, …
  Future<String> _updatePlatform() async {
    if (Platform.isAndroid) {
      final abi = await (core as AndroidCore).native('abi') as String? ?? 'arm64-v8a';
      return 'android-$abi.apk';
    }
    if (Platform.isMacOS) return Abi.current() == Abi.macosArm64 ? 'macos-arm64.tar.gz' : 'macos-amd64.tar.gz';
    return Platform.isWindows ? 'windows-x64.zip' : 'linux-x64.tar.gz';
  }

  String get version => (_version ?? '').isEmpty ? '' : _version!;
  String? _version;

  /// Asks GitHub for a newer release; with automatic updates on, downloads it too.
  Future<void> checkUpdate({bool manual = false}) async {
    _updateChecked = DateTime.now();
    updateError = null;
    try {
      _version ??= ((await core.call('version')) as Map)['version'] as String?;
      final info = Map<String, dynamic>.from(await core.call('update.check', {'platform': await _updatePlatform()}) as Map);
      update = info['newer'] == true ? info : null;
    } catch (e) {
      if (manual) updateError = '$e';
    }
    notifyListeners();
    if (update != null && settings.updateMode == 'auto') await downloadUpdate(thenInstall: true);
  }

  /// Downloads the update (checked against the release's SHA-256); [thenInstall] installs it once
  /// it is here: Android shows its installer, desktops restart into the new version.
  Future<void> downloadUpdate({bool thenInstall = false}) async {
    final u = update;
    if (u == null) return;
    try {
      updateJob = Map<String, dynamic>.from(await core.call('update.download', u) as Map);
    } catch (e) {
      updateError = '$e';
      notifyListeners();
      return;
    }
    notifyListeners();
    final done = Completer<void>();
    _updatePoll?.cancel();
    _updatePoll = Timer.periodic(const Duration(milliseconds: 500), (t) async {
      try {
        updateJob = Map<String, dynamic>.from(await core.call('update.status') as Map);
      } catch (_) {}
      final st = updateJob?['state'];
      if (st != 'downloading') {
        t.cancel();
        if (st == 'failed') updateError = updateJob?['error'] as String?;
        if (!done.isCompleted) done.complete();
      }
      notifyListeners();
    });
    await done.future;
    if (thenInstall && updateJob?['state'] == 'ready') await installUpdate(automatic: true);
  }

  /// Installs the downloaded update. On desktops the app quits and a copy of the core puts the new
  /// files in place and starts it again; on Android, Android's installer asks.
  Future<String> installUpdate({bool automatic = false}) async {
    final path = updateJob?['path'] as String?;
    if (path == null) return 'missing';
    if (Platform.isAndroid) {
      // automatic: ask once per version, not every time the check runs
      if (automatic && _prefs.getJson('updatePrompted') == update?['latest']) return 'asked';
      await _prefs.setJson('updatePrompted', update?['latest']);
      return await (core as AndroidCore).native('installApk', {'path': path}) as String? ?? 'missing';
    }
    if (automatic && (connected || busy)) return 'later'; // never drop a connection on its own
    var dir = File(Platform.resolvedExecutable).parent.path;
    if (Platform.isMacOS) dir = Directory(dir).parent.parent.path; // xtune.app, not Contents/MacOS
    final tmp = await Directory.systemTemp.createTemp('xtune-update');
    final updater = '${tmp.path}/${Platform.isWindows ? 'xtune-updater.exe' : 'xtune-updater'}';
    await File(DesktopCore.coreExe).copy(updater);
    if (!Platform.isWindows) await Process.run('chmod', ['700', updater]);
    if (connected) await disconnect();
    await Process.start(updater, ['--apply-update', path, '--dir', dir, '--restart', Platform.resolvedExecutable], mode: ProcessStartMode.detached);
    final c = core;
    if (c is DesktopCore) await c.shutdown();
    exit(0);
  }

  // ------------------------------------------------------------ data saver

  /// On a metered network (mobile data) with the data saver on.
  Future<bool> savingData() async {
    if (!settings.dataSaver || !Platform.isAndroid) return false;
    try {
      return await (core as AndroidCore).native('metered') == true;
    } catch (_) {
      return false;
    }
  }

  /// The current Wi-Fi wants a sign-in first (Android).
  Future<bool> captivePortal() async {
    if (!Platform.isAndroid) return false;
    try {
      return await (core as AndroidCore).native('captive') == true;
    } catch (_) {
      return false;
    }
  }

  // ------------------------------------------------------------ crash log

  /// The crash log, newest first: {at (ms), source (go, android, dart), kind (crash, error), where, title, text}.
  Future<List<Map<String, dynamic>>> crashes() async =>
      ((await core.call('crash.list', {'n': 30})) as List? ?? []).map((e) => Map<String, dynamic>.from(e as Map)).toList();

  final _recentErrors = <String, DateTime>{};

  /// Entries the user has not opened the crash log since.
  int newCrashes = 0;

  Future<void> refreshCrashCount() async {
    try {
      final l = await crashes();
      newCrashes = l.where((e) => ((e['at'] as num?) ?? 0) > settings.crashSeen).length;
      notifyListeners();
    } catch (_) {}
  }

  Future<void> markCrashesSeen(List<Map<String, dynamic>> l) async {
    newCrashes = 0;
    final newest = l.isEmpty ? 0 : ((l.first['at'] as num?) ?? 0).toInt();
    if (newest > settings.crashSeen) await updateSettings((s) => s.crashSeen = newest);
    notifyListeners();
  }

  Future<void> clearCrashes() async {
    await core.call('crash.clear');
    newCrashes = 0;
    notifyListeners();
  }

  /// A Dart error, kept in the crash log (the app carries on after these).
  Future<void> recordError(String where, Object error, StackTrace? stack) async {
    // the same error again soon (a broken frame repeats every frame) is written once
    final key = '$where|$error';
    final now = DateTime.now();
    _recentErrors.removeWhere((_, t) => now.difference(t) > const Duration(minutes: 1));
    if (_recentErrors.containsKey(key)) return;
    _recentErrors[key] = now;
    try {
      await core.call('crash.record', {'source': 'dart', 'kind': 'error', 'where': where, 'text': '$error\n\n${stack ?? ''}'});
    } catch (_) {}
  }

  // ------------------------------------------------------------ timeline, leak test

  Future<List<Map<String, dynamic>>> timeline() async =>
      ((await core.call('timeline.list', {'n': 300})) as List? ?? []).map((e) => Map<String, dynamic>.from(e as Map)).toList();

  Future<void> clearTimeline() => core.call('timeline.clear');

  /// The first hop: a TCP handshake from this device to each host, in ms (-1: no answer).
  Future<Map<String, int>> hostRtts(List<String> hosts) async {
    if (hosts.isEmpty) return {};
    final r = await core.call('net.rtt', {'hosts': hosts}) as Map? ?? {};
    return r.map((k, v) => MapEntry(k as String, (v as num).toInt()));
  }

  /// A config's delay: from the running connection, else from the last check; -1: not working.
  int? delayFor(String id) {
    final d = delayOf(id);
    if (d != null) return d;
    for (final r in (check?['results'] as List?) ?? const []) {
      final m = r as Map;
      if (m['id'] != id) continue;
      final st = m['state'] as String? ?? '';
      if (st == 'blocked') return -1;
      final ms = (m['warmMs'] as num?)?.toInt() ?? 0;
      return ms > 0 ? ms : null;
    }
    return null;
  }

  Future<Map<String, dynamic>> leakTest() async => Map<String, dynamic>.from(await core.call('leak.test') as Map);

  // ------------------------------------------------------------ backup

  /// Everything the app holds, servers' logins included, sealed with [pass].
  Future<String> exportBackup(String pass) async {
    final secrets = <String, String>{};
    for (final sv in servers) {
      for (final k in ['password', 'key', 'keypass']) {
        final v = await Secrets.read('srv-${sv.id}-$k');
        if (v != null && v.isNotEmpty) secrets['srv-${sv.id}-$k'] = v;
      }
    }
    final data = jsonEncode({
      'v': 1,
      'settings': settings.toJson(),
      'subs': subs.map((x) => x.toJson()).toList(),
      'activeSub': activeSubId,
      'servers': servers.map((x) => x.toJson()).toList(),
      'activeServer': activeServerId,
      'secrets': secrets,
    });
    return ((await core.call('backup.seal', {'data': data, 'pass': pass})) as Map)['text'] as String;
  }

  /// Restores a backup: its subscriptions and servers join the ones here (the same link or
  /// address is replaced), and its settings replace these. Returns what was added.
  Future<(int, int)> importBackup(String text, String pass) async {
    final data = ((await core.call('backup.open', {'text': text, 'pass': pass})) as Map)['data'] as String;
    final j = jsonDecode(data) as Map<String, dynamic>;
    final inSubs = ((j['subs'] as List?) ?? []).map((x) => Sub.fromJson(Map<String, dynamic>.from(x as Map))).toList();
    final inServers = ((j['servers'] as List?) ?? []).map((x) => ServerEntry.fromJson(Map<String, dynamic>.from(x as Map))).toList();
    for (final x in inSubs) {
      subs.removeWhere((o) => o.id == x.id || (o.url.isNotEmpty && o.url == x.url));
      subs.add(x);
    }
    for (final x in inServers) {
      servers.removeWhere((o) => o.id == x.id || (o.host == x.host && o.port == x.port && o.user == x.user));
      servers.add(x);
    }
    final secrets = Map<String, dynamic>.from(j['secrets'] as Map? ?? {});
    for (final e in secrets.entries) {
      await Secrets.write(e.key, '${e.value}');
    }
    if (j['settings'] is Map) {
      final lang = settings.lang;
      settings = Settings.fromJson(Map<String, dynamic>.from(j['settings'] as Map))..onboarded = true;
      settings.lang = lang;
    }
    activeSubId ??= j['activeSub'] as String? ?? subs.firstOrNull?.id;
    activeServerId ??= j['activeServer'] as String? ?? servers.firstOrNull?.id;
    await _save();
    notifyListeners();
    return (inSubs.length, inServers.length);
  }

  // ------------------------------------------------------------ servers (manage)

  /// Shows the server on the home-screen widget (Android), as the Manage tab last saw it.
  Future<void> serverWidget(ServerEntry srv, Map<String, dynamic> o) async {
    if (!Platform.isAndroid) return;
    final entries = (o['entries'] as List?) ?? [];
    final blocked = <String>{};
    for (final n in (o['networks'] as List?) ?? []) {
      blocked.addAll(((n as Map)['blocked'] as List? ?? []).cast<String>());
    }
    final ok = entries.length - entries.where((e) => blocked.contains((e as Map)['id'])).length;
    try {
      await (core as AndroidCore).native('serverWidget', {
        'id': srv.id,
        'json': jsonEncode({
          'name': srv.name.isNotEmpty ? srv.name : srv.host,
          'online': o['online'] ?? 0,
          'users': o['users'] ?? 0,
          'today': fmtBytes((o['todayBytes'] as num?) ?? 0),
          'configs': T.s('widgetConfigs', {'ok': ok, 'n': entries.length}),
          'ok': blocked.isEmpty,
          'at': DateTime.now().millisecondsSinceEpoch,
        }),
      });
    } catch (_) {}
  }

  Future<Map<String, dynamic>> serverConn(ServerEntry s) async {
    return {
      'id': s.id,
      'name': s.name,
      'host': s.host,
      'port': s.port,
      'user': s.user,
      'hostKey': s.hostKey,
      'password': await Secrets.read('srv-${s.id}-password') ?? '',
      'key': await Secrets.read('srv-${s.id}-key') ?? '',
      'keyPass': await Secrets.read('srv-${s.id}-keypass') ?? '',
    };
  }

  /// Connects to a new server, pins its host key and keeps it.
  Future<Map<String, dynamic>> addServer(ServerEntry s, {String password = '', String key = '', String keyPass = ''}) async {
    final conn = {'name': s.name, 'host': s.host, 'port': s.port, 'user': s.user, 'password': password, 'key': key, 'keyPass': keyPass};
    final r = Map<String, dynamic>.from(await core.call('manage.connect', conn) as Map);
    s.hostKey = r['hostKey'] as String? ?? '';
    if (password.isNotEmpty) await Secrets.write('srv-${s.id}-password', password);
    if (key.isNotEmpty) await Secrets.write('srv-${s.id}-key', key);
    if (keyPass.isNotEmpty) await Secrets.write('srv-${s.id}-keypass', keyPass);
    servers.removeWhere((x) => x.id == s.id);
    servers.add(s);
    activeServerId = s.id;
    notifyListeners();
    await _save();
    return r;
  }

  Future<void> removeServer(ServerEntry s) async {
    try {
      await core.call('manage.disconnect', await serverConn(s));
    } catch (_) {}
    for (final k in ['password', 'key', 'keypass']) {
      await Secrets.delete('srv-${s.id}-$k');
    }
    servers.remove(s);
    overviews.remove(s.id);
    if (activeServerId == s.id) activeServerId = servers.firstOrNull?.id;
    notifyListeners();
    await _save();
    if (Platform.isAndroid) {
      try {
        await (core as AndroidCore).native('serverWidgetKeep', {'ids': servers.map((x) => x.id).toList()});
      } catch (_) {}
    }
  }

  /// Every server's dashboard as last loaded (All servers), by server ID: the overview, or the
  /// error, and when.
  final Map<String, ({Map<String, dynamic>? overview, String? error, DateTime at})> overviews = {};

  /// Loads every server's dashboard at once; each one fills in as it answers.
  Future<void> loadOverviews() async {
    await Future.wait([
      for (final srv in List.of(servers))
        () async {
          try {
            final o = Map<String, dynamic>.from(await manage('manage.overview', srv) as Map);
            overviews[srv.id] = (overview: o, error: null, at: DateTime.now());
            unawaited(serverWidget(srv, o));
          } catch (e) {
            overviews[srv.id] = (overview: overviews[srv.id]?.overview, error: '$e', at: DateTime.now());
          }
          notifyListeners();
        }(),
    ]);
  }

  Future<void> selectServer(ServerEntry s) async {
    activeServerId = s.id;
    notifyListeners();
    await _save();
  }

  Future<dynamic> manage(String method, ServerEntry s, [Map<String, dynamic> extra = const {}]) async {
    final conn = await serverConn(s);
    if (extra.isEmpty) return core.call(method, conn);
    return core.call(method, {'server': conn, ...extra});
  }

  // ------------------------------------------------------------ the community directory

  /// One call to the community directory's API (community/ in the repository).
  Future<dynamic> community(String method, String path, {Map<String, dynamic>? body, String? auth}) =>
      core.call('community.request', {'base': settings.communityUrl, 'method': method, 'path': path, 'body': ?body, 'auth': ?auth});

  /// The directory's VPNs, most free places first.
  Future<List<Map<String, dynamic>>> communityList() async {
    final r = Map<String, dynamic>.from(await community('GET', '/v1/vpns') as Map);
    return ((r['vpns'] as List?) ?? []).map((v) => Map<String, dynamic>.from(v as Map)).toList();
  }

  /// This device's member key: random, made once, kept in secure storage. The directory sees a
  /// hash of it per VPN; an xtune pool sees a label made from that hash.
  Future<String> communityMember() async {
    var k = await Secrets.read('community-member');
    if (k == null || !RegExp(r'^[0-9a-f]{32,64}$').hasMatch(k)) {
      final r = Random.secure();
      k = List.generate(32, (_) => r.nextInt(16).toRadixString(16)).join();
      await Secrets.write('community-member', k);
    }
    return k;
  }

  /// The subscription that came from this community VPN, if joined.
  Sub? communitySub(String id) => subs.where((s) => s.community == id).firstOrNull;

  /// Joins a community VPN: an xtune pool gives this device its own user and subscription; a
  /// shared subscription or links are added as they are. It becomes the subscription in use.
  Future<Sub> joinCommunity(Map<String, dynamic> vpn) async {
    final id = vpn['id'] as String;
    final r = Map<String, dynamic>.from(await community('POST', '/v1/vpns/$id/join', body: {'member': await communityMember()}) as Map);
    final text = (r['sub'] as String?) ?? (r['source'] as String?) ?? '';
    if (text.isEmpty) throw CoreError('the directory sent nothing to connect with');
    final (s, _) = await addSub(text);
    s.community = id;
    if (s.local && (s.profile['name'] as String?)?.isNotEmpty != true) s.profile['name'] = vpn['name'];
    notifyListeners();
    await _save();
    return s;
  }

  /// Leaves a community VPN: an xtune pool deletes this device's user; the subscription goes.
  Future<void> leaveCommunity(Sub s) async {
    try {
      await community('POST', '/v1/vpns/${s.community}/leave', body: {'member': await communityMember()});
    } catch (_) {} // gone from the directory already: leaving here is what matters
    await removeSub(s);
  }

  Future<void> reportCommunity(String id, String reason) async {
    await community('POST', '/v1/vpns/$id/report', body: {'member': await communityMember(), 'reason': reason});
  }

  /// Shares one of the user's servers with the community: makes an xtune public pool on it with
  /// these limits (each member gets their own user), and lists its connect link in the directory.
  Future<SharedVpn> shareServer(
    ServerEntry srv, {
    required String pool,
    required String name,
    String description = '',
    String country = '',
    int members = 0,
    double quotaGb = 0,
    int days = 0,
    int devices = 0,
  }) async {
    final out =
        ((await manage('manage.xtune', srv, {
              'args': ['public', 'add', pool, '--json', '--members', '$members', '--quota', '$quotaGb', '--days', '$days', '--devices', '$devices'],
            })) as Map)['output']
            as String? ??
        '';
    Map<String, dynamic> p;
    try {
      p = Map<String, dynamic>.from(jsonDecode(out.trim().split('\n').last) as Map);
    } catch (_) {
      throw CoreError(out.contains('Xray tuner and manager') ? 'old xtune' : out.trim());
    }
    final link = p['link'] as String? ?? '';
    if (link.isEmpty) throw CoreError('no subscription server');
    return shareSource(link, name: name, description: description, country: country, serverId: srv.id, pool: pool);
  }

  /// Lists a connect link, subscription URL or share links in the directory.
  Future<SharedVpn> shareSource(
    String source, {
    required String name,
    String description = '',
    String country = '',
    String serverId = '',
    String pool = '',
  }) async {
    final r = Map<String, dynamic>.from(
      await community('POST', '/v1/vpns', body: {'source': source, 'name': name, 'description': description, 'country': country.toUpperCase()})
          as Map,
    );
    final v = SharedVpn(id: r['id'] as String, name: name, serverId: serverId, pool: pool);
    await Secrets.write('community-owner-${v.id}', r['ownerKey'] as String);
    await updateSettings((x) => x.shared = [...x.shared, v]);
    return v;
  }

  /// The owner's view of a shared VPN: status, members from the app, reports.
  Future<Map<String, dynamic>> sharedStatus(SharedVpn v) async =>
      Map<String, dynamic>.from(await community('GET', '/v1/vpns/${v.id}/owner', auth: await _ownerAuth(v)) as Map);

  Future<void> editShared(SharedVpn v, Map<String, dynamic> change) async {
    await community('PATCH', '/v1/vpns/${v.id}', body: change, auth: await _ownerAuth(v));
    if (change['name'] is String) {
      v.name = change['name'] as String;
      await updateSettings((_) {});
    }
  }

  /// Takes a shared VPN out of the directory; with removePool, also deletes the pool and its
  /// members' users on the server.
  Future<void> unshare(SharedVpn v, {bool removePool = false}) async {
    try {
      await community('DELETE', '/v1/vpns/${v.id}', auth: await _ownerAuth(v));
    } on CoreError catch (e) {
      if (!e.message.contains('gone')) rethrow;
    }
    if (removePool && v.pool.isNotEmpty) {
      final srv = servers.where((x) => x.id == v.serverId).firstOrNull;
      if (srv != null) {
        await manage('manage.xtune', srv, {
          'args': ['public', 'del', v.pool, '--yes'],
        });
      }
    }
    await Secrets.delete('community-owner-${v.id}');
    await updateSettings((x) => x.shared = x.shared.where((y) => y.id != v.id).toList());
  }

  Future<String> _ownerAuth(SharedVpn v) async {
    final k = await Secrets.read('community-owner-${v.id}');
    if (k == null) throw CoreError('the owner key for ${v.name} is not on this device');
    return 'Owner $k';
  }
}
