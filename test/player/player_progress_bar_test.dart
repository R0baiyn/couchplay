import 'dart:async';

import 'package:couchplay/player/player_progress_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';

import '../support/real_font.dart';

/// Lecteur sans libmpv : position et durée que le test fait avancer.
class _FakePlayer implements Player {
  _FakePlayer({required Duration duration, Duration position = Duration.zero})
    : state = PlayerState(duration: duration, position: position);

  @override
  PlayerState state;

  final _positions = StreamController<Duration>.broadcast();

  final _durations = StreamController<Duration>.broadcast();

  @override
  late final PlayerStream stream = _Streams(
    _positions.stream,
    _durations.stream,
  );

  void lasts(Duration duration) {
    state = PlayerState(duration: duration, position: state.position);
    _durations.add(duration);
  }

  /// Comme libmpv : l'état change, puis le flux le dit.
  void moveTo(Duration position) {
    state = PlayerState(duration: state.duration, position: position);
    _positions.add(position);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

class _Streams implements PlayerStream {
  _Streams(this._position, this._duration);

  final Stream<Duration> _position;
  final Stream<Duration> _duration;

  @override
  Stream<Duration> get duration => _duration;

  @override
  Stream<Duration> get position => _position;

  @override
  dynamic noSuchMethod(Invocation invocation) => const Stream<Never>.empty();
}

void main() {
  setUpAll(loadRoboto);

  Finder byKey(String key) => find.byKey(ValueKey(key));
  String text(WidgetTester tester, String key) =>
      tester.widget<Text>(byKey(key)).data!;

  Future<void> pump(
    WidgetTester tester,
    _FakePlayer player, {
    Duration? length,
    double width = 600,
  }) => tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: width,
            child: PlayerProgressBar(
              player: player,
              onSeek: () {},
              length: length,
            ),
          ),
        ),
      ),
    ),
  );

  testWidgets('film : écoulé / durée à gauche, -restant à droite', (
    tester,
  ) async {
    final player = _FakePlayer(
      duration: const Duration(hours: 1, minutes: 42),
      position: const Duration(minutes: 5, seconds: 9),
    );
    await pump(tester, player);

    expect(text(tester, 'player.elapsed'), '5:09');
    expect(find.text(' / '), findsOneWidget);
    expect(text(tester, 'player.duration'), '1:42:00');
    expect(text(tester, 'player.remaining'), '-1:36:51');
    final left = tester.getRect(byKey('player.duration')).right;
    final bar = tester.getRect(byKey('player.progress'));
    expect(left, lessThanOrEqualTo(bar.left + 1));
    expect(
      tester.getRect(byKey('player.remaining')).left,
      greaterThanOrEqualTo(bar.right - 1),
    );
  });

  testWidgets('durée inconnue : --:--, puis la durée dès qu\'elle arrive', (
    tester,
  ) async {
    final player = _FakePlayer(duration: Duration.zero);
    await pump(tester, player);
    expect(text(tester, 'player.elapsed'), '0:00');
    expect(text(tester, 'player.duration'), '--:--');
    expect(text(tester, 'player.remaining'), '--:--');

    player.lasts(const Duration(minutes: 90));
    await tester.pump();
    expect(text(tester, 'player.duration'), '1:30:00');
    expect(text(tester, 'player.remaining'), '-1:30:00');
  });

  testWidgets('replay : durée du programme connue avant celle du fichier', (
    tester,
  ) async {
    final player = _FakePlayer(duration: Duration.zero);
    await pump(tester, player, length: const Duration(minutes: 45));
    expect(text(tester, 'player.duration'), '45:00');
    expect(text(tester, 'player.remaining'), '-45:00');
  });

  testWidgets('au-delà d\'une heure : 1:05:09 / 2:10:00, -1:04:51', (
    tester,
  ) async {
    final player = _FakePlayer(
      duration: const Duration(hours: 2, minutes: 10),
      position: const Duration(hours: 1, minutes: 5, seconds: 9),
    );
    await pump(tester, player);

    expect(text(tester, 'player.elapsed'), '1:05:09');
    expect(text(tester, 'player.duration'), '2:10:00');
    expect(text(tester, 'player.remaining'), '-1:04:51');
  });

  testWidgets('le restant suit la position, à chaque seconde', (tester) async {
    final player = _FakePlayer(
      duration: const Duration(minutes: 90),
      position: const Duration(minutes: 10),
    );
    await pump(tester, player);
    expect(text(tester, 'player.remaining'), '-1:20:00');

    player.moveTo(const Duration(minutes: 10, seconds: 1));
    await tester.pump();
    expect(text(tester, 'player.elapsed'), '10:01');
    expect(text(tester, 'player.remaining'), '-1:19:59');
  });

  testWidgets('replay : restant = durée du programme − position, jamais '
      'négatif', (tester) async {
    // Le fichier dure 40 s de plus que le programme.
    final player = _FakePlayer(
      duration: const Duration(minutes: 45, seconds: 40),
      position: const Duration(minutes: 20),
    );
    await pump(tester, player, length: const Duration(minutes: 45));
    expect(text(tester, 'player.duration'), '45:00');
    expect(text(tester, 'player.remaining'), '-25:00');

    player.moveTo(const Duration(minutes: 45, seconds: 20));
    await tester.pump();
    expect(text(tester, 'player.elapsed'), '45:00');
    expect(text(tester, 'player.remaining'), '-0:00');
  });

  testWidgets('← → : le restant part de la position tenue', (tester) async {
    final player = _FakePlayer(
      duration: const Duration(hours: 1, minutes: 42),
      position: const Duration(minutes: 5, seconds: 9),
    );
    await pump(tester, player);
    tester.widget<Slider>(byKey('player.progress')).focusNode!.requestFocus();
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(text(tester, 'player.elapsed'), '5:19');
    expect(text(tester, 'player.remaining'), '-1:36:41');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(text(tester, 'player.elapsed'), '4:59');
    expect(text(tester, 'player.remaining'), '-1:37:01');
    // Le délai de maintien écoulé, on revient à la position de la vidéo.
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('glisser : écoulé + restant = durée à chaque instant', (
    tester,
  ) async {
    final player = _FakePlayer(duration: const Duration(minutes: 100));
    await pump(tester, player);
    int seconds(String key) => text(tester, key)
        .replaceFirst('-', '')
        .split(':')
        .fold(0, (total, part) => total * 60 + int.parse(part));

    final drag = await tester.startGesture(
      tester.getCenter(byKey('player.progress')),
    );
    await drag.moveBy(const Offset(60, 0));
    await tester.pump();
    final elapsed = seconds('player.elapsed');
    expect(elapsed, greaterThan(50 * 60), reason: 'au-delà du milieu');
    expect(elapsed + seconds('player.remaining'), 100 * 60);
    await drag.up();
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('320 px, Roboto, film de plus d\'une heure : rien ne déborde', (
    tester,
  ) async {
    final player = _FakePlayer(
      duration: const Duration(hours: 1, minutes: 42),
      position: const Duration(hours: 1, minutes: 5, seconds: 9),
    );
    await pump(tester, player, width: 320);

    // Ahem cache les débordements : les vraies largeurs le montrent.
    expect(tester.takeException(), isNull);
    final row = tester.getRect(find.byType(Row));
    final remaining = tester.getRect(byKey('player.remaining'));
    expect(row.width, lessThanOrEqualTo(320));
    expect(remaining.right, lessThanOrEqualTo(row.right));
    expect(tester.getRect(byKey('player.progress')).width, greaterThan(100));
  });
}
