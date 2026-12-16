import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'settle.dart';

/// Ouvre le guide depuis l'onglet TV, par son entrée de la liste des
/// catégories : dans le panneau, ou la feuille du bas sur écran étroit.
Future<void> openGuideEntry(WidgetTester tester, {bool columns = false}) async {
  final id = columns ? 'guideColumns' : 'guide';
  Finder byKey(String key) => find.byKey(ValueKey(key));
  final picker = byKey('live.categoryPicker');
  final narrow = picker.evaluate().isNotEmpty;
  if (narrow) {
    await tester.tap(picker);
    await settle(tester);
  }
  await tester.tap(
    byKey(narrow ? 'live.categorySheetTile.$id' : 'live.categoryTile.$id'),
  );
  await settle(tester);
}
