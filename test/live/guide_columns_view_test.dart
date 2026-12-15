import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:couchplay/accounts/account.dart';
import 'package:couchplay/accounts/account_files.dart';
import 'package:couchplay/accounts/account_store.dart';
import 'package:couchplay/accounts/app_settings.dart';
import 'package:couchplay/accounts/server_session.dart';
import 'package:couchplay/app.dart';
import 'package:couchplay/catalog/catalog_repository.dart';
import 'package:couchplay/downloads/downloads.dart';
import 'package:couchplay/format.dart';
import 'package:couchplay/library/library.dart';
import 'package:couchplay/library/library_store.dart';
import 'package:couchplay/live/guide.dart';
import 'package:couchplay/live/guide_column_card.dart';
import 'package:couchplay/live/live_providers.dart';
import 'package:couchplay/live/live_screen.dart';
import 'package:couchplay/live/live_tuner.dart';
import 'package:couchplay/live/replay_providers.dart';
import 'package:couchplay/live/replay_repository.dart';
import 'package:couchplay/player/playback.dart';
import 'package:couchplay/server/server_client.dart';
import 'package:couchplay/television.dart';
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

/// Guide que le test change en route.
final class _Guide extends GuideNotifier {
  _Guide(this.guide);

  Guide Function() guide;

  @override
  Future<Loaded<Guide>> build() async => Loaded(guide());
}

