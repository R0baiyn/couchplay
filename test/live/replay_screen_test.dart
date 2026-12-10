import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:couchplay/accounts/account.dart';
import 'package:couchplay/accounts/account_files.dart';
import 'package:couchplay/accounts/account_store.dart';
import 'package:couchplay/accounts/server_session.dart';
import 'package:couchplay/app.dart';
import 'package:couchplay/downloads/downloads.dart';
import 'package:couchplay/focus_ring.dart';
import 'package:couchplay/library/library.dart';
import 'package:couchplay/library/library_store.dart';
import 'package:couchplay/live/channel.dart';
import 'package:couchplay/live/live_providers.dart';
import 'package:couchplay/live/replay_providers.dart';
import 'package:couchplay/live/replay_repository.dart';
import 'package:couchplay/live/replay_screen.dart';
import 'package:couchplay/player/playback.dart';
import 'package:couchplay/player/player_screen.dart';
import 'package:couchplay/server/server_client.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_downloads.dart';
import '../support/fake_playback.dart';
import '../support/fake_server.dart';
import '../support/settle.dart';

/// Jeudi 4 décembre 2026, 21:00, heure de l'appareil : les jours se
/// comptent en heure locale, quel que soit le fuseau de la machine.
final _now = DateTime(2026, 12, 4, 21);

/// Chaîne à 3 jours d'archive : limite au lundi 1er décembre, 21:00.
const _channel = Channel(id: '9002', name: 'Chaîne 2 HD', archiveDays: 3);

DateTime _at(int day, int hour, [int minute = 0]) =>
    DateTime(2026, 12, day, hour, minute);

/// Programmes de la grille : (début, fin, titre, heure texte du serveur).
final _grid = <(DateTime, DateTime, String, bool)>[
  (_at(1, 10), _at(1, 11), 'Avant la limite', true),
  (_at(2, 18), _at(2, 19), 'Mercredi soir', true),
  (_at(3, 23), _at(4, 0, 30), 'Nuit', true),
  (_at(4, 6), _at(4, 7), 'Matin', true),
  (_at(4, 8), _at(4, 9), 'Sans heure', false),
  (_at(4, 19), _at(4, 20, 30), 'Le journal', true),
  (_at(4, 20, 30), _at(4, 21, 30), 'En direct', true),
  (_at(4, 21, 30), _at(4, 22, 30), 'Plus tard', true),
];

String _two(int n) => n.toString().padLeft(2, '0');

/// Réponse de `get_simple_data_table` pour [_grid], serveur à UTC + 1.
String _table() => jsonEncode({
  'epg_listings': [
    for (final (start, stop, title, text) in _grid)
      {
        'title': base64.encode(utf8.encode(title)),
        'description': base64.encode(utf8.encode('Résumé de $title.')),
        if (text)
          'start': () {
            final t = start.toUtc().add(const Duration(hours: 1));
            return '${t.year}-${_two(t.month)}-${_two(t.day)} '
                '${_two(t.hour)}:${_two(t.minute)}:00';
          }(),
        'start_timestamp': start.millisecondsSinceEpoch ~/ 1000,
        'stop_timestamp': stop.millisecondsSinceEpoch ~/ 1000,
        'has_archive': stop.isBefore(_now) ? 1 : 0,
      },
  ],
});

String _key(DateTime start) =>
    'live.replay.programme.${start.millisecondsSinceEpoch ~/ 1000}';

