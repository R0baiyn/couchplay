import 'package:couchplay/accounts/server_session.dart';
import 'package:couchplay/catalog/history_screen.dart';
import 'package:couchplay/catalog/home_screen.dart';
import 'package:couchplay/downloads/downloads.dart';
import 'package:couchplay/format.dart';
import 'package:couchplay/library/library.dart';
import 'package:couchplay/library/library_store.dart';
import 'package:couchplay/player/playback.dart';
import 'package:couchplay/player/player_screen.dart';
import 'package:couchplay/poster_tile.dart';
import 'package:couchplay/server/server_client.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_downloads.dart';
import '../support/fake_playback.dart';
import '../support/fake_server.dart';
import '../support/library_container.dart';

/// L'heure des écrans : loin dans le futur, pour qu'un replay « expiré » à
/// cette heure ne le soit pas pour le fichier de la bibliothèque.
final _now = DateTime.utc(2030, 1, 10, 12);

final _start = DateTime.utc(2030, 1, 9, 19);

PlayItem _replay(String id, {DateTime? until}) => PlayItem.replay(
  id: id,
  name: 'Chaîne $id',
  replay: ReplaySlot(
    programme: 'Programme $id',
    start: _start,
    length: const Duration(minutes: 45),
    serverOffset: const Duration(hours: 1),
    until: until ?? _now.add(const Duration(days: 3)),
  ),
);

final _expired = _replay(
  'expiré',
  until: _now.subtract(const Duration(minutes: 1)),
);

const _movie = PlayItem.movie(id: '1', extension: 'mkv', name: 'Horizon');

Finder _byKey(String key) => find.byKey(ValueKey(key));

Finder _replayTile(PlayItem item) => _byKey('library.replayTile.${item.key}');

Finder _historyRow(PlayItem item) => _byKey('library.historyRow.${item.key}');

Future<ProviderContainer> _container(WidgetTester tester) => libraryContainer(
  tester,
  overrides: [
    libraryClockProvider.overrideWithValue(() => _now),
    downloadsProvider.overrideWith(FakeDownloads.new),
    playbackProvider.overrideWithValue(fakePlayback(FakePlayer())),
    serverClientFactoryProvider.overrideWithValue(
      (account) => ServerClient(
        host: account.host,
        username: account.username,
        password: account.password,
        userAgent: account.userAgent,
        adapter: FakeAdapter((_) async => ResponseBody.fromString('', 404)),
      ),
    ),
  ],
);

/// Regarde [item] jusqu'à [position], puis attend que l'horloge ait avancé :
/// l'ordre des rangées repose sur `updatedAt`.
Future<void> _watch(
  WidgetTester tester,
  ProviderContainer container,
  PlayItem item, {
  Duration position = const Duration(minutes: 10),
}) => tester.runAsync(() async {
  await container
      .read(libraryProvider.notifier)
      .saveProgress(
        item,
        position: position,
        duration: const Duration(minutes: 45),
      );
  final saved = DateTime.now();
  while (!DateTime.now().isAfter(saved)) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
});

Future<void> _show(
  WidgetTester tester,
  ProviderContainer container,
  Widget screen,
) async {
  tester.view.physicalSize = const Size(1280, 1400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(home: screen),
    ),
  );
  await tester.pump(const Duration(seconds: 1));
}

/// Quelques tours de l'horloge factice et de la vraie boucle : le lecteur et
/// l'écriture de la bibliothèque attendent hors de la première.
Future<void> _run(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 1));
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
  }
}

/// Touche [target] et rend le lecteur ouvert, puis le referme.
Future<PlayerScreen> _opens(WidgetTester tester, Finder target) async {
  await tester.tap(target);
  await _run(tester);
  final player = tester.widget<PlayerScreen>(find.byType(PlayerScreen));
  await tester.sendKeyEvent(LogicalKeyboardKey.escape);
  await _run(tester);
  expect(find.byType(PlayerScreen), findsNothing);
  return player;
}

