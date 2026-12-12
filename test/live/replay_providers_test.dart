import 'dart:async';
import 'dart:io';

import 'package:couchplay/live/channel.dart';
import 'package:couchplay/live/guide.dart';
import 'package:couchplay/live/live_providers.dart';
import 'package:couchplay/live/replay_providers.dart';
import 'package:couchplay/live/replay_repository.dart';
import 'package:couchplay/server/server_client.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_server.dart';
import '../support/fixed_guide.dart';

/// Pendant « Journal & météo » (21:25-22:30 UTC) de la fixture.
final _now = DateTime.utc(2026, 12, 4, 22);

const _one = Channel(
  id: '9001',
  name: 'Une',
  epgChannelId: 'chaine1.test',
  archiveDays: 10,
);
const _two = Channel(
  id: '9002',
  name: 'Deux',
  epgChannelId: 'chaine2.test',
  archiveDays: 3,
);

void main() {
  late List<String> asked;
  late Completer<void>? gate;
  late DateTime clock;

  setUp(() {
    asked = [];
    gate = null;
    clock = _now;
  });

  ProviderContainer container() {
    final fixture = File('test/fixtures/simple_data_table.json')
        .readAsStringSync();
    final server = FakeAdapter((options) async {
      final id = options.uri.queryParameters['stream_id'] ?? '';
      asked.add(id);
      await gate?.future;
      return id == '9001'
          ? ResponseBody.fromString(fixture, 200)
          : ResponseBody.fromString('', 500);
    });
    // Le guide ne connaît que le programme en cours et le suivant.
    final guide = Guide(
      channels: const {'chaine1.test', 'chaine2.test'},
      programmes: {
        'chaine1.test': [
          programmeAt(DateTime.utc(2026, 12, 4, 21, 25), 0, 3900, 'Journal'),
          programmeAt(DateTime.utc(2026, 12, 4, 22, 30), 0, 3900, 'Été'),
        ],
      },
    );
    final c = ProviderContainer.test(
      overrides: [
        replayRepositoryProvider.overrideWith(
          (ref) => ReplayRepository(
            ServerClient(
              host: 'http://example.com',
              username: 'u',
              password: 'p',
              userAgent: 'test',
              adapter: server,
            ),
            now: () => _now,
          ),
        ),
        guideProvider.overrideWith(() => FixedGuide(guide)),
        guideNowProvider.overrideWithValue(() => clock),
      ],
    );
    c.listen(replayGuideProvider, (_, _) {});
    return c;
  }

  List<String> titles(ProviderContainer c, String id) => [
    for (final p in c.read(replayGuideProvider).programmes[id] ?? []) p.title,
  ];

  test('la grille ne demande rien seule ; une chaîne chargée lui ajoute '
      'son passé d’avant le guide', () async {
    final c = container();
    await c.read(guideProvider.future);
    expect(titles(c, 'chaine1.test'), ['Journal', 'Été']);
    expect(asked, isEmpty);

    c.listen(channelReplayProvider(_one), (_, _) {});
    final list = await c.read(channelReplayProvider(_one).future);
    expect(list, hasLength(15));
    final merged = titles(c, 'chaine1.test');
    // 14 programmes passés, puis le guide (l'en-cours de la grille écarté).
    expect(merged, hasLength(16));
    expect(merged.first, 'Journal & météo');
    expect(merged.sublist(14), ['Journal', 'Été']);
    expect(asked, ['9001']);
  });

  test(
    'échec : en erreur pour cette chaîne seule, le guide ne change pas',
    () async {
      final c = container();
      await c.read(guideProvider.future);
      c.listen(channelReplayProvider(_two), (_, _) {});
      await expectLater(
        c.read(channelReplayProvider(_two).future),
        throwsA(isA<ServerException>()),
      );
      expect(c.read(channelReplayProvider(_two)).hasError, isTrue);
      expect(titles(c, 'chaine1.test'), ['Journal', 'Été']);
      expect(c.read(replayGuideProvider).programmes['chaine2.test'], isNull);
    },
  );

  test(
    'une chaîne qui quitte l’écran avant son tour n’est pas demandée',
    () async {
      final c = container();
      gate = Completer<void>();
      final one = c.listen(channelReplayProvider(_one), (_, _) {});
      final two = c.listen(channelReplayProvider(_two), (_, _) {});
      await Future<void>.delayed(Duration.zero);
      two.close();
      await Future<void>.delayed(Duration.zero);
      gate!.complete();
      await c.read(channelReplayProvider(_one).future);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(asked, ['9001']);
      one.close();
    },
  );

  test('« Actualiser » relit la chaîne, même dans l’heure', () async {
    final c = container();
    c.listen(channelReplayProvider(_one), (_, _) {});
    await c.read(channelReplayProvider(_one).future);
    await c.read(channelReplayProvider(_one).notifier).refresh();
    expect(asked, ['9001', '9001']);
    expect(c.read(channelReplayProvider(_one)).value, hasLength(15));
  });

  group('passé demandé par la grille (S090)', () {
    // Aucune attente réelle : le délai [GuidePast.settle] est simulé et avancé
    // à la main, l'écart entre deux requêtes ([ServerClient.minInterval]) est
    // ramené à zéro pour qu'une demande, voulue ou non, parte dans le
    // [pumpEventQueue] qui suit. Seul l'isolate de lecture reste à attendre.
    late FakeAsync time;
    setUp(() => time = FakeAsync());

    void show(ProviderContainer c, List<Channel> channels) => runZoned(
      () => c.read(guidePastProvider.notifier).show(channels),
      zoneSpecification: ZoneSpecification(
        createTimer: (_, parent, zone, duration, f) =>
            duration == GuidePast.settle
            ? time.run((_) => Timer(duration, f))
            : parent.createTimer(
                zone,
                duration <= ServerClient.minInterval ? Duration.zero : duration,
                f,
              ),
      ),
    );

    /// Laisse la vue « se poser » : le délai passé, puis les demandes parties.
    Future<void> rest() async {
      time.elapse(GuidePast.settle);
      await pumpEventQueue();
    }

    /// Attend que la réponse de la chaîne [id] soit lue.
    Future<void> answered(ProviderContainer c, String id) {
      final done = Completer<void>();
      c.listen(guidePastProvider, (_, loading) {
        if (!loading.contains(id) && !done.isCompleted) done.complete();
      }, fireImmediately: true);
      return done.future;
    }

    ProviderContainer grid() {
      final c = container();
      c.listen(guidePastProvider, (_, _) {});
      return c;
    }

    test('chaînes à archive visibles : demandées quand la vue s’est posée, '
        'une seule fois', () async {
      final c = grid();
      gate = Completer<void>();
      const plain = Channel(id: '9003', name: 'Sans', epgChannelId: 'x');
      const noGuide = Channel(id: '9004', name: 'Sans guide', archiveDays: 3);
      show(c, [_one, plain, noGuide]);
      await pumpEventQueue();
      expect(asked, isEmpty);
      expect(c.read(guidePastProvider), isEmpty);
      await rest();
      expect(asked, ['9001']);
      // « Chargement… » pendant la demande.
      expect(c.read(guidePastProvider), {'9001'});
      gate!.complete();
      await answered(c, '9001');
      expect(c.read(guidePastProvider), isEmpty);
      expect(
        c.read(replayGuideProvider).programmes['chaine1.test'],
        hasLength(16),
      );
      show(c, [_one]);
      await rest();
      expect(asked, ['9001']);
    });

    test(
      'une chaîne qui sort de l’écran avant son tour n’est pas demandée',
      () async {
        final c = grid();
        gate = Completer<void>();
        show(c, [_one, _two]);
        await rest();
        expect(asked, ['9001']);
        expect(c.read(guidePastProvider), {'9001', '9002'});
        show(c, [_one]);
        await rest();
        expect(c.read(guidePastProvider), {'9001'});
        gate!.complete();
        await answered(c, '9001');
        await pumpEventQueue();
        expect(asked, ['9001']);
      },
    );

    test('une ligne qui sort de l’écran puis revient avant son tour : ses '
        'programmes, pas « Pas de programme »', () async {
      final c = grid();
      gate = Completer<void>();
      show(c, [_two, _one]);
      await rest();
      expect(asked, ['9002']);
      show(c, [_two]);
      await rest();
      show(c, [_two, _one]);
      await rest();
      expect(c.read(guidePastProvider), contains('9001'));
      gate!.complete();
      await answered(c, '9001');
      expect(asked, ['9002', '9001']);
      expect(
        c.read(replayGuideProvider).programmes['chaine1.test'],
        hasLength(16),
      );
    });

    test('défilement rapide : seule la dernière vue compte', () async {
      final c = grid();
      show(c, [_two]);
      time.elapse(GuidePast.settle ~/ 2);
      show(c, [_one]);
      await rest();
      expect(asked, ['9001']);
    });

    test(
      'échec : rien de bloquant, nouvel essai seulement après 1 h',
      () async {
        final c = grid();
        show(c, [_two]);
        await rest();
        expect(asked, ['9002']);
        expect(c.read(guidePastProvider), isEmpty);
        show(c, [_two]);
        await rest();
        expect(asked, ['9002']);
        clock = _now.add(const Duration(minutes: 61));
        show(c, [_two]);
        await rest();
        await rest();
        expect(asked, ['9002', '9002']);
      },
    );
  });
}