void main() {
  // Ids des chaînes, dans l'ordre : 9001, 9002 et 20000… ont 3 jours
  // d'archive ; 9003 n'en a pas, 9004 n'a pas de guide.
  final ids = [
    '9001',
    '9002',
    '9003',
    '9004',
    for (var i = 0; i < 30; i++) '${20000 + i}',
  ];
  final day = DateTime.utc(2026, 11, 25, 20);
  DateTime hour(int hours) => day.subtract(Duration(hours: hours));
  String label(int h) => '${hour(h).day}/${hour(h).hour}';

  String streams(List<String> ids) => jsonEncode([
    for (final id in ids)
      {
        'num': int.parse(id),
        'name': 'Chaîne $id',
        'stream_type': 'live',
        'stream_id': int.parse(id),
        if (id != '9004') 'epg_channel_id': 'c$id.test',
        'category_id': '104',
        'tv_archive': id == '9003' ? 0 : 1,
        'tv_archive_duration': id == '9003' ? '0' : '3',
      },
  ]);

  /// Une émission par heure, de [past] heures avant 20:00 à [future] après.
  Guide hourly({int past = 5, int future = 12}) => Guide(
    channels: {for (final id in ids) 'c$id.test'},
    programmes: {
      for (final id in ids)
        if (id != '9004')
          'c$id.test': [
            for (var h = past; h > -future; h--)
              Programme(
                start: hour(h),
                stop: hour(h - 1),
                title: 'Émission ${label(h)}',
              ),
          ],
    },
  );

  String two(int n) => n.toString().padLeft(2, '0');
  String table() => jsonEncode({
    'epg_listings': [
      for (var h = 72; h > -3; h--)
        {
          'title': base64.encode(utf8.encode('Ancien ${label(h)}')),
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
  late FakePlayer player;
  late List<String> asked;
  late List<String> shownIds;
  late Completer<void>? gate;
  late DateTime now;
  late Guide guide;

  setUp(() {
    root = Directory.systemTemp.createTempSync('couchplay_columns_');
    asked = [];
    shownIds = ids;
    gate = null;
    now = DateTime.utc(2026, 11, 25, 20, 10);
    guide = hourly();
  });
  tearDown(() => root.deleteSync(recursive: true));

  final server = FakeAdapter((options) async {
    switch (options.uri.queryParameters['action']) {
      case 'get_live_categories':
        return ResponseBody.fromString(
          File('test/fixtures/live_categories.json').readAsStringSync(),
          200,
        );
      case 'get_live_streams':
        return ResponseBody.fromString(streams(shownIds), 200);
      case 'get_simple_data_table':
        asked.add(options.uri.queryParameters['stream_id'] ?? '');
        await gate?.future;
        return ResponseBody.fromString(table(), 200);
    }
    return ResponseBody.fromString('', 404);
  });

  Finder byKey(String key) => find.byKey(ValueKey(key));
  String card(String channel, int hours) =>
      'live.columns.$channel.${hour(hours).millisecondsSinceEpoch ~/ 1000}';
  String header(String channel) => 'live.columns.channel.$channel';

  /// Key de la carte, de l'en-tête ou du bouton qui a le focus, ou null.
  String? focused() {
    final context = FocusManager.instance.primaryFocus?.context;
    final key =
        (context?.findAncestorWidgetOfExactType<GuideColumnCard>() ??
                context?.findAncestorWidgetOfExactType<GuideColumnHeader>() ??
                context?.findAncestorWidgetOfExactType<TextButton>())
            ?.key;
    return key is ValueKey<String> ? key.value : null;
  }

  ProviderContainer container(WidgetTester tester) =>
      ProviderScope.containerOf(tester.element(find.byType(CouchPlayApp)));

  Future<void> pump(
    WidgetTester tester, {
    Size size = const Size(960, 540),
    bool columns = true,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    FlutterSecureStorage.setMockInitialValues({});
    player = FakePlayer();
    Directory('${root.path}/accounts/compte').createSync(recursive: true);
    final settings = File('${root.path}/settings.json')
      ..writeAsStringSync(jsonEncode({'guideColumns': columns}));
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
          appSettingsFileProvider.overrideWithValue(settings),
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
          guideProvider.overrideWith(() => _Guide(() => guide)),
          guideNowProvider.overrideWithValue(() => now),
        ],
        child: const CouchPlayApp(home: LiveScreen()),
      ),
    );
    await settle(tester);
    await tester.tap(byKey('live.guide.open'));
    await settle(tester);
  }

  Future<void> press(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyEvent(key);
    await tester.pumpAndSettle();
  }

  /// La vue posée, les demandes de passé parties et arrivées.
  Future<void> rest(WidgetTester tester) async {
    await tester.pump(GuidePast.settle);
    // Le client espace ses requêtes ; une colonne en vue à la fois.
    for (var i = 0; i < 6; i++) {
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 300));
    }
    await settle(tester);
  }

  /// [key] a le focus et se voit en entier sous les en-têtes.
  void expectHeld(WidgetTester tester, String key) {
    expect(focused(), key);
    final view = tester.getRect(byKey('live.columns'));
    final rect = tester.getRect(byKey(key));
    expect(
      rect.left >= view.left &&
          rect.right <= view.right + 0.01 &&
          rect.top >= view.top &&
          rect.bottom <= view.bottom + 0.01,
      isTrue,
      reason: '$rect hors de $view',
    );
  }

  List<String> opened() => [
    for (final url in player.urls) url.split('/').last.split('.').first,
  ];

  const up = LogicalKeyboardKey.arrowUp;
  const down = LogicalKeyboardKey.arrowDown;
  const left = LogicalKeyboardKey.arrowLeft;
  const right = LogicalKeyboardKey.arrowRight;
  const ok = LogicalKeyboardKey.select;

  testWidgets('chaque colonne s’ouvre sur son programme en cours, toutes les '
      'cartes de la même taille', (tester) async {
    await pump(tester);
    expectHeld(tester, card('9001', 0));
    final size = tester.getSize(byKey(card('9001', 0)));
    for (final id in ['9001', '9002', '9003']) {
      final top = tester.getRect(byKey(card(id, 0)));
      expect(top.top, tester.getRect(byKey(header(id))).bottom, reason: id);
      expect(top.size, size);
      expect(
        find.descendant(
          of: byKey(card(id, 0)),
          matching: byKey('live.columns.progress'),
        ),
        findsOneWidget,
      );
      expect(tester.getSize(byKey(card(id, -2))), size);
    }
    expect(
      find.descendant(
        of: byKey('live.columns.9004.empty'),
        matching: find.text('Pas de programme'),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('↑ ↓ : le passé, puis l’en-tête, puis les boutons ; ↓ revient à '
      'la même colonne, puis au programme en cours', (tester) async {
    await pump(tester);
    await press(tester, right);
    await press(tester, right);
    await press(tester, down);
    expectHeld(tester, card('9003', -1));
    for (var h = 0; h <= 5; h++) {
      await press(tester, up);
      expectHeld(tester, card('9003', h));
    }
    await press(tester, up);
    expectHeld(tester, header('9003'));
    await press(tester, up);
    expect(focused(), 'live.guide.now');
    await press(tester, right);
    expect(focused(), 'live.guide.layout');
    await press(tester, down);
    expectHeld(tester, header('9003'));
    await press(tester, down);
    expectHeld(tester, card('9003', 0));
  });

  testWidgets('↓ jusqu’au dernier programme, puis rien', (tester) async {
    await pump(tester);
    for (var i = 0; i < 11; i++) {
      await press(tester, down);
      expectHeld(tester, card('9001', -i - 1 < -11 ? -11 : -i - 1));
    }
    await press(tester, down);
    expectHeld(tester, card('9001', -11));
  });

  testWidgets('← → : la chaîne voisine sur son programme en cours, même '
      'défilée ; depuis un en-tête, l’en-tête voisin', (tester) async {
    await pump(tester);
    for (var i = 0; i < 3; i++) {
      await press(tester, up);
    }
    expectHeld(tester, card('9001', 3));
    await press(tester, right);
    expectHeld(tester, card('9002', 0));
    await press(tester, left);
    expectHeld(tester, card('9001', 0));
    // Au bord, rien.
    await press(tester, left);
    expectHeld(tester, card('9001', 0));

    await press(tester, LogicalKeyboardKey.contextMenu);
    for (final id in ids.skip(1).take(8)) {
      await press(tester, right);
      expectHeld(tester, header(id));
    }
    await press(tester, down);
    expectHeld(tester, card(ids[8], 0));
  });

  testWidgets('← → rapides : une colonne pas encore construite prend le '
      'focus', (tester) async {
    await pump(tester);
    for (var i = 0; i < 12; i++) {
      await tester.sendKeyEvent(right);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pumpAndSettle();
    expectHeld(tester, card(ids[12], 0));
  });

  testWidgets('Menu sur un programme : l’en-tête de sa chaîne', (tester) async {
    await pump(tester);
    for (var i = 0; i < 3; i++) {
      await press(tester, up);
    }
    await press(tester, LogicalKeyboardKey.contextMenu);
    expectHeld(tester, header('9001'));
    expect(byKey('live.guide.detail'), findsNothing);
  });

  testWidgets('OK maintenu : l’en-tête, sans lancer la chaîne à la fin du '
      'maintien ; un nouvel OK la lance', (tester) async {
    await pump(tester);
    await press(tester, down);
    await tester.sendKeyDownEvent(ok);
    for (var i = 0; i < 4; i++) {
      await tester.sendKeyRepeatEvent(ok);
      await tester.pump(const Duration(milliseconds: 50));
    }
    expectHeld(tester, header('9001'));
    await tester.sendKeyUpEvent(ok);
    // Un clavier qui répète par paires relâchement et appui.
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 30));
      await tester.sendKeyEvent(ok);
    }
    await settle(tester);
    expect(byKey('live.player'), findsNothing);
    expect(byKey('live.guide.detail'), findsNothing);
    expectHeld(tester, header('9001'));

    await tester.pump(heldKeyGap * 2);
    await tester.sendKeyEvent(ok);
    await settle(tester);
    expect(byKey('live.player'), findsOneWidget);
    expect(opened(), ['9001']);
  });

  testWidgets('OK sur le programme en cours : son détail ; au retour, la '
      'même carte', (tester) async {
    await pump(tester);
    await press(tester, ok);
    await settle(tester);
    expect(byKey('live.guide.detail'), findsOneWidget);
    expect(byKey('live.guide.restart'), findsOneWidget);
    expect(opened(), isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expectHeld(tester, card('9001', 0));
  });

  testWidgets('au doigt : appui long comme un toucher, programme passé → son '
      'replay, en-tête → le lecteur', (tester) async {
    await pump(tester);
    await tester.longPress(byKey(card('9002', -1)));
    await settle(tester);
    expect(byKey('live.guide.detail'), findsOneWidget);
    await tester.tap(find.text('Fermer'));
    await settle(tester);
    expectHeld(tester, card('9002', -1));

    await tester.drag(byKey(card('9002', -1)), const Offset(0, 200));
    await tester.pumpAndSettle();
    await tester.tap(byKey(card('9002', 1)));
    await settle(tester);
    expect(byKey('live.guide.replay'), findsOneWidget);
    await tester.tap(find.text('Fermer'));
    await settle(tester);

    await tester.tap(byKey(header('9003')));
    await settle(tester);
    expect(opened(), ['9003']);
  });

  testWidgets('retour du lecteur : le focus sur la dernière chaîne regardée', (
    tester,
  ) async {
    await pump(tester);
    await press(tester, LogicalKeyboardKey.contextMenu);
    await tester.sendKeyEvent(ok);
    await settle(tester);
    expect(opened(), ['9001']);
    for (var i = 0; i < 7; i++) {
      await tester.sendKeyEvent(down);
      await tester.pump();
    }
    await tester.pump(LiveTuner.zapDelay);
    await settle(tester);
    expect(opened(), ['9001', ids[7]]);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expectHeld(tester, header(ids[7]));
  });

  testWidgets('« Maintenant » : le programme en cours de la colonne tenue', (
    tester,
  ) async {
    await pump(tester);
    await press(tester, right);
    for (var i = 0; i < 8; i++) {
      await press(tester, down);
    }
    // Trois heures plus tard : le programme en cours n'est plus le même.
    now = now.add(const Duration(hours: 3));
    await tester.tap(byKey('live.guide.now'));
    await tester.pumpAndSettle();
    expectHeld(tester, card('9002', -3));
    expect(
      tester.getRect(byKey(card('9002', -3))).top,
      tester.getRect(byKey(header('9002'))).bottom,
    );
  });

  testWidgets('passé demandé seulement quand le haut approche, pour les '
      'colonnes en vue, une fois la vue posée', (tester) async {
    guide = hourly(past: 30);
    await pump(tester);
    await rest(tester);
    expect(asked, isEmpty, reason: 'le guide a déjà 30 h de passé');

    guide = hourly(past: 1);
    container(tester).invalidate(guideProvider);
    await tester.pump();
    // Colonnes traversées sans s'arrêter : rien pour elles.
    for (var i = 0; i < 12; i++) {
      await tester.sendKeyEvent(right);
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(asked, isEmpty);
    await tester.pumpAndSettle();
    await rest(tester);
    expect(asked, isNotEmpty);
    expect(asked.toSet().length, asked.length);
    expect(asked, isNot(contains('9001')));
    expect(asked, isNot(contains('9003')));
    expect(asked.length, lessThanOrEqualTo(5));
  });

  testWidgets('passé arrivé au-dessus : la carte tenue et sa place à l’écran '
      'ne changent pas', (tester) async {
    gate = Completer();
    guide = hourly(past: 3);
    await pump(tester);
    await press(tester, up);
    await press(tester, up);
    await tester.pump(GuidePast.settle);
    await tester.pump();
    expectHeld(tester, card('9001', 2));
    expect(asked, isNotEmpty);
    final before = tester.getRect(byKey(card('9001', 2)));
    final other = tester.getRect(byKey(card('9002', 0)));

    gate!.complete();
    await rest(tester);
    expectHeld(tester, card('9001', 2));
    expect(tester.getRect(byKey(card('9001', 2))), before);
    expect(tester.getRect(byKey(card('9002', 0))), other);
    // Il est bien là : ↑ remonte plus haut que le guide.
    for (var h = 3; h <= 8; h++) {
      await press(tester, up);
      expectHeld(tester, card('9001', h));
    }
  });

  testWidgets('premier programme pendant le chargement du passé : ↑ va à '
      'l’en-tête, qui garde le focus à l’arrivée', (tester) async {
    gate = Completer();
    guide = hourly(past: 1);
    await pump(tester);
    await press(tester, up);
    await tester.pump(GuidePast.settle);
    await tester.pump();
    expect(asked, isNotEmpty);
    await press(tester, up);
    expectHeld(tester, header('9001'));
    gate!.complete();
    await rest(tester);
    expectHeld(tester, header('9001'));
  });

  testWidgets('au doigt, loin de la colonne tenue : le passé arrivé ne ramène '
      'pas la vue', (tester) async {
    gate = Completer();
    guide = hourly(past: 1);
    await pump(tester);
    for (var i = 0; i < 4; i++) {
      await tester.drag(byKey('live.columns'), const Offset(-800, 0));
      await tester.pumpAndSettle();
    }
    expect(byKey(header('9001')), findsNothing);
    final at = tester.getRect(byKey(header(ids[16])));
    await tester.pump(GuidePast.settle);
    gate!.complete();
    await rest(tester);
    expect(asked, isNotEmpty);
    expect(tester.getRect(byKey(header(ids[16]))), at);
  });

  testWidgets('guide relu : le programme tenu garde le focus ; parti, celui '
      'en cours', (tester) async {
    await pump(tester);
    await press(tester, right);
    for (var i = 0; i < 3; i++) {
      await press(tester, down);
    }
    expectHeld(tester, card('9002', -3));
    guide = hourly(past: 2);
    container(tester).invalidate(guideProvider);
    await settle(tester);
    expectHeld(tester, card('9002', -3));

    // Le lendemain : l'ancien programme n'est plus dans le guide.
    now = now.add(const Duration(hours: 24));
    guide = Guide(
      channels: guide.channels,
      programmes: {
        for (final MapEntry(:key) in guide.programmes.entries)
          key: [
            for (var h = -22; h > -30; h--)
              Programme(start: hour(h), stop: hour(h - 1), title: 'Demain'),
          ],
      },
    );
    container(tester).invalidate(guideProvider);
    await settle(tester);
    expectHeld(tester, card('9002', -24));
  });

  testWidgets('chaînes changées : la colonne tenue garde le focus à son '
      'nouveau rang', (tester) async {
    shownIds = ids.skip(1).toList();
    await pump(tester);
    for (var i = 0; i < 5; i++) {
      await press(tester, right);
    }
    await press(tester, down);
    expectHeld(tester, card(ids[6], -1));
    shownIds = ids;
    unawaited(container(tester).read(liveCatalogProvider.notifier).refresh());
    await rest(tester);
    expect(byKey(header('9001')).evaluate().length, lessThanOrEqualTo(1));
    expectHeld(tester, card(ids[6], -1));
    await press(tester, left);
    expectHeld(tester, card(ids[5], 0));
  });

  testWidgets('bouton de présentation : colonnes, puis grille, et le choix '
      'est retenu à la réouverture', (tester) async {
    await pump(tester, columns: false, size: const Size(1280, 800));
    expect(byKey('live.columns'), findsNothing);
    Finder label(String text) => find.descendant(
      of: byKey('live.guide.layout'),
      matching: find.text(text),
    );
    expect(label('Colonnes'), findsOneWidget);
    await tester.tap(byKey('live.guide.layout'));
    await settle(tester);
    expect(byKey('live.guide.grid'), findsNothing);
    expect(label('Grille'), findsOneWidget);
    expectHeld(tester, card('9001', 0));

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expect(
      jsonDecode(File('${root.path}/settings.json').readAsStringSync()),
      containsPair('guideColumns', true),
    );
    await tester.tap(byKey('live.guide.open'));
    await settle(tester);
    expectHeld(tester, card('9001', 0));
    await tester.tap(byKey('live.guide.layout'));
    await settle(tester);
    expect(byKey('live.columns'), findsNothing);
    expect(byKey('live.guide.nowLine'), findsOneWidget);
  });

  testWidgets('marques d’un replay vu, et programme passé sans archive', (
    tester,
  ) async {
    await pump(tester);
    await press(tester, up);
    Finder mark(String id, IconData icon) =>
        find.descendant(of: byKey(card(id, 1)), matching: find.byIcon(icon));
    expect(mark('9001', Icons.replay), findsOneWidget);
    expect(mark('9001', Icons.check_circle), findsNothing);
    final library = container(tester).read(libraryProvider.notifier);
    unawaited(
      library.setWatched(
        PlayItem.replay(
          id: '9001',
          name: 'Chaîne 9001',
          replay: ReplaySlot(
            programme: 'Émission',
            start: hour(1),
            length: const Duration(hours: 1),
            serverOffset: Duration.zero,
            until: day.add(const Duration(days: 3)),
          ),
        ),
        watched: true,
      ),
    );
    await settle(tester);
    expect(mark('9001', Icons.check_circle), findsOneWidget);
    await press(tester, right);
    await press(tester, right);
    await press(tester, up);
    expectHeld(tester, card('9003', 1));
    expect(mark('9003', Icons.replay), findsNothing);
  });

  testWidgets('téléphone en portrait, 360 dp : deux colonnes entières, rien '
      'ne déborde, même en grand texte', (tester) async {
    await pump(tester, size: const Size(360, 740));
    final first = tester.getRect(byKey(header('9001')));
    final second = tester.getRect(byKey(header('9002')));
    expect(first.left, 0);
    expect(second.left, first.right);
    expect(second.right, 360);
    expect(tester.takeException(), isNull);

    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('téléphone : l’écran tourne pendant l’ouverture du lecteur et à '
      'sa fermeture, la chaîne regardée reste en vue', (tester) async {
    await pump(tester, size: const Size(360, 740));
    for (var i = 0; i < 25; i++) {
      await press(tester, right);
    }
    await press(tester, LogicalKeyboardKey.contextMenu);
    expectHeld(tester, header(ids[25]));
    // Le paysage arrive pendant l’animation, le guide encore dessous ; le
    // portrait, une fois le lecteur fermé.
    await tester.sendKeyEvent(ok);
    tester.view.physicalSize = const Size(740, 360);
    await tester.pump();
    await settle(tester);
    expect(byKey('live.player'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expect(byKey('live.player'), findsNothing);
    tester.view.physicalSize = const Size(360, 740);
    await settle(tester);
    expectHeld(tester, header(ids[25]));
  });

  testWidgets('tablette qui tourne : la colonne tenue reste en vue ; au doigt, '
      'la première visible le reste', (tester) async {
    await pump(tester, size: const Size(1280, 800));
    for (var i = 0; i < 8; i++) {
      await press(tester, right);
    }
    expectHeld(tester, card(ids[8], 0));
    tester.view.physicalSize = const Size(800, 1280);
    await settle(tester);
    expectHeld(tester, card(ids[8], 0));

    await tester.drag(byKey('live.columns'), const Offset(-2200, 0));
    await settle(tester);
    double left(String id) => tester.getRect(byKey(header(id))).left;
    final first = ids.firstWhere(
      (id) => byKey(header(id)).evaluate().isNotEmpty && left(id) > -220,
    );
    final part = left(first) / 220;
    tester.view.physicalSize = const Size(400, 800);
    await settle(tester);
    expect(left(first) / 200, moreOrLessEquals(part, epsilon: 0.01));
  });

  testWidgets('heure de début seule aujourd’hui, avec le jour sinon', (
    tester,
  ) async {
    guide = hourly(past: 30);
    await pump(tester);
    Finder text(int hours, String text) => find.descendant(
      of: byKey(card('9001', hours)),
      matching: find.text(text),
    );
    expect(text(0, formatClock(hour(0))), findsOneWidget);
    for (var i = 0; i < 24; i++) {
      await press(tester, up);
    }
    expect(
      text(24, '${formatClock(hour(24))} · ${formatDay(hour(24))}'),
      findsOneWidget,
    );
  });

  testWidgets('seules les colonnes et les cartes proches sont construites', (
    tester,
  ) async {
    guide = hourly(past: 72, future: 72);
    await pump(tester);
    final built = find.byType(GuideColumnCard, skipOffstage: false);
    expect(built.evaluate().length, inInclusiveRange(1, 120));
  });
}
