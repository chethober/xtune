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

    // 3. Inline horizontal country strip (no popup sheet)
    expect(find.byType(CountryStrip), findsOneWidget);
    expect(find.text('Auto'), findsOneWidget);
    expect(find.text('DE'), findsOneWidget);

    // 4. Vertical list of all available configs below the country strip
    expect(find.byType(ConfigRowCard), findsNWidgets(5));
    expect(find.text('🇩🇪 XHTTP'), findsOneWidget);
    expect(find.text('🇫🇷 Hysteria2'), findsOneWidget);
    expect(find.text('no flag here'), findsOneWidget);

    // Tapping DE in CountryStrip selects its best config AND filters the list below
    await t.tap(find.text('DE'));
    await settle(t);
    expect(s.settings.selected, 'b', reason: 'DE is the XHTTP config');
    expect(find.byType(ConfigRowCard), findsOneWidget);
    expect(find.text('🇩🇪 XHTTP'), findsOneWidget);
    expect(find.text('🇫🇷 Hysteria2'), findsNothing);

    // Tapping Auto resets selection to Auto and restores all configs
    await t.tap(find.text('Auto'));
    await settle(t);
    expect(s.settings.selected, isNull);
    expect(find.byType(ConfigRowCard), findsNWidgets(5));
    expect(find.text('🇫🇷 Hysteria2'), findsOneWidget);
    expect(find.text('no flag here'), findsOneWidget);

    // Long-pressing a config opens its details sheet
    await t.longPress(find.text('🇩🇪 XHTTP'));
    await settle(t);
    expect(find.text('Test'), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });
}
