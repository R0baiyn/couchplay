import 'package:couchplay/accounts/app_settings.dart';
import 'package:couchplay/focus_ring.dart';
import 'package:couchplay/settings/advanced_settings_screen.dart';
import 'package:couchplay/settings/settings_screen.dart';
import 'package:couchplay/television.dart';
import 'package:couchplay/update/updater.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<void> pumpSettings(WidgetTester tester, {bool tv = false}) =>
      tester.pumpWidget(
        ProviderScope(
          overrides: [
            appVersionProvider.overrideWithValue('0.1.0'),
            televisionProvider.overrideWithValue(tv),
          ],
          child: const MaterialApp(home: SettingsScreen()),
        ),
      );

  testWidgets('la version de l\'app est affichée', (tester) async {
    await pumpSettings(tester);
    await tester.scrollUntilVisible(find.text('Version 0.1.0'), 100);
    expect(find.text('Version 0.1.0'), findsOneWidget);
  });

  for (final tv in [false, true]) {
    testWidgets('« Licences », sous la version, ouvre la page de licences '
        '(TV : $tv)', (tester) async {
      await pumpSettings(tester, tv: tv);
      final licenses = find.byKey(const ValueKey('settings.licenses'));
      await tester.scrollUntilVisible(licenses, 100);
      expect(
        tester.getTopLeft(licenses).dy,
        greaterThan(
          tester.getTopLeft(find.byKey(const ValueKey('settings.version'))).dy,
        ),
      );
      expect(
        find.descendant(of: licenses, matching: find.byType(FocusRing)),
        findsOneWidget,
      );

      await tester.tap(licenses);
      // La page charge les licences : un indicateur tourne, pas de
      // pumpAndSettle.
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      final page = tester.widget<LicensePage>(find.byType(LicensePage));
      expect(page.applicationName, 'CouchPlay');
      expect(page.applicationVersion, '0.1.0');
      expect(page.applicationLegalese, contains('R0baiyn'));
    });
  }

  testWidgets('TV : la télécommande ouvre un composant et fait défiler son '
      'texte', (tester) async {
    tester.view
      ..physicalSize = const Size(960, 540)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    LicenseRegistry.addLicense(
      () => Stream.value(
        LicenseEntryWithLineBreaks([
          'composant',
        ], List.generate(80, (i) => 'Ligne $i').join('\n\n')),
      ),
    );
    addTearDown(LicenseRegistry.reset);

    Future<void> press(LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }

    await pumpSettings(tester, tv: true);
    final licenses = find.byKey(const ValueKey('settings.licenses'));
    await tester.scrollUntilVisible(licenses, 100);
    await tester.tap(licenses);
    await tester.pumpAndSettle();

    // Jusqu'au composant, seul de la liste.
    await press(LogicalKeyboardKey.arrowDown);
    await press(LogicalKeyboardKey.arrowDown);
    await press(LogicalKeyboardKey.enter);
    final text = find.text('Ligne 0');
    expect(text, findsOneWidget);
    final top = tester.getTopLeft(text).dy;
    final position = Scrollable.of(tester.element(text)).position;

    for (var i = 0; i < 40; i++) {
      await press(LogicalKeyboardKey.arrowDown);
    }
    expect(position.pixels, position.maxScrollExtent);
    expect(position.pixels, greaterThan(0));

    for (var i = 0; i < 40; i++) {
      await press(LogicalKeyboardKey.arrowUp);
    }
    expect(tester.getTopLeft(text).dy, top);
  });

  testWidgets('les interrupteurs de téléchargement changent les réglages', (
    tester,
  ) async {
    await pumpSettings(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(SettingsScreen)),
    );
    expect(container.read(appSettingsProvider).wifiOnly, isTrue);
    expect(container.read(appSettingsProvider).deleteWatched, isFalse);

    await tester.tap(find.byKey(const ValueKey('settings.wifiOnly')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('settings.deleteWatched')));
    await tester.pump();

    expect(container.read(appSettingsProvider).wifiOnly, isFalse);
    expect(container.read(appSettingsProvider).deleteWatched, isTrue);
  });

  testWidgets('Android TV : pas d’interrupteur de téléchargement', (
    tester,
  ) async {
    await pumpSettings(tester, tv: true);
    expect(find.byKey(const ValueKey('settings.wifiOnly')), findsNothing);
    expect(find.byKey(const ValueKey('settings.deleteWatched')), findsNothing);
    expect(find.byKey(const ValueKey('settings.advanced')), findsOneWidget);
  });

  // D-069 : les outils d'essai et de dépannage sont dans « Réglages avancés ».
  for (final tv in [false, true]) {
    testWidgets('« Réglages avancés » ouvre leur écran (TV : $tv)', (
      tester,
    ) async {
      await pumpSettings(tester, tv: tv);
      for (final key in [
        'settings.directVideo',
        'settings.debug',
        'settings.journal',
      ]) {
        expect(find.byKey(ValueKey(key)), findsNothing, reason: key);
      }
      final advanced = find.byKey(const ValueKey('settings.advanced'));
      await tester.scrollUntilVisible(advanced, 100);
      expect(tester.widget<ListTile>(advanced).subtitle, isNull);

      await tester.tap(advanced);
      await tester.pumpAndSettle();
      expect(find.byType(AdvancedSettingsScreen), findsOneWidget);
      expect(find.text('Réglages avancés'), findsWidgets);
    });
  }

  testWidgets('« Réglages avancés » est juste avant « Version »', (
    tester,
  ) async {
    await pumpSettings(tester);
    final advanced = find.byKey(const ValueKey('settings.advanced'));
    await tester.scrollUntilVisible(advanced, 100);
    final version = find.byKey(const ValueKey('settings.version'));
    await tester.scrollUntilVisible(version, 100);
    expect(
      tester.getTopLeft(advanced).dy,
      lessThan(tester.getTopLeft(version).dy),
    );
    expect(
      tester
          .getTopLeft(find.byKey(const ValueKey('settings.deleteWatched')))
          .dy,
      lessThan(tester.getTopLeft(advanced).dy),
    );
  });
}
