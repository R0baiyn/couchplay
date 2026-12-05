import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:couchplay/live/channel.dart';
import 'package:couchplay/live/guide.dart';
import 'package:couchplay/live/replay_repository.dart';
import 'package:couchplay/server/server_client.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_server.dart';

/// Pendant « Journal & météo » (21:25-22:30 UTC) de la fixture.
final _now = DateTime.utc(2026, 12, 4, 22);

final _fixture = File('test/fixtures/simple_data_table.json')
    .readAsStringSync();

const _tf = Channel(
  id: '9001',
  name: 'Une',
  epgChannelId: 'chaine1.test',
  archiveDays: 10,
);

String _b64(String text) => base64.encode(utf8.encode(text));

/// Entrée de `get_simple_data_table` de [from] à [to] (secondes depuis
/// [_now]), heure du serveur à UTC + 1.
Map<String, Object?> _entry(int from, int to, String title, {String? desc}) {
  final start = _now.add(Duration(seconds: from));
  String local(DateTime t) => t
      .add(const Duration(hours: 1))
      .toIso8601String()
      .substring(0, 19)
      .replaceFirst('T', ' ');
  return {
    'title': _b64(title),
    'description': desc == null ? '' : _b64(desc),
    'start': local(start),
    'end': local(_now.add(Duration(seconds: to))),
    'start_timestamp': start.millisecondsSinceEpoch ~/ 1000,
    'stop_timestamp':
        _now.add(Duration(seconds: to)).millisecondsSinceEpoch ~/ 1000,
    'has_archive': from < 0 ? 1 : 0,
  };
}

String _table(List<Object?> entries) => jsonEncode({'epg_listings': entries});

List<String> _titles(List<Programme> list) => [for (final p in list) p.title];

