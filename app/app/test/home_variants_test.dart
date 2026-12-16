import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xtune_client/main.dart';
import 'package:xtune_client/state/app_state.dart';
import 'package:xtune_client/ui/locations.dart';
import 'package:xtune_client/ui/route_map.dart';

import 'route_map_test.dart' show sub;
import 'tune_page_test.dart' show loadFonts;
import 'v13_test.dart' show TableCore, phone, settle;

Future<AppState> open(WidgetTester t, [String? variant]) async {
  if (variant != null) homeVariant = variant;
  await phone(t);
  SharedPreferences.setMockInitialValues({});
  final s = AppState(TableCore({'net.rtt': (a) => {for (final h in a['hosts'] as List) h: 40}}))
    ..settings.onboarded = true
    ..subs = [sub()];
  await t.runAsync(s.openPrefsForTest);
  await t.pumpWidget(XtuneApp(state: s));
  await settle(t);
  await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
  await settle(t);
  return s;
}

void main() {
  setUpAll(() async {
    FlutterSecureStorage.setMockInitialValues({});
    await loadFonts();
  });
  tearDown(() => homeVariant = 'b');

  test('places group the configs by the country they exit in', () {
    final s = AppState(TableCore({}))..subs = [sub()];
    final cc = locationsOf(s).map((l) => l.cc).toSet();
    expect(cc, {'NL', 'DE', 'FR', 'FI'}, reason: 'a config with no flag in its name has no place');
    expect(locationsOf(s).firstWhere((l) => l.cc == 'NL').pickId, 'a');
    expect(flagEmoji('de'), '🇩🇪');
  });

  testWidgets('the map-first home is the default', (t) async {
    await open(t);
    expect(homeVariant, 'b');
    expect(find.byType(RouteMap), findsOneWidget);
    expect(find.byType(LocationBar), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  for (final v in ['a', 'b', 'c']) {
    testWidgets('home $v: draws, and the location row or list picks a place', (t) async {
      final s = await open(t, v);
      expect(t.takeException(), isNull);
      if (v == 'b') expect(find.byType(RouteMap), findsOneWidget, reason: 'the map is the page');
      if (v == 'c') {
        expect(find.byType(LocationRow), findsWidgets, reason: 'the places are listed on the page');
        await t.tap(find.text('DE'));
      } else {
        await t.tap(find.byType(LocationBar));
        await settle(t);
        expect(find.byType(RouteMap), findsNWidgets(v == 'b' ? 2 : 1), reason: 'the sheet has the map (B has its own under it)');
        expect(find.byType(LocationRow), findsWidgets);
        await t.tap(find.text('DE'));
      }
      await settle(t);
      expect(s.settings.selected, 'b', reason: 'DE is the XHTTP config');
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    });
  }
}
