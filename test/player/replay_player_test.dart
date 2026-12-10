import 'dart:io';

import 'package:couchplay/accounts/account.dart';
import 'package:couchplay/accounts/account_files.dart';
import 'package:couchplay/accounts/account_store.dart';
import 'package:couchplay/accounts/server_session.dart';
import 'package:couchplay/app.dart';
import 'package:couchplay/catalog/player_launch.dart';
import 'package:couchplay/downloads/downloads.dart';
import 'package:couchplay/library/library.dart';
import 'package:couchplay/library/library_store.dart';
import 'package:couchplay/player/playback.dart';
import 'package:couchplay/player/player_next_up.dart';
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
import '../support/real_font.dart';

String _info({required int active}) =>
    '{"user_info":{"auth":1,"status":"Active",'
    '"active_cons":"$active","max_connections":"1"}}';

/// Replay d'un programme de [length] commencé à [start] (UTC), sur un
/// serveur à UTC + 1.
PlayItem _replay(
  DateTime start, {
  Duration length = const Duration(minutes: 45),
}) => PlayItem.replay(
  id: '9001',
  name: 'Chaîne A',
  replay: ReplaySlot(
    programme: 'Le journal',
    start: start,
    length: length,
    serverOffset: const Duration(hours: 1),
    until: start.add(const Duration(days: 10)),
  ),
);

/// Le journal de 20:00 (heure du serveur), fini depuis longtemps.
final _past = _replay(DateTime.utc(2026, 12, 4, 19));

/// Son adresse sur le compte d'essai : 45 min depuis 20:00, heure du
/// serveur.
const _pastUrl = 'http://127.0.0.1:9/timeshift/u/p/45/2026-12-04:20-00/9001.ts';

/// Où le serveur redirige chaque replay : un autre hôte, à nom (D-103).
const _redirect = 'http://localhost:9/t/v2.1.ab12/9001.ts';

/// La météo, juste après le journal : le programme suivant.
final _following = PlayItem.replay(
  id: '9001',
  name: 'Chaîne A',
  replay: ReplaySlot(
    programme: 'La météo',
    start: DateTime.utc(2026, 12, 4, 19, 45),
    length: const Duration(minutes: 10),
    serverOffset: const Duration(hours: 1),
    until: DateTime.utc(2026, 12, 14, 19, 45),
  ),
);

/// Ce que mpv reçoit : le nom résolu (`localhost`, sans réseau, tient lieu
/// de Cloudflare) et l'hôte de la redirection en `Host`.
const _target = 'http://127.0.0.1:9/t/v2.1.ab12/9001.ts';

const _cutMessage =
    'La lecture s\'est interrompue : le serveur a coupé la connexion.';

