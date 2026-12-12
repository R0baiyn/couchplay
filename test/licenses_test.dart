import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Les textes de `flutter: licenses:` vont tels quels dans `NOTICES` : un
/// fichier mal formé rattache un texte à un mauvais nom dans la page
/// « Licences ».
void main() {
  final declared = [
    for (final m in RegExp(
      r'^    - (licenses/\S+)$',
      multiLine: true,
    ).allMatches(_read('pubspec.yaml')))
      m[1]!,
  ];
  final separator = '\n${'-' * 80}\n';

  test('tout fichier de licenses/ est déclaré, et inversement', () {
    final present = [
      for (final f in Directory('licenses').listSync().whereType<File>())
        'licenses/${f.uri.pathSegments.last}',
    ];
    expect(present, isNotEmpty);
    expect(declared, unorderedEquals(present));
  });

  test('chaque texte suit le format du collecteur : noms, ligne vide, '
      'texte', () {
    for (final path in declared) {
      final bytes = File(path).readAsBytesSync();
      expect(bytes, isNot(contains(13)), reason: '$path : fins de ligne CRLF');
      expect(bytes.first, isNot(0xEF), reason: '$path : marque BOM');
      for (final entry in _read(path).split(separator)) {
        final end = entry.indexOf('\n\n');
        expect(end, greaterThan(0), reason: '$path : pas d’en-tête');
        for (final name in entry.substring(0, end).split('\n')) {
          expect(
            name,
            matches(RegExp(r'^\S.{0,59}$')),
            reason: '$path : nom de composant',
          );
          expect(name, isNot(endsWith('.')), reason: '$path : nom');
        }
        expect(entry.substring(end).trim(), isNotEmpty, reason: path);
      }
    }
  });

  // Une montée de ces paquets change les bibliothèques livrées : relire la
  // notice et l'inventaire avant de changer leur numéro ici.
  test('la notice de libmpv et FFmpeg suit les versions embarquées', () {
    final notice = _read('licenses/libmpv-ffmpeg.txt').split(separator).first;
    for (final expected in [
      'libmpv',
      'FFmpeg',
      'LGPL',
      'https://github.com/media-kit/libmpv-win32-video-build/releases/tag/'
          '2023-09-24',
      'https://github.com/media-kit/libmpv-android-video-build/tree/v1.1.7',
      for (final package in [
        'media_kit_libs_windows_video',
        'media_kit_libs_android_video',
      ])
        '$package ${_lockedVersion(package)}',
    ]) {
      expect(notice, contains(expected));
    }
  });
}

String _read(String path) => File(path).readAsStringSync();

String _lockedVersion(String package) => RegExp(
  '^  $package:\\n(?:    .*\\n|      .*\\n)*?    version: "([^"]+)"',
  multiLine: true,
).firstMatch(_read('pubspec.lock').replaceAll('\r\n', '\n'))![1]!;