void main() {
  group('Accueil, rangée « Replays »', () {
    testWidgets('absente sans replay commencé et pas vu', (tester) async {
      final container = await _container(tester);
      await _watch(tester, container, _movie);
      await _watch(
        tester,
        container,
        _replay('vu'),
        position: const Duration(minutes: 45),
      );
      await _watch(tester, container, _expired);
      await _show(tester, container, const HomeScreen());

      expect(_byKey('library.replaysRow'), findsNothing);
    });

    testWidgets('après « Continuer à regarder », avant « Ma liste » ; le plus '
        'récent d\'abord, sans les vus, les expirés ni les à peine commencés ; '
        'aucun replay dans les autres rangées', (tester) async {
      final container = await _container(tester);
      final old = _replay('ancien');
      final recent = _replay('récent');
      final seen = _replay('vu');
      final barely = _replay('effleuré');
      await _watch(tester, container, _movie);
      await _watch(tester, container, old);
      await _watch(tester, container, recent);
      await _watch(
        tester,
        container,
        seen,
        position: const Duration(minutes: 45),
      );
      await _watch(tester, container, _expired);
      await _watch(
        tester,
        container,
        barely,
        position: const Duration(seconds: 10),
      );
      await _show(tester, container, const HomeScreen());

      expect(_replayTile(recent), findsOneWidget);
      expect(_replayTile(old), findsOneWidget);
      for (final absent in [seen, _expired, barely]) {
        expect(_replayTile(absent), findsNothing, reason: absent.key);
      }
      expect(
        tester.getTopLeft(_replayTile(recent)).dx,
        lessThan(tester.getTopLeft(_replayTile(old)).dx),
      );
      final continued = _byKey('library.continueTile.${_movie.key}');
      expect(
        tester.getBottomLeft(continued).dy,
        lessThan(tester.getTopLeft(_replayTile(recent)).dy),
      );
      expect(
        tester.getBottomLeft(_replayTile(recent)).dy,
        lessThan(tester.getTopLeft(_byKey('library.favoritesEmpty')).dy),
      );
      for (final item in [old, recent, seen]) {
        expect(_byKey('library.continueTile.${item.key}'), findsNothing);
        expect(_byKey('library.seenTile.${item.key}'), findsNothing);
      }
    });

    testWidgets('au plus 20 tuiles, les plus récentes', (tester) async {
      final container = await _container(tester);
      for (var i = 0; i < 21; i++) {
        await _watch(tester, container, _replay('$i'));
      }
      await _show(tester, container, const HomeScreen());

      expect(
        find.descendant(
          of: _byKey('library.replaysRow'),
          matching: find.byType(PosterTile, skipOffstage: false),
          skipOffstage: false,
        ),
        findsNWidgets(20),
      );
      expect(
        find.byKey(
          ValueKey('library.replayTile.${_replay('0').key}'),
          skipOffstage: false,
        ),
        findsNothing,
      );
    });

    testWidgets('tuile : programme, chaîne, jour et heure, barre de '
        'visionnage ; la toucher reprend à la position', (tester) async {
      final container = await _container(tester);
      final item = _replay('a');
      await _watch(tester, container, item);
      await _show(tester, container, const HomeScreen());

      for (final text in ['Programme a', 'Chaîne a', formatDayClock(_start)]) {
        expect(
          find.descendant(of: _replayTile(item), matching: find.text(text)),
          findsOneWidget,
          reason: text,
        );
      }
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.descendant(
                of: _replayTile(item),
                matching: find.byType(LinearProgressIndicator),
              ),
            )
            .value,
        closeTo(10 / 45, 0.001),
      );

      final player = await _opens(tester, _replayTile(item));
      expect(player.item.key, item.key);
      expect(player.startAt, const Duration(minutes: 10));
    });

    testWidgets('appui long : « Retirer » ôte la tuile, la progression reste', (
      tester,
    ) async {
      final container = await _container(tester);
      final item = _replay('a');
      await _watch(tester, container, item);
      await _show(tester, container, const HomeScreen());

      await tester.longPress(_replayTile(item));
      await tester.pumpAndSettle();
      await tester.tap(_byKey('confirm.action'));
      await _run(tester);

      expect(_replayTile(item), findsNothing);
      final kept = container.read(libraryProvider).progress[item.key]!;
      expect(kept.hidden, isTrue);
      expect(kept.position, const Duration(minutes: 10));
    });

    testWidgets('bouton « Historique » : là pour un seul replay vu, pas pour '
        'un seul replay expiré', (tester) async {
      final container = await _container(tester);
      await _watch(tester, container, _expired);
      await _show(tester, container, const HomeScreen());
      expect(_byKey('library.historyButton'), findsNothing);

      await _watch(
        tester,
        container,
        _replay('vu'),
        position: const Duration(minutes: 45),
      );
      await tester.pump();
      expect(_byKey('library.historyButton'), findsOneWidget);
    });

    testWidgets('télécommande : ↓ et ↑ passent par la rangée, entre '
        '« Continuer à regarder » et « Ma liste »', (tester) async {
      final container = await _container(tester);
      final item = _replay('a');
      await _watch(tester, container, _movie);
      await _watch(tester, container, item);
      await tester.runAsync(
        () => container
            .read(libraryProvider.notifier)
            .addFavorite(key: 'movie:9', name: 'Dune'),
      );
      await _show(tester, container, const HomeScreen());

      String? focused() =>
          (FocusManager.instance.primaryFocus?.context
                      ?.findAncestorWidgetOfExactType<PosterTile>()
                      ?.key
                  as ValueKey<String>?)
              ?.value;
      Focus.of(
        tester.element(
          find.descendant(
            of: _byKey('library.continueTile.${_movie.key}'),
            matching: find.byType(AspectRatio),
          ),
        ),
      ).requestFocus();
      await tester.pump();
      expect(focused(), 'library.continueTile.${_movie.key}');

      Future<void> press(LogicalKeyboardKey key) async {
        await tester.sendKeyEvent(key);
        await tester.pump();
      }

      await press(LogicalKeyboardKey.arrowDown);
      expect(focused(), 'library.replayTile.${item.key}');
      await press(LogicalKeyboardKey.arrowDown);
      expect(focused(), 'library.favoriteTile.movie:9');
      await press(LogicalKeyboardKey.arrowUp);
      expect(focused(), 'library.replayTile.${item.key}');
      await press(LogicalKeyboardKey.arrowUp);
      expect(focused(), 'library.continueTile.${_movie.key}');
    });
  });

  group('Historique et replays', () {
    testWidgets('replays commencés et vus à leur date, avec films ; jamais un '
        'expiré', (tester) async {
      final container = await _container(tester);
      final started = _replay('commencé');
      final seen = _replay('vu');
      await _watch(tester, container, started);
      await _watch(tester, container, _movie);
      await _watch(tester, container, _expired);
      await _watch(
        tester,
        container,
        seen,
        position: const Duration(minutes: 45),
      );
      await _show(tester, container, const HistoryScreen());

      expect(_historyRow(_expired), findsNothing);
      final tops = [
        for (final item in [seen, _movie, started])
          tester.getTopLeft(_historyRow(item)).dy,
      ];
      expect(tops, [...tops]..sort());
      final row = find.ancestor(
        of: _historyRow(started),
        matching: find.byType(ListTile),
      );
      expect(
        find.descendant(
          of: row,
          matching: find.textContaining(
            'Chaîne commencé · ${formatDayClock(_start)}',
          ),
        ),
        findsOneWidget,
      );
    });

    testWidgets('toucher : un replay commencé reprend à sa position, un vu '
        'repart du début', (tester) async {
      final container = await _container(tester);
      final started = _replay('commencé');
      final seen = _replay('vu');
      await _watch(tester, container, started);
      await _watch(
        tester,
        container,
        seen,
        position: const Duration(minutes: 45),
      );
      await _show(tester, container, const HistoryScreen());

      var player = await _opens(tester, _historyRow(started));
      expect(player.item.key, started.key);
      expect(player.startAt, const Duration(minutes: 10));

      player = await _opens(tester, _historyRow(seen));
      expect(player.item.key, seen.key);
      expect(player.startAt, Duration.zero);
    });

    testWidgets('« Effacer l\'historique » efface aussi les replays', (
      tester,
    ) async {
      final container = await _container(tester);
      await _watch(tester, container, _replay('a'));
      await _show(tester, container, const HistoryScreen());

      await tester.tap(_byKey('library.historyClear'));
      await tester.pumpAndSettle();
      await tester.tap(_byKey('confirm.action'));
      await _run(tester);

      expect(container.read(libraryProvider).progress, isEmpty);
      expect(_byKey('library.historyEmpty'), findsOneWidget);
    });
  });
}
