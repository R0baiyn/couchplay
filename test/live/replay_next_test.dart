import 'dart:convert';

import 'package:couchplay/catalog/catalog_repository.dart';
import 'package:couchplay/catalog/catalog_settings.dart';
import 'package:couchplay/catalog/category_filter.dart';
import 'package:couchplay/library/library.dart';
import 'package:couchplay/live/channel.dart';
import 'package:couchplay/live/channel_groups.dart';
import 'package:couchplay/live/guide.dart';
import 'package:couchplay/live/live_player_screen.dart';
import 'package:couchplay/live/live_providers.dart';
import 'package:couchplay/live/replay_next.dart';
import 'package:couchplay/live/replay_providers.dart';
import 'package:couchplay/live/replay_repository.dart';
import 'package:couchplay/player/player_next_up.dart';
import 'package:couchplay/server/models.dart';
import 'package:couchplay/server/server_client.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_server.dart';
import '../support/fixed_guide.dart';

/// Le journal de 19:00 à 19:45 UTC, sur un serveur à UTC + 1.
final _journal = ReplaySlot(
  programme: 'Le journal',
  start: DateTime.utc(2026, 12, 4, 19),
  length: const Duration(minutes: 45),
  serverOffset: const Duration(hours: 1),
  until: DateTime.utc(2026, 12, 14, 19),
);

PlayItem _replayOf(ReplaySlot slot) =>
    PlayItem.replay(id: '9001', name: 'Une', replay: slot);

Programme _at(int hour, int minute, int minutes, String title) => Programme(
  start: DateTime.utc(2026, 12, 4, hour, minute),
  stop: DateTime.utc(2026, 12, 4, hour, minute + minutes),
  title: title,
);

/// La dernière route posée à la place d'une autre.
class _Replaced extends NavigatorObserver {
  Route<void>? last;

  @override
  void didReplace({Route<void>? newRoute, Route<void>? oldRoute}) =>
      last = newRoute;
}

