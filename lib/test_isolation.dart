import 'dart:io';

import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

/// Dossier des données d'une app d'essai (D-125), ou `null` hors essai : avec
/// `COUCHPLAY_TEST_HIDDEN`, un dossier par processus sous [temp], ou celui de
/// `COUCHPLAY_TEST_SUPPORT` pour que deux lancements partagent leurs données.
/// Un chemin vide ou relatif est une erreur : jamais de repli sur les vrais
/// dossiers.
Directory? testDataRoot(
  Map<String, String> environment, {
  required Directory temp,
  required int pid,
}) {
  if (!environment.containsKey('COUCHPLAY_TEST_HIDDEN')) return null;
  final shared = environment['COUCHPLAY_TEST_SUPPORT'];
  if (shared == null) {
    return Directory(
      '${temp.path}${Platform.pathSeparator}couchplay-test-$pid',
    );
  }
  if (!Directory(shared).isAbsolute) {
    throw ArgumentError.value(
      shared,
      'COUCHPLAY_TEST_SUPPORT',
      'chemin absolu attendu',
    );
  }
  return Directory(shared);
}

/// Range sous [root] les dossiers que `path_provider` donne à l'app et à ses
/// plugins : le coffre de `flutter_secure_storage` sous Windows est un fichier
/// du dossier de support, il suit donc.
void isolateAppFolders(Directory root) =>
    PathProviderPlatform.instance = _IsolatedFolders(root);

/// Les autres dossiers de `path_provider` lèvent `UnimplementedError` : aucun
/// n'est lu aujourd'hui, et aucun ne doit retomber sur un vrai dossier.
final class _IsolatedFolders extends PathProviderPlatform {
  _IsolatedFolders(this.root);

  final Directory root;

  Future<String> _folder(String name) async {
    final folder = Directory('${root.path}${Platform.pathSeparator}$name');
    await folder.create(recursive: true);
    return folder.path;
  }

  @override
  Future<String?> getApplicationSupportPath() => _folder('support');

  @override
  Future<String?> getApplicationCachePath() => _folder('cache');

  @override
  Future<String?> getTemporaryPath() => _folder('temp');
}