void main() {
  late Directory root;
  late FakePlayer player;
  late Playback playback;
  late ProviderContainer container;

  /// Le serveur du compte, vu par son `Dio` : chaque `/timeshift/…` répond
  /// 302 vers [_redirect].
  late FakeAdapter server;

  /// Le serveur refuse désormais le replay (404 : sorti de l'archive).
  var refused = false;

  /// Réponse aux infos du compte (`null` : 404), et le nombre de lectures.
  String? account;
  var accountReads = 0;

  setUp(() => root = Directory.systemTemp.createTempSync('couchplay_replay_'));
  tearDown(() {
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // Écriture encore en cours sous Windows : le dossier reste, sans effet.
    }
  });

  Finder byKey(String key) => find.byKey(ValueKey(key));

  /// Fait avancer l'horloge de [duration], puis quelques tours de vraie
  /// boucle : `Playback` et l'écriture de la bibliothèque attendent hors de
  /// l'horloge factice.
  Future<void> run(
    WidgetTester tester, [
    Duration duration = Duration.zero,
  ]) async {
    await tester.pump(duration);
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
  }

  Future<void> key(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyEvent(key);
    await run(tester);
  }

  /// Monte l'app d'essai : un bouton ouvre [item] par `openPlayer`, comme
  /// les écrans du replay le feront. Le fichier servi dure [file].
  Future<void> mount(
    WidgetTester tester,
    PlayItem item, {
    required Duration file,
    NextProgramme? Function(PlayItem item)? next,
  }) async {
    player = FakePlayer()..duration = file;
    refused = false;
    account = null;
    accountReads = 0;
    server = FakeAdapter((options) async {
      if (!refused && options.uri.path.contains('/timeshift/')) {
        return ResponseBody.fromString(
          '',
          302,
          headers: {
            'location': [_redirect],
          },
        );
      }
      if (options.uri.path.endsWith('/player_api.php')) {
        accountReads++;
        if (account case final body?) {
          return ResponseBody.fromString(body, 200);
        }
      }
      return ResponseBody.fromString('', 404);
    });
    playback = fakePlayback(player);
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    FlutterSecureStorage.setMockInitialValues({});
    final (store, files) = (await tester.runAsync(() async {
      final store = await AccountStore.open();
      await store.save(
        const AccountsState().withAccount(
          const Account(
            id: 'compte',
            name: 'Salon',
            // Une adresse IP : rien à résoudre par Cloudflare.
            host: 'http://127.0.0.1:9',
            username: 'u',
            password: 'p',
            userAgent: defaultUserAgent,
          ),
        ),
      );
      final files = AccountFiles(Directory('${root.path}/accounts'));
      await files.sync({'compte'});
      return (store, files);
    }))!;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          accountStoreProvider.overrideWithValue(store),
          accountFilesProvider.overrideWithValue(files),
          playbackProvider.overrideWithValue(playback),
          serverClientFactoryProvider.overrideWithValue(
            (account) => ServerClient(
              host: account.host,
              username: account.username,
              password: account.password,
              userAgent: account.userAgent,
              adapter: server,
            ),
          ),
          downloadsProvider.overrideWith(FakeDownloads.new),
          // Comme `main.dart` (D-113).
          connectionsFullProvider.overrideWith(accountConnectionsFull),
          if (next != null) nextProgrammeProvider.overrideWithValue(next),
        ],
        child: CouchPlayApp(
          home: Consumer(
            builder: (context, ref, _) => Scaffold(
              body: TextButton(
                key: const ValueKey('test.open'),
                onPressed: () => openPlayer(context, ref, item),
                child: const Text('Ouvrir'),
              ),
            ),
          ),
        ),
      ),
    );
    container = ProviderScope.containerOf(tester.element(byKey('test.open')));
    await run(tester);
  }

  /// Ouvre le lecteur ; la redirection passe par le `Dio` du compte, qui
  /// demande quelques tours de boucle de plus.
  Future<void> open(WidgetTester tester) async {
    await tester.tap(byKey('test.open'));
    await run(tester, const Duration(milliseconds: 400));
    await run(tester);
  }

  /// Ferme le lecteur par Échap et laisse finir l'arrêt et l'écriture.
  Future<void> close(WidgetTester tester) async {
    await key(tester, LogicalKeyboardKey.escape);
    await run(tester, const Duration(seconds: 1));
  }

  Progress? saved(PlayItem item) =>
      container.read(libraryProvider).progress[item.key];

  testWidgets('ouvre l\'adresse du replay à l\'heure du serveur, titre '
      'complet, barre sur la durée du programme', (tester) async {
    // Le fichier dure 40 s de plus que le programme (REPLAY.md point 6).
    await mount(tester, _past, file: const Duration(minutes: 45, seconds: 40));
    await open(tester);

    expect(server.last!.uri.toString(), _pastUrl);
    expect(player.urls, [_target]);
    expect(player.opened.single.httpHeaders?['Host'], 'localhost:9');
    expect(player.opened.single.start, isNull);
    expect(find.text(_past.title), findsOneWidget);
    expect(
      tester.widget<Text>(byKey('player.duration')).data,
      '45:00',
      reason: 'durée du programme, pas celle du fichier',
    );
    await close(tester);
  });

  testWidgets('reprise proposée ; la position part dans Media.start, '
      'l\'adresse garde le début du programme', (tester) async {
    await mount(tester, _past, file: const Duration(minutes: 45, seconds: 40));
    await tester.runAsync(
      () => container
          .read(libraryProvider.notifier)
          .saveProgress(
            _past,
            position: const Duration(minutes: 20),
            duration: const Duration(minutes: 45),
          ),
    );
    await open(tester);
    expect(byKey('player.resumeContinue'), findsOneWidget);
    await tester.tap(byKey('player.resumeContinue'));
    await run(tester, const Duration(milliseconds: 400));
    await run(tester);

    expect(server.last!.uri.toString(), _pastUrl);
    expect(player.urls, [_target]);
    expect(player.opened.single.start, const Duration(minutes: 20));
    await close(tester);
  });

  testWidgets('± 10 s : avance dans le même fichier, depuis la position du '
      'programme, sans rouvrir ; aussi au-delà de la fin du programme', (
    tester,
  ) async {
    await mount(tester, _past, file: const Duration(minutes: 45, seconds: 40));
    await open(tester);
    player.position = const Duration(minutes: 20);

    await key(tester, LogicalKeyboardKey.arrowRight);
    await key(tester, LogicalKeyboardKey.arrowRight);
    expect(player.seeks, [
      const Duration(minutes: 20, seconds: 10),
      const Duration(minutes: 20, seconds: 20),
    ]);

    // Dans les 40 s qui suivent le programme, +10 s avance toujours.
    player.position = const Duration(minutes: 45, seconds: 20);
    await key(tester, LogicalKeyboardKey.arrowRight);
    expect(player.seeks.last, const Duration(minutes: 45, seconds: 30));
    expect(player.urls, [_target], reason: 'pas de réouverture');
    expect(server.calls, 1);
    await close(tester);
  });

  testWidgets('barre glissée au bout : jamais au-delà du fichier servi', (
    tester,
  ) async {
    final start = DateTime.now().toUtc().subtract(const Duration(minutes: 13));
    final live = _replay(start, length: const Duration(minutes: 65));
    // Instantané jusqu'à la requête : 13 min sur 65.
    await mount(tester, live, file: const Duration(minutes: 13));
    await open(tester);
    expect(tester.widget<Text>(byKey('player.duration')).data, '1:05:00');

    await tester.drag(byKey('player.progress'), const Offset(2000, 0));
    await run(tester, const Duration(seconds: 1));
    expect(player.seeks.last, const Duration(minutes: 13));
    await close(tester);
  });

  testWidgets('progression : durée du programme ; ne recule pas au raccord, '
      'recule après un retour voulu', (tester) async {
    await mount(tester, _past, file: const Duration(minutes: 45, seconds: 40));
    await open(tester);

    player.position = const Duration(minutes: 5);
    player.announcePlaying(true);
    player.announcePlaying(false);
    await run(tester);
    expect(saved(_past)?.position, const Duration(minutes: 5));
    expect(saved(_past)?.duration, const Duration(minutes: 45));

    // Raccord : la position recule de 29 s sans qu'on ait rien demandé.
    player.position = const Duration(minutes: 4, seconds: 31);
    player.announcePlaying(true);
    player.announcePlaying(false);
    await run(tester);
    expect(saved(_past)?.position, const Duration(minutes: 5));

    // ← : recul voulu, enregistré.
    await key(tester, LogicalKeyboardKey.arrowLeft);
    expect(player.seeks.last, const Duration(minutes: 4, seconds: 21));
    await close(tester);
    expect(saved(_past)?.position, const Duration(minutes: 4, seconds: 21));
  });

  testWidgets('fin d\'un instantané au bord du direct : pas de « coupé », '
      'rouvre plus loin quand 1 min de plus est servie', (tester) async {
    final start = DateTime.now().toUtc().subtract(const Duration(minutes: 13));
    final live = _replay(start, length: const Duration(minutes: 65));
    await mount(tester, live, file: const Duration(minutes: 13));
    await open(tester);

    player
      ..position = const Duration(minutes: 13)
      ..cut();
    await run(tester);
    expect(find.text(_cutMessage), findsNothing);
    expect(player.urls, hasLength(1));

    await run(tester, const Duration(seconds: 61));
    await run(tester);
    expect(player.urls, hasLength(2));
    expect(player.urls.last, player.urls.first);
    expect(server.calls, 2, reason: 'adresse redemandée à chaque ouverture');
    expect(player.opened.last.start, const Duration(minutes: 13));
    await close(tester);
  });

  testWidgets('réouverture au bord refusée par le serveur : le message '
      's\'affiche', (tester) async {
    final start = DateTime.now().toUtc().subtract(const Duration(minutes: 13));
    final live = _replay(start, length: const Duration(minutes: 65));
    await mount(tester, live, file: const Duration(minutes: 13));
    await open(tester);
    player
      ..position = const Duration(minutes: 13)
      ..cut();
    await run(tester);
    refused = true;

    await run(tester, const Duration(seconds: 61));
    await run(tester);
    expect(server.calls, 2);
    expect(byKey('player.error'), findsOneWidget);
    await close(tester);
  });

  testWidgets('retour en arrière pendant l\'attente du bord : l\'attente '
      'est annulée, la lecture continue', (tester) async {
    final start = DateTime.now().toUtc().subtract(const Duration(minutes: 13));
    final live = _replay(start, length: const Duration(minutes: 65));
    await mount(tester, live, file: const Duration(minutes: 13));
    await open(tester);
    player
      ..position = const Duration(minutes: 13)
      ..cut();
    await run(tester);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    player.position = const Duration(minutes: 12);
    (player.stream as FakePlayerStream).completions.add(false);
    await run(tester);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await run(tester, const Duration(seconds: 61));
    expect(player.urls, hasLength(1), reason: 'pas de réouverture');
    await close(tester);
  });

  testWidgets('coupé par le serveur loin de la fin du fichier : même '
      'message que les films', (tester) async {
    await mount(tester, _past, file: const Duration(minutes: 45, seconds: 40));
    await open(tester);
    player
      ..position = const Duration(minutes: 10)
      ..cut();
    await run(tester);
    expect(find.text(_cutMessage), findsOneWidget);
    await close(tester);
  });

  testWidgets('un seul flux : le direct ouvert est fermé avant le replay', (
    tester,
  ) async {
    await mount(tester, _past, file: const Duration(minutes: 45, seconds: 40));
    await tester.runAsync(
      () => playback.open(
        PlayRequest(
          title: 'Chaîne A',
          url: Uri.parse(
            'http://127.0.0.1:9/live/u/p/9001.ts', // pre-push:allow : valeur de test fictive
          ),
          userAgent: defaultUserAgent,
        ),
      ),
    );
    final stops = player.stops;
    await open(tester);
    expect(player.urls.last, _target);
    expect(player.stops, greaterThan(stops));
    await close(tester);
  });

  group('refus du serveur (D-113)', () {
    const refusal = 'Le serveur refuse cette vidéo. Réessaie dans un moment.';

    Future<void> refusedPlay(WidgetTester tester, String? info) async {
      await mount(tester, _past, file: const Duration(minutes: 45));
      // Adresse obtenue, puis le flux refusé au lecteur (403).
      player.refuse = true;
      account = info;
      await open(tester);
      // Les nouvelles tentatives de `Playback.open` (une par seconde).
      await run(tester, const Duration(seconds: 1));
      await run(tester, const Duration(seconds: 1));
      await run(tester);
      expect(player.urls, hasLength(3));
    }

    testWidgets('compte à sa limite : relu une fois, le message le dit', (
      tester,
    ) async {
      await refusedPlay(tester, _info(active: 1));
      expect(find.text('$refusal ${PlaybackFailed.inUse}'), findsOneWidget);
      expect(accountReads, 1);
      await run(tester, const Duration(seconds: 30));
      expect(accountReads, 1, reason: 'aucune relance seule');
      await close(tester);
    });

    testWidgets('compte sous sa limite : le message seul', (tester) async {
      await refusedPlay(tester, _info(active: 0));
      expect(find.text(refusal), findsOneWidget);
      expect(accountReads, 1);
      await close(tester);
    });

    testWidgets('abonnement illisible : le message seul', (tester) async {
      await refusedPlay(tester, null);
      expect(find.text(refusal), findsOneWidget);
      await close(tester);
    });
  });

  group('programme suivant (D-098)', () {
    // Vraies largeurs de lettres : les boutons du panneau tiennent.
    setUpAll(loadRoboto);

    /// Après le journal vient [_following], en replay.
    NextProgramme? replayNext(PlayItem item) =>
        item.key == _past.key ? (item: _following, live: null) : null;

    /// Fin normale du fichier du journal, programme fini.
    Future<void> finish(WidgetTester tester) async {
      player
        ..position = const Duration(minutes: 45, seconds: 40)
        ..cut();
      await run(tester);
    }

    testWidgets('fin du replay : panneau « Programme suivant », le suivant '
        's\'ouvre seul après 10 s et sa progression s\'enregistre', (
      tester,
    ) async {
      await mount(
        tester,
        _past,
        file: const Duration(minutes: 45, seconds: 40),
        next: replayNext,
      );
      await open(tester);
      await finish(tester);
      expect(byKey('player.nextPanel'), findsOneWidget);
      expect(find.text('Programme suivant dans 10 s'), findsOneWidget);
      expect(find.text(_following.title), findsOneWidget);
      expect(find.text(_cutMessage), findsNothing);

      await run(tester, const Duration(seconds: 10));
      await run(tester, const Duration(milliseconds: 400));
      await run(tester);
      expect(byKey('player.nextPanel'), findsNothing);
      expect(player.urls, hasLength(2));
      expect(server.calls, 2);
      expect(
        server.last?.uri.path,
        '/timeshift/u/p/10/2026-12-04:20-45/9001.ts',
      );
      expect(player.opened.last.start, isNull, reason: 'depuis le début');

      player.position = const Duration(minutes: 2);
      await close(tester);
      expect(saved(_following)?.position, const Duration(minutes: 2));
      expect(saved(_past)?.watched, isTrue);
    });

    testWidgets('« Lire maintenant » ouvre tout de suite ; « Annuler » '
        'retire le panneau sans rien ouvrir', (tester) async {
      await mount(
        tester,
        _past,
        file: const Duration(minutes: 45, seconds: 40),
        next: replayNext,
      );
      await open(tester);
      // Fin de l'animation d'ouverture : les boutons sont à leur place.
      await run(tester, const Duration(seconds: 1));
      await finish(tester);
      await tester.tap(byKey('player.nextCancel'));
      await run(tester, const Duration(seconds: 11));
      expect(byKey('player.nextPanel'), findsNothing);
      expect(player.urls, hasLength(1));

      // Retour en arrière puis nouvelle fin : proposé de nouveau.
      await finish(tester);
      expect(byKey('player.nextPanel'), findsOneWidget);
      await tester.tap(byKey('player.nextPlay'));
      await run(tester, const Duration(milliseconds: 400));
      await run(tester);
      expect(player.urls, hasLength(2));
      await close(tester);
    });

    testWidgets('suivant en cours : le direct remplace le lecteur, dont le '
        'flux est arrêté', (tester) async {
      await mount(
        tester,
        _past,
        file: const Duration(minutes: 45, seconds: 40),
        next: (item) => (
          item: _following,
          live: (context) => Navigator.of(context).pushReplacement(
            MaterialPageRoute<void>(builder: (_) => const Text('direct')),
          ),
        ),
      );
      await open(tester);
      await finish(tester);
      expect(find.text('Programme suivant dans 10 s'), findsOneWidget);
      final stops = player.stops;

      await run(tester, const Duration(seconds: 10));
      await run(tester, const Duration(seconds: 1));
      expect(find.text('direct'), findsOneWidget);
      expect(find.byType(PlayerScreen), findsNothing);
      expect(player.urls, hasLength(1), reason: 'pas de replay ouvert');
      expect(player.stops, greaterThan(stops));
      expect(server.calls, 1);
    });

    testWidgets('sans programme suivant (par défaut) : aucun panneau, le '
        'lecteur reste sur la fin', (tester) async {
      await mount(
        tester,
        _past,
        file: const Duration(minutes: 45, seconds: 40),
      );
      await open(tester);
      await finish(tester);
      await run(tester, const Duration(seconds: 11));
      expect(byKey('player.nextPanel'), findsNothing);
      expect(find.byType(PlayerScreen), findsOneWidget);
      expect(player.urls, hasLength(1));
      await close(tester);
    });

    testWidgets('fin d\'un instantané au bord du direct : pas encore de '
        'suivant, le programme n\'est pas fini', (tester) async {
      final start = DateTime.now().toUtc().subtract(
        const Duration(minutes: 13),
      );
      final live = _replay(start, length: const Duration(minutes: 65));
      var asked = 0;
      await mount(
        tester,
        live,
        file: const Duration(minutes: 13),
        next: (item) {
          asked++;
          return (item: _following, live: null);
        },
      );
      await open(tester);
      player
        ..position = const Duration(minutes: 13)
        ..cut();
      await run(tester);
      expect(byKey('player.nextPanel'), findsNothing);
      expect(asked, 0);
      await close(tester);
    });
  });
}
