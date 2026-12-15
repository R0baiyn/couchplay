import 'package:couchplay/live/channel_name.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  ChannelName parse(String name) => ChannelName.parse(name);
  String text(String name) => parse(name).text;

  test('nom affichable et qualité, sans préfixe de pays ni étiquette', () {
    for (final (name, display, quality) in [
      ('TF1 HD', 'TF1', 'HD'),
      ('FR | TF1 [H265]', 'TF1', 'H265'),
      // Deux étiquettes : l'image, puis le codec, quel que soit leur ordre.
      ('FR | FRANCE 2 FHD [H265]', 'FRANCE 2', 'FHD H265'),
      ('FRANCE 2 (HEVC) fhd', 'FRANCE 2', 'FHD H265'),
      ('TF1 ⓈⓊⓅⒺⓇⒽⒹ', 'TF1', 'SUPERHD'),
      ('Arte ⓤⓗⓓ', 'Arte', 'UHD'),
      ('CANAL+ DOCS HD ', 'CANAL+ DOCS', 'HD'),
      ('LCI  HD', 'LCI', 'HD'),
      ('TF1 SÉRIES FILMS', 'TF1 SÉRIES FILMS', null),
      ('Arte ', 'Arte', null),
      // Pas une étiquette : collée à d'autres lettres, ou suivie d'un « + ».
      ('HDTV 1', 'HDTV 1', null),
      ('HD+ 1', 'HD+ 1', null),
    ]) {
      final parsed = parse(name);
      expect(parsed.display, display, reason: name);
      expect(parsed.quality, quality, reason: name);
    }
  });

  test('même chaîne : même texte', () {
    for (final (a, b) in [
      ('TF1 HD', 'FR | TF1 [H265]'),
      ('TF1 HD', 'TF1 ⓈⓊⓅⒺⓇⒽⒹ'),
      ('FRANCE 2 SD', 'FR | FRANCE 2 FHD [H265]'),
      ('Arte', 'ARTE'),
      ('TF1 SÉRIES FILMS', 'TF1 SERIES & FILMS'),
      ('CANAL+ DOCS HD ', 'FR | CANAL+DOCS [H265] '),
      ('Arte HD ', 'Arte'),
    ]) {
      expect(text(a), text(b), reason: '$a = $b');
      expect(text(a), isNotEmpty);
    }
  });

  test('chaînes différentes : textes différents', () {
    for (final (a, b) in [
      ('FRANCE 2 HD', 'FRANCE 3 HD'),
      ('DISNEY CHANNEL HD', 'DISNEY CHANNEL +1 HD'),
      ('CANAL+ HD', 'CANAL HD'),
      ('HD+ 1', '1'),
    ]) {
      expect(text(a), isNot(text(b)), reason: '$a ≠ $b');
    }
  });

  test('nom fait d\'étiquettes ou de signes : texte vide, nom gardé', () {
    for (final name in ['FHD', '----', '']) {
      expect(text(name), isEmpty, reason: name);
      expect(parse(name).display, name);
    }
  });
}
