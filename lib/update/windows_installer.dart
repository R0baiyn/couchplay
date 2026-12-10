import 'dart:convert';
import 'dart:io';

import '../accounts/account_files.dart';
import '../logging.dart';
import 'updater.dart';
import 'hidden_process.dart';

/// Installation sous Windows, toujours après la fermeture de l'app : un
/// script, lancé détaché, attend la fin du processus, lance l'installateur
/// en silencieux ou copie le zip extrait par-dessus le dossier de l'app,
/// puis relance l'app si on le lui a demandé.
final class WindowsInstaller implements Installer {
  WindowsInstaller({
    required this.portable,
    required this.appDir,
    Directory? workDir,
    this._exit = exit,
  }) : workDir =
           workDir ??
           Directory('${Directory.systemTemp.path}\\couchplay-update');

  /// Sortie du processus : `exit` de `dart:io`, remplacé dans les tests.
  final void Function(int code) _exit;

  /// Pour l'app dont l'exe est dans [appDir], d'après ce qu'il y a à côté :
  /// le marqueur `portable` du zip, ou le désinstalleur d'Inno Setup de
  /// l'installation. Ni l'un ni l'autre (un build local, une copie) : `null`,
  /// pas de mise à jour, qui installerait la version publiée ailleurs puis
  /// relancerait cette copie inchangée.
  static WindowsInstaller? forApp(Directory appDir) {
    bool has(String name) => File('${appDir.path}\\$name').existsSync();
    final portable = has('portable');
    if (!portable && !has('unins000.exe')) return null;
    return WindowsInstaller(portable: portable, appDir: appDir);
  }

  /// Zip portable (fichier `portable` à côté de l'exe), sinon installation.
  final bool portable;

  /// Dossier de l'exe, remplacé par la version portable.
  final Directory appDir;

  /// Téléchargement et script. Chemins avec `\` : le script les passe à
  /// `robocopy`, qui lit `/` comme une option.
  @override
  final Directory workDir;

  @override
  String get assetSuffix =>
      portable ? '-windows-portable.zip' : '-windows-setup.exe';

  @override
  Future<void> Function(Uri page)? get openPage => null;

  /// Rien ne vérifie l'installateur ni le zip après nous : il est lancé en
  /// silencieux.
  @override
  bool get signed => true;

  @override
  String? get closingNotice => null;

  @override
  String get later => 'à la fermeture de CouchPlay';

  @override
  String get packageName => portable ? 'update.zip' : 'update.exe';

  File _file(String name) => File('${workDir.path}\\$name');

  /// Lance le script, qui attend la fermeture de l'app. [sha256] vient de la
  /// liste signée ([signed]) : le script la recalcule juste avant
  /// d'installer. Absente ou d'une autre forme, rien n'est lancé.
  @override
  Future<void> prepared(Update update, File package, String? sha256) async {
    if (sha256 == null || !_sha256.hasMatch(sha256)) {
      throw ArgumentError('Somme du paquet absente ou illisible');
    }
    final script = _file('install.cmd');
    // Fins de ligne Windows, quelles que soient celles du fichier source.
    await script.writeAsString(LineSplitter.split(installScript).join('\r\n'));
    // Chaque chemin est un argument séparé, jamais inséré dans le texte du
    // script.
    startHiddenScript(script.path, [
      '$pid',
      package.path,
      appDir.path,
      Platform.resolvedExecutable,
      _file('relaunch').path,
      sha256,
    ]);
  }

  static final _sha256 = RegExp(r'^[0-9a-f]{64}$');

  /// Demande la relance au script, puis ferme l'app : l'installation
  /// commence aussitôt.
  @override
  Future<void> installNow() async {
    try {
      await _file('relaunch').create();
    } on FileSystemException {
      // Sans ce marqueur, l'app ne se relance pas : elle se ferme quand même.
    }
    // Réglages et bibliothèque encore en file : écrits avant de quitter, sans
    // bloquer l'installation sur un disque qui ne répond plus.
    await SerialFileWriter.flushAll().timeout(
      const Duration(seconds: 5),
      onTimeout: () {},
    );
    // Le journal aussi, dernière ligne comprise (D-058).
    log('Fermeture pour installer la mise à jour');
    await flushJournal();
    _exit(0);
  }

