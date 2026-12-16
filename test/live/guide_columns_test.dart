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
  GuideColumns columns(List<Channel> channels, {List<Programme>? guide}) =>
      GuideColumns(channels, guide: guideOf(guide ?? kept), now: now);
  List<String> titles(List<Programme> list) => [for (final p in list) p.title];

  test('sans passé : du programme en cours au dernier, archive ou pas', () {
    final c = columns([plain, archived, silent, unknown]);
    expect(titles(c.programmes(0)), ['-1', '1']);
    expect(titles(c.programmes(1)), ['-1', '1']);
    expect(c.programmes(2), isEmpty);
    expect(c.programmes(3), isEmpty);
    // Un trou : le prochain. Tout est fini : rien.
    expect(
      titles(columns([plain], guide: [p(-3, -1), p(1, 2)]).programmes(0)),
      ['1'],
    );
    expect(
      columns([plain], guide: [p(-3, -2), p(-2, -1)]).programmes(0),
      isEmpty,
    );
  });

  test('programme en cours à une heure donnée, sinon le prochain, sinon le '
      'dernier', () {
    Programme? current(List<Programme> list, [int hours = 0]) => columns([
      plain,
    ], guide: list).current(0, now.add(Duration(hours: hours)));
    expect(current(kept)?.title, '-1');
    expect(current([p(-3, -1), p(1, 2)])?.title, '1');
    expect(current(const []), isNull);
    // Bornes : fini à l'heure pile, le suivant est en cours.
    expect(current([p(-1, 0), p(0, 1)])?.title, '0');
    // Le guide resté ouvert : le suivant, puis le dernier, même fini.
    expect(current(kept, 1)?.title, '1');
    expect(current(kept, 5)?.title, '1');
  });

  group('place tenue', () {
    final c = columns([plain, archived, silent]);

    test('programme ou en-tête toujours là : inchangé, au nouveau rang', () {
      final film = programmeSpot(plain, kept.last);
      expect(c.locate(film, 2, now), (column: 0, spot: film));
      final header = headerSpot(silent);
      expect(c.locate(header, 0, now), (column: 2, spot: header));
    });

    test('programme fini depuis l’ouverture : celui en cours', () {
      final held = programmeSpot(plain, kept[1]);
      expect(c.locate(held, 0, now)?.spot, held);
      final later = now.add(const Duration(minutes: 61));
      expect(c.locate(held, 0, later)?.spot, programmeSpot(plain, kept[2]));
      // Le dernier, fini lui aussi, reste la place de sa colonne.
      final last = programmeSpot(plain, kept[2]);
      expect(c.locate(last, 0, now.add(const Duration(hours: 5)))?.spot, last);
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
