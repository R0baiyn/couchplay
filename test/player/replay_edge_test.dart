import 'package:couchplay/library/library.dart';
import 'package:couchplay/player/replay_edge.dart';
import 'package:flutter_test/flutter_test.dart';

final _start = DateTime.utc(2026, 12, 4, 21, 25);

/// Programme de 65 min commencé à 21:25 UTC.
final _slot = ReplaySlot(
  programme: 'Magazine',
  start: _start,
  length: const Duration(minutes: 65),
  serverOffset: const Duration(hours: 1),
  until: _start.add(const Duration(days: 3)),
);

DateTime _at(int minutes, [int seconds = 0]) =>
    _start.add(Duration(minutes: minutes, seconds: seconds));

Duration? _delay({
  required DateTime requestedAt,
  required DateTime now,
  required Duration position,
}) => replayReopenDelay(_slot, position, requestedAt: requestedAt, now: now);

void main() {
  test('programme fini avant la requête : le fichier avait tout, fin', () {
    expect(
      _delay(
        requestedAt: _at(70),
        now: _at(140),
        position: const Duration(minutes: 30),
      ),
      isNull,
    );
  });

  test('programme en cours, au moins 1 min de plus à servir : rouvre tout '
      'de suite', () {
    // Instantané de 13 min demandé à 21:38, regardé jusqu'au bout à 21:51.
    expect(
      _delay(
        requestedAt: _at(13),
        now: _at(26),
        position: const Duration(minutes: 13),
      ),
      Duration.zero,
    );
  });

  test('programme en cours, au bord du direct : attend d\'avoir 1 min de '
      'plus', () {
    expect(
      _delay(
        requestedAt: _at(13),
        now: _at(13, 20),
        position: const Duration(minutes: 13),
      ),
      const Duration(seconds: 40),
    );
  });

  test('programme fini pendant la lecture : rouvre pour la fin manquante', () {
    expect(
      _delay(
        requestedAt: _at(60),
        now: _at(66),
        position: const Duration(minutes: 60),
      ),
      Duration.zero,
    );
  });

  test('programme fini pendant la lecture, rien de plus : fin', () {
    expect(
      _delay(
        requestedAt: _at(60),
        now: _at(80),
        position: const Duration(minutes: 65),
      ),
      isNull,
    );
  });

  test('sans requête connue : fin', () {
    expect(
      replayReopenDelay(
        _slot,
        const Duration(minutes: 13),
        requestedAt: null,
        now: _at(26),
      ),
      isNull,
    );
  });
}
