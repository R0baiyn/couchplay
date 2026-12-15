import 'package:couchplay/app.dart';
import 'package:couchplay/downloads/downloads.dart';
import 'package:couchplay/library/library_store.dart';
import 'package:couchplay/live/channel.dart';
import 'package:couchplay/live/guide.dart';
import 'package:couchplay/live/live_player_screen.dart';
import 'package:couchplay/live/live_providers.dart';
import 'package:couchplay/live/live_tuner.dart';
import 'package:couchplay/live/replay_next.dart';
import 'package:couchplay/player/playback.dart';
import 'package:couchplay/television.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_downloads.dart';
import '../support/fake_playback.dart';
import '../support/fixed_guide.dart';
import '../support/library_container.dart';

/// Chaîne dont les versions sont [versions] (id → qualité), la première
/// étant la principale.
Channel _channel(int number, String name, Map<String, String> versions) {
  final all = [
    for (final MapEntry(key: id, value: quality) in versions.entries)
      Channel(id: id, name: '$name $quality', number: number),
  ];
  return all.length == 1 ? all.single : Channel.grouped(all.first, all);
}

final _channels = [
  _channel(1, 'Une', {'9001': 'HD', '9006': 'FHD', '9008': 'SD'}),
  _channel(2, 'Deux', {'9002': 'HD', '9007': 'FHD'}),
  _channel(3, 'Trois', {'9003': 'SD', '9013': 'HD'}),
  _channel(4, 'Quatre', {'9004': 'HD'}),
];

