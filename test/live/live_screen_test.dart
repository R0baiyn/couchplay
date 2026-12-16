import 'dart:async';
import 'dart:io';

import 'package:couchplay/accounts/account.dart';
import 'package:couchplay/accounts/account_files.dart';
import 'package:couchplay/accounts/account_store.dart';
import 'package:couchplay/accounts/server_session.dart';
import 'package:couchplay/app.dart';
import 'package:couchplay/catalog/catalog_settings.dart';
import 'package:couchplay/downloads/downloads.dart';
import 'package:couchplay/format.dart';
import 'package:couchplay/library/library.dart';
import 'package:couchplay/library/library_store.dart';
import 'package:couchplay/live/channel.dart';
import 'package:couchplay/live/channel_list_view.dart';
import 'package:couchplay/live/guide.dart';
import 'package:couchplay/live/live_providers.dart';
import 'package:couchplay/live/live_screen.dart';
import 'package:couchplay/live/live_tuner.dart';
import 'package:couchplay/player/playback.dart';
import 'package:couchplay/server/models.dart';
import 'package:couchplay/server/server_client.dart';
import 'package:couchplay/television.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/catalog_app.dart' as shell;
import '../support/fake_downloads.dart';
import '../support/fake_playback.dart';
import '../support/fake_server.dart';
import '../support/fixed_guide.dart';
import '../support/settle.dart';

String _fixture(String name) =>
    File('test/fixtures/$name.json').readAsStringSync();

