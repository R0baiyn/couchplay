import 'dart:convert';
import 'dart:io';

import 'package:couchplay/library/library.dart';
import 'package:couchplay/library/library_store.dart';
import 'package:flutter_test/flutter_test.dart';

import '../json_generators.dart';

String _encode(Library library) => jsonEncode(library.toJson());

void main() {
  late Directory dir;
  late File file;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('couchplay_library_json_');
    file = File('${dir.path}${Platform.pathSeparator}library.json');
  });
  tearDown(() => dir.deleteSync(recursive: true));

  group('aller-retour', () {
    test(
      '200 bibliothèques générées : relues, puis réencodées à l\'identique',
      () {
        final gen = Gen(38);
        for (var i = 0; i < 200; i++) {
          final library = gen.library();
          final first = _encode(library);
          final back = Library.fromJson(jsonDecode(first));
          expect(_encode(back), first, reason: 'itération $i');
          expect(back.favorites.length, library.favorites.length);
          expect(back.progress.length, library.progress.length);
          expect(back.channelFavorites.length, library.channelFavorites.length);
          expect(back.recentChannels.length, library.recentChannels.length);
          expect(back.channelVersions, library.channelVersions);
        }
      },
    );

    test('50 bibliothèques par l\'écriture atomique réelle', () async {
      final gen = Gen(39);
      for (var i = 0; i < 50; i++) {
        final library = gen.library();
        await LibraryStore(file).save(library);
        expect(
          _encode(LibraryStore(file).load()),
          _encode(library),
          reason: 'itération $i',
        );
      }
      expect(File('${file.path}.bak').existsSync(), isFalse);
    });
  });

  group('fichier abîmé', () {
    Library load() => LibraryStore(file).load();

    test('vide ou blanc : bibliothèque vide, rien mis de côté', () {
      for (final content in ['', '   \n\t']) {
        file.writeAsStringSync(content);
        expect(load().favorites, isEmpty);
        expect(file.existsSync(), isTrue);
        expect(File('${file.path}.bak').existsSync(), isFalse);
      }
    });

    test('tronqué en 100 endroits : vide, original gardé en .bak', () {
      final library = Gen(40).library().withFavorite(Gen(40).favorite());
      final text = const JsonEncoder.withIndent(' ').convert(library.toJson());
      final gen = Gen(41);
      final bak = File('${file.path}.bak');
      for (var i = 0; i < 100; i++) {
        // Moins que le texte entier : l'accolade finale manque toujours.
        final part = text.substring(0, gen.between(1, text.length - 3));
        file.writeAsStringSync(part);
        if (bak.existsSync()) bak.deleteSync();
        final loaded = load();
        if (part.trim().isEmpty) {
          expect(loaded.favorites, isEmpty);
          continue;
        }
        expect(loaded.favorites, isEmpty, reason: 'coupé à ${part.length}');
        expect(loaded.progress, isEmpty);
        expect(file.existsSync(), isFalse, reason: 'mis de côté');
        expect(bak.readAsStringSync(), part);
      }
    });

    test(
      'JSON valide mais pas un objet : bibliothèque vide, fichier laissé',
      () {
        for (final content in ['[]', '"texte"', '42', 'null', 'true']) {
          file.writeAsStringSync(content);
          expect(load().favorites, isEmpty, reason: content);
          expect(file.readAsStringSync(), content);
          expect(File('${file.path}.bak').existsSync(), isFalse);
        }
      },
    );

    test('rubriques mal typées : vides ; entrées mal typées : ignorées', () {
      expect(
        Library.fromJson({'favorites': [], 'progress': 'x'}).favorites,
        isEmpty,
      );
      final library = Library.fromJson({
        'favorites': {
          'movie:1': 5,
          'movie:2': {'name': []},
          'movie:3': {'name': '  '},
          'film:4': {'name': 'Clé inconnue'},
          'series:': {'name': 'Sans id'},
          // Un nombre devient du texte : l'entrée est gardée.
          'movie:5': {'name': 7, 'poster': 3, 'addedAt': 'pas une date'},
          'series:6': {'name': 'Série', 'addedAt': 1700000000},
        },
        'progress': {
          'movie:1': {'name': 'Film', 'extension': 'mkv'},
          'movie:2': {'name': 'Film', 'extension': 'mkv', 'position': '90'},
          'movie:3': {'name': 'Film'},
          'episode:4': {'name': 'S', 'extension': 'mkv', 'seriesId': 9},
          'episode:5': {
            'name': 'S',
            'extension': 'mkv',
            'seriesId': 9,
            'season': '2',
            'episode': 3.0,
          },
          'foo:6': {'name': 'Film', 'extension': 'mkv'},
        },
      });
      expect(library.favorites.keys, ['movie:5', 'series:6']);
      expect(library.favorites['movie:5']!.name, '7');
      expect(library.favorites['movie:5']!.poster, '3');
      expect(library.favorites['movie:5']!.addedAt.millisecondsSinceEpoch, 0);
      expect(library.progress.keys, ['movie:1', 'movie:2', 'episode:5']);
      // Valeurs absentes : par défaut (0, ni vu ni retiré).
      final p1 = library.progress['movie:1']!;
      expect(
        (p1.position, p1.duration, p1.watched, p1.hidden),
        (Duration.zero, Duration.zero, false, false),
      );
      expect(
        library.progress['movie:2']!.position,
        const Duration(seconds: 90),
      );
      expect(library.progress['episode:5']!.item.season, 2);
    });

    test(
      'champ inconnu en plus : ignoré, puis perdu à la réécriture',
      () async {
        file.writeAsStringSync(
          jsonEncode({
            'version': 1,
            'futur': {'a': 1},
            'favorites': {
              'movie:1': {'name': 'A', 'nouveau': true},
            },
          }),
        );
        final library = load();
        expect(library.favorites.keys, ['movie:1']);
        await LibraryStore(file).save(library);
        expect(file.readAsStringSync(), isNot(contains('futur')));
        expect(file.readAsStringSync(), isNot(contains('nouveau')));
      },
    );

    test('valeurs mutées au hasard : jamais d\'exception', () {
      final gen = Gen(42);
      for (var i = 0; i < 300; i++) {
        final json = jsonDecode(_encode(gen.library()));
        final mutated = gen.mutate(json);
        // Chaque entrée est relue seule : la bibliothèque ne lève jamais.
        final library = Library.fromJson(mutated);
        _encode(library);
        library.continueWatching;
        library.history(DateTime.now());
      }
    });

    test('fichier muté au hasard : le magasin rend une bibliothèque', () {
      final gen = Gen(43);
      for (var i = 0; i < 60; i++) {
        final mutated = gen.mutate(jsonDecode(_encode(gen.library())));
        // NaN et infini ne s'écrivent pas en JSON : ils sont écartés avant.
        final String text;
        try {
          text = jsonEncode(mutated);
        } on JsonUnsupportedObjectError {
          continue;
        }
        file.writeAsStringSync(text);
        expect(load, returnsNormally);
      }
    });
  });

  group('replay (D-102)', () {
    final start = DateTime.utc(2026, 12, 4, 19);
    final replay = PlayItem.replay(
      id: '9001',
      name: 'Chaîne 1 HD',
      poster: 'https://example.com/logo/1.png',
      replay: ReplaySlot(
        programme: 'Journal',
        start: start,
        length: const Duration(minutes: 45),
        serverOffset: const Duration(hours: 1),
        until: start.add(const Duration(days: 10)),
      ),
    );
    Progress progress(PlayItem item) => Progress(
      item: item,
      position: const Duration(minutes: 12),
      duration: const Duration(minutes: 46),
      updatedAt: start.add(const Duration(hours: 1)),
    );

    test(
      'aller-retour : clé `replay:<chaîne>:<début en s>`, champs gardés',
      () {
        final library = const Library().withProgress(progress(replay));
        final json = jsonDecode(_encode(library)) as Map<String, Object?>;
        final entries = json['progress']! as Map<String, Object?>;
        expect(entries.keys, ['replay:9001:1796410800']);
        expect(entries.values.single, {
          'programme': 'Journal',
          'length': 2700,
          'offset': 3600,
          'until': 1797274800,
          'name': 'Chaîne 1 HD',
          'poster': 'https://example.com/logo/1.png',
          'position': 720,
          'duration': 2760,
          'watched': false,
          'hidden': false,
          'updatedAt': '2026-12-04T20:00:00.000Z',
        });
        final back = Library.fromJson(json).progress.values.single;
        expect(back.item.isReplay, isTrue);
        expect(back.item.key, replay.key);
        expect(back.item.id, '9001');
        expect(back.item.name, 'Chaîne 1 HD');
        expect(back.item.poster, 'https://example.com/logo/1.png');
        final slot = back.item.replay!;
        expect(slot.programme, 'Journal');
        expect(slot.start, start);
        expect(slot.start.isUtc, isTrue);
        expect(slot.length, const Duration(minutes: 45));
        expect(slot.serverOffset, const Duration(hours: 1));
        expect(slot.until, start.add(const Duration(days: 10)));
        expect(back.position, const Duration(minutes: 12));
        expect(_encode(Library.fromJson(json)), _encode(library));
      },
    );

    test('titre : chaîne, programme, jour et heure locale du début', () {
      final local = PlayItem.replay(
        id: '9001',
        name: 'Chaîne A',
        replay: ReplaySlot(
          programme: 'Le journal',
          start: DateTime(2026, 12, 3, 20).toUtc(),
          length: const Duration(minutes: 45),
          serverOffset: Duration.zero,
          until: start.add(const Duration(days: 10)),
        ),
      );
      expect(local.title, 'Chaîne A · Le journal · jeu. 3 déc. 20:00');
      // Les affiches gardent le programme seul.
      expect(local.shortTitle, 'Le journal');
    });

    test('200 replays générés : relus à l\'identique', () {
      final gen = Gen(44);
      for (var i = 0; i < 200; i++) {
        final library = const Library().withProgress(
          gen.progress(gen.replay()),
        );
        final first = _encode(library);
        final back = Library.fromJson(jsonDecode(first));
        expect(back.progress.values.single.item.isReplay, isTrue);
        expect(_encode(back), first, reason: 'itération $i');
      }
    });

    test('entrée `replay:` illisible : ignorée seule', () {
      final good = replay.toJson();
      final library = Library.fromJson({
        'progress': {
          'movie:1': {'name': 'Film', 'extension': 'mkv'},
          replay.key: good,
          'replay:9001:abc': good,
          'replay:9001:0': good,
          'replay:9001:-5': good,
          'replay::1796410800': good,
          'replay:1796410800': good,
          'replay:9001:1796410801': {...good}..remove('programme'),
          'replay:9001:1796410802': {...good}..remove('name'),
          'replay:9001:1796410803': {...good, 'length': 'x'},
          'replay:9001:1796410804': {...good, 'offset': null},
          'replay:9001:1796410805': {...good, 'until': 'jamais'},
          'replay:9001:1796410806': {...good, 'until': 0},
          // Décalage invraisemblable (au-delà de ± 14 h).
          'replay:9001:1796410807': {...good, 'offset': 86400},
          // Clé d'une chaîne dont l'id contient `:` : le début est après le
          // dernier.
          'replay:a:b:1796410800': good,
        },
      });
      expect(library.progress.keys, [
        'movie:1',
        replay.key,
        'replay:a:b:1796410800',
      ]);
      expect(library.progress['replay:a:b:1796410800']!.item.id, 'a:b');
    });

    test('expiré (maintenant après la limite) : écarté à la lecture', () {
      final json = const Library().withProgress(progress(replay)).toJson();
      final until = replay.replay!.until;
      expect(Library.fromJson(json, now: until).progress, hasLength(1));
      expect(
        Library.fromJson(
          json,
          now: until.add(const Duration(seconds: 1)),
        ).progress,
        isEmpty,
      );
      // Sans date : rien n'est écarté (aller-retour des tests).
      expect(Library.fromJson(json).progress, hasLength(1));
    });

    test(
      'expiré : le magasin ne le relit pas, la réécriture l\'efface',
      () async {
        final old = PlayItem.replay(
          id: '9002',
          name: 'Chaîne 2',
          replay: ReplaySlot(
            programme: 'Vieux',
            start: DateTime.utc(2020),
            length: const Duration(hours: 1),
            serverOffset: Duration.zero,
            until: DateTime.utc(2020, 1, 4),
          ),
        );
        final fresh = PlayItem.replay(
          id: '9003',
          name: 'Chaîne 3',
          replay: ReplaySlot(
            programme: 'Récent',
            start: DateTime.utc(2099),
            length: const Duration(hours: 1),
            serverOffset: Duration.zero,
            until: DateTime.utc(2099, 1, 4),
          ),
        );
        await LibraryStore(file).save(
          const Library()
              .withProgress(progress(old))
              .withProgress(progress(fresh)),
        );
        expect(file.readAsStringSync(), contains(old.key));
        final loaded = LibraryStore(file).load();
        expect(loaded.progress.keys, [fresh.key]);
        await LibraryStore(file).save(loaded);
        expect(file.readAsStringSync(), isNot(contains(old.key)));
      },
    );
  });

  test("titre d'épisode enregistré avec le préfixe du fournisseur : relu "
      'sans lui (D-061)', () {
    final item = PlayItem.fromJson('episode:7', {
      'seriesId': '4',
      'season': 1,
      'episode': 2,
      'title': 'Les Navigateurs - S01E02 - Le Retour',
      'name': 'Les Navigateurs',
      'extension': 'mkv',
    });
    expect(item?.episodeTitle, 'Le Retour');
  });
}
