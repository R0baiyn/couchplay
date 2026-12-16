import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:couchplay/accounts/account.dart';
import 'package:couchplay/accounts/account_files.dart';
import 'package:couchplay/accounts/account_store.dart';
import 'package:couchplay/accounts/server_session.dart';
import 'package:couchplay/app.dart';
import 'package:couchplay/catalog/catalog_repository.dart';
import 'package:couchplay/downloads/downloads.dart';
import 'package:couchplay/format.dart';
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
import '../support/open_guide.dart';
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
  late DateTime now;
  late Guide guide;

  setUp(() {
    root = Directory.systemTemp.createTempSync('couchplay_columns_');
    asked = [];
    shownIds = ids;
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
          guideProvider.overrideWith(() => _Guide(() => guide)),
          guideNowProvider.overrideWithValue(() => now),
        ],
        child: const CouchPlayApp(home: LiveScreen()),
      ),
    );
    await settle(tester);
    await openGuideEntry(tester, columns: columns);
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

  testWidgets('↑ depuis le programme en cours : l’en-tête, puis les boutons ; '
      '↓ revient à la même colonne, puis au programme en cours', (
    tester,
  ) async {
    await pump(tester);
    await press(tester, right);
    await press(tester, right);
    await press(tester, down);
    await press(tester, down);
    expectHeld(tester, card('9003', -2));
    await press(tester, up);
    expectHeld(tester, card('9003', -1));
    await press(tester, up);
    expectHeld(tester, card('9003', 0));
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

  testWidgets('sans passé : ni carte finie, ni ⟲, ni demande au serveur, même '
      'pour une chaîne à archive', (tester) async {
    guide = hourly(past: 1);
    await pump(tester);
    await rest(tester);
    for (var i = 0; i < 6; i++) {
      await press(tester, right);
    }
    await rest(tester);
    expect(asked, isEmpty);
    for (final id in ids.skip(3).take(4)) {
      expect(byKey(card(id, 1)), findsNothing);
    }
    expect(
      find.descendant(
        of: byKey('live.guide'),
        matching: find.byIcon(Icons.replay),
      ),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('tout est fini : « Pas de programme », OK ouvre la chaîne', (
    tester,
  ) async {
    guide = hourly(future: 0);
    await pump(tester);
    expectHeld(tester, 'live.columns.9001.empty');
    await tester.sendKeyEvent(ok);
    await settle(tester);
    expect(opened(), ['9001']);
  });

  testWidgets('guide resté ouvert : la carte du dessus est finie, ↑ va à '
      'l’en-tête, ↓ au programme en cours', (tester) async {
    await pump(tester);
    await press(tester, down);
    await press(tester, down);
    now = now.add(const Duration(hours: 2));
    await press(tester, up);
    expectHeld(tester, header('9001'));
    await press(tester, down);
    expectHeld(tester, card('9001', -2));
    // Tenue, puis finie elle aussi : ↑ ne remonte pas dans le passé.
    now = now.add(const Duration(hours: 1));
    await press(tester, up);
    expectHeld(tester, header('9001'));
  });

  testWidgets('colonne construite bien après l’ouverture : elle commence au '
      'programme en cours', (tester) async {
    await pump(tester);
    now = now.add(const Duration(hours: 10));
    for (var i = 0; i < 12; i++) {
      await press(tester, right);
    }
    // Deux programmes restants, moins qu'un écran : rien au-dessus.
    expectHeld(tester, card(ids[12], -10));
    expect(
      tester.getRect(byKey(card(ids[12], -10))).top,
      tester.getRect(byKey(header(ids[12]))).bottom,
    );
    expect(byKey(card(ids[12], -9)), findsNothing);
  });

  testWidgets('programme fini hors de la vue : revenir des boutons mène à '
      'celui en cours', (tester) async {
    await pump(tester);
    await press(tester, up);
    await press(tester, down);
    expectHeld(tester, card('9001', 0));
    await tester.drag(byKey('live.columns'), const Offset(-3000, 0));
    await tester.pumpAndSettle();
    expect(byKey(header('9001')), findsNothing);
    now = now.add(const Duration(hours: 2));
    Focus.of(tester.element(find.text('Maintenant'))).requestFocus();
    await tester.pump();
    await press(tester, down);
    expectHeld(tester, card('9001', -2));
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
    for (var i = 0; i < 8; i++) {
      await press(tester, down);
    }
    expectHeld(tester, card('9001', -8));
    await press(tester, right);
    expectHeld(tester, card('9002', 0));
    await press(tester, left);
    expectHeld(tester, card('9001', 0));
    // Au bord, rien.
    await press(tester, left);
    expectHeld(tester, card('9001', 0));

    await press(tester, up);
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

  testWidgets('Menu sur un programme : son détail, comme OK', (tester) async {
    await pump(tester);
    await press(tester, down);
    await press(tester, LogicalKeyboardKey.contextMenu);
    expect(byKey('live.guide.detail'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expectHeld(tester, card('9001', -1));
  });

  testWidgets('OK maintenu sur un programme : son détail, une seule fois, et '
      'la fin du maintien n’y choisit rien', (tester) async {
    Future<void> hold() async {
      await tester.sendKeyDownEvent(ok);
      for (var i = 0; i < 8; i++) {
        await tester.sendKeyRepeatEvent(ok);
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.sendKeyUpEvent(ok);
      // Un clavier qui répète par paires relâchement et appui.
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 30));
        await tester.sendKeyEvent(ok);
      }
      await settle(tester);
    }

    await pump(tester);
    await hold();
    expect(byKey('live.guide.detail'), findsOneWidget);
    expect(opened(), isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expect(byKey('live.guide.detail'), findsNothing);
    expectHeld(tester, card('9001', 0));

    // Fermé par un OK maintenu : la carte retrouvée ne se rouvre pas.
    await press(tester, ok);
    Focus.of(tester.element(find.text('Fermer'))).requestFocus();
    await tester.pump(heldKeyGap * 2);
    await hold();
    expect(byKey('live.guide.detail'), findsNothing);
    expectHeld(tester, card('9001', 0));

    await tester.pump(heldKeyGap * 2);
    await press(tester, ok);
    expect(byKey('live.guide.detail'), findsOneWidget);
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

  testWidgets('au doigt : appui long comme un toucher, en-tête → le lecteur', (
    tester,
  ) async {
    await pump(tester);
    await tester.longPress(byKey(card('9002', -1)));
    await settle(tester);
    expect(byKey('live.guide.detail'), findsOneWidget);
    await tester.tap(find.text('Fermer'));
    await settle(tester);
    expectHeld(tester, card('9002', -1));

    await tester.tap(byKey(header('9003')));
    await settle(tester);
    expect(opened(), ['9003']);
  });

  testWidgets('retour du lecteur : le focus sur la dernière chaîne regardée', (
    tester,
  ) async {
    await pump(tester);
    await press(tester, up);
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

  testWidgets('au doigt, loin de la place tenue : un guide relu ne ramène pas '
      'la vue, et une colonne défilée garde ses cartes en place', (
    tester,
  ) async {
    await pump(tester);
    Focus.of(tester.element(find.text('Maintenant'))).requestFocus();
    await tester.drag(byKey('live.columns'), const Offset(-800, 0));
    await tester.pumpAndSettle();
    final held = ids[5];
    await tester.drag(byKey(card(held, -1)), const Offset(0, -300));
    await tester.pumpAndSettle();
    final before = tester.getRect(byKey(card(held, -5)));
    final other = tester.getRect(byKey(header(ids[6])));
    // Deux programmes finis entre-temps ne sont plus dans la colonne.
    now = now.add(const Duration(hours: 2));
    guide = hourly(past: 0);
    container(tester).invalidate(guideProvider);
    await settle(tester);
    expect(tester.getRect(byKey(header(ids[6]))), other);
    expect(tester.getRect(byKey(card(held, -5))), before);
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

  testWidgets('bouton de présentation : il ne change que l’écran ouvert', (
    tester,
  ) async {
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

    // Chaque entrée ouvre toujours la sienne.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    await openGuideEntry(tester);
    expect(byKey('live.guide.grid'), findsOneWidget);
    expect(byKey('live.columns'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    await openGuideEntry(tester, columns: true);
    expectHeld(tester, card('9001', 0));
    await tester.tap(byKey('live.guide.layout'));
    await settle(tester);
    expect(byKey('live.columns'), findsNothing);
    expect(byKey('live.guide.nowLine'), findsOneWidget);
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
    await press(tester, up);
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
    guide = hourly(future: 30);
    await pump(tester);
    Finder text(int hours, String text) => find.descendant(
      of: byKey(card('9001', hours)),
      matching: find.text(text),
    );
    expect(text(0, formatClock(hour(0))), findsOneWidget);
    for (var i = 0; i < 24; i++) {
      await press(tester, down);
    }
    expect(
      text(-24, '${formatClock(hour(-24))} · ${formatDay(hour(-24))}'),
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
