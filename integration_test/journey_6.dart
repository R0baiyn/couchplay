// Parcours 6 de Docs/FEATURES.md : le replay, de l'entrée « Replay » à la
// rangée « Replays » de l'Accueil, au guide et à « Reprendre au début ».
// Lancé par app_test.dart : flutter test integration_test -d windows.
import 'package:couchplay/format.dart';
import 'package:couchplay/live/guide_cell_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'bench.dart';

/// mpv reprend sur l'image clé qui précède la position demandée : la mire en
/// a une par seconde, et l'affichage arrondit à la seconde (comme le
/// parcours 2). On part d'au moins 40 s : une reprise à 0 ne passe pas.
const _tolerance = 2;

/// Le faux serveur ne donne de replay que pour les chaînes à archive : la
/// 9001 (Chaîne 1 HD, 10 jours) est la 1re de la catégorie 104.
const _channel = 9001;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  // Nul si le démarrage a échoué : son erreur reste la seule affichée.
  FakeServer? server;
  setUpAll(() async => server = await FakeServer.start(live: true));
  tearDownAll(() async => server?.stop());

  testWidgets('parcours 6 : replay, reprise, guide, reprendre au début', (
    tester,
  ) async {
    await startIsolatedApp(tester);
    await addBenchAccount(tester, server!);
    int elapsed() => shownSeconds(tester, 'player.elapsed');

    // 1. Onglet TV → « Replay » → la chaîne → sa page : jours, « Aujourd'hui »,
    // le dernier programme fini.
    await _openReplayPage(tester);
    expect(byKey('live.replay.day.0'), findsOneWidget);
    expect(
      find.descendant(
        of: byKey('live.replay.day.0'),
        matching: find.text('Aujourd\'hui'),
      ),
      findsOneWidget,
    );
    expect(byKey('live.replay.day.1'), findsOneWidget);
    final past = await _findProgramme(tester, current: false);
    final runtime = _subtitle(tester, past);
    final pastStart = _startSeconds(tester, past);

    // 2. Le replay : il avance ; la durée et la barre sont celles du
    // programme ; 4 sauts de 10 s, dans le fichier ouvert (aucune 2e
    // demande d'adresse), après la redirection vers l'autre hôte.
    await tester.tap(past);
    await waitPlaying(tester);
    expect(byKey('player.resumeContinue'), findsNothing);
    final duration = shownSeconds(tester, 'player.duration');
    expect(
      runtime,
      contains(formatRuntime(Duration(seconds: duration))),
      reason: 'durée du programme, pas celle du fichier',
    );
    final mouse = await showPlayerControls(tester);
    for (var i = 0; i < 4; i++) {
      await tester.tap(byKey('player.forward'));
      await tester.pump();
    }
    await waitUntil(
      tester,
      () => elapsed() >= 40,
      what: 'la position dépasse 40 s après les sauts',
    );
    final bar = tester.widget<Slider>(byKey('player.progress'));
    expect(bar.max, closeTo(duration, 1));
    expect(bar.value, closeTo(elapsed(), 1));
    expect(server!.requestsStartingWith('/timeshift/'), 1);
    expect(server!.requestsStartingWith('/t/v2.1.'), greaterThanOrEqualTo(1));

    // 3. Sortie après plus de 30 s : Accueil → « Replays » → la tuile du
    // programme → reprise sans dialogue, à la position.
    final left = await _leavePlayer(tester, mouse, elapsed);
    await waitFor(tester, byKey('live.replay'));
    await settledPageBack(tester);
    // La page couvre les onglets jusqu'à la fin de sa sortie.
    await waitFor(tester, byKey('shell.tabHome'));
    await tester.tap(byKey('shell.tabHome'));
    await waitFor(tester, byKey('library.replaysRow'));
    final tile = byKey('library.replayTile.replay:$_channel:$pastStart');
    await waitFor(tester, tile);
    await tester.tap(tile);
    await waitPlaying(tester);
    expect(byKey('player.resumeContinue'), findsNothing);
    expect(elapsed(), greaterThanOrEqualTo(left - _tolerance));
    await _leavePlayer(tester, await showPlayerControls(tester), elapsed);

    // 4. Guide TV → ← vers le programme d'avant (celui de l'étape 1) →
    // détail → « Regarder le replay » → reprise proposée, même lecteur.
    await tester.tap(byKey('shell.tabLive'));
    await waitFor(tester, byKey('live.categoryTile.104'));
    await tester.tap(byKey('live.categoryTile.104'));
    await waitFor(tester, byKey('live.channel.$_channel'));
    await tester.tap(byKey('live.categoryTile.guide'));
    await waitSettled(tester, byKey('live.guide'));
    final cells = byKeyPrefix('live.guide.$_channel.');
    await waitUntil(
      tester,
      () => focused(cells),
      what: 'le focus sur un programme de la chaîne',
    );
    final now = _focusedCell(tester, cells).slot.programme!;
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await waitUntil(
      tester,
      () => _focusedCell(tester, cells).slot.programme != now,
      what: 'le focus sur le programme d\'avant',
    );
    final before = _focusedCell(tester, cells).slot.programme!;
    expect(
      before.start.millisecondsSinceEpoch ~/ 1000,
      pastStart,
      reason: 'le programme d\'avant est celui de l\'étape 1',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await waitFor(tester, byKey('live.guide.detail'));
    await tester.tap(byKey('live.guide.replay'));
    await waitFor(tester, byKey('player.resumeContinue'));
    await tester.tap(byKey('player.resumeContinue'));
    await waitPlaying(tester);
    expect(byKey('live.player'), findsNothing);
    expect(elapsed(), greaterThanOrEqualTo(left - _tolerance));
    await _leavePlayer(tester, await showPlayerControls(tester), elapsed);
    await waitSettled(tester, byKey('live.guide'));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await waitUntil(
      tester,
      () => byKey('live.guide').evaluate().isEmpty,
      what: 'la grille est fermée',
    );

    // 5. Page Replay, programme en cours, « Reprendre au début » : le
    // lecteur s'ouvre à 0:00 du programme, sans dialogue.
    await _openReplayPage(tester);
    final current = await _findProgramme(tester, current: true);
    await tester.tap(current);
    await waitPlaying(tester);
    expect(byKey('player.resumeContinue'), findsNothing);
    expect(elapsed(), lessThan(10), reason: 'pas parti du début');
    await _leavePlayer(tester, await showPlayerControls(tester), elapsed);
    await waitFor(tester, byKey('live.replay'));
  }, timeout: const Timeout(Duration(minutes: 4)));
}

