import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xtune_client/main.dart';
import 'package:xtune_client/screens/configs.dart';
import 'package:xtune_client/state/app_state.dart';
import 'package:xtune_client/ui/locations.dart';
import 'package:xtune_client/ui/power_button.dart';
import 'package:xtune_client/ui/route_map.dart';
import 'package:xtune_client/ui/world.dart';

import 'route_map_test.dart' show sub;
import 'tune_page_test.dart' show loadFonts;
import 'v13_test.dart' show TableCore, phone, settle;

Future<AppState> open(WidgetTester t) async {
  await phone(t);
  SharedPreferences.setMockInitialValues({});
  final s = AppState(TableCore({'net.rtt': (a) => {for (final h in a['hosts'] as List) h: 40}}))
    ..settings.onboarded = true
    ..network = {'name': 'MCI', 'asn': 'AS197207'}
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

  test('world polygons decode cleanly and cover countryPlaces', () {
    expect(worldCountries.length, greaterThan(200));
    for (final cc in ['IR', 'NL', 'DE', 'FR', 'FI', 'US', 'SG']) {
      final poly = worldByCode[cc];
      expect(poly, isNotNull, reason: '$cc polygon should be present');
      expect(poly!.rings, isNotEmpty);
      expect(poly.bounds.width, greaterThan(0));
      expect(countryPlaces.containsKey(cc), isTrue);
    }
  });

  test('places group the configs by the country they exit in', () {
    final s = AppState(TableCore({}))..subs = [sub()];
    final cc = locationsOf(s).map((l) => l.cc).toSet();
    expect(cc, {'NL', 'DE', 'FR', 'FI'}, reason: 'a config with no flag in its name has no place');
    expect(locationsOf(s).firstWhere((l) => l.cc == 'NL').pickId, 'a');
    expect(flagEmoji('de'), '🇩🇪');
  });

  testWidgets('unified home: map, dashboard card, inline country strip, and filtered vertical config list', (t) async {
    final s = await open(t);
    expect(t.takeException(), isNull);

    // 1. Vector route map on top
    expect(find.byType(RouteMap), findsOneWidget);

    // 2. Compact dashboard strip below map: connect button, ASN, and usage
    expect(find.byType(PowerButton), findsOneWidget);
    expect(t.getTopLeft(find.byType(PowerButton)).dy, greaterThan(t.getBottomLeft(find.byType(RouteMap)).dy));
    expect(find.text('MCI · AS197207'), findsOneWidget);
    expect(find.textContaining('18.0 GB of 50.0 GB'), findsOneWidget);

    // 3. Inline horizontal country strip (no popup sheet). Disconnected Auto
    // mode also shows "Auto" on the dashboard card, so strip lookups stay scoped.
    final strip = find.byType(CountryStrip);
    Finder stripText(String text) => find.descendant(of: strip, matching: find.text(text));
    expect(strip, findsOneWidget);
    expect(stripText('Auto'), findsOneWidget);
    expect(find.text('Auto'), findsNWidgets(2), reason: 'dashboard target and Auto chip');
    expect(stripText('DE'), findsOneWidget);

    // 4. Vertical list of all available configs below the country strip. The list is lazy, so
    // off-screen rows are reached by scrolling.
    expect(find.byType(ConfigRowCard), findsWidgets);
    expect(find.text('🇩🇪 XHTTP'), findsOneWidget);
    final homeList = find.byWidgetPredicate((w) => w is Scrollable && w.axisDirection == AxisDirection.down).first;
    await t.scrollUntilVisible(find.text('🇫🇷 Hysteria2'), 200, scrollable: homeList);
    expect(find.text('🇫🇷 Hysteria2'), findsOneWidget);
    await t.scrollUntilVisible(find.text('no flag here'), 200, scrollable: homeList);
    expect(find.text('no flag here'), findsOneWidget);

    // Tapping DE in CountryStrip selects its best config AND filters the list below
    await t.scrollUntilVisible(stripText('DE'), -200, scrollable: homeList);
    await t.tap(stripText('DE'));
    await settle(t);
    expect(s.settings.selected, 'b', reason: 'DE is the XHTTP config');
    expect(find.byType(ConfigRowCard), findsOneWidget);
    expect(
      find.descendant(of: find.byType(ConfigRowCard), matching: find.text('🇩🇪 XHTTP')),
      findsOneWidget,
    );
    expect(find.text('🇩🇪 XHTTP'), findsNWidgets(2), reason: 'dashboard target and the filtered config row');
    expect(find.text('🇫🇷 Hysteria2'), findsNothing);
    expect(stripText('Auto'), findsOneWidget);
    expect(find.text('Auto'), findsOneWidget, reason: 'dashboard now shows the picked config');
    expect(t.takeException(), isNull, reason: 'the filtered configs header should fit on a phone');

    // Tapping Auto resets selection to Auto and restores all configs
    await t.ensureVisible(stripText('Auto'));
    await t.tap(stripText('Auto'));
    await settle(t);
    expect(s.settings.selected, isNull);
    expect(find.byType(ConfigRowCard), findsWidgets);
    await t.scrollUntilVisible(find.text('🇫🇷 Hysteria2'), 200, scrollable: homeList);
    expect(find.text('🇫🇷 Hysteria2'), findsOneWidget);
    await t.scrollUntilVisible(find.text('no flag here'), 200, scrollable: homeList);
    expect(find.text('no flag here'), findsOneWidget);
    await t.scrollUntilVisible(stripText('Auto'), -200, scrollable: homeList);
    expect(find.text('Auto'), findsNWidgets(2));

    // Long-pressing a config opens its details sheet
    final xhttp = find.descendant(of: find.byType(ConfigRowCard), matching: find.text('🇩🇪 XHTTP'));
    await t.ensureVisible(xhttp);
    await settle(t);
    await t.longPress(xhttp);
    await settle(t);
    expect(find.text('Test'), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });
}
