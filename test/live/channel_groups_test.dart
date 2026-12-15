import 'package:couchplay/library/library.dart';
import 'package:couchplay/live/channel.dart';
import 'package:couchplay/live/channel_groups.dart';
import 'package:couchplay/live/live_providers.dart';
import 'package:couchplay/server/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  /// Un direct : nom de catégorie (son id aussi) → noms de ses chaînes, dont
  /// les ids et numéros se suivent à partir de 1.
  LiveGroups groups(Map<String, List<String>> content) {
    var number = 0;
    return LiveGroups(
      LiveCatalog(
        [for (final name in content.keys) Category(id: name, name: name)],
        [
          for (final MapEntry(:key, :value) in content.entries)
            for (final name in value)
              Channel(
                id: '${++number}',
                name: name,
                number: number,
                categoryId: key,
              ),
        ],
      ),
      [for (final name in content.keys) Category(id: name, name: name)],
    );
  }

  List<String> names(LiveGroups g) => [for (final c in g.categories) c.name];
  List<String> channels(LiveGroups g, String id) => [
    for (final c in g.channelsOf(id)!) c.name,
  ];

  group('catégories semblables', () {
    test('quatre qualités des mêmes chaînes : une seule catégorie, au nom '
        'commun, à la place de la première, avec l\'id de la plus grande', () {
      final g = groups({
        'CINÉMA': ['Film 1', 'Film 2'],
        'NORD FHD': ['Une FHD', 'Deux FHD'],
        'NORD HD': ['Une HD', 'Deux HD', 'Trois HD'],
        'NORD SD': ['Une SD', 'Deux SD'],
        'SPORT': ['Match 1', 'Match 2'],
        'NORD H265': [
          'FR | Une [H265]',
          'Deux ⓈⓊⓅⒺⓇⒽⒹ',
          'FR | Trois FHD [H265]',
        ],
      });
      expect(names(g), ['CINÉMA', 'NORD', 'SPORT']);
      expect(g.categories[1].id, 'NORD HD');
      expect(channels(g, 'NORD HD'), ['Une', 'Deux', 'Trois']);
      // L'id de chaque catégorie réunie mène à la même liste.
      expect(g.channelsOf('NORD SD'), same(g.channelsOf('NORD HD')));
      expect(g.channelsOf('inconnue'), isNull);
    });

    test('moins de la moitié des noms de la plus petite (8 %), ou un seul '
        'nom en commun : à part', () {
      final g = groups({
        'A': [for (var i = 0; i < 50; i++) 'Chaîne $i'],
        'B': ['Chaîne 1', 'Chaîne 2', for (var i = 0; i < 23; i++) 'Autre $i'],
        'C': ['Chaîne 3'],
      });
      expect(names(g), ['A', 'B', 'C']);
      // Hors d'une catégorie réunie, une même chaîne reste dans chacune.
      expect(channels(g, 'B').first, 'Chaîne 1');
      expect(g.find('2')!.versions, hasLength(1));
    });

    test('tout juste la moitié de la plus petite : réunies', () {
      final g = groups({
        'A x': ['1', '2', '3', '4', '5', '6'],
        'A y': ['1', '2', '7', '8'],
      });
      expect(names(g), ['A']);
    });

    test('deux pays différents : jamais réunis, même de proche en proche par '
        'une catégorie sans pays', () {
      const same = ['Une', 'Deux', 'Trois'];
      expect(names(groups({'DE | TOUT': same, 'ES | TOUT': same})), [
        'DE | TOUT',
        'ES | TOUT',
      ]);
      expect(
        groups({'DE | TOUT': same, 'TOUT': same, 'ES | TOUT': same}).categories
            .map((c) => c.id),
        ['DE | TOUT', 'ES | TOUT'],
      );
      // La catégorie sans pays en dernier : elle ne fait pas le pont.
      expect(
        groups({'DE | TOUT': same, 'ES | TOUT': same, 'TOUT': same}).categories
            .map((c) => c.id),
        ['DE | TOUT', 'ES | TOUT'],
      );
    });

    test('de proche en proche : A et C se rejoignent par B', () {
      final g = groups({
        'Z A': ['1', '2', '3', '4'],
        'Z C': ['5', '6', '7', '8'],
        'Z B': ['3', '4', '5', '6'],
      });
      expect(names(g), ['Z']);
      expect(channels(g, 'Z A'), hasLength(8));
    });

    test('aucun mot commun : le nom de la plus grande', () {
      final g = groups({
        'PETITE HD': ['Une', 'Deux'],
        'GRANDE HD': ['Une', 'Deux', 'Trois'],
      });
      expect(names(g), ['GRANDE HD']);
    });
  });

  group('groupes de chaînes', () {
    Channel channel(int n, String name, {int archive = 0, String? guide}) =>
        Channel(
          id: '$n',
          name: name,
          number: n,
          archiveDays: archive,
          epgChannelId: guide,
          logo: n == 3 ? 'http://logo.test/3.png' : null,
        );

    test('principale : l\'archive d\'abord, avec l\'id de guide et le logo '
        'd\'une autre version', () {
      final [one, two] = groupedChannels([
        channel(1, 'Une SD'),
        channel(2, 'Deux'),
        channel(3, 'Une HD', guide: 'une.test'),
        channel(4, 'Une FHD', archive: 7),
      ]);
      // Par numéro de la principale.
      expect(one.id, '2');
      expect(one.name, 'Deux');
      expect(two.id, '4');
      expect(two.name, 'Une');
      expect(two.archiveDays, 7);
      expect(two.epgChannelId, 'une.test');
      expect(two.logo, 'http://logo.test/3.png');
      expect(two.versionIds, {'1', '3', '4'});
      expect(two.versions.map((v) => v.parsedName.quality), [
        'SD',
        'HD',
        'FHD',
      ]);
    });

    test('sans archive : celle du guide, sinon la première', () {
      expect(
        mainVersion([
          channel(1, 'Une SD'),
          channel(2, 'Une HD', guide: 'une.test'),
          channel(3, 'Une FHD', guide: 'autre.test'),
        ]).id,
        '2',
      );
      expect(mainVersion([channel(1, 'Une SD'), channel(2, 'Une HD')]).id, '1');
    });

    test('une seule version : la chaîne du serveur, nom compris', () {
      final only = channel(1, 'Une HD');
      expect(groupedChannels([only]).single, same(only));
      expect(only.versions, [same(only)]);
    });

    test('même nom dans deux pays : deux chaînes ; un seul pays, ou aucun : '
        'la même', () {
      final result = groupedChannels([
        channel(1, 'BE | Radio Une'),
        channel(2, 'CH | Radio Une'),
        channel(3, 'CH | Radio Une HD'),
        channel(4, 'FR | Deux HD'),
        channel(5, 'Deux SD'),
      ]);
      expect(
        [for (final c in result) c.versionIds.toList()],
        [
          ['1'],
          ['2', '3'],
          ['4', '5'],
        ],
      );
    });

    test('noms sans texte : jamais regroupés', () {
      expect(
        groupedChannels([channel(1, '----'), channel(2, '----')]),
        hasLength(2),
      );
    });
  });

  /// Une chaîne groupée : qualité de chaque version, dont les ids sont
  /// [prefix]1, [prefix]2… ; la principale est la version [main].
  Channel grouped(List<String> qualities, {String prefix = 'a', int main = 1}) {
    final versions = [
      for (final (i, quality) in qualities.indexed)
        Channel(id: '$prefix${i + 1}', name: 'Une $quality', number: i + 1),
    ];
    return Channel.grouped(versions[main - 1], versions);
  }

  group('version à jouer', () {
    const none = Library();
    final watched = grouped(['SD', 'FHD'], prefix: 'b').versions.last;

    test('celle choisie, même contre la qualité d\'avant ; un choix qui '
        'n\'existe plus ne compte pas', () {
      final channel = grouped(['HD', 'FHD', 'SD']);
      final chosen = none.withChannelVersion('a3', channel.versionIds);
      expect(versionToPlay(channel, chosen, previous: watched).id, 'a3');
      final gone = none.withChannelVersion('a9', {'a9'});
      expect(versionToPlay(channel, gone).id, 'a1');
    });

    test('celle choisie survit au masquage d\'une autre catégorie '
        'réunie', () {
      const names = ['Une', 'Deux'];
      final all = groups({
        for (final q in ['HD', 'FHD', 'SD'])
          'NORD $q': [for (final name in names) '$name $q'],
      });
      final channel = all.channelsOf('NORD HD')!.first;
      expect(channel.versionIds, {'1', '3', '5'});
      final chosen = none.withChannelVersion('3', channel.versionIds);
      final fewer = LiveGroups(all.catalog, [
        for (final c in all.catalog.categories)
          if (c.id != 'NORD SD') c,
      ]).channelsOf('NORD HD')!.first;
      expect(fewer.versionIds, {'1', '3'});
      expect(versionToPlay(fewer, chosen).id, '3');
    });

    test('sans choix : la qualité d\'avant, sinon HD, sinon la '
        'principale', () {
      String play(List<String> qualities, {int main = 1, Channel? previous}) =>
          versionToPlay(
            grouped(qualities, main: main),
            none,
            previous: previous,
          ).id;
      expect(play(['HD', 'FHD'], previous: watched), 'a2');
      expect(play(['SD', 'FHD H265', 'HD'], previous: watched), 'a3');
      expect(play(['SD', 'HD']), 'a2');
      expect(play(['SD', 'FHD'], main: 2), 'a2');
      // Une qualité d'avant inconnue n'est pas une qualité.
      const plain = Channel(id: 'b', name: 'Deux');
      expect(play(['', 'HD'], previous: plain), 'a2');
      // À égalité, la principale.
      expect(play(['HD', 'HD'], main: 2), 'a2');
    });

    test('chaîne rouverte (coupure, « Réessayer ») : la même version', () {
      final channel = grouped(['HD', 'FHD', 'FHD']);
      final last = channel.versions.last;
      expect(versionToPlay(channel, none, previous: last).id, 'a3');
    });

    test('une seule version : la chaîne', () {
      const channel = Channel(id: '1', name: 'Seule');
      expect(versionToPlay(channel, none, previous: watched), same(channel));
    });
  });

  test('noms des versions : la qualité, numérotée si elle se répète, sinon '
      'la place', () {
    expect(
      versionLabels(grouped(['FHD', '', 'HD', 'FHD', 'FHD [H265]', ''])).values,
      ['FHD 1', 'Version 2', 'HD', 'FHD 2', 'FHD H265', 'Version 6'],
    );
  });
}