  /// Rien : le script attend déjà la fermeture de l'app.
  @override
  Future<void> installOnLeave() async {}

  /// Rien à faire : le script d'une session précédente a déjà installé la
  /// mise à jour à sa fermeture. Un fichier resté dans [workDir] (préparé
  /// par une version qui ne vérifiait pas la signature, ou script
  /// interrompu) n'est jamais lancé d'ici : la prochaine préparation vide le
  /// dossier, puis télécharge et vérifie de nouveau.
  @override
  Future<bool> installPending(
    String current, {
    Future<bool> Function(int size)? allow,
  }) async => false;

  @override
  Future<int?> freeSpace() async => null;

  /// Jamais : le script lance le paquet en silencieux, il est toujours
  /// retéléchargé et revérifié.
  @override
  Future<bool> ready(Update update) async => false;
}

/// Script d'installation, en `.cmd`, sans dépendre de la politique
/// d'exécution de PowerShell. Ses outils sont fournis avec Windows 10 et 11,
/// et appelés par leur chemin : un autre `find` ou `tar` dans le PATH (celui
/// de Git, par exemple) n'est jamais pris.
///
/// Arguments : PID de l'app, paquet (`.zip` ou `.exe`), dossier de l'app,
/// exe à relancer, fichier qui demande la relance, SHA-256 attendu du paquet.
/// L'app est attendue toutes les 3 s : après « Plus tard », le script peut
/// attendre des heures. Puis le SHA-256 du paquet est recalculé
/// (`certutil`, 2e ligne de sa sortie, espaces retirés) : s'il diffère de
/// celui de la liste signée, rien n'est installé, zip comme exe. Limite : ce
/// script est dans le même dossier que le paquet, modifiable par le même
/// utilisateur (installation sans droits d'administrateur) ; la
/// revérification ferme la fenêtre de remplacement du paquet, pas celle du
/// script. Avec
/// relance, l'installateur montre sa progression (`/SILENT`) : l'utilisateur
/// voit que ça avance. L'app est relancée même si l'extraction échoue (elle
/// reste dans sa version). À la fin, seul un dossier nommé
/// `couchplay-update` est effacé.
///
/// Portable : seul `data\flutter_assets` est remis en miroir, un nom propre
/// à Flutter ; le reste est seulement recopié. Le zip a pu être extrait au
/// milieu d'autres fichiers (Bureau, Téléchargements, avec peut-être un
/// dossier `data` à soi), jamais effacés.
const installScript = r'''
@echo off
setlocal
set "bin=%SystemRoot%\System32"
:wait
"%bin%\tasklist.exe" /fi "PID eq %~1" /fi "IMAGENAME eq %~nx4" /nh > "%~dp2pid.txt"
"%bin%\find.exe" " %~1 " "%~dp2pid.txt" >nul && ("%bin%\ping.exe" -n 4 127.0.0.1 >nul & goto wait)
"%bin%\certutil.exe" -hashfile "%~2" SHA256 > "%~dp2sum.txt" || goto relaunch
set "sum="
for /f "usebackq skip=1 delims=" %%h in ("%~dp2sum.txt") do if not defined sum set "sum=%%h"
if not defined sum goto relaunch
set "sum=%sum: =%"
if /i not "%sum%"=="%~6" goto relaunch
if /i "%~x2"==".zip" (
  mkdir "%~dp2files"
  "%bin%\tar.exe" -xf "%~2" -C "%~dp2files" || goto relaunch
  "%bin%\robocopy.exe" "%~dp2files\data\flutter_assets" "%~3\data\flutter_assets" /mir /r:5 /w:1 >nul
  "%bin%\robocopy.exe" "%~dp2files" "%~3" /e /r:5 /w:1 >nul
) else if exist "%~5" (
  start "" /wait "%~2" /SILENT /SUPPRESSMSGBOXES /NORESTART
) else (
  start "" /wait "%~2" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART
)
:relaunch
if exist "%~5" start "" "%~4"
for %%d in ("%~dp2.") do if /i "%%~nxd"=="couchplay-update" rd /s /q "%%~fd"
''';
