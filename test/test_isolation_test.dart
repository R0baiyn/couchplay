import 'dart:io';

import 'package:couchplay/test_isolation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

void main() {
  final temp = Directory.systemTemp;
  final sep = Platform.pathSeparator;

  Directory? root(Map<String, String> environment) =>
      testDataRoot(environment, temp: temp, pid: 42);

  test('sans COUCHPLAY_TEST_HIDDEN : les dossiers normaux', () {
    expect(root({}), isNull);
    // La variable de partage seule ne détourne rien.
    expect(root({'COUCHPLAY_TEST_SUPPORT': temp.path}), isNull);
  });

  test('avec elle, même vide : un dossier temporaire par processus', () {
    for (final value in ['1', '']) {
      expect(
        root({'COUCHPLAY_TEST_HIDDEN': value})!.path,
        '${temp.path}${sep}couchplay-test-42',
      );
    }
  });

  test('COUCHPLAY_TEST_SUPPORT : ce dossier, partagé entre lancements', () {
    final shared = '${temp.path}${sep}partage';
    expect(
      root({'COUCHPLAY_TEST_HIDDEN': '1', 'COUCHPLAY_TEST_SUPPORT': shared})!
          .path,
      shared,
    );
  });

  test('chemin vide ou relatif : erreur, jamais les vrais dossiers', () {
    for (final path in ['', 'essai', '.${sep}essai']) {
      expect(
        () => root({
          'COUCHPLAY_TEST_HIDDEN': '1',
          'COUCHPLAY_TEST_SUPPORT': path,
        }),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '$e',
            'message',
            contains('COUCHPLAY_TEST_SUPPORT'),
          ),
        ),
        reason: '« $path »',
      );
    }
  });

  test('isolation installée : support, cache et temporaire dessous', () async {
    final previous = PathProviderPlatform.instance;
    final folder = temp.createTempSync('couchplay_isolation_');
    addTearDown(() {
      PathProviderPlatform.instance = previous;
      folder.deleteSync(recursive: true);
    });

    isolateAppFolders(folder);

    // Le coffre de `flutter_secure_storage` suit : il demande le support.
    for (final (name, directory) in [
      ('support', await getApplicationSupportDirectory()),
      ('cache', await getApplicationCacheDirectory()),
      ('temp', await getTemporaryDirectory()),
    ]) {
      expect(directory.path, '${folder.path}$sep$name');
      expect(directory.existsSync(), isTrue, reason: name);
    }
  });
}