void main() {
  late Directory root;
  late HttpClientAdapter server;
  late FakePlayer player;

  FakeAdapter routes() => FakeAdapter.routes({
    'get_live_categories': _fixture('live_categories'),
    'get_live_streams': _fixture('live_streams'),
  });

  setUp(() {
    root = Directory.systemTemp.createTempSync('couchplay_live_screen_');
    server = routes();
  });
  tearDown(() => root.deleteSync(recursive: true));

  Future<void> pump(
    WidgetTester tester, {
    Size size = const Size(1280, 800),
    String? settings,
    String? library,
    List<Override> overrides = const [],
    Guide guide = Guide.empty,
    void Function()? onGuideRefresh,
    Widget home = const LiveScreen(),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    FlutterSecureStorage.setMockInitialValues({});
    // Créé dans l'horloge factice du test (voir `FakePlayer`).
    player = FakePlayer();
    final account = Directory('${root.path}/accounts/compte')
      ..createSync(recursive: true);
    if (settings != null) {
      File('${account.path}/catalog_settings.json').writeAsStringSync(settings);
    }
    if (library != null) {
      File('${account.path}/library.json').writeAsStringSync(library);
    }
    final store = await tester.runAsync(() async {
      final store = await AccountStore.open();
      await store.save(
        const AccountsState().withAccount(
          const Account(
            id: 'compte',
            name: 'Salon',
            // Une adresse IP : le lecteur n'a rien à résoudre par Cloudflare.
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
          // Guide vide par défaut : le vrai (30 Mo, 3e requête) est prouvé par
          // `test/live/guide_*_test.dart` ; il resterait en vol à la fin des tests.
          guideProvider.overrideWith(
            () => FixedGuide(guide, onRefresh: onGuideRefresh),
          ),
          ...overrides,
        ],
        child: CouchPlayApp(home: home),
      ),
    );
    await settle(tester);
  }

  Finder byKey(String key) => find.byKey(ValueKey(key));
  Finder inChannel(String id, Finder finder) =>
      find.descendant(of: byKey('live.channel.$id'), matching: finder);

  Future<void> tap(WidgetTester tester, String key) async {
    await tester.tap(byKey(key));
    await settle(tester);
  }

  /// Id de la chaîne qui a le focus, ou null.
  String? focused() {
    final context = FocusManager.instance.primaryFocus?.context;
    final key = context?.findAncestorWidgetOfExactType<ListTile>()?.key;
    return key is ValueKey<String> && key.value.startsWith('live.channel.')
        ? key.value.substring('live.channel.'.length)
        : null;
  }

  testWidgets('catégories visibles, et les chaînes de la première avec leur '
      'numéro et leur nom', (tester) async {
    await pump(tester);

    expect(byKey('live.categoryTile.104'), findsOneWidget);
    // FRANCE FHD (1) : réunie à FRANCE HD.
    expect(byKey('live.categoryTile.1'), findsNothing);
    expect(byKey('live.categoryTile.105'), findsOneWidget);
    // BELGIUM : masquée par le filtre du compte.
    expect(byKey('live.categoryTile.60'), findsNothing);
    // Deux versions : le nom sans qualité ; une seule : celui du serveur.
    expect(inChannel('9001', find.text('Chaîne 1')), findsOneWidget);
    expect(inChannel('9003', find.text('Chaîne 3 HD')), findsOneWidget);
    expect(inChannel('9001', find.text('1')), findsOneWidget);
    // Version FHD de la 9001.
    expect(byKey('live.channel.9006'), findsNothing);
    // SD, pas encore choisie.
    expect(byKey('live.channel.9008'), findsNothing);

    await tap(tester, 'live.categoryTile.105');
    expect(byKey('live.channel.9008'), findsOneWidget);
    expect(byKey('live.channel.9001'), findsNothing);
  });

  testWidgets('logo vide ou en échec : icône de repli', (tester) async {
    await pump(tester);
    // 9003 : sans logo. 9001 : adresse qui ne répond pas (400 en test).
    expect(inChannel('9003', find.byType(Image)), findsNothing);
    expect(inChannel('9003', find.byIcon(Icons.live_tv)), findsOneWidget);
    expect(inChannel('9001', find.byIcon(Icons.live_tv)), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('écran étroit : la catégorie se choisit dans le panneau', (
    tester,
  ) async {
    await pump(tester, size: const Size(360, 740));
    expect(byKey('live.categoryTile.104'), findsNothing);
    await tap(tester, 'live.categoryPicker');
    await tap(tester, 'live.categorySheetTile.105');
    expect(byKey('live.channel.9008'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('écran étroit, clavier : la catégorie choisie dans le panneau '
      'donne le focus à sa 1re chaîne', (tester) async {
    await pump(tester, size: const Size(360, 740));
    await tap(tester, 'live.categoryPicker');
    // Le panneau s'ouvre sur la catégorie affichée (104) ; la suivante : 105.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await settle(tester);
    final first = ProviderScope.containerOf(
      tester.element(find.byType(LiveScreen)),
    ).read(liveChannelsProvider('105')).requireValue.first;
    expect(focused(), first.id);
  });

  for (final (television, name) in [
    (true, 'télévision : catégories à gauche, comme sur PC'),
    (false, 'sinon : la catégorie se choisit dans le panneau'),
  ]) {
    testWidgets('960 de large, $name', (tester) async {
      await pump(
        tester,
        size: const Size(960, 540),
        overrides: [televisionProvider.overrideWithValue(television)],
      );
      expect(
        byKey('live.categoryTile.104'),
        television ? findsOneWidget : findsNothing,
      );
      expect(
        byKey('live.categoryPicker'),
        television ? findsNothing : findsOneWidget,
      );
      expect(byKey('live.channel.9001'), findsOneWidget);
    });
  }

  group('télécommande dans l\'accueil', () {
    shell.setUpCatalogApp();

    /// Ce qui a le focus : « rail », ou la Key de la rangée.
    String where() {
      final context = FocusManager.instance.primaryFocus!.context!;
      if (context.findAncestorWidgetOfExactType<NavigationRail>() != null) {
        return 'rail';
      }
      final key = context.findAncestorWidgetOfExactType<ListTile>()?.key;
      return key is ValueKey<String> ? key.value : '?';
    }

    testWidgets('télévision : ← depuis une chaîne va aux catégories, → '
        'revient aux chaînes, le rail reste atteignable', (tester) async {
      await shell.pumpApp(
        tester,
        size: const Size(960, 540),
        openMovies: false,
        overrides: [televisionProvider.overrideWithValue(true)],
      );
      Future<void> press(LogicalKeyboardKey key) async {
        await tester.sendKeyEvent(key);
        await settle(tester);
      }

      // Le focus part du rail, sur l'Accueil : descendre jusqu'à « TV ».
      for (var i = 0; i < 3; i++) {
        await press(LogicalKeyboardKey.arrowDown);
      }
      await press(LogicalKeyboardKey.select);
      expect(byKey('live.categoryTile.104'), findsOneWidget);

      await press(LogicalKeyboardKey.arrowRight);
      // 1re entrée du panneau : « Guide en grille », la 104 reste affichée.
      expect(where(), 'live.categoryTile.guide');
      await press(LogicalKeyboardKey.arrowRight);
      expect(where(), startsWith('live.channel.'));
      await press(LogicalKeyboardKey.arrowDown);
      final channel = where();
      expect(channel, startsWith('live.channel.'));

      await press(LogicalKeyboardKey.arrowLeft);
      expect(where(), startsWith('live.categoryTile.'));
      await press(LogicalKeyboardKey.arrowRight);
      expect(where(), channel);

      // Retour par une autre ligne : → sur une chaîne n'y rejoue pas
      // l'ancien ← (historique des flèches de Flutter).
      await press(LogicalKeyboardKey.arrowLeft);
      await press(LogicalKeyboardKey.arrowDown);
      await press(LogicalKeyboardKey.arrowRight);
      final other = where();
      expect(other, startsWith('live.channel.'));
      expect(other, isNot(channel));
      await press(LogicalKeyboardKey.arrowRight);
      expect(where(), other);

      // Après des allers-retours, un seul ← par zone.
      await press(LogicalKeyboardKey.arrowLeft);
      expect(where(), startsWith('live.categoryTile.'));
      await press(LogicalKeyboardKey.arrowLeft);
      expect(where(), 'rail');
      await press(LogicalKeyboardKey.arrowRight);
      expect(where(), startsWith('live.categoryTile.'));
    });
  });

  /// Chaînes dont le flux a été ouvert, dans l'ordre.
  List<String> opened() => [
    for (final url in player.urls) url.split('/').last.split('.').first,
  ];

  testWidgets('toucher une chaîne l\'ouvre', (tester) async {
    await pump(tester);
    await tap(tester, 'live.channel.9002');
    await tap(tester, 'live.version.9002');
    expect(byKey('live.player'), findsOneWidget);
    expect(opened(), ['9002']);
  });

  testWidgets('retour du lecteur : le focus sur la dernière chaîne regardée', (
    tester,
  ) async {
    await pump(tester);
    await tap(tester, 'live.channel.9001');
    await tap(tester, 'live.version.9001');
    // Zapping dans la catégorie affichée : 9001 → 9003.
    for (var i = 0; i < 2; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
    }
    await tester.pump(LiveTuner.zapDelay);
    await settle(tester);
    expect(opened(), ['9001', '9003']);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);

    expect(byKey('live.player'), findsNothing);
    expect(focused(), '9003');
  });

  testWidgets('clavier : les flèches parcourent la liste, OK ouvre', (
    tester,
  ) async {
    await pump(tester);
    for (var i = 0; focused() == null; i++) {
      if (i == 20) fail('aucune chaîne atteinte au clavier');
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    final first = focused()!;
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    final second = focused();
    expect(second, isNotNull);
    expect(second, isNot(first));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(focused(), first);
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await settle(tester);
    await tap(tester, 'live.version.$first');
    expect(byKey('live.player'), findsOneWidget);
    expect(opened(), [first]);
  });

  testWidgets('OK relâché puis renvoyé aussitôt (clavier qui répète) : la '
      'fenêtre des versions s\'ouvre et reste ; un nouvel OK choisit', (
    tester,
  ) async {
    await pump(tester);
    for (var i = 0; focused() != '9001'; i++) {
      if (i == 20) fail('chaîne jamais atteinte au clavier');
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    for (var i = 0; i < 5; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump(const Duration(milliseconds: 33));
    }
    await settle(tester);
    expect(byKey('live.version'), findsOneWidget);
    expect(opened(), isEmpty);

    await tester.pump(heldKeyGap);
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await settle(tester);
    expect(opened(), ['9001']);
  });

  testWidgets('erreur du serveur : « Réessayer » recharge', (tester) async {
    var broken = true;
    final online = routes();
    server = FakeAdapter(
      (options) => broken
          ? Future.value(ResponseBody.fromString('', 500))
          : online.fetch(options, null, null),
    );
    await pump(tester);
    expect(byKey('live.error'), findsOneWidget);

    broken = false;
    await tester.tap(
      find.descendant(
        of: byKey('live.error'),
        matching: byKey('catalog.errorRetry'),
      ),
    );
    await settle(tester);
    expect(byKey('live.error'), findsNothing);
    expect(byKey('live.channel.9001'), findsOneWidget);
  });

  testWidgets('« Actualiser » sans réseau : la liste reste, avec le bandeau '
      'hors ligne', (tester) async {
    var down = false;
    final online = routes();
    server = FakeAdapter((options) {
      if (down) {
        throw DioException(
          requestOptions: options,
          type: DioExceptionType.connectionError,
        );
      }
      return online.fetch(options, null, null);
    });
    await pump(tester);
    expect(byKey('live.offlineBanner'), findsNothing);

    down = true;
    await tap(tester, 'live.refresh');
    expect(byKey('live.offlineBanner'), findsOneWidget);
    expect(byKey('live.channel.9001'), findsOneWidget);
  });

  testWidgets('« Actualiser » recharge aussi le guide', (tester) async {
    var refreshes = 0;
    await pump(tester, onGuideRefresh: () => refreshes++);
    await tap(tester, 'live.refresh');
    expect(refreshes, 1);
  });

  testWidgets('aucune catégorie visible : renvoi vers les réglages', (
    tester,
  ) async {
    await pump(tester, settings: '{"tags":["ZZ"]}');
    expect(byKey('live.noCategory'), findsOneWidget);
    expect(find.textContaining('réglages'), findsOneWidget);
  });

  group('chaînes favorites et récentes', () {
    ProviderContainer container(WidgetTester tester) =>
        ProviderScope.containerOf(
          tester.element(find.byType(LiveScreen, skipOffstage: false)),
        );
    Library library(WidgetTester tester) =>
        container(tester).read(libraryProvider);

    testWidgets('cœur de la rangée : favorite ajoutée, entrée « Favorites » en '
        'tête, zapping dans les favorites', (tester) async {
      await pump(tester);
      expect(byKey('live.categoryTile.favorites'), findsNothing);

      await tap(tester, 'live.favorite.9003');
      await tap(tester, 'live.favorite.9001');
      expect(library(tester).channelFavorites.map((c) => c.id), [
        '9003',
        '9001',
      ]);
      expect(library(tester).favorites, isEmpty, reason: 'pas dans Ma liste');
      expect(inChannel('9001', find.byIcon(Icons.favorite)), findsOneWidget);
      expect(
        inChannel('9002', find.byIcon(Icons.favorite_border)),
        findsOneWidget,
      );
      final tiles = tester.widgetList<ListTile>(
        find.byWidgetPredicate(
          (w) =>
              w is ListTile &&
              w.key is ValueKey<String> &&
              (w.key! as ValueKey<String>).value.startsWith(
                'live.categoryTile.',
              ),
        ),
      );
      // Juste après les deux guides.
      expect(
        (tiles.elementAt(2).key! as ValueKey<String>).value,
        'live.categoryTile.favorites',
      );

      // Plus au catalogue du serveur : affichée telle qu'enregistrée.
      // Sans attendre l'écriture du fichier : hors de l'horloge factice.
      unawaited(
        container(tester)
            .read(libraryProvider.notifier)
            .addChannelFavorite(id: '777', name: 'Disparue'),
      );
      await tap(tester, 'live.categoryTile.favorites');
      expect(inChannel('777', find.text('Disparue')), findsOneWidget);
      // Par numéro, pas par ordre d'ajout, sans numéro à la fin ; 9002 n'y
      // est pas.
      expect(byKey('live.channel.9002'), findsNothing);
      expect(
        tester.getTopLeft(byKey('live.channel.9001')).dy,
        lessThan(tester.getTopLeft(byKey('live.channel.9003')).dy),
      );
      expect(
        tester.getTopLeft(byKey('live.channel.9003')).dy,
        lessThan(tester.getTopLeft(byKey('live.channel.777')).dy),
      );
      await tap(tester, 'live.channel.9001');
      await tap(tester, 'live.version.9001');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump(LiveTuner.zapDelay);
      await settle(tester);
      expect(opened(), ['9001', '9003']);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);

      // Retirer la dernière : l'entrée disparaît, la suivante la remplace,
      // « Récentes » (9001 et 9003 viennent d'être regardées).
      for (final id in ['9001', '9003', '777']) {
        await tap(tester, 'live.favorite.$id');
      }
      expect(byKey('live.categoryTile.favorites'), findsNothing);
      expect(byKey('live.channel.9001'), findsOneWidget);
      expect(byKey('live.channel.9003'), findsOneWidget);
      expect(byKey('live.channel.9002'), findsNothing);
    });

    testWidgets('deux versions enregistrées avant le regroupement : une seule '
        'entrée, et le cœur retire les deux', (tester) async {
      const saved =
          '[{"id":"9006","name":"Chaîne 1 FHD","at":"2026-11-25T20:00:00Z"},'
          '{"id":"9001","name":"Chaîne 1 HD","at":"2026-11-26T20:00:00Z"},'
          '{"id":"9007","name":"Chaîne 2 FHD","at":"2026-11-27T20:00:00Z"},'
          // D'une catégorie masquée, puis disparue du serveur.
          '{"id":"9016","name":"Chaîne 8","at":"2026-11-27T21:00:00Z"},'
          '{"id":"9999","name":"Perdue","at":"2026-11-27T22:00:00Z"}]';
      await pump(
        tester,
        library:
            '{"version":1,"favorites":{},"progress":{},'
            '"channels":{"favorites":$saved,"recent":$saved}}',
      );
      List<String> shown(Provider<AsyncValue<List<Channel>>> provider) => [
        for (final c in container(tester).read(provider).requireValue) c.id,
      ];
      const all = ['9001', '9002', '9016', '9999'];
      expect(shown(favoriteChannelsProvider), all);
      expect(shown(recentChannelsProvider), all);

      await tap(tester, 'live.categoryTile.favorites');
      expect(inChannel('9002', find.byIcon(Icons.favorite)), findsOneWidget);
      await tap(tester, 'live.favorite.9001');
      expect(library(tester).channelFavorites.map((c) => c.id), [
        '9007',
        '9016',
        '9999',
      ]);
      expect(byKey('live.channel.9001'), findsNothing);

      // Regardée : en tête des récentes, une seule fois.
      await tap(tester, 'live.categoryTile.recent');
      await tap(tester, 'live.channel.9001');
      await tap(tester, 'live.version.9001');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      expect(library(tester).recentChannels.map((c) => c.id), [
        '9001',
        '9007',
        '9016',
        '9999',
      ]);
      expect(focused(), '9001');

      // Retirée : toutes ses versions.
      await tester.longPress(byKey('live.channel.9002'));
      await settle(tester);
      await tap(tester, 'confirm.action');
      expect(library(tester).recentChannels.map((c) => c.id), [
        '9001',
        '9016',
        '9999',
      ]);
    });

    testWidgets('OK maintenu : favorite ajoutée puis retirée, avec un '
        'message ; le lecteur ne s\'ouvre pas', (tester) async {
      await pump(tester);
      for (var i = 0; focused() == null; i++) {
        if (i == 20) fail('aucune chaîne atteinte au clavier');
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
      }
      final id = focused()!;
      Future<void> hold() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.select);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
        await tester.pump();
      }

      await hold();
      expect(library(tester).isChannelFavorite(id), isTrue);
      expect(find.textContaining('ajoutée aux favorites'), findsOneWidget);
      expect(byKey('live.player'), findsNothing);
      await hold();
      expect(library(tester).isChannelFavorite(id), isFalse);
      expect(find.textContaining('retirée des favorites'), findsOneWidget);
      expect(opened(), isEmpty);
      // Les deux écritures de la bibliothèque finies avant le tearDown.
      await settle(tester);
    });

    testWidgets('flux démarré : en tête des récentes, au zapping aussi ; cœur '
        'du lecteur', (tester) async {
      await pump(tester);
      await tap(tester, 'live.channel.9001');
      await tap(tester, 'live.version.9001');
      expect(library(tester).recentChannels.map((c) => c.id), ['9001']);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump(LiveTuner.zapDelay);
      await settle(tester);
      expect(library(tester).recentChannels.map((c) => c.id), ['9002', '9001']);
      expect(library(tester).recentChannels.first.name, 'Chaîne 2');

      // Toucher l'image affiche les barres, avec le cœur.
      await tester.tap(byKey('live.player.video'));
      await tester.pump(const Duration(milliseconds: 400));
      await tap(tester, 'live.favorite.9002');
      expect(library(tester).isChannelFavorite('9002'), isTrue);
      expect(byKey('live.player'), findsOneWidget);
    });

    /// Récentes enregistrées sans attendre l'écriture du fichier : hors de
    /// l'horloge factice. La dernière donnée est la plus récente.
    Future<void> watched(WidgetTester tester, List<String> ids) async {
      for (final id in ids) {
        unawaited(
          container(tester)
              .read(libraryProvider.notifier)
              .addRecentChannel(id: id, name: 'Récente $id'),
        );
      }
      await settle(tester);
    }

    /// Entrées du choix de catégorie, de haut en bas.
    List<String> categories(WidgetTester tester) => [
      for (final tile in tester.widgetList<ListTile>(find.byType(ListTile)))
        if (tile.key case ValueKey<String>(:final value)
            when value.startsWith('live.categoryTile.'))
          value.substring('live.categoryTile.'.length),
    ];

    testWidgets('« Récentes » : seulement s\'il y en a, juste après '
        '« Favorites », la plus récente en premier', (tester) async {
      await pump(tester);
      expect(byKey('live.categoryTile.recent'), findsNothing);

      await watched(tester, ['9001', '9003']);
      // Juste après les deux guides.
      expect(categories(tester).elementAt(2), 'recent');
      unawaited(
        container(tester)
            .read(libraryProvider.notifier)
            .addChannelFavorite(id: '9002', name: 'Chaîne 2 HD'),
      );
      await settle(tester);
      expect(categories(tester).take(4), [
        'guide',
        'guideColumns',
        'favorites',
        'recent',
      ]);

      await tap(tester, 'live.categoryTile.recent');
      expect(byKey('live.channel.9002'), findsNothing);
      expect(
        tester.getTopLeft(byKey('live.channel.9003')).dy,
        lessThan(tester.getTopLeft(byKey('live.channel.9001')).dy),
      );
      // Les données du catalogue, pas le nom enregistré.
      expect(inChannel('9001', find.text('Chaîne 1')), findsOneWidget);

      // « Effacer l'historique » : l'entrée disparaît.
      unawaited(
        container(tester).read(libraryProvider.notifier).clearHistory(),
      );
      await settle(tester);
      expect(byKey('live.categoryTile.recent'), findsNothing);
      expect(byKey('live.categoryTile.favorites'), findsOneWidget);
    });

    testWidgets('« Récentes » : zapping dans la liste ouverte ; au retour, la '
        'chaîne regardée, montée en tête, a le focus', (tester) async {
      await pump(tester);
      await watched(tester, ['9001', '9003']);
      await tap(tester, 'live.categoryTile.recent');

      await tap(tester, 'live.channel.9003');
      // Après 9003 dans les récentes : 9001 (dans la catégorie, ce serait
      // 9004).
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump(LiveTuner.zapDelay);
      await settle(tester);
      expect(opened(), ['9003', '9001']);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);

      expect(focused(), '9001');
      expect(
        tester.getTopLeft(byKey('live.channel.9001')).dy,
        lessThan(tester.getTopLeft(byKey('live.channel.9003')).dy),
      );
    });

    /// Les deux formes d'un OK maintenu : celle d'une télécommande ou d'un
    /// clavier USB, et celle du clavier d'un ordinateur, où la répétition
    /// d'Android ouvre le menu puis la touche revient par paires relâchement
    /// et appui très rapprochées. Chacune finit par un relâchement.
    final holds = <String, Future<void> Function(WidgetTester)>{
      'appui, répétitions, un relâchement': (tester) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
        for (var i = 0; i < 5; i++) {
          await tester.sendKeyRepeatEvent(LogicalKeyboardKey.select);
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
      },
      'paires relâchement et appui': (tester) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.select);
        for (var i = 0; i < 20; i++) {
          await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
          await tester.pump(const Duration(milliseconds: 33));
        }
        await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
      },
    };
    for (final MapEntry(key: form, value: hold) in holds.entries) {
      testWidgets('OK maintenu ($form) : favorite, jamais de lancement ; un '
          'OK court et isolé ensuite ouvre', (tester) async {
        await pump(tester);
        for (var i = 0; focused() == null; i++) {
          if (i == 20) fail('aucune chaîne atteinte au clavier');
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
        }
        final id = focused()!;

        await hold(tester);
        await settle(tester);
        expect(library(tester).isChannelFavorite(id), isTrue);
        expect(byKey('live.player'), findsNothing);
        expect(opened(), isEmpty);

        await tester.pump(const Duration(milliseconds: 300));
        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await settle(tester);
        await tap(tester, 'live.version.$id');
        expect(opened(), [id]);
      });
    }

    final removal = find.text('Retirer des chaînes récentes ?');
    List<String> recent(WidgetTester tester) => [
      for (final c in library(tester).recentChannels) c.id,
    ];

    for (final MapEntry(key: form, value: hold) in holds.entries) {
      testWidgets('« Récentes », OK maintenu ($form) : retrait proposé, rien '
          'de validé ni lancé ; « Retirer » retire', (tester) async {
        await pump(tester);
        await watched(tester, ['9001', '9003']);
        await tap(tester, 'live.categoryTile.recent');
        for (var i = 0; focused() == null; i++) {
          if (i == 20) fail('aucune chaîne atteinte au clavier');
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
        }
        final id = focused()!;
        final other = id == '9001' ? '9003' : '9001';

        Future<void> holdThenWait() async {
          await hold(tester);
          await settle(tester);
          await tester.pump(const Duration(milliseconds: 300));
        }

        await holdThenWait();
        expect(removal, findsOneWidget);
        expect(recent(tester), ['9003', '9001']);
        expect(library(tester).channelFavorites, isEmpty);
        expect(opened(), isEmpty);

        // « Annuler » a le focus : un OK court ferme sans rien faire.
        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await settle(tester);
        expect(removal, findsNothing);
        expect(recent(tester), ['9003', '9001']);
        expect(focused(), id);

        await holdThenWait();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await settle(tester);
        expect(recent(tester), [other]);
        expect(byKey('live.channel.$id'), findsNothing);
        // La télécommande ne reste pas sans focus : la voisine le prend.
        expect(focused(), other);
        expect(opened(), isEmpty);
      });
    }

    testWidgets('« Récentes » : appui long ou touche Menu proposent le '
        'retrait ; ailleurs, ils gardent la favorite', (tester) async {
      await pump(tester);
      await watched(tester, ['9001']);
      await tap(tester, 'live.categoryTile.recent');

      await tester.longPress(byKey('live.channel.9001'));
      await settle(tester);
      expect(removal, findsOneWidget);
      await tap(tester, 'confirm.cancel');
      expect(recent(tester), ['9001']);

      for (var i = 0; focused() == null; i++) {
        if (i == 20) fail('aucune chaîne atteinte au clavier');
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      await settle(tester);
      expect(removal, findsOneWidget);
      await tap(tester, 'confirm.action');
      expect(recent(tester), isEmpty);
      // La dernière retirée : l'entrée disparaît, la 1re catégorie revient.
      expect(byKey('live.categoryTile.recent'), findsNothing);

      await tester.longPress(byKey('live.channel.9002'));
      await settle(tester);
      expect(removal, findsNothing);
      expect(library(tester).isChannelFavorite('9002'), isTrue);
    });

    /// Key de la rangée qui a le focus (chaîne ou entrée du panneau).
    String? focusedTile() {
      final context = FocusManager.instance.primaryFocus?.context;
      final key = context?.findAncestorWidgetOfExactType<ListTile>()?.key;
      return key is ValueKey<String> ? key.value : null;
    }

    Future<void> focusChannel(WidgetTester tester, String id) async {
      for (var i = 0; focused() != id; i++) {
        if (i == 20) fail('chaîne $id jamais atteinte au clavier');
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
      }
    }

    testWidgets('télécommande, dernière favorite retirée depuis « Favorites » '
        ': le focus va à l\'entrée qui prend sa place', (tester) async {
      await pump(tester);
      await tap(tester, 'live.favorite.9001');
      await tap(tester, 'live.categoryTile.favorites');
      await focusChannel(tester, '9001');

      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      await settle(tester);
      expect(library(tester).channelFavorites, isEmpty);
      // « Guide », « Favorites », « Replay » : « Replay » prend sa place.
      expect(focusedTile(), 'live.categoryTile.replay');
    });

    testWidgets('télécommande, dernière récente retirée depuis « Récentes » '
        ': le focus va à l\'entrée qui prend sa place', (tester) async {
      await pump(tester);
      await watched(tester, ['9001']);
      await tap(tester, 'live.categoryTile.recent');
      await focusChannel(tester, '9001');

      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      await settle(tester);
      await tap(tester, 'confirm.action');
      expect(recent(tester), isEmpty);
      expect(focusedTile(), 'live.categoryTile.replay');
    });
  });

  group('guide des programmes', () {
    final origin = DateTime.utc(2026, 11, 24, 12);
    late DateTime now;

    Guide guide({String suffix = ''}) => Guide(
      channels: const {'chaine1.test', 'chaine2.test', 'sansprogramme.test'},
      programmes: {
        'chaine1.test': [
          programmeAt(origin, -600, 90, 'Journal$suffix'),
          programmeAt(origin, 90, 1800, 'Météo$suffix'),
        ],
        // Trou : rien en cours, le suivant dans une heure.
        'chaine2.test': [programmeAt(origin, 3600, 7200, 'Film$suffix')],
      },
    );

    Future<void> pumpGuide(
      WidgetTester tester, {
      Size size = const Size(1280, 800),
      String suffix = '',
    }) {
      now = origin;
      return pump(
        tester,
        size: size,
        guide: guide(suffix: suffix),
        overrides: [guideNowProvider.overrideWithValue(() => now)],
      );
    }

    String? text(WidgetTester tester, String channel, String key) =>
        tester.widget<Text>(inChannel(channel, byKey(key))).data;

    testWidgets('en cours et à suivre sous le nom ; sans programme, aucun '
        'sous-titre', (tester) async {
      await pumpGuide(tester);

      expect(text(tester, '9001', 'live.onAir.current'), 'Journal');
      expect(
        text(tester, '9001', 'live.onAir.next'),
        '${formatClock(origin.add(const Duration(seconds: 90)))} Météo',
      );
      expect(inChannel('9001', byKey('live.onAir.progress')), findsOneWidget);
      // Dans un trou du guide : le suivant seul, sans barre.
      expect(inChannel('9002', byKey('live.onAir.current')), findsNothing);
      expect(inChannel('9002', byKey('live.onAir.progress')), findsNothing);
      expect(text(tester, '9002', 'live.onAir.next'), endsWith(' Film'));
      // Sans id de guide, id absent du guide, chaîne sans programme.
      for (final id in ['9003', '9004', '9005']) {
        expect(inChannel(id, byKey('live.onAir')), findsNothing, reason: id);
        final tile = tester.widget<ListTile>(byKey('live.channel.$id'));
        expect(tile.subtitle, isNull, reason: id);
      }
    });

    testWidgets('à la fin du programme, le suivant prend sa place', (
      tester,
    ) async {
      await pumpGuide(tester);
      expect(text(tester, '9001', 'live.onAir.current'), 'Journal');

      now = origin.add(const Duration(seconds: 89));
      await tester.pump(const Duration(seconds: 89));
      expect(text(tester, '9001', 'live.onAir.current'), 'Journal');

      now = origin.add(const Duration(seconds: 90));
      await tester.pump(const Duration(seconds: 1));
      expect(text(tester, '9001', 'live.onAir.current'), 'Météo');
      expect(inChannel('9001', byKey('live.onAir.next')), findsNothing);
    });

    testWidgets('téléphone, titres très longs : rien ne déborde', (
      tester,
    ) async {
      await pumpGuide(
        tester,
        size: const Size(360, 740),
        suffix: ' : une émission au titre beaucoup trop long pour la rangée',
      );
      expect(inChannel('9001', byKey('live.onAir.current')), findsOneWidget);
      expect(inChannel('9001', byKey('live.onAir.next')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('Replay', () {
    /// Entrées du panneau des catégories, de haut en bas.
    List<String> categories(WidgetTester tester) => [
      for (final tile in tester.widgetList<ListTile>(find.byType(ListTile)))
        if (tile.key case ValueKey<String>(:final value)
            when value.startsWith('live.categoryTile.'))
          value.substring('live.categoryTile.'.length),
    ];

    testWidgets('entrée « Replay » juste après « Récentes », jamais celle '
        'ouverte à l\'arrivée', (tester) async {
      await pump(tester);
      // 9001 et 9002 (catégorie 104) ont une archive.
      // Après les deux guides.
      expect(categories(tester).take(4), [
        'guide',
        'guideColumns',
        'replay',
        '104',
      ]);
      // L'arrivée reste sur la 1re vraie catégorie : le direct.
      expect(byKey('live.channel.9003'), findsOneWidget);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(LiveScreen)),
      );
      unawaited(
        container
            .read(libraryProvider.notifier)
            .addRecentChannel(id: '9006', name: 'Récente'),
      );
      await settle(tester);
      expect(categories(tester).take(5), [
        'guide',
        'guideColumns',
        'recent',
        'replay',
        '104',
      ]);
    });

    testWidgets('sans chaîne à archive dans les catégories visibles : pas '
        'd\'entrée « Replay »', (tester) async {
      await pump(
        tester,
        // 9001 et 9002 (104), 9011 (12) : les seules à archive.
        settings:
            '{"tags":["FR"],"overrides":{"live:104":false,"live:12":false}}',
      );
      expect(byKey('live.categoryTile.1'), findsOneWidget);
      expect(byKey('live.categoryTile.104'), findsNothing);
      expect(byKey('live.categoryTile.replay'), findsNothing);
    });

    testWidgets('« Replay » : les chaînes à archive par numéro, avec ⟲ ; '
        'pas de ⟲ dans une catégorie ordinaire (D-108)', (tester) async {
      await pump(tester);
      // 9001 a une archive, dans la catégorie ordinaire 104.
      expect(byKey('live.channel.9001'), findsOneWidget);
      expect(inChannel('9001', find.byIcon(Icons.replay)), findsNothing);

      await tap(tester, 'live.categoryTile.replay');
      expect(inChannel('9001', find.byIcon(Icons.replay)), findsOneWidget);
      expect(byKey('live.channel.9001'), findsOneWidget);
      expect(byKey('live.channel.9002'), findsOneWidget);
      expect(byKey('live.channel.9003'), findsNothing);
      expect(
        tester.getTopLeft(byKey('live.channel.9001')).dy,
        lessThan(tester.getTopLeft(byKey('live.channel.9002')).dy),
      );
    });

    testWidgets('dans « Replay », toucher une chaîne ouvre sa page, pas le '
        'direct ; ailleurs, le direct', (tester) async {
      await pump(tester);
      await tap(tester, 'live.categoryTile.replay');
      await tap(tester, 'live.channel.9002');
      expect(byKey('live.replay'), findsOneWidget);
      expect(byKey('live.player'), findsNothing);
      expect(opened(), isEmpty);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      expect(byKey('live.replay'), findsNothing);
      expect(focused(), '9002');

      await tap(tester, 'live.categoryTile.104');
      await tap(tester, 'live.channel.9002');
      await tap(tester, 'live.version.9002');
      expect(byKey('live.player'), findsOneWidget);
      expect(opened(), ['9002']);
    });
  });

  group('en-tête de l’app (S090)', () {
    shell.setUpCatalogApp();

    testWidgets('téléphone 360 dp : le titre reste dans l’en-tête avec les '
        'boutons de l’app, sans bouton de guide, rien ne déborde', (
      tester,
    ) async {
      await shell.pumpApp(
        tester,
        size: const Size(360, 740),
        openMovies: false,
      );
      await tester.tap(byKey('shell.tabLive'));
      await settle(tester);
      final button = tester.getRect(byKey('live.refresh'));
      final title = tester.getRect(find.text('TV').first);
      expect(byKey('live.guide.open'), findsNothing);
      expect(find.text('Guide TV'), findsNothing);
      expect(title.left, greaterThanOrEqualTo(0));
      expect(title.right, lessThanOrEqualTo(button.left));
      expect(button.right, lessThanOrEqualTo(360));
      expect(tester.takeException(), isNull);
    });
  });

  group('accès au guide (S090)', () {
    /// Key de la tuile ou du bouton qui a le focus, ou null.
    String? where() {
      final context = FocusManager.instance.primaryFocus?.context;
      final key =
          context?.findAncestorWidgetOfExactType<ListTile>()?.key ??
          context?.findAncestorWidgetOfExactType<TextButton>()?.key;
      return key is ValueKey<String> ? key.value : null;
    }

    testWidgets('un guide n’est jamais la catégorie d’arrivée ni de repli', (
      tester,
    ) async {
      await pump(
        tester,
        size: const Size(960, 540),
        overrides: [televisionProvider.overrideWithValue(true)],
      );
      bool selected(String id) =>
          tester.widget<ListTile>(byKey('live.categoryTile.$id')).selected;
      expect(selected('guide'), isFalse);
      expect(selected('guideColumns'), isFalse);
      expect(selected('104'), isTrue);
      expect(byKey('live.channel.9003'), findsOneWidget);
      // La catégorie affichée disparaît (filtre) : le repli n'est pas
      // un guide non plus.
      final container = ProviderScope.containerOf(
        tester.element(find.byType(LiveScreen)),
      );
      await tester.runAsync(
        () => container
            .read(catalogFilterProvider.notifier)
            .setLiveCategory(
              const Category(id: '104', name: 'FRANCE HD'),
              shown: false,
            ),
      );
      await settle(tester);
      expect(byKey('live.categoryTile.104'), findsNothing);
      expect(selected('guide'), isFalse);
      expect(selected('guideColumns'), isFalse);
      expect(byKey('live.guide'), findsNothing);
      expect(find.byType(ChannelTile), findsWidgets);
    });

    const entries = {
      'guide': ('Guide en grille', Icons.view_timeline, 'live.guide.grid'),
      'guideColumns': ('Guide en colonnes', Icons.view_column, 'live.columns'),
    };

    /// Les deux premières entrées de la liste [prefix], chacune avec son nom
    /// et son icône.
    void expectEntries(WidgetTester tester, String prefix) {
      final tiles = tester
          .widgetList<ListTile>(find.byType(ListTile))
          .map((t) => t.key)
          .whereType<ValueKey<String>>()
          .where((k) => k.value.startsWith(prefix));
      expect(tiles.take(2).map((k) => k.value), [
        for (final id in entries.keys) '$prefix$id',
      ]);
      for (final MapEntry(key: id, value: (name, icon, _)) in entries.entries) {
        for (final part in [find.text(name), find.byIcon(icon)]) {
          expect(
            find.descendant(of: byKey('$prefix$id'), matching: part),
            findsOneWidget,
          );
        }
      }
    }

    for (final MapEntry(key: id, value: (name, _, view)) in entries.entries) {
      testWidgets('entrée « $name » : ouvre sa présentation sans changer la '
          'catégorie, le focus revient sur l’entrée', (tester) async {
        await pump(
          tester,
          size: const Size(960, 540),
          overrides: [televisionProvider.overrideWithValue(true)],
        );
        expectEntries(tester, 'live.categoryTile.');
        final tile = byKey('live.categoryTile.$id');

        await tester.sendKeyEvent(LogicalKeyboardKey.shiftLeft);
        Focus.of(
          tester.element(find.descendant(of: tile, matching: find.text(name))),
        ).requestFocus();
        await settle(tester);
        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await settle(tester);
        expect(byKey('live.guide'), findsOneWidget);
        expect(byKey(view), findsOneWidget);
        expect(find.text('Guide · FRANCE'), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await settle(tester);
        expect(byKey('live.guide'), findsNothing);
        expect(where(), 'live.categoryTile.$id');
        // La catégorie affichée n'a pas changé.
        expect(byKey('live.channel.9003'), findsOneWidget);
        final selected = tester.widget<ListTile>(
          byKey('live.categoryTile.104'),
        );
        expect(selected.selected, isTrue);
      });

      testWidgets('téléphone : « $name » en tête du panneau, ouvre sa '
          'présentation sans changer la catégorie', (tester) async {
        await pump(tester, size: const Size(360, 740));
        await tap(tester, 'live.categoryPicker');
        expectEntries(tester, 'live.categorySheetTile.');
        await tap(tester, 'live.categorySheetTile.$id');
        expect(byKey('live.guide'), findsOneWidget);
        expect(byKey(view), findsOneWidget);
        expect(find.text('Guide · FRANCE'), findsOneWidget);

        await tester.pageBack();
        await settle(tester);
        expect(byKey('live.guide'), findsNothing);
        expect(
          find.descendant(
            of: byKey('live.categoryPicker'),
            matching: find.text('FRANCE'),
          ),
          findsOneWidget,
        );
      });
    }
  });
}
