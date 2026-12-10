import 'dart:io';

import 'updater.dart';

/// Ouvre une page dans le navigateur de l'utilisateur.
Future<void> _xdgOpen(Uri page) => Process.run('xdg-open', [page.toString()]);

/// Sous Linux, rien ne s'installe tout seul : l'app annonce la version (si
/// son archive est publiée) et ouvre la page de la release. Seuls
/// [assetSuffix] et [openPage] servent ; le reste de [Installer] n'est
/// jamais appelé.
final class LinuxInstaller implements Installer {
  /// `open` remplace `xdg-open` (tests).
  LinuxInstaller({this._open = _xdgOpen});

  final Future<void> Function(Uri page) _open;

  @override
  Future<void> Function(Uri page) get openPage => _open;

  @override
  String get assetSuffix => '-linux-x64.tar.gz';

  @override
  bool get signed => false;

  @override
  String? get closingNotice => null;

  @override
  String get later => 'jamais seule';

  @override
  Directory get workDir => Directory.systemTemp;

  @override
  String get packageName => 'couchplay.tar.gz';

  @override
  Future<void> prepared(Update update, File package, String? sha256) =>
      throw UnsupportedError('Pas d\'installation sous Linux');

  @override
  Future<void> installNow() =>
      throw UnsupportedError('Pas d\'installation sous Linux');

  @override
  Future<void> installOnLeave() async {}

  @override
  Future<bool> installPending(
    String current, {
    Future<bool> Function(int size)? allow,
  }) async => false;

  @override
  Future<int?> freeSpace() async => null;

  @override
  Future<bool> ready(Update update) async => false;
}
