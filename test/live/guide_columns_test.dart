import 'package:couchplay/live/channel.dart';
import 'package:couchplay/live/guide.dart';
import 'package:couchplay/live/guide_columns.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime.utc(2026, 11, 25, 20, 10);
  Programme p(int a, int b) => Programme(
    start: now.add(Duration(hours: a)),
    stop: now.add(Duration(hours: b)),
    title: '$a',
  );
  Guide guideOf(List<Programme> list) =>
      Guide(channels: const {'a'}, programmes: {'a': list});

  const plain = Channel(id: '1', name: 'Un', epgChannelId: 'a');
  const archived = Channel(
    id: '2',
    name: 'Deux',
    epgChannelId: 'a',
    archiveDays: 2,
  );
  const silent = Channel(id: '3', name: 'Trois');
  const unknown = Channel(id: '4', name: 'Quatre', epgChannelId: 'x');

  final kept = [p(-3, -1), p(-1, 1), p(1, 2)];
  // 3 jours chargés : plus que les 2 jours d'archive.
  final loaded = [for (var h = -72; h < -3; h++) p(h, h + 1), ...kept];
  GuideColumns columns(
    List<Channel> channels, {
    List<Programme>? guide,
    List<Programme>? past,
  }) => GuideColumns(
    channels,
    guide: guideOf(guide ?? kept),
    past: guideOf(past ?? guide ?? kept),
    now: now,
  );
  List<String> titles(List<Programme> list) => [for (final p in list) p.title];

  test('passé : limite de l’archive, sinon ce que le guide garde', () {
    final c = columns([plain, archived, silent, unknown], past: loaded);
    expect(titles(c.programmes(0)), ['-3', '-1', '1']);
    expect(c.programmes(1).first.title, '-48');
    expect(c.programmes(1), hasLength(45 + 3));
    expect(c.programmes(2), isEmpty);
    expect(c.programmes(3), isEmpty);
  });

  test('programme en cours, sinon le prochain, sinon le dernier', () {
    Programme? current(List<Programme> list) =>
        columns([plain], guide: list).current(0, now);
    expect(current(kept)?.title, '-1');
    expect(current([p(-3, -1), p(1, 2)])?.title, '1');
    expect(current([p(-3, -2), p(-2, -1)])?.title, '-2');
    expect(current(const []), isNull);
    // Bornes : fini à l'heure pile, le suivant est en cours.
    expect(current([p(-1, 0), p(0, 1)])?.title, '0');
  });

  test(
    'passé manquant : chaîne à archive dont la limite n’est pas atteinte',
    () {
      final c = columns([plain, archived, silent, unknown]);
      expect(
        [for (var i = 0; i < 4; i++) c.missesPast(i)],
        [false, true, false, false],
      );
      expect(columns([archived], past: loaded).missesPast(0), isFalse);
      expect(columns([archived], guide: const []).missesPast(0), isTrue);
    },
  );

  group('place tenue', () {
    final c = columns([plain, archived, silent]);

    test('programme ou en-tête toujours là : inchangé, au nouveau rang', () {
      final film = programmeSpot(plain, kept.last);
      expect(c.locate(film, 2, now), (column: 0, spot: film));
      final header = headerSpot(silent);
      expect(c.locate(header, 0, now), (column: 2, spot: header));
    });

    test('programme parti : celui en cours de la même chaîne', () {
      expect(c.locate(programmeSpot(archived, p(-30, -29)), 0, now), (
        column: 1,
        spot: programmeSpot(archived, kept[1]),
      ));
      // « Pas de programme » devenu un guide, et l'inverse.
      expect(c.locate(programmeSpot(plain, null), 0, now), (
        column: 0,
        spot: programmeSpot(plain, kept[1]),
      ));
      expect(c.locate(programmeSpot(silent, kept.first), 0, now), (
        column: 2,
        spot: programmeSpot(silent, null),
      ));
    });

    test('chaîne partie : celle qui a pris son rang, ou la dernière', () {
      final gone = headerSpot(unknown);
      expect(c.locate(gone, 1, now)?.spot, programmeSpot(archived, kept[1]));
      expect(c.locate(gone, 9, now)?.column, 2);
      expect(c.locate(null, 0, now)?.spot, programmeSpot(plain, kept[1]));
      expect(columns(const []).locate(gone, 0, now), isNull);
    });
  });

  test('bande montrée en entier, sans bouger si elle se voit déjà', () {
    expect(revealBand(0, 300, 100, 200), 0);
    expect(revealBand(0, 300, 250, 350), 50);
    expect(revealBand(0, 300, -100, 0), -100);
  });

  test('vue qui change de taille : la colonne tenue reste en vue, sinon la '
      'première visible', () {
    double resized(double offset, int held, {bool portrait = true}) {
      const tall = (extent: 360.0, width: 180.0);
      const wide = (extent: 780.0, width: 220.0);
      return resizedOffset(
        offset,
        from: portrait ? wide : tall,
        to: portrait ? tall : wide,
        held: held,
        columns: 200,
      );
    }

    // Tenue au bord droit du paysage : au bord droit du portrait.
    expect(resized(101 * 220 - 780, 100), 101 * 180 - 360);
    // Hors de la vue : la première visible reste la première.
    expect(resized(50 * 220, 100), 50 * 180);
    expect(resized(50 * 180, 100, portrait: false), 50 * 220);
    // Jamais au-delà de la dernière colonne.
    expect(resized(198 * 180, 0, portrait: false), 200 * 220 - 780);
  });
}
