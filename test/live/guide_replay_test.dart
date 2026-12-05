import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:couchplay/accounts/account.dart';
import 'package:couchplay/accounts/account_files.dart';
import 'package:couchplay/accounts/account_store.dart';
import 'package:couchplay/accounts/server_session.dart';
import 'package:couchplay/app.dart';
import 'package:couchplay/downloads/downloads.dart';
import 'package:couchplay/library/library.dart';
import 'package:couchplay/library/library_store.dart';
import 'package:couchplay/live/channel.dart';
import 'package:couchplay/live/guide.dart';
import 'package:couchplay/live/guide_cell_view.dart';
import 'package:couchplay/live/live_providers.dart';
import 'package:couchplay/live/live_screen.dart';
import 'package:couchplay/live/replay_providers.dart';
import 'package:couchplay/live/replay_repository.dart';
import 'package:couchplay/player/playback.dart';
import 'package:couchplay/player/player_screen.dart';
import 'package:couchplay/server/server_client.dart';
import 'package:dio/dio.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_downloads.dart';
import '../support/fake_playback.dart';
import '../support/fake_server.dart';
import '../support/fixed_guide.dart';
import '../support/settle.dart';

/// Grille dans le passé des chaînes à archive (S090).
void main() {
  final now = DateTime.utc(2026, 11, 25, 20, 10);

  /// Heure ronde [hours] avant 20:00 aujourd'hui (UTC).
  DateTime hour(int hours) =>
      DateTime.utc(2026, 11, 25, 20).subtract(Duration(hours: hours));
  String label(DateTime t) => '${t.day}/${t.hour}';

  // 9001, 9002 et 30 chaînes de remplissage : 3 jours d'archive ; 9005 :
  // sans archive. Guide : une émission par heure, de − 24 h à + 3 h.
  final archived = [
    '9001',
    '9002',
    for (var i = 0; i < 30; i++) '${20000 + i}',
  ];
  String streams() => jsonEncode([
    for (final (i, id) in ['9001', '9002', '9005', ...archived.skip(2)].indexed)
      {
        'num': i + 1,
        'name': 'Chaîne $id',
        'stream_type': 'live',
        'stream_id': int.parse(id),
        'epg_channel_id': 'c$id.test',
        'category_id': '104',
        'tv_archive': id == '9005' ? 0 : 1,
        'tv_archive_duration': id == '9005' ? '0' : '3',
      },
  ]);
  final guide = Guide(
    channels: {
      for (final id in [...archived, '9005']) 'c$id.test',
    },
    programmes: {
      for (final id in [...archived, '9005'])
        'c$id.test': [
          for (var h = 24; h > -3; h--)
            Programme(
              start: hour(h),
              stop: hour(h - 1),
              title: 'Guide ${label(hour(h))}',
            ),
        ],
    },
  );

  String two(int n) => n.toString().padLeft(2, '0');

  /// Grille de la chaîne : une émission par heure depuis la limite de
  /// l'archive (22 nov. 20:00), serveur à UTC + 1.
  String table() => jsonEncode({
    'epg_listings': [
      for (var h = 72; h > -3; h--)
        {
          'title': base64.encode(utf8.encode('Ancien ${label(hour(h))}')),
          'start': () {
            final t = hour(h).add(const Duration(hours: 1));
            return '${t.year}-${two(t.month)}-${two(t.day)} '
                '${two(t.hour)}:00:00';
          }(),
          'start_timestamp': hour(h).millisecondsSinceEpoch ~/ 1000,
          'stop_timestamp': hour(h - 1).millisecondsSinceEpoch ~/ 1000,
          'has_archive': h > 0 ? 1 : 0,
        },
    ],
  });

  late Directory root;
  late List<String> asked;
  late Completer<void>? gate;
  late Set<String> failing;

  setUp(() {
    root = Directory.systemTemp.createTempSync('couchplay_guide_replay_');
    asked = [];
    gate = null;
    failing = {};
  });
  tearDown(() => root.deleteSync(recursive: true));

  final server = FakeAdapter((options) async {
    if (options.uri.path.contains('/timeshift/')) {
      return ResponseBody.fromString(
        '',
        302,
        headers: {
          'location': ['http://127.0.0.1:9/t/v2.1.ab12/9001.ts'],
        },
      );
    }
    switch (options.uri.queryParameters['action']) {
      case 'get_live_categories':
        return ResponseBody.fromString(
          File('test/fixtures/live_categories.json').readAsStringSync(),
          200,
        );
      case 'get_live_streams':
        return ResponseBody.fromString(streams(), 200);
      case 'get_simple_data_table':
        final id = options.uri.queryParameters['stream_id'] ?? '';
        asked.add(id);
        await gate?.future;
        return failing.contains(id)
            ? ResponseBody.fromString('', 500)
            : ResponseBody.fromString(table(), 200);
    }
    return ResponseBody.fromString('', 404);
  });

  Future<void> pump(
    WidgetTester tester, {
    Size size = const Size(1280, 800),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    FlutterSecureStorage.setMockInitialValues({});
    final player = FakePlayer();
    Directory('${root.path}/accounts/compte').createSync(recursive: true);
    final store = await tester.runAsync(() async {
      final store = await AccountStore.open();
      await store.save(
        const AccountsState().withAccount(
          const Account(
            id: 'compte',
            name: 'Salon',
            host: 'http://127.0.0.1:9',
            username: 'u',
            password: 'p',
            userAgent: defaultUserAgent,
          ),
        ),
      );
      return store;
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          accountStoreProvider.overrideWithValue(store!),
          accountFilesProvider.overrideWithValue(
            AccountFiles(Directory('${root.path}/accounts')),
          ),
          playbackProvider.overrideWithValue(fakePlayback(player)),
          downloadsProvider.overrideWith(FakeDownloads.new),
          serverClientFactoryProvider.overrideWithValue(
            (a) => ServerClient(
              host: a.host,
              username: a.username,
              password: a.password,
              userAgent: a.userAgent,
              adapter: server,
            ),
          ),
          replayRepositoryProvider.overrideWith((ref) {
            ref.keepAlive();
            return ReplayRepository(
              ref.watch(serverClientProvider)!,
              now: () => now,
            );
          }),
          guideProvider.overrideWith(() => FixedGuide(guide)),
          guideNowProvider.overrideWithValue(() => now),
        ],
        child: const CouchPlayApp(home: LiveScreen()),
      ),
    );
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('live.guide.open')));
    await settle(tester);
  }

  Finder byKey(String key) => find.byKey(ValueKey(key));
  String cell(String channel, DateTime start) =>
      'live.guide.$channel.${start.millisecondsSinceEpoch ~/ 1000}';
  Finder inCell(String channel, DateTime start, Finder finder) =>
      find.descendant(of: byKey(cell(channel, start)), matching: finder);
  ProviderContainer container(WidgetTester tester) =>
      ProviderScope.containerOf(tester.element(byKey('live.guide')));

  /// Key de la case qui a le focus, ou null.
  String? focused() {
    final context = FocusManager.instance.primaryFocus?.context;
    final key = context?.findAncestorWidgetOfExactType<GuideCell>()?.key;
    return key is ValueKey<String> ? key.value : null;
  }

  Future<void> press(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyEvent(key);
    await tester.pumpAndSettle();
  }

  /// La vue s'est posée : les demandes partent, puis leurs réponses.
  Future<void> rest(WidgetTester tester) async {
    await tester.pump(GuidePast.settle);
    await settle(tester);
  }

  /// Toutes les chaînes demandées ont leur réponse : elles passent l'une
  /// après l'autre, au rythme du client du serveur.
  Future<void> drain(WidgetTester tester) async {
    for (var i = 0; i < 15; i++) {
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
    }
  }

  void expectShown(WidgetTester tester, String key) {
    expect(focused(), key);
    final grid = tester.getRect(byKey('live.guide.grid'));
    final rect = tester.getRect(byKey(key));
    expect(grid.overlaps(rect), isTrue, reason: '$rect hors de $grid');
  }

  testWidgets('⟲ dans la colonne des chaînes à archive seulement ; ⟲ sur un '
      'programme passé ouvrable ; passé sans replay grisé', (tester) async {
    await pump(tester);
    for (final (id, mark) in [('9001', true), ('9005', false)]) {
      expect(
        find.descendant(
          of: byKey('live.guide.channel.$id'),
          matching: find.byIcon(Icons.replay),
        ),
        mark ? findsOneWidget : findsNothing,
        reason: id,
      );
    }
    expect(inCell('9001', hour(1), find.byIcon(Icons.replay)), findsOneWidget);
    // En cours et à venir : pas de ⟲.
    expect(inCell('9001', hour(0), find.byIcon(Icons.replay)), findsNothing);
    expect(inCell('9005', hour(1), find.byIcon(Icons.replay)), findsNothing);
    Color? color(String id) => tester
        .widget<Text>(
          inCell(
            id,
            hour(1),
            find.byWidgetPredicate(
              (w) =>
                  w is Text &&
                  (w.textSpan?.toPlainText() ?? w.data ?? '').contains(
                    'Guide ${label(hour(1))}',
                  ),
            ),
          ),
        )
        .style
        ?.color;
    expect(color('9005')!.a, lessThan(0.6));
    expect(color('9001')?.a ?? 1, greaterThan(0.6));
    // Grisée mais focalisable : la télécommande y passe.
    expect(asked, isEmpty);
  });

  testWidgets('glisser vers le passé au-delà du guide : « Chargement… » pour '
      'les chaînes visibles seules, puis leurs programmes, la vue ne bouge '
      'pas ; pas de seconde demande', (tester) async {
    await pump(tester);
    gate = Completer();
    final grid = byKey('live.guide.grid');
    // Au moins 25 h vers la gauche : le passé d'avant le guide.
    for (var i = 0; i < 4; i++) {
      await tester.drag(grid, const Offset(2000, 0));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(asked, isEmpty, reason: 'rien avant que la vue se pose');
    await tester.pump(GuidePast.settle);
    await tester.pump();
    expect(asked, isNotEmpty);
    expect(asked, contains('9001'));
    expect(asked, isNot(contains('9005')));
    expect(asked, isNot(contains('20025')), reason: 'hors de l’écran');
    expect(find.text('Chargement…'), findsWidgets);
    // Les demandes passent une à une : les chaînes en attente le disent.
    expect(
      container(tester).read(guidePastProvider),
      allOf(
        contains('9001'),
        isNot(contains('9005')),
        isNot(contains('20025')),
      ),
    );
    // Un repère de l'axe à l'écran : il ne doit pas bouger.
    final ticks = find.descendant(
      of: byKey('live.guide.time'),
      matching: find.byType(Text),
    );
    final tick = find.descendant(
      of: byKey('live.guide.time'),
      matching: find.text(tester.widget<Text>(ticks.at(2)).data!),
    );
    final before = tester.getRect(tick.first);

    gate!.complete();
    await drain(tester);
    expect(asked, isNot(contains('20025')), reason: 'hors de l’écran');
    expect(find.text('Chargement…'), findsNothing);
    expect(find.textContaining('Ancien 24/', findRichText: true), findsWidgets);
    expect(tester.getRect(tick.first), before);

    final count = asked.length;
    await tester.drag(grid, const Offset(-200, 0));
    await rest(tester);
    expect(asked, hasLength(count));
  });

  testWidgets('← jusqu’au passé d’avant le guide : la case prend le '
      'programme chargé, le focus reste visible', (tester) async {
    await pump(tester, size: const Size(960, 540));
    expect(focused(), cell('9001', hour(0)));
    // Encore dans le guide (− 20 h) : rien n'est demandé.
    for (var i = 0; i < 20; i++) {
      await press(tester, LogicalKeyboardKey.arrowLeft);
    }
    await rest(tester);
    expect(asked, isEmpty);
    // 24 programmes du guide, puis l'heure d'avant (sans programme).
    for (var i = 0; i < 5; i++) {
      await press(tester, LogicalKeyboardKey.arrowLeft);
    }
    expect(focused(), cell('9001', hour(25)));
    await rest(tester);
    await tester.pumpAndSettle();
    expect(asked, contains('9001'));
    expect(asked, isNot(contains('20020')));
    expectShown(tester, cell('9001', hour(25)));
    expect(
      inCell(
        '9001',
        hour(25),
        find.textContaining('Ancien ${label(hour(25))}', findRichText: true),
      ),
      findsOneWidget,
    );
    await press(tester, LogicalKeyboardKey.arrowLeft);
    expectShown(tester, cell('9001', hour(26)));
  });

  testWidgets('échec : « Pas de programme », sans message', (tester) async {
    failing = {...archived};
    await pump(tester, size: const Size(960, 540));
    for (var i = 0; i < 25; i++) {
      await press(tester, LogicalKeyboardKey.arrowLeft);
    }
    await rest(tester);
    expect(asked, contains('9001'));
    expect(inCell('9001', hour(25), find.text('Pas de programme')), findsOne);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    await drain(tester);
  });

  testWidgets('replay vu : coche ; commencé : petite barre', (tester) async {
    await pump(tester);
    final notifier = container(tester).read(libraryProvider.notifier);
    PlayItem item(int h) => replayItem(
      const Channel(id: '9001', name: 'Chaîne 9001', archiveDays: 3),
      Programme(
        start: hour(h),
        stop: hour(h - 1),
        title: 'Guide ${label(hour(h))}',
        serverOffset: const Duration(hours: 1),
      ),
    );
    unawaited(notifier.setWatched(item(2), watched: true));
    unawaited(
      notifier.saveProgress(
        item(1),
        position: const Duration(minutes: 12),
        duration: const Duration(hours: 1),
      ),
    );
    await settle(tester);
    expect(
      inCell('9001', hour(2), find.byIcon(Icons.check_circle)),
      findsOneWidget,
    );
    expect(inCell('9001', hour(2), find.byIcon(Icons.replay)), findsOneWidget);
    expect(
      inCell('9001', hour(1), find.byType(LinearProgressIndicator)),
      findsOneWidget,
    );
    expect(
      inCell('9001', hour(1), find.byIcon(Icons.check_circle)),
      findsNothing,
    );
  });

  testWidgets('passé ouvrable : « Regarder le replay » ouvre le bon replay ; '
      'au retour, le focus sur la case', (tester) async {
    await pump(tester);
    await press(tester, LogicalKeyboardKey.arrowLeft);
    expect(focused(), cell('9001', hour(1)));
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await settle(tester);
    expect(byKey('live.guide.detail'), findsOneWidget);
    expect(byKey('live.guide.watch'), findsNothing);
    await tester.tap(byKey('live.guide.replay'));
    await settle(tester);

    final opened = tester.widget<PlayerScreen>(find.byType(PlayerScreen)).item;
    expect(opened.key, 'replay:9001:${hour(1).millisecondsSinceEpoch ~/ 1000}');
    expect(opened.replay!.programme, 'Guide ${label(hour(1))}');
    expect(opened.replay!.length, const Duration(hours: 1));
    // Heure du serveur prise dans la grille de la chaîne.
    expect(opened.replay!.serverOffset, const Duration(hours: 1));
    expect(asked, ['9001']);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.byType(PlayerScreen), findsNothing);
    expectShown(tester, cell('9001', hour(1)));
  });

  testWidgets('replay remplacé par le direct (programme suivant, S092) : la '
      'grille ne reprend pas le focus dessous ; au retour, la case', (
    tester,
  ) async {
    await pump(tester);
    await press(tester, LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await settle(tester);
    await tester.tap(byKey('live.guide.replay'));
    await settle(tester);

    // Comme `replaceWithLivePlayer` : le direct remplace le lecteur.
    unawaited(
      Navigator.of(tester.element(find.byType(PlayerScreen))).pushReplacement(
        MaterialPageRoute<void>(
          builder: (_) => Scaffold(
            body: TextButton(
              key: const ValueKey('test.direct'),
              autofocus: true,
              onPressed: () {},
              child: const Text('direct'),
            ),
          ),
        ),
      ),
    );
    await settle(tester);
    await tester.pump(const Duration(seconds: 1));
    await settle(tester);
    expect(focused(), isNull, reason: 'focus resté au direct');
    expect(
      FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<TextButton>()
          ?.key,
      const ValueKey('test.direct'),
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expectShown(tester, cell('9001', hour(1)));
  });

  testWidgets('grille de la chaîne illisible : « Regarder le replay » le dit, '
      'rien ne s’ouvre', (tester) async {
    failing = {'9001'};
    await pump(tester);
    await tester.tap(byKey(cell('9001', hour(1))));
    await settle(tester);
    await tester.tap(byKey('live.guide.replay'));
    await settle(tester);
    expect(find.byType(PlayerScreen), findsNothing);
    expect(find.text('Replay indisponible pour le moment.'), findsOneWidget);
    expect(byKey('live.guide'), findsOneWidget);
  });

  testWidgets('passé sans replay : détail inchangé, « Regarder la chaîne »', (
    tester,
  ) async {
    await pump(tester);
    await tester.tap(byKey(cell('9005', hour(1))));
    await settle(tester);
    expect(byKey('live.guide.detail'), findsOneWidget);
    expect(byKey('live.guide.watch'), findsOneWidget);
    expect(byKey('live.guide.replay'), findsNothing);
    expect(byKey('live.guide.restart'), findsNothing);
  });

  testWidgets('en cours sur une chaîne à archive (appui long) : « Regarder en '
      'direct » et « Reprendre au début »', (tester) async {
    await pump(tester);
    await tester.longPress(byKey(cell('9001', hour(0))));
    await settle(tester);
    expect(byKey('live.guide.detail'), findsOneWidget);
    expect(byKey('live.guide.live'), findsOneWidget);
    await tester.tap(byKey('live.guide.restart'));
    await settle(tester);
    final opened = tester.widget<PlayerScreen>(find.byType(PlayerScreen)).item;
    expect(opened.replay!.programme, 'Guide ${label(hour(0))}');
    expect(opened.replay!.start, hour(0));
  });

  testWidgets('clic droit sur le programme en cours : son détail ; OK : le '
      'direct, sans détail', (tester) async {
    await pump(tester);
    await tester.tap(
      byKey(cell('9001', hour(0))),
      buttons: kSecondaryMouseButton,
    );
    await settle(tester);
    expect(byKey('live.guide.live'), findsOneWidget);
    await tester.tap(byKey('live.guide.live'));
    await settle(tester);
    expect(byKey('live.player'), findsOneWidget);
  });
}