/// Onglet TV → entrée « Replay » → la chaîne → sa page.
Future<void> _openReplayPage(WidgetTester tester) async {
  await tester.tap(byKey('shell.tabLive'));
  await waitFor(tester, byKey('live.categoryTile.replay'));
  await tester.tap(byKey('live.categoryTile.replay'));
  await waitFor(tester, byKey('live.channel.$_channel'));
  await tester.tap(byKey('live.channel.$_channel'));
  await waitSettled(tester, byKey('live.replay'));
}

/// Le programme en cours (« Reprendre au début ») ou le dernier fini : la
/// liste d'un jour va du plus récent au plus ancien. Juste après minuit,
/// aujourd'hui n'a pas encore de programme fini (ou aucun) : hier alors.
Future<Finder> _findProgramme(
  WidgetTester tester, {
  required bool current,
}) async {
  final tiles = byKeyPrefix('live.replay.programme.');
  for (final day in [0, 1]) {
    await tester.tap(byKey('live.replay.day.$day'));
    // La liste du jour touché : sans ce rendu, celle d'avant répond encore.
    await tester.pump();
    await waitUntil(
      tester,
      () =>
          tiles.evaluate().isNotEmpty ||
          byKey('live.replay.empty').evaluate().isNotEmpty,
      what: 'les programmes du jour $day',
    );
    for (var i = 0; i < tiles.evaluate().length; i++) {
      final tile = tiles.at(i);
      final isCurrent = find
          .descendant(
            of: tile,
            matching: find.textContaining('Reprendre au début'),
          )
          .evaluate()
          .isNotEmpty;
      if (isCurrent == current) {
        return byKey((tester.widget(tile).key! as ValueKey<String>).value);
      }
    }
  }
  fail('aucun programme ${current ? 'en cours' : 'fini'} aujourd\'hui ni hier');
}

/// La 2e ligne d'un programme : marques, durée, résumé.
String _subtitle(WidgetTester tester, Finder programme) =>
    (tester.widget<ListTile>(programme).subtitle! as Text).data!;

/// Le début d'un programme de la page, en secondes UTC (sa Key).
int _startSeconds(WidgetTester tester, Finder programme) => int.parse(
  (tester.widget(programme).key! as ValueKey<String>).value.split('.').last,
);

GuideCell _focusedCell(WidgetTester tester, Finder cells) => tester
    .widgetList<GuideCell>(cells)
    .singleWhere((c) => focused(find.byWidget(c)));

/// Quitte le lecteur par `player.back` ; rend la position affichée juste
/// avant la sortie.
Future<int> _leavePlayer(
  WidgetTester tester,
  TestGesture mouse,
  int Function() elapsed,
) async {
  await mouse.moveBy(const Offset(1, 1));
  await tester.pump();
  final left = elapsed();
  await tester.tap(byKey('player.back'));
  await waitUntil(
    tester,
    () => byKey('player.elapsed').evaluate().isEmpty,
    what: 'le lecteur est fermé',
  );
  await mouse.removePointer();
  return left;
}
