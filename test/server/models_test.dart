import 'dart:io';

import 'package:couchplay/server/models.dart';
import 'package:flutter_test/flutter_test.dart';

String _fixture(String name) =>
    File('test/fixtures/$name.json').readAsStringSync();

void main() {
  test('abonnement : toutes les connexions prises ; maximum nul ou inconnu '
      ': jamais', () {
    bool full(Object? active, Object? max) =>
        AccountInfo.fromJson({'active_cons': active, 'max_connections': max})
            .connectionsFull;
    expect(full('1', '1'), isTrue);
    expect(full(3, '2'), isTrue);
    expect(full('0', '1'), isFalse);
    expect(full('0', '0'), isFalse);
    expect(full('1', null), isFalse);
    expect(full(null, '1'), isFalse);
  });

  group('catégories', () {
    test('lit toutes les catégories de la fixture', () {
      final categories = parseCategories(_fixture('vod_categories'));
      expect(categories, hasLength(36));
      expect(categories.first.id, '619');
      expect(categories.first.name, 'Films 4K');
    });

    test('ignore les entrées sans id ou sans nom', () {
      final categories = parseCategories(
        '[{"category_id":"1","category_name":"A"},{"category_id":"2"},'
        '{"category_name":"B"},"texte",{"category_id":3,"category_name":" C "}]',
      );
      expect(categories.map((c) => (c.id, c.name)), [('1', 'A'), ('3', 'C')]);
    });
  });

  group('listes', () {
    test(
      'films : id, affiche, tmdb et extension, quels que soient les types',
      () {
        final movies = parseCatalogItems(
          _fixture('vod_streams'),
          ContentKind.movies,
        );
        // 9 entrées, dont une au nom vide (vraie donnée du serveur) : ignorée.
        expect(movies, hasLength(8));
        final horizon = movies.first;
        expect(horizon.id, '144014');
        expect(horizon.name, 'Horizon (2024) HD VF');
        expect(horizon.tmdbId, '7000012');
        expect(horizon.extension, 'mp4');
        expect(horizon.poster, startsWith('https://example.com/img/'));
        // tmdb_id en entier dans la réponse : lu en texte comme les autres.
        expect(movies.firstWhere((m) => m.id == '122716').tmdbId, '7000013');
      },
    );

    test('séries : id et couverture', () {
      final series = parseCatalogItems(_fixture('series'), ContentKind.series);
      expect(series, hasLength(5));
      expect(series.first.id, '17');
      expect(series.first.name, 'Les Veilleurs');
      expect(series.first.extension, isNull);
    });

    test('une entrée invalide est ignorée, pas toute la liste', () {
      final items = parseCatalogItems(
        '[{"stream_id":1,"name":"A","stream_icon":"/relatif.jpg","tmdb":"0"},'
        '{"name":"sans id"},null,{"stream_id":"2","name":""}]',
        ContentKind.movies,
      );
      expect(items, hasLength(1));
      expect(items.single.poster, isNull);
      expect(items.single.tmdbId, isNull);
    });
  });

  group('fiche film', () {
    test('version complète', () {
      final movie = parseMovieDetails(_fixture('vod_info'));
      final d = movie.details;
      expect(d.name, 'Horizon (2024) FHD VF');
      expect(d.year, 2024);
      expect(d.duration, const Duration(hours: 1, minutes: 50, seconds: 30));
      expect(d.genre, 'Action, Romance, Drame');
      expect(d.rating, closeTo(6.586, 0.001));
      expect(d.director, 'Réalisateur Fictif');
      expect(d.cast, startsWith('Acteur Un'));
      expect(d.plot, startsWith('Résumé fictif'));
      expect(d.backdrop, startsWith('https://example.com/img/'));
      expect(movie.extension, 'mkv');
    });

    test('version minimale ou mal typée : champs absents à null', () {
      final movie = parseMovieDetails(
        '{"info":[],"movie_data":{"name":"Titre (1999)","container_extension":"avi"}}',
      );
      final d = movie.details;
      expect(d.name, 'Titre (1999)');
      expect(d.year, 1999);
      expect(d.duration, isNull);
      expect(d.rating, isNull);
      expect(d.poster, isNull);
      expect(d.backdrop, isNull);
      expect(movie.extension, 'avi');
    });

    test('réponse vide du serveur : fiche « Sans titre », sans planter', () {
      expect(
        parseMovieDetails('{"info":[],"movie_data":[]}').details.name,
        'Sans titre',
      );
    });
  });

  group('fiche série', () {
    test('saisons depuis les épisodes, pas depuis la liste TMDB', () {
      final series = parseSeriesDetails(_fixture('series_info'));
      expect(series.details.name, 'Les Veilleurs');
      // La fixture garde 2 saisons de 3 épisodes ; la saison 0 de `seasons`
      // n'a aucun épisode et n'apparaît pas.
      expect(series.seasons.map((s) => s.number), [1, 2]);
      expect(series.seasons.first.name, 'Saison 1');
      expect(series.seasons.first.episodes.map((e) => e.number), [1, 2, 3]);
      final first = series.seasons.first.episodes.first;
      expect(first.id, '6912');
      expect(first.extension, 'mkv');
      expect(first.duration, isNull, reason: 'durée à 0 dans la fixture');
    });

    test('saisons en chaînes et épisodes dans le désordre', () {
      final series = parseSeriesDetails('''
{"info":{"name":"S"},"seasons":[],"episodes":{
  "10":[{"id":"c","episode_num":"2"},{"id":"d","episode_num":1}],
  "2":[{"id":"a","episode_num":"3","info":{"duration_secs":"1500"}},
       {"id":"b","episode_num":"1","title":"Pilote"}],
  "0":[{"id":"e","episode_num":1}],
  "3":[],
  "x":[{"id":"f","episode_num":1}]
}}''');
      expect(series.seasons.map((s) => s.number), [0, 2, 10]);
      expect(series.seasons.first.name, 'Épisodes spéciaux');
      expect(series.seasons[1].episodes.map((e) => e.id), ['b', 'a']);
      expect(series.seasons[1].episodes.first.title, 'Pilote');
      expect(series.seasons[1].episodes.last.title, 'Épisode 3');
      expect(
        series.seasons[1].episodes.last.duration,
        const Duration(minutes: 25),
      );
      expect(series.seasons[2].episodes.map((e) => e.id), ['d', 'c']);
    });
  });

  group("préfixe des titres d'épisode (D-061)", () {
    test('« <série> - SxxEyy - » retiré, le reste inchangé', () {
      expect(
        withoutEpisodePrefix('Les Navigateurs - S04E14 - À cette heure'),
        'À cette heure',
      );
      expect(withoutEpisodePrefix('Un - Deux - s1e2 - Fin'), 'Fin');
      expect(withoutEpisodePrefix('Le Retour'), 'Le Retour');
      expect(withoutEpisodePrefix('Pilote - partie 1'), 'Pilote - partie 1');
      // Rien après le préfixe : le titre reste tel quel, jamais vide.
      expect(
        withoutEpisodePrefix('Les Navigateurs - S04E14 - '),
        'Les Navigateurs - S04E14 - ',
      );
    });

    test('appliqué aux épisodes de la fiche série', () {
      final series = parseSeriesDetails(_fixture('series_info'));
      expect(series.seasons.first.episodes.first.title, 'Épisode 1');
    });
  });

  test('entrée faite à la main : nom décomposé une seule fois', () {
    const item = CatalogItem(
      kind: ContentKind.movies,
      id: '1',
      name: 'FR · Horizon (2024) HD VF',
    );
    final first = item.parsedName;
    expect(first.year, 2024);
    expect(identical(item.parsedName, first), isTrue);
  });
}