void main() {
  group('lecture de get_simple_data_table', () {
    test('fixture : passé et programme en cours, dans l’ordre, titres et '
        'résumés en base64, décalage du serveur au début', () {
      final list = parseReplayProgrammes(
        _fixture,
        from: _now.subtract(const Duration(days: 10)),
        now: _now,
      );
      expect(list, hasLength(15));
      expect(list.first.title, 'Journal & météo');
      expect(list.first.description, isNull);
      expect(list[1].title, 'L\'été indien');
      expect(list[1].description, 'Résumé de « L\'été indien ».');
      expect(list.first.start, DateTime.utc(2026, 11, 24, 22, 5));
      expect(list.first.stop, DateTime.utc(2026, 11, 24, 23, 5));
      expect(list.first.serverOffset, const Duration(hours: 1));
      // Le programme en cours, pas les suivants.
      expect(list.last.start, DateTime.utc(2026, 12, 4, 21, 25));
      expect(list.last.stop, DateTime.utc(2026, 12, 4, 22, 30));
    });

    test('fenêtre : de la limite de l’archive à maintenant, bornes '
        'comprises', () {
      final list = parseReplayProgrammes(
        _table([
          _entry(-3 * 86400 - 60, -3 * 86400, 'Avant'),
          _entry(-3 * 86400, -3 * 86400 + 60, 'Limite'),
          _entry(-60, 0, 'Fini maintenant'),
          _entry(0, 60, 'Commence maintenant'),
          _entry(60, 120, 'Futur'),
        ]),
        from: _now.subtract(const Duration(days: 3)),
        now: _now,
      );
      expect(_titles(list), [
        'Limite',
        'Fini maintenant',
        'Commence maintenant',
      ]);
    });

    test('entrée cassée ignorée seule ; chevauchement : la première reste', () {
      final broken = [
        {..._entry(-600, -500, 'x'), 'title': '%%% pas du base64'},
        {..._entry(-500, -400, 'x'), 'title': ''},
        {..._entry(-400, -300, 'x'), 'start_timestamp': null},
        {..._entry(-300, -200, 'x'), 'stop_timestamp': 'demain'},
        _entry(-200, -200, 'Durée nulle'),
        'pas un objet',
      ];
      final list = parseReplayProgrammes(
        _table([
          _entry(-7200, -3600, 'Bon', desc: 'Résumé'),
          ...broken,
          _entry(-3700, -3000, 'Chevauche'),
          {..._entry(-100, -50, 'Sans heure texte'), 'start': null},
          {..._entry(-50, -10, 'Résumé abîmé'), 'description': '%%'},
        ]),
        from: _now.subtract(const Duration(days: 1)),
        now: _now,
      );
      expect(_titles(list), ['Bon', 'Sans heure texte', 'Résumé abîmé']);
      expect(list.first.description, 'Résumé');
      expect(list[1].serverOffset, isNull);
      expect(list[2].description, isNull);
    });

    test('chaîne sans données, liste vide ou objet inattendu : aucune', () {
      for (final text in ['{"epg_listings":[]}', '[]', '{}', '{"a":1}']) {
        expect(
          parseReplayProgrammes(text, from: _now, now: _now),
          isEmpty,
          reason: text,
        );
      }
    });

    test('pas du JSON : FormatException', () {
      expect(
        () => parseReplayProgrammes('<html>', from: _now, now: _now),
        throwsFormatException,
      );
    });
  });

  group('ouvrable en replay', () {
    final days = const Duration(days: 3);
    Programme p(Duration start, Duration stop) =>
        Programme(start: _now.add(start), stop: _now.add(stop), title: 't');
    bool open(Programme programme, [int archiveDays = 3]) =>
        canOpenReplay(programme, archiveDays: archiveDays, now: _now);

    test('fini à l’instant, en cours, commencé à la limite : oui', () {
      expect(open(p(const Duration(hours: -1), Duration.zero)), isTrue);
      expect(
        open(p(const Duration(hours: -1), const Duration(hours: 1))),
        isTrue,
      );
      expect(open(p(-days, -days + const Duration(hours: 1))), isTrue);
    });

    test('commencé une seconde avant la limite, futur, sans archive : non', () {
      final before = -days - const Duration(seconds: 1);
      expect(open(p(before, before + const Duration(hours: 1))), isFalse);
      expect(
        open(p(const Duration(seconds: 1), const Duration(hours: 1))),
        isFalse,
      );
      expect(
        open(p(const Duration(hours: -2), const Duration(hours: -1)), 0),
        isFalse,
      );
    });
  });

  group('fusion avec le guide', () {
    Programme p(int fromH, int toH, String title) => Programme(
      start: _now.add(Duration(hours: fromH)),
      stop: _now.add(Duration(hours: toH)),
      title: title,
    );

    test('le passé d’avant le guide s’ajoute en tête, le guide garde le '
        'reste ; les autres chaînes ne changent pas', () {
      final guide = Guide(
        channels: const {'a', 'b'},
        programmes: {
          'a': [p(-2, 0, 'Guide 1'), p(0, 2, 'Guide 2')],
          'b': [p(0, 1, 'B')],
        },
      );
      final merged = mergeReplays(guide, {
        'a': [p(-5, -3, 'Vieux'), p(-3, -1, 'Chevauche'), p(-1, 1, 'En cours')],
        'c': [p(-4, -3, 'Sans guide')],
      });
      expect(_titles(merged.programmes['a']!), ['Vieux', 'Guide 1', 'Guide 2']);
      expect(merged.programmes['b'], same(guide.programmes['b']));
      expect(_titles(merged.programmes['c']!), ['Sans guide']);
      expect(merged.channels, guide.channels);
      expect(mergeReplays(guide, const {}), same(guide));
    });
  });

  group('dépôt', () {
    late FakeAdapter server;
    late DateTime now;
    late Map<String, String> bodies;
    late List<String> asked;

    setUp(() {
      now = _now;
      bodies = {
        '9001': _fixture,
        '9002': _table([_entry(-60, 60, 'Deux')]),
      };
      asked = [];
      server = FakeAdapter((options) async {
        final id = options.uri.queryParameters['stream_id'] ?? '';
        asked.add(id);
        final body = bodies[id];
        return body == null
            ? ResponseBody.fromString('', 500)
            : ResponseBody.fromString(body, 200);
      });
    });

    ReplayRepository repository() => ReplayRepository(
      ServerClient(
        host: 'http://example.com',
        username: 'u',
        password: 'p',
        userAgent: 'test',
        adapter: server,
      ),
      now: () => now,
    );

    test('get_simple_data_table de la chaîne, lu en isolate', () async {
      final list = await repository().programmes(_tf);
      expect(
        server.last!.uri.queryParameters['action'],
        'get_simple_data_table',
      );
      expect(asked, ['9001']);
      expect(list, hasLength(15));
    });

    test('en mémoire une heure, puis relu ; « Actualiser » relit', () async {
      final repo = repository();
      await repo.programmes(_tf);
      now = now.add(const Duration(minutes: 59));
      await repo.programmes(_tf);
      expect(asked, hasLength(1));
      now = now.add(const Duration(minutes: 2));
      await repo.programmes(_tf);
      expect(asked, hasLength(2));
      await repo.programmes(_tf, refresh: true);
      expect(asked, hasLength(3));
    });

    test(
      'une demande en cours n’est jamais doublée, même par « Actualiser »',
      () async {
        final gate = Completer<void>();
        final inner = server;
        server = FakeAdapter((options) async {
          await gate.future;
          return inner.fetch(options, null, null);
        });
        final repo = repository();
        final first = repo.programmes(_tf);
        final second = repo.programmes(_tf);
        final third = repo.programmes(_tf, refresh: true);
        gate.complete();
        final results = await Future.wait([first, second, third]);
        expect(asked, ['9001']);
        expect(results[1], same(results[0]));
        expect(results[2], same(results[0]));
      },
    );

    test(
      'une à la fois ; une demande annulée avant son tour ne part pas',
      () async {
        final gate = Completer<void>();
        final inner = server;
        server = FakeAdapter((options) async {
          await gate.future;
          return inner.fetch(options, null, null);
        });
        final repo = repository();
        var gone = false;
        final first = repo.programmes(_tf);
        final second = repo.programmes(
          const Channel(id: '9002', name: 'Deux', archiveDays: 1),
          cancelled: () => gone,
        );
        await Future<void>.delayed(Duration.zero);
        gone = true;
        gate.complete();
        await first;
        await expectLater(second, throwsA(isA<ReplayCancelled>()));
        expect(asked, ['9001']);
        // Annulée, elle n'est pas gardée : la suivante part.
        gone = false;
        await repo.programmes(
          const Channel(id: '9002', name: 'Deux', archiveDays: 1),
        );
        expect(asked, ['9001', '9002']);
      },
    );

    test('une demande annulée en attente part quand même pour un appel '
        'suivant qui n’a rien annulé (S090)', () async {
      final gate = Completer<void>();
      final inner = server;
      server = FakeAdapter((options) async {
        await gate.future;
        return inner.fetch(options, null, null);
      });
      final repo = repository();
      const two = Channel(id: '9002', name: 'Deux', archiveDays: 1);
      var gone = false;
      final first = repo.programmes(_tf);
      final dropped = repo.programmes(two, cancelled: () => gone);
      await Future<void>.delayed(Duration.zero);
      // La ligne quitte l'écran, puis revient avant son tour.
      gone = true;
      final again = repo.programmes(two);
      gate.complete();
      await first;
      expect(await again, hasLength(1));
      await dropped.then((_) {}, onError: (_) {});
      expect(asked, ['9001', '9002']);
    });

    test(
      'erreur du serveur : remonte pour cette chaîne seule, pas gardée',
      () async {
        final repo = repository();
        const broken = Channel(id: '404', name: 'Cassée', archiveDays: 2);
        await expectLater(
          repo.programmes(broken),
          throwsA(isA<ServerException>()),
        );
        expect(await repo.programmes(_tf), hasLength(15));
        bodies['404'] = '{"epg_listings":[]}';
        expect(await repo.programmes(broken), isEmpty);
        expect(asked, ['404', '9001', '404']);
      },
    );

    test('réponse illisible : InvalidResponse', () async {
      bodies['9001'] = '<html>';
      await expectLater(
        repository().programmes(_tf),
        throwsA(isA<InvalidResponse>()),
      );
    });
  });

  group('jours de la page Replay', () {
    final now = DateTime(2026, 3, 30, 1);

    test('d\'aujourd\'hui au jour de la limite, minuit local, heure d\'été '
        'comprise', () {
      expect(replayDays(now, 2), [
        DateTime(2026, 3, 30),
        DateTime(2026, 3, 29),
        DateTime(2026, 3, 28),
      ]);
      expect(replayDays(now, 0), [DateTime(2026, 3, 30)]);
    });

    test('libellés : Aujourd\'hui, Hier, puis le jour et la date', () {
      final days = replayDays(now, 2);
      expect(
        [for (final d in days) replayDayLabel(d, now)],
        ['Aujourd\'hui', 'Hier', 'sam. 28 mars'],
      );
    });

    Programme at(DateTime start, DateTime stop, String title) => Programme(
      start: start,
      stop: stop,
      title: title,
      serverOffset: const Duration(hours: 1),
    );

    test('le programme en cours commencé la veille est en tête '
        'd\'aujourd\'hui, pas dans hier ; sans heure du serveur, absent', () {
      final all = [
        at(DateTime(2026, 3, 29, 20), DateTime(2026, 3, 29, 23), 'Soir'),
        at(DateTime(2026, 3, 29, 23), DateTime(2026, 3, 30, 2), 'Nuit'),
        Programme(
          start: DateTime(2026, 3, 29, 18),
          stop: DateTime(2026, 3, 29, 19),
          title: 'Sans heure',
        ),
      ];
      List<String> of(DateTime day) => [
        for (final p in replayProgrammesOfDay(
          all,
          day,
          archiveDays: 2,
          now: now,
        ))
          p.title,
      ];
      expect(of(DateTime(2026, 3, 30)), ['Nuit']);
      expect(of(DateTime(2026, 3, 29)), ['Soir']);
    });
  });

  group('heure du serveur d’un programme du guide (S090)', () {
    final at = DateTime.utc(2026, 10, 25, 1);
    Programme p(int hours, [Duration? offset]) => Programme(
      start: at.add(Duration(hours: hours)),
      stop: at.add(Duration(hours: hours + 1)),
      title: 'P$hours',
      description: 'Résumé',
      serverOffset: offset,
    );

    test('celle du programme de même début, sinon du plus proche', () {
      const summer = Duration(hours: 2);
      const winter = Duration(hours: 1);
      final loaded = [p(-3, summer), p(-1), p(0, summer), p(2, winter)];
      final same = withServerOffset(p(0), loaded)!;
      expect(same.serverOffset, summer);
      expect((same.title, same.description), ('P0', 'Résumé'));
      expect(withServerOffset(p(3), loaded)!.serverOffset, winter);
      expect(withServerOffset(p(-1), loaded)!.serverOffset, summer);
    });

    test('grille sans heure du serveur : aucune', () {
      expect(withServerOffset(p(0), [p(0)]), isNull);
      expect(withServerOffset(p(0), []), isNull);
    });
  });
}