void main() {
  late Directory root;
  late List<String> asked;
  late Completer<void>? gate;
  late bool failing;

  /// Heure de l'appareil, [_now] sauf si un test l'avance.
  late DateTime clock;

  setUp(() {
    root = Directory.systemTemp.createTempSync('couchplay_replay_screen_');
    asked = [];
    gate = null;
    failing = false;
    clock = _now;
  });
  tearDown(() => root.deleteSync(recursive: true));

  final server = FakeAdapter((options) async {
    if (options.uri.path.contains('/timeshift/')) {
      return ResponseBody.fromString(
        '',
        302,
        headers: {
          'location': ['http://127.0.0.1:9/t/v2.1.ab12/9002.ts'],
        },
      );
    }
    final action = options.uri.queryParameters['action'];
    if (action != 'get_simple_data_table') {
      return ResponseBody.fromString('', 404);
    }
    asked.add(options.uri.queryParameters['stream_id'] ?? '');
    await gate?.future;
    return failing
        ? ResponseBody.fromString('', 500)
        : ResponseBody.fromString(_table(), 200);
  });

  Future<void> pump(
    WidgetTester tester, {
    Size size = const Size(1280, 800),
    bool settled = true,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    FlutterSecureStorage.setMockInitialValues({});
    final player = FakePlayer();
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
              now: () => clock,
            );
          }),
          guideNowProvider.overrideWithValue(() => clock),
        ],
        child: const CouchPlayApp(home: ReplayScreen(channel: _channel)),
      ),
    );
    if (settled) await settle(tester);
  }

  Finder byKey(String key) => find.byKey(ValueKey(key));
  Finder inTile(DateTime start, Finder finder) =>
      find.descendant(of: byKey(_key(start)), matching: finder);
  ProviderContainer container(WidgetTester tester) =>
      ProviderScope.containerOf(tester.element(find.byType(ReplayScreen)));

  Future<void> tap(WidgetTester tester, String key) async {
    await tester.tap(byKey(key));
    await settle(tester);
  }

  /// Titres des programmes affichés, de haut en bas.
  List<String> titles(WidgetTester tester) => [
    for (final (start, _, title, _) in _grid)
      if (byKey(_key(start)).evaluate().isNotEmpty)
        (tester.getTopLeft(byKey(_key(start))).dy, title),
  ].sortedByFirst();

  testWidgets('en-tête : nom de la chaîne et ⟲ ; jours de l\'archive, '
      'd\'aujourd\'hui à la limite', (tester) async {
    await pump(tester);
    expect(find.text('Chaîne 2 HD'), findsOneWidget);
    expect(find.byIcon(Icons.replay), findsOneWidget);
    expect(asked, ['9002']);
    final days = [
      for (var i = 0; byKey('live.replay.day.$i').evaluate().isNotEmpty; i++)
        tester
            .widget<Text>(
              find.descendant(
                of: byKey('live.replay.day.$i'),
                matching: find.byType(Text),
              ),
            )
            .data,
    ];
    expect(days, ['Aujourd\'hui', 'Hier', 'mer. 2 déc.', 'mar. 1 déc.']);
  });

  testWidgets('aujourd\'hui : le programme en cours en tête avec « Reprendre '
      'au début », puis le passé du plus récent au plus ancien ; ni l\'avenir '
      'ni un programme sans heure du serveur', (tester) async {
    await pump(tester);
    expect(titles(tester), ['En direct', 'Le journal', 'Matin']);
    expect(
      inTile(_at(4, 20, 30), find.textContaining('Reprendre au début')),
      findsOneWidget,
    );
    expect(
      inTile(_at(4, 19), find.textContaining('Reprendre au début')),
      findsNothing,
    );
    // Heure, titre, durée, résumé.
    expect(inTile(_at(4, 19), find.textContaining('1 h 30')), findsOneWidget);
    expect(
      inTile(_at(4, 19), find.textContaining('Résumé de Le journal.')),
      findsOneWidget,
    );
  });

  testWidgets('autres jours : leurs programmes ; avant la limite de '
      'l\'archive, rien', (tester) async {
    await pump(tester);
    await tap(tester, 'live.replay.day.1');
    expect(titles(tester), ['Nuit']);
    await tap(tester, 'live.replay.day.2');
    expect(titles(tester), ['Mercredi soir']);
    await tap(tester, 'live.replay.day.3');
    expect(titles(tester), isEmpty);
    expect(find.text('Pas de programme ce jour-là.'), findsOneWidget);
  });

  testWidgets('replay commencé : « 12 min vues » ; vu : coché', (tester) async {
    await pump(tester);
    final notifier = container(tester).read(libraryProvider.notifier);
    PlayItem item(DateTime start) => replayItem(
      _channel,
      container(tester)
          .read(channelReplayProvider(_channel))
          .value!
          .firstWhere((p) => p.start.isAtSameMomentAs(start)),
    );
    unawaited(
      notifier.saveProgress(
        item(_at(4, 19)),
        position: const Duration(minutes: 12),
        duration: const Duration(minutes: 90),
      ),
    );
    unawaited(notifier.setWatched(item(_at(4, 6)), watched: true));
    await settle(tester);
    expect(
      inTile(_at(4, 19), find.textContaining('12 min vues')),
      findsOneWidget,
    );
    expect(inTile(_at(4, 19), find.byIcon(Icons.check_circle)), findsNothing);
    expect(inTile(_at(4, 6), find.byIcon(Icons.check_circle)), findsOneWidget);
    expect(inTile(_at(4, 6), find.textContaining('vues')), findsNothing);
  });

  testWidgets('chargement : barre de progression ; échec : « Réessayer » '
      'relit', (tester) async {
    gate = Completer();
    failing = true;
    await pump(tester, settled: false);
    await tester.pump();
    expect(byKey('live.replay.loading'), findsOneWidget);
    gate!.complete();
    await settle(tester);
    expect(byKey('live.replay.error'), findsOneWidget);

    failing = false;
    await tap(tester, 'catalog.errorRetry');
    expect(asked, ['9002', '9002']);
    expect(titles(tester), ['En direct', 'Le journal', 'Matin']);
  });

  testWidgets('« Actualiser » relit la grille, même dans l\'heure', (
    tester,
  ) async {
    await pump(tester);
    await tap(tester, 'live.replay.refresh');
    expect(asked, ['9002', '9002']);
    expect(titles(tester), ['En direct', 'Le journal', 'Matin']);
  });

  testWidgets('toucher un programme ouvre son replay ; commencé, la reprise '
      'est proposée', (tester) async {
    await pump(tester);
    await tap(tester, _key(_at(4, 20, 30)));
    final opened = tester.widget<PlayerScreen>(find.byType(PlayerScreen)).item;
    expect(
      opened.key,
      'replay:9002:${_at(4, 20, 30).millisecondsSinceEpoch ~/ 1000}',
    );
    expect(opened.name, 'Chaîne 2 HD');
    expect(opened.replay!.programme, 'En direct');
    expect(opened.replay!.length, const Duration(hours: 1));
    expect(opened.replay!.serverOffset, const Duration(hours: 1));
    expect(
      opened.replay!.until,
      _at(4, 20, 30).toUtc().add(const Duration(days: 3)),
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expect(find.byType(PlayerScreen), findsNothing);

    unawaited(
      container(tester)
          .read(libraryProvider.notifier)
          .saveProgress(
            replayItem(
              _channel,
              container(tester)
                  .read(channelReplayProvider(_channel))
                  .value!
                  .firstWhere((p) => p.start.isAtSameMomentAs(_at(4, 19))),
            ),
            position: const Duration(minutes: 12),
            duration: const Duration(minutes: 90),
          ),
    );
    await settle(tester);
    await tap(tester, _key(_at(4, 19)));
    expect(byKey('player.resumeContinue'), findsOneWidget);
    await tap(tester, 'player.resumeContinue');
    final screen = tester.widget<PlayerScreen>(find.byType(PlayerScreen));
    expect(screen.item.replay!.programme, 'Le journal');
    expect(screen.startAt, const Duration(minutes: 12));
  });

  group('page revue (D-113)', () {
    Future<void> escape(WidgetTester tester) async {
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      expect(find.byType(PlayerScreen), findsNothing);
    }

    /// L'app passe à l'arrière puis revient.
    Future<void> resume(WidgetTester tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await settle(tester);
    }

    testWidgets('retour du lecteur après plus d’1 h : relue, le replay '
        'expiré est retiré', (tester) async {
      // Limite de l'archive : lundi 1er, 09:00 ; puis 11:00.
      clock = _at(4, 9);
      await pump(tester);
      await tap(tester, 'live.replay.day.3');
      expect(titles(tester), ['Avant la limite']);
      await tap(tester, _key(_at(1, 10)));
      clock = _at(4, 11);
      await escape(tester);

      expect(asked, ['9002', '9002']);
      expect(titles(tester), isEmpty);
      expect(byKey('live.replay.empty'), findsOneWidget);
    });

    testWidgets('retour du lecteur avant 1 h : aucune requête', (tester) async {
      await pump(tester);
      await tap(tester, _key(_at(4, 19)));
      clock = _now.add(const Duration(minutes: 59));
      await escape(tester);
      expect(asked, ['9002']);
    });

    testWidgets('app revenue au premier plan : relue après plus d’1 h, pas '
        'avant', (tester) async {
      await pump(tester);
      clock = _now.add(const Duration(minutes: 30));
      await resume(tester);
      expect(asked, ['9002']);

      clock = _at(4, 23);
      await resume(tester);
      expect(asked, ['9002', '9002']);
      expect(titles(tester).first, 'Plus tard');
    });

    testWidgets('sans retour sur la page, rien ne part : pas de minuterie', (
      tester,
    ) async {
      await pump(tester);
      clock = _at(4, 23);
      await tester.pump(const Duration(hours: 2));
      await settle(tester);
      expect(asked, ['9002']);
    });
  });

  group('télécommande', () {
    /// Programme qui a le focus (titre), ou null.
    String? focused() {
      final context = FocusManager.instance.primaryFocus?.context;
      final key = context?.findAncestorWidgetOfExactType<ListTile>()?.key;
      for (final (start, _, title, _) in _grid) {
        if (key == ValueKey(_key(start))) return title;
      }
      return null;
    }

    Future<void> press(WidgetTester tester, LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      await settle(tester);
    }

    testWidgets('focus de départ sur le programme en cours ; ↓ ↑ dans la '
        'liste ; → ← changent de jour', (tester) async {
      await pump(tester);
      expect(focused(), 'En direct');
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(focused(), 'Le journal');
      await press(tester, LogicalKeyboardKey.arrowUp);
      expect(focused(), 'En direct');

      await press(tester, LogicalKeyboardKey.arrowRight);
      expect(focused(), 'Nuit');
      await press(tester, LogicalKeyboardKey.arrowRight);
      expect(focused(), 'Mercredi soir');
      await press(tester, LogicalKeyboardKey.arrowLeft);
      await press(tester, LogicalKeyboardKey.arrowLeft);
      expect(focused(), 'En direct');
      // Pas de jour avant aujourd'hui : rien ne bouge.
      await press(tester, LogicalKeyboardKey.arrowLeft);
      expect(focused(), 'En direct');
    });

    testWidgets('↑ depuis la liste va à la puce du jour choisi, pas à la '
        'plus proche', (tester) async {
      await pump(tester);
      String? chip() {
        final key = FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<ChoiceChip>()
            ?.key;
        return key is ValueKey<String> ? key.value : null;
      }

      for (final day in [1, 2]) {
        await press(tester, LogicalKeyboardKey.arrowRight);
        await press(tester, LogicalKeyboardKey.arrowUp);
        expect(chip(), 'live.replay.day.$day');
        await press(tester, LogicalKeyboardKey.arrowDown);
        expect(chip(), isNull, reason: 'retour dans la liste');
      }
    });

    testWidgets('↑ vers les jours : la puce qui a le focus a l’anneau '
        '(D-006)', (tester) async {
      await pump(tester);
      expect(focused(), 'En direct');
      await press(tester, LogicalKeyboardKey.arrowUp);
      final chip = FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<ChoiceChip>();
      expect(chip?.key, isA<ValueKey<String>>());
      final ring = find.descendant(
        of: find.byKey(chip!.key!),
        matching: find.byType(FocusRing),
      );
      expect(ring, findsOneWidget);
      expect(
        tester.renderObject(ring),
        paints..rrect(color: Colors.white, strokeWidth: focusRing.width),
      );
    });

    testWidgets('OK ouvre le programme ; au retour du lecteur, le focus lui '
        'revient', (tester) async {
      await pump(tester);
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.select);
      expect(find.byType(PlayerScreen), findsOneWidget);
      await press(tester, LogicalKeyboardKey.escape);
      expect(find.byType(PlayerScreen), findsNothing);
      expect(focused(), 'Le journal');
    });

    testWidgets('page relue au retour du lecteur, un programme de plus en '
        'tête : le focus reste sur le programme regardé', (tester) async {
      await pump(tester);
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.select);
      clock = _at(4, 23);
      await press(tester, LogicalKeyboardKey.escape);

      expect(asked, ['9002', '9002']);
      expect(titles(tester), ['Plus tard', 'En direct', 'Le journal', 'Matin']);
      expect(focused(), 'Le journal');
      await press(tester, LogicalKeyboardKey.arrowUp);
      expect(focused(), 'En direct');
    });
  });

  testWidgets('téléphone en portrait : jours en puces défilantes, rien ne '
      'déborde', (tester) async {
    await pump(tester, size: const Size(360, 740));
    expect(byKey('live.replay.day.0'), findsOneWidget);
    expect(titles(tester), ['En direct', 'Le journal', 'Matin']);
    expect(tester.takeException(), isNull);
  });
}

extension on List<(double, String)> {
  List<String> sortedByFirst() => ([
    ...this,
  ]..sort((a, b) => a.$1.compareTo(b.$1))).map((e) => e.$2).toList();
}