void main() {
  group('nextProgrammeAfter', () {
    final meteo = _at(19, 45, 10, 'La météo');
    final film = _at(19, 55, 120, 'Le film');

    ({String title, bool live})? next(List<Programme> list, DateTime now) =>
        switch (nextProgrammeAfter(_journal, list, archiveDays: 10, now: now)) {
          final n? => (title: n.programme.title, live: n.live),
          null => null,
        };

    test('suivant fini : son replay', () {
      final list = [_at(19, 0, 45, 'Le journal'), meteo, film];
      expect(next(list, DateTime.utc(2026, 12, 5, 12)), (
        title: 'La météo',
        live: false,
      ));
    });

    test('suivant en cours : le direct', () {
      expect(next([film, meteo], DateTime.utc(2026, 12, 4, 19, 50)), (
        title: 'La météo',
        live: true,
      ));
    });

    test('suivant à venir, inconnu ou hors archive : rien', () {
      // À venir : le journal se finit avant l'heure de son programme.
      expect(next([meteo], DateTime.utc(2026, 12, 4, 19, 44)), isNull);
      expect(next(const [], DateTime.utc(2026, 12, 5)), isNull);
      // Seulement des programmes d'avant la fin du journal.
      expect(
        next([_at(18, 0, 60, 'Avant')], DateTime.utc(2026, 12, 5)),
        isNull,
      );
      expect(
        nextProgrammeAfter(
          _journal,
          [meteo],
          archiveDays: 0,
          now: DateTime.utc(2026, 12, 5),
        ),
        isNull,
      );
      // Sorti de l'archive depuis.
      expect(next([meteo], DateTime.utc(2026, 12, 14, 20)), isNull);
    });
  });

  group('liveNextProgramme (surcharge de la composition)', () {
    const one = Channel(
      id: '9001',
      name: 'Une',
      logo: 'http://logo.test/une.png',
      epgChannelId: 'une.test',
      categoryId: '7',
      archiveDays: 10,
    );
    const sansGuide = Channel(
      id: '9002',
      name: 'Deux',
      categoryId: '7',
      archiveDays: 3,
    );
    late int asked;

    ProviderContainer container(
      DateTime now, {
      List<Programme>? guide,
      LiveCatalog? catalog,
    }) {
      asked = 0;
      final server = FakeAdapter((options) async {
        asked++;
        // Grille de la chaîne 9002 : le journal puis la météo, en heure de
        // Paris (UTC + 1).
        String entry(int start, int minutes, String title, String local) =>
            '''
{"start_timestamp": $start, "stop_timestamp": ${start + minutes * 60},
 "start": "$local", "title": "${base64.encode(utf8.encode(title))}"}''';
        final t = DateTime.utc(2026, 12, 4, 19).millisecondsSinceEpoch ~/ 1000;
        return ResponseBody.fromString(
          '{"epg_listings": [${entry(t, 45, 'Le journal', '2026-12-04 20:00:00')}, '
          '${entry(t + 2700, 10, 'La météo', '2026-12-04 20:45:00')}]}',
          200,
        );
      });
      final c = ProviderContainer.test(
        overrides: [
          liveCatalogProvider.overrideWithBuild(
            (ref, notifier) async => Loaded(
              catalog ?? LiveCatalog(const [], const [one, sansGuide]),
            ),
          ),
          catalogFilterProvider.overrideWithBuild(
            (ref, notifier) => const CatalogFilter(tags: {}),
          ),
          guideProvider.overrideWith(
            () => FixedGuide(
              Guide(
                channels: const {'une.test'},
                programmes: {'une.test': ?guide},
              ),
            ),
          ),
          replayRepositoryProvider.overrideWith(
            (ref) => ReplayRepository(
              ServerClient(
                host: 'http://example.com',
                username: 'u',
                password: 'p',
                userAgent: 'test',
                adapter: server,
              ),
              now: () => now,
            ),
          ),
          guideNowProvider.overrideWithValue(() => now),
          nextProgrammeProvider.overrideWith(liveNextProgramme),
        ],
      );
      return c;
    }

    NextProgramme? nextOf(ProviderContainer c, PlayItem item) =>
        c.read(nextProgrammeProvider)(item);

    test('onglet TV jamais ouvert : rien, et aucune demande', () async {
      final c = container(
        DateTime.utc(2026, 12, 5),
        guide: [_at(19, 45, 10, 'La météo')],
      );
      expect(nextOf(c, _replayOf(_journal)), isNull);
      await Future<void>.delayed(Duration.zero);
      expect(c.read(liveCatalogProvider.exists), isFalse);
      expect(c.read(guideProvider.exists), isFalse);
      expect(asked, 0);
    });

    test('guide chargé : replay du suivant, heure du serveur de la '
        'chaîne, logo', () async {
      final c = container(
        DateTime.utc(2026, 12, 5),
        guide: [_at(19, 45, 10, 'La météo')],
      );
      c.listen(liveCatalogProvider, (_, _) {});
      c.listen(guideProvider, (_, _) {});
      await c.read(liveCatalogProvider.future);
      await c.read(guideProvider.future);

      final next = nextOf(c, _replayOf(_journal))!;
      expect(next.live, isNull);
      expect(
        next.item.key,
        PlayItem.replayKey('9001', _at(19, 45, 0, '').start),
      );
      expect(next.item.replay?.programme, 'La météo');
      expect(next.item.replay?.length, const Duration(minutes: 10));
      expect(next.item.replay?.serverOffset, const Duration(hours: 1));
      expect(next.item.poster, one.logo);
      expect(asked, 0, reason: 'aucune demande nouvelle');
    });

    test('suivant en cours : une ouverture du direct', () async {
      final c = container(
        DateTime.utc(2026, 12, 4, 19, 50),
        guide: [_at(19, 45, 10, 'La météo')],
      );
      c.listen(liveCatalogProvider, (_, _) {});
      c.listen(guideProvider, (_, _) {});
      await c.read(liveCatalogProvider.future);
      await c.read(guideProvider.future);

      final next = nextOf(c, _replayOf(_journal))!;
      expect(next.live, isNotNull);
      expect(next.item.replay?.programme, 'La météo');
    });

    test(
      'chaîne sans guide : la grille déjà chargée par la page Replay',
      () async {
        final c = container(DateTime.utc(2026, 12, 5));
        c.listen(liveCatalogProvider, (_, _) {});
        final catalog = await c.read(liveCatalogProvider.future);
        final channel = catalog.value.byId['9002']!;
        final item = PlayItem.replay(
          id: '9002',
          name: 'Deux',
          replay: _journal,
        );
        expect(nextOf(c, item), isNull, reason: 'grille pas chargée');

        c.listen(channelReplayProvider(channel), (_, _) {});
        await c.read(channelReplayProvider(channel).future);
        final next = nextOf(c, item)!;
        expect(next.item.replay?.programme, 'La météo');
        expect(asked, 1);
      },
    );

    testWidgets('chaîne à plusieurs versions : la grille de la page Replay, '
        'et le direct avec la liste regroupée', (tester) async {
      // La page Replay a ouvert la principale ; le replay commencé avant le
      // regroupement porte l'id d'une autre version.
      final c = container(
        DateTime.utc(2026, 12, 4, 19, 50),
        catalog: LiveCatalog(
          const [Category(id: '7', name: 'TOUT')],
          const [
            Channel(id: '1', name: 'Deux SD', categoryId: '7'),
            Channel(
              id: '9002',
              name: 'Deux HD',
              categoryId: '7',
              archiveDays: 3,
            ),
            Channel(id: '3', name: 'Trois', categoryId: '7'),
          ],
        ),
      );
      // Dans la vraie boucle : minuteries de riverpod, grille décodée par un
      // isolate.
      await tester.runAsync(() async {
        c.listen(liveGroupsProvider, (_, _) {});
        await c.read(liveCatalogProvider.future);
        final main = c.read(liveChannelsProvider('7')).requireValue.first;
        final grid = channelReplayProvider(main);
        c.listen(grid, (_, _) {});
        await c.read(grid.future);
      });
      final channels = c.read(liveGroupsProvider).requireValue.channelsOf('7')!;
      expect(channels.map((v) => v.id), ['9002', '3']);

      for (final id in ['9002', '1']) {
        final next = nextOf(
          c,
          PlayItem.replay(id: id, name: 'Deux', replay: _journal),
        )!;
        expect(next.item.replay?.programme, 'La météo');

        final routes = _Replaced();
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey(id),
            navigatorObservers: [routes],
            home: const SizedBox(),
          ),
        );
        final context = tester.element(find.byType(SizedBox));
        next.live!(context);
        // L'écran du lecteur, sans le monter.
        final screen = (routes.last! as MaterialPageRoute).builder(
          context,
        ) as LivePlayerScreen;
        expect(screen.channel, same(channels.first));
        expect(screen.channels, same(channels));
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