void main() {
  late FakePlayer player;
  late ProviderContainer container;

  Finder byKey(String key) => find.byKey(ValueKey(key));
  Finder banner(String text) => find.descendant(
    of: byKey('live.player.banner'),
    matching: find.text(text),
  );

  /// Versions dont le flux a été demandé, dans l'ordre.
  List<String> opened() => [
    for (final url in player.urls) url.split('/').last.split('.').first,
  ];
  List<String> chosen() => container.read(libraryProvider).channelVersions;

  /// Ligne de la fenêtre qui a le focus.
  Key? focusedTile() => FocusManager.instance.primaryFocus?.context
      ?.findAncestorWidgetOfExactType<ListTile>()
      ?.key;

  /// Comme `run` de `live_player_screen_test.dart` : horloge factice, puis
  /// quelques tours de vraie boucle pour les écoutes de `Playback`.
  Future<void> run(
    WidgetTester tester, [
    Duration duration = const Duration(milliseconds: 400),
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

  Future<void> tap(WidgetTester tester, String key) async {
    await tester.tap(byKey(key));
    await run(tester);
  }

  Future<void> close(WidgetTester tester) async {
    await key(tester, LogicalKeyboardKey.escape);
    await run(tester, const Duration(seconds: 1));
    expect(byKey('live.player'), findsNothing);
  }

  /// Un écran dont le bouton « test.open » ouvre la chaîne [start].
  Future<void> pump(
    WidgetTester tester, {
    int start = 0,
    bool television = false,
    Size size = const Size(1280, 720),
  }) async {
    player = FakePlayer();
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    container = await libraryContainer(
      tester,
      // Une adresse IP : rien à résoudre par Cloudflare.
      host: 'http://127.0.0.1:9',
      overrides: [
        playbackProvider.overrideWithValue(fakePlayback(player)),
        connectionsFullProvider.overrideWithValue(() async => false),
        downloadsProvider.overrideWith(FakeDownloads.new),
        televisionProvider.overrideWithValue(television),
        guideProvider.overrideWith(() => FixedGuide(Guide.empty)),
      ],
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: CouchPlayApp(
          home: Consumer(
            builder: (context, ref, _) => Scaffold(
              body: TextButton(
                key: const ValueKey('test.open'),
                onPressed: () =>
                    openLivePlayer(context, ref, _channels[start], _channels),
                child: const Text('Ouvrir'),
              ),
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('première ouverture : la fenêtre, puis la version choisie ; '
      'rouverte, la même sans question', (tester) async {
    await pump(tester);
    await tap(tester, 'test.open');
    expect(byKey('live.version'), findsOneWidget);
    expect(player.urls, isEmpty);
    for (final (id, label) in [
      ('9001', 'HD'),
      ('9006', 'FHD'),
      ('9008', 'SD'),
    ]) {
      expect(
        find.descendant(
          of: byKey('live.version.$id'),
          matching: find.text(label),
        ),
        findsOneWidget,
      );
    }
    // Le focus sur celle qui serait jouée sans choix : HD.
    expect(focusedTile(), const ValueKey('live.version.9001'));

    await tap(tester, 'live.version.9006');
    expect(opened(), ['9006']);
    expect(chosen(), ['9006']);
    expect(banner('1 · Une · FHD'), findsOneWidget);
    await close(tester);

    await tap(tester, 'test.open');
    expect(byKey('live.version'), findsNothing);
    expect(opened(), ['9006', '9006']);
    await close(tester);
  });

  testWidgets('fenêtre fermée par Échap : rien ne s\'ouvre, rien n\'est '
      'gardé', (tester) async {
    await pump(tester);
    await tap(tester, 'test.open');
    await key(tester, LogicalKeyboardKey.escape);
    expect(byKey('live.version'), findsNothing);
    expect(byKey('live.player'), findsNothing);
    expect(player.urls, isEmpty);
    expect(chosen(), isEmpty);
  });

  testWidgets('une seule version : ni question, ni bouton, ni version au '
      'bandeau', (tester) async {
    await pump(tester, start: 3);
    await tap(tester, 'test.open');
    expect(opened(), ['9004']);
    expect(banner('4 · Quatre HD'), findsOneWidget);
    expect(byKey('live.player.version'), findsNothing);
    await close(tester);
  });

  testWidgets('zapping : la qualité regardée, sinon HD, sinon le choix '
      'gardé ; rien n\'est enregistré', (tester) async {
    await pump(tester);
    await tap(tester, 'test.open');
    await tap(tester, 'live.version.9006');

    await key(tester, LogicalKeyboardKey.arrowDown);
    // Aperçu : la chaîne affichée ne joue pas encore.
    expect(banner('2 · Deux'), findsOneWidget);
    await run(tester, LiveTuner.zapDelay);
    expect(banner('2 · Deux · FHD'), findsOneWidget);
    await key(tester, LogicalKeyboardKey.arrowDown);
    await run(tester, LiveTuner.zapDelay);
    expect(opened(), ['9006', '9007', '9013']);
    expect(chosen(), ['9006']);

    // Coupure : la même version est rouverte.
    player.cut();
    await run(tester);
    await run(tester, LiveTuner.reconnectDelay);
    expect(opened().last, '9013');
    expect(opened(), hasLength(4));

    // De retour sur la première : son choix, pas la qualité regardée (HD).
    await key(tester, LogicalKeyboardKey.arrowUp);
    await key(tester, LogicalKeyboardKey.arrowUp);
    await run(tester, LiveTuner.zapDelay);
    expect(opened().last, '9006');
    expect(chosen(), ['9006']);
    await close(tester);
  });

  testWidgets('bouton « Version » : une ouverture de plus, le flux d\'avant '
      'fermé ; la même version ne fait rien', (tester) async {
    await pump(tester);
    await tap(tester, 'test.open');
    await tap(tester, 'live.version.9001');
    await tap(tester, 'live.player.video');
    await tap(tester, 'live.player.version');
    expect(focusedTile(), const ValueKey('live.version.9001'));
    expect(
      find.descendant(
        of: byKey('live.version.9001'),
        matching: find.byIcon(Icons.check),
      ),
      findsOneWidget,
    );
    final stops = player.stops;
    await tap(tester, 'live.version.9001');
    expect(opened(), ['9001']);
    expect(player.stops, stops);

    await tap(tester, 'live.player.version');
    await tap(tester, 'live.version.9008');
    await run(tester, const Duration(seconds: 2));
    expect(opened(), ['9001', '9008']);
    expect(player.stops, stops + 1);
    expect(chosen(), ['9008']);
    expect(byKey('live.player.error'), findsNothing);
    // Barres masquées ensuite : les touches reviennent à l'image.
    await run(tester, const Duration(seconds: 4));
    await key(tester, LogicalKeyboardKey.arrowDown);
    expect(banner('2 · Deux'), findsOneWidget);
    await close(tester);
  });

  testWidgets('fenêtre restée ouverte plus que les barres : elles reviennent '
      'avec le focus sur leur bouton', (tester) async {
    await pump(tester);
    await tap(tester, 'test.open');
    await tap(tester, 'live.version.9001');
    await tap(tester, 'live.player.video');
    await tap(tester, 'live.player.version');
    await run(tester, const Duration(seconds: 5));
    await key(tester, LogicalKeyboardKey.escape);
    expect(byKey('live.player'), findsOneWidget);
    expect(byKey('live.player.banner'), findsOneWidget);
    await run(tester, const Duration(seconds: 4));
    expect(byKey('live.player.banner'), findsNothing);
    await key(tester, LogicalKeyboardKey.arrowDown);
    expect(banner('2 · Deux'), findsOneWidget);
    await close(tester);
  });

  testWidgets('pendant l\'aperçu, le bouton vise la chaîne affichée', (
    tester,
  ) async {
    await pump(tester);
    await tap(tester, 'test.open');
    await tap(tester, 'live.version.9001');
    await tap(tester, 'live.player.video');
    await tester.tap(byKey('live.player.next'));
    await tester.pump();
    await tester.tap(byKey('live.player.version'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(byKey('live.version.9007'));
    await run(tester);
    await run(tester, LiveTuner.zapDelay);
    expect(opened(), ['9001', '9007']);
    expect(chosen(), ['9001', '9007']);
    await close(tester);
  });

  testWidgets('version refusée par le serveur : le message la nomme, et le '
      'bouton permet d\'en changer', (tester) async {
    await pump(tester);
    await tap(tester, 'test.open');
    player.refuse = true;
    await tap(tester, 'live.version.9006');
    await run(tester, const Duration(seconds: 1));
    await run(tester, const Duration(seconds: 1));
    expect(find.textContaining('1 · Une · FHD'), findsOneWidget);
    expect(opened().toSet(), {'9006'});

    player.refuse = false;
    await tap(tester, 'live.player.version');
    await tap(tester, 'live.version.9001');
    expect(byKey('live.player.error'), findsNothing);
    expect(opened().last, '9001');
    expect(chosen(), ['9001']);
    await key(tester, LogicalKeyboardKey.arrowDown);
    expect(banner('2 · Deux'), findsOneWidget);
    await close(tester);
  });

  testWidgets('TV : le bouton s\'atteint aux flèches ; OK maintenu dessus ne '
      'valide pas la fenêtre', (tester) async {
    await pump(tester, television: true);
    await tap(tester, 'test.open');
    await tap(tester, 'live.version.9001');
    await key(tester, LogicalKeyboardKey.select);
    bool onVersion() =>
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<IconButton>()
            ?.key ==
        const ValueKey('live.player.version');
    for (var i = 0; !onVersion(); i++) {
      if (i == 10) fail('bouton jamais atteint');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
    }
    await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
    await run(tester);
    expect(byKey('live.version'), findsOneWidget);
    for (var i = 0; i < 5; i++) {
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.select);
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
    await run(tester);
    expect(byKey('live.version'), findsOneWidget);

    await key(tester, LogicalKeyboardKey.arrowDown);
    await key(tester, LogicalKeyboardKey.select);
    expect(opened(), ['9001', '9006']);
    await close(tester);
  });

  testWidgets('direct à la suite d\'un replay : aucune question, HD', (
    tester,
  ) async {
    await pump(tester, start: 3);
    await tap(tester, 'test.open');
    replaceWithLivePlayer(
      tester.element(find.byType(LivePlayerScreen)),
      _channels[2],
      _channels,
    );
    await run(tester, const Duration(seconds: 1));
    expect(byKey('live.version'), findsNothing);
    expect(opened().last, '9013');
    expect(chosen(), isEmpty);
    await close(tester);
  });

  testWidgets('téléphone en paysage (640 × 360) : ni la fenêtre ni les '
      'barres ne débordent', (tester) async {
    await pump(tester, size: const Size(640, 360));
    await tap(tester, 'test.open');
    await tap(tester, 'live.version.9001');
    await tap(tester, 'live.player.video');
    expect(byKey('live.player.version').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await close(tester);
  });
}
