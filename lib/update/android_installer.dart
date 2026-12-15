import 'dart:ffi';
import 'dart:io';

import 'package:flutter/services.dart';

import '../logging.dart';
import 'release_signature.dart';
import 'updater.dart';

/// Fin du nom de l'APK publié pour l'architecture [abi], `null` si aucun ne
/// l'est (émulateur x86_64). Un appareil 64 bits qui fait tourner Android en
/// 32 bits (beaucoup de TV) prend l'armv7.
String? androidAssetSuffix(Abi abi) => switch (abi) {
  Abi.androidArm64 => '-android-arm64.apk',
  Abi.androidArm => '-android-armv7.apk',
  _ => null,
};

/// APK à installer d'après les architectures 64 bits de l'appareil
/// (`Build.SUPPORTED_64_BIT_ABIS`) et celle du processus [current] : une app
/// armv7 passe à l'arm64 dès que l'appareil le lit (code de version plus
/// grand, Android accepte le passage). Sinon celui du processus
/// ([androidAssetSuffix]) : armv7 d'une TV 32 bits (liste vide), rien pour
/// un x86_64, même s'il traduit l'arm64 (émulateurs, Chromebooks :
/// `x86_64,arm64-v8a`).
String? androidAssetSuffixFor(List<String> supported64BitAbis, Abi current) =>
    current == Abi.androidArm && supported64BitAbis.contains('arm64-v8a')
    ? androidAssetSuffix(Abi.androidArm64)
    : androidAssetSuffix(current);

/// Installation sous Android. Dès Android 12 ([sdk] ≥ 31), « Mettre à
/// jour » installe sans l'écran de confirmation d'Android (D-111) : une
/// session de l'app, préparée dès le téléchargement (APK copié dedans, id
/// gardé dans [workDir]), puis validée ; Android ferme l'app. La session vit
/// dans le système et survit à la mort du processus. Sous Android 12, ou si
/// la session échoue, l'installateur du système s'ouvre sur l'APK et
/// demande une confirmation.
///
/// Comme sous Windows, l'APK doit figurer, avec sa somme, dans la liste
/// signée de sa release ([signed]) avant d'entrer dans une session ou
/// d'arriver à l'installateur.
///
/// Remise à plus tard, la mise à jour reste dans [workDir] avec sa version et
/// sa somme, recalculée avant que l'APK resserve ([ready], [installPending]).
/// Dès Android 12, la session est armée ([installOnLeave]) et
/// `MainActivity.kt` la valide quand l'app part (D-118) ; si elle attend
/// encore au démarrage suivant, le dialogue la propose de nouveau (D-111).
/// Sous Android 12, au démarrage suivant, l'installateur s'ouvre de lui-même,
/// sauf si la place manque : il attend alors l'accord de l'utilisateur.
/// Refusée, elle revient au démarrage d'après. Une fois installée, le
/// dossier est vidé.
final class AndroidInstaller implements Installer {
  AndroidInstaller({
    required this.assetSuffix,
    required this.workDir,
    this.sdk = 0,
  });

  /// Version d'Android (API, [deviceSdk]) ; 0 : inconnue, l'installateur du
  /// système.
  final int sdk;

  /// Android 12 : la session s'installe sans confirmation.
  static const _selfUpdateSdk = 31;

  bool get _selfUpdate => sdk >= _selfUpdateSdk;

  /// Statut d'une session annulée sur l'écran d'Android ou refusée par son
  /// vérificateur d'apps (`STATUS_FAILURE_ABORTED`, le même pour les deux) :
  /// pas de second écran.
  static const _aborted = 3;

  /// Canal de `MainActivity.kt`. Il ne reçoit aucun chemin : l'APK est
  /// toujours `<cache>/update/couchplay.apk`, seul fichier que l'app expose
  /// à l'installateur.
  static const _channel = MethodChannel('couchplay/update');

  /// APK publié pour cet appareil ([androidAssetSuffixFor]). Canal sans
  /// réponse (ancienne activité, test) : l'architecture du processus seule.
  /// [current] : celle du processus, remplacée dans les tests.
  static Future<String?> deviceAssetSuffix({Abi? current}) async {
    List<String>? abis;
    try {
      abis = await _channel.invokeListMethod<String>('supported64BitAbis');
    } on PlatformException {
      // Liste inconnue : l'architecture du processus décide.
    } on MissingPluginException {
      // Idem.
    }
    return androidAssetSuffixFor(abis ?? const [], current ?? Abi.current());
  }

  /// Version d'Android (API) ; écrit au journal l'installateur de référence
  /// de l'app. 0 si le canal ne répond pas.
  static Future<int> deviceSdk() async {
    try {
      final info = await _channel.invokeMapMethod<String, Object?>(
        'androidInfo',
      );
      final sdk = info?['sdk'] as int? ?? 0;
      log(
        'Mise à jour : Android API $sdk, '
        'installée par ${info?['installer'] ?? 'inconnu'}',
      );
      return sdk;
    } on PlatformException {
      return 0;
    } on MissingPluginException {
      return 0;
    }
  }

  @override
  final String assetSuffix;

  /// Android vérifie la signature de l'APK, mais un vieil APK de l'app la
  /// porte aussi : joint à une release récente, un arm64 ancien passerait
  /// sur un appareil armv7 (code de version plus grand).
  @override
  bool get signed => true;

  /// `<cache>/update` : le dossier que voit `MainActivity.kt`.
  @override
  final Directory workDir;

  @override
  String get later => _selfUpdate
      ? 'en quittant CouchPlay'
      : 'au prochain démarrage de CouchPlay';

  @override
  String? get closingNotice => _selfUpdate
      ? 'CouchPlay va se fermer pour se mettre à jour. Rouvre-la dans '
            'quelques secondes.'
      : null;

  @override
  String get packageName => 'couchplay.apk';

  File get _apk => File('${workDir.path}/$packageName');

  /// Somme de l'APK lue dans la liste signée, écrite avant [_version].
  File get _sum => File('${workDir.path}/sha256');

  /// Écrite une fois l'APK vérifié : sans elle, le fichier est incomplet.
  File get _version => File('${workDir.path}/version');

  /// Id de la session prête, écrit une fois l'APK copié dedans.
  File get _session => File('${workDir.path}/session');

  /// Id de la session armée : `MainActivity.kt` la valide quand l'app part,
  /// puis efface ce fichier (D-118).
  File get _leave => File('${workDir.path}/leave');

  /// L'APK vérifié prépare aussi la session : la validation restera rapide.
  /// Un échec n'empêche rien : [installNow] la retente, puis se replie.
  /// [sha256] `null` : l'APK était déjà là, [ready] vient de le vérifier
  /// contre la somme gardée, qui reste.
  @override
  Future<void> prepared(Update update, File package, String? sha256) async {
    await _delete(_leave);
    if (sha256 != null) await _sum.writeAsString(sha256);
    await _version.writeAsString(update.version);
    if (!_selfUpdate) return;
    try {
      await _prepareSession();
    } on PlatformException catch (e) {
      log('Mise à jour : session impossible à préparer', error: e.code);
    }
  }

  /// Id de la session prête : celle de [_session] si Android l'a encore,
  /// sinon une nouvelle (`prepareSession` du canal).
  Future<int> _prepareSession() async {
    int? stored;
    try {
      stored = int.tryParse(await _session.readAsString());
    } on FileSystemException {
      // Aucune session gardée.
    }
    final id = await _channel.invokeMethod<int>('prepareSession', stored);
    if (id == null) throw PlatformException(code: 'session');
    await _session.writeAsString('$id');
    log(
      id == stored
          ? 'Mise à jour : session $id reprise'
          : 'Mise à jour : session $id préparée',
    );
    return id;
  }

  /// Une session validée ou refusée ne resert pas, ni ne reste armée.
  Future<void> _forgetSession() async {
    await _delete(_leave);
    await _delete(_session);
  }

  static Future<void> _delete(File file) async {
    try {
      await file.delete();
    } on FileSystemException {
      // Déjà effacé.
    }
  }

  /// Abandonne les sessions de l'app (`abandonSessions` du canal) avant
  /// l'installateur du système ou un dossier effacé : leur copie de l'APK
  /// resterait sinon en plus de celle que D-059 compte. Un échec ne bloque
  /// rien : Android finit par les expirer.
  Future<void> _abandonSessions() async {
    if (!_selfUpdate) return;
    try {
      await _channel.invokeMethod<void>('abandonSessions');
      log('Mise à jour : sessions abandonnées');
    } on PlatformException catch (e) {
      log('Mise à jour : sessions non abandonnées', error: e.code);
    } on MissingPluginException {
      // Ancienne activité : rien à abandonner d'ici.
    }
    await _forgetSession();
  }

  /// Session validée par le dernier [installNow], la seule dont le statut
  /// compte. `null` : aucune en attente, ou armée pour le départ
  /// ([installOnLeave]) : aucun écran ni repli ne s'ouvre sur l'app partie.
  int? _committed;

  /// `onFailed` du dernier [installNow], pas encore appelé.
  void Function(bool fallback)? _onFailed;

  /// Numéro du dernier choix ([installNow] ou [installOnLeave]) : un « Plus
  /// tard » dont la session finit de se préparer après un choix plus récent
  /// ne change plus rien.
  var _choice = 0;

  /// L'app ne se fermera pas : dit une fois ([Installer.installNow]).
  void _failed({required bool fallback}) {
    final onFailed = _onFailed;
    _onFailed = null;
    onFailed?.call(fallback);
  }

  /// Dès Android 12, la session est validée : Android installe sans rien
  /// demander et ferme l'app ; son statut arrive à [_onStatus]. Session
  /// impossible : l'installateur du système.
  @override
  Future<void> installNow({void Function(bool fallback)? onFailed}) async {
    _choice++;
    _committed = null;
    _onFailed = onFailed;
    await _delete(_leave);
    if (_selfUpdate) {
      try {
        final id = await _prepareSession();
        _committed = id;
        _channel.setMethodCallHandler(_onStatus);
        await _channel.invokeMethod<void>('commitSession', id);
        await _forgetSession();
        log('Mise à jour : session $id validée');
        return;
      } on PlatformException catch (e) {
        log(
          "Mise à jour : session impossible, installateur d'Android",
          error: e.code,
        );
        _committed = null;
        await _forgetSession();
      }
    }
    // Android demandera une confirmation : pas de fermeture d'office.
    _failed(fallback: true);
    await _openInstaller();
  }

  /// Arme la session prête : son id dans [_leave], puis `armSession`.
  /// `MainActivity.kt` la valide sans rien ouvrir à son `onStop` (Accueil,
  /// apps récentes, autre app, Retour), ou aussitôt si l'app est déjà partie
  /// (D-118) ; Android installe puis tue l'app. Confirmation demandée ou
  /// échec : rien, la mise à jour attend le démarrage suivant.
  @override
  Future<void> installOnLeave() async {
    if (!_selfUpdate) return;
    final choice = ++_choice;
    _committed = null;
    _onFailed = null;
    try {
      final id = await _prepareSession();
      if (choice != _choice) return;
      _channel.setMethodCallHandler(_onStatus);
      // Synchrone : un « Mettre à jour » choisi ensuite efface toujours ce
      // marqueur, jamais l'inverse.
      _leave.writeAsStringSync('$id');
      await _channel.invokeMethod<void>('armSession');
      log('Mise à jour : session $id armée pour le départ');
    } on PlatformException catch (e) {
      log('Mise à jour : session impossible à armer', error: e.code);
      if (choice == _choice) await _delete(_leave);
    }
  }

  /// Statut d'une session validée (`sessionStatus` de `MainActivity.kt`).
  /// Confirmation demandée (-1) : l'écran d'Android est déjà ouvert (sauf
  /// en quittant) ; réussite (0) : Android ferme l'app. Échec : l'app reste,
  /// l'installateur du système s'ouvre, sauf pour le statut 3, et [_failed]
  /// le dit. En quittant, ou pour une session remplacée depuis (Android peut
  /// annoncer son abandon) : rien.
  Future<void> _onStatus(MethodCall call) async {
    if (call.method != 'sessionStatus') return;
    final args = call.arguments as Map<Object?, Object?>;
    final status = args['status'];
    log('Mise à jour : session ${args['id']} : statut $status');
    if (args['id'] != _committed || status is! int || status <= 0) return;
    _committed = null;
    if (status == _aborted) return _failed(fallback: false);
    try {
      await _openInstaller();
      _failed(fallback: true);
    } on PlatformException catch (e) {
      log("Mise à jour : installateur d'Android impossible", error: e.code);
      _failed(fallback: false);
    }
  }

  /// Ouvre l'installateur du système sur l'APK : Android demande une
  /// confirmation.
  Future<void> _openInstaller() async {
    // Le paquet de l'installateur du système qui ouvre l'APK ; vide : aucun
    // trouvé, Android a choisi l'app (D-060).
    final installer = await _channel.invokeMethod<String>('install');
    if (installer == null) return;
    log(
      installer.isEmpty
          ? 'Mise à jour : installateur du système introuvable, choix laissé '
                'à Android'
          : 'Mise à jour : installateur $installer',
    );
  }

  @override
  Future<int?> freeSpace() async {
    try {
      return await _channel.invokeMethod<int>('freeSpace');
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// Version de l'APK vérifié dans [workDir], `null` sans lui.
  Future<String?> _preparedVersion() async {
    try {
      return await _version.readAsString();
    } on FileSystemException {
      return null;
    }
  }

  /// L'APK a encore la somme lue dans la liste signée. `false` sans elle :
  /// préparé par une version de l'app qui ne vérifiait pas la liste.
  Future<bool> _verified() async {
    try {
      return await _sum.readAsString() == await sha256OfFile(_apk);
    } on FileSystemException {
      return false;
    }
  }

  /// Même version, APK entier et toujours conforme à sa somme : sa session
  /// sera reprise par [prepared]. Sinon, [Updater.prepare] vide [workDir],
  /// id de session compris : elle ne resservira pas.
  @override
  Future<bool> ready(Update update) async =>
      await _preparedVersion() == update.version &&
      await _apk.exists() &&
      await _apk.length() == update.size &&
      await _verified();

  @override
  Future<bool> installPending(
    String current, {
    Future<bool> Function(int size)? allow,
  }) async {
    // Armée avant un plantage : seul un nouveau « Plus tard » réarme.
    await _delete(_leave);
    final version = await _preparedVersion();
    if (version == null) return false;
    if (!isNewer(version, current) || !await _apk.exists()) {
      // Déjà installée, ou effacée avec le cache par Android : place nette.
      await _abandonSessions();
      await workDir.delete(recursive: true);
      return false;
    }
    // Dès Android 12, rien d'ici : la vérification qui suit propose de
    // nouveau le dialogue (D-111), sa session gardée ; [ready] vérifie l'APK.
    if (_selfUpdate) return false;
    // Avant [allow] : retenue, l'accord de l'utilisateur ouvre l'installateur
    // sans repasser par ici. Place nette : la vérification qui suit propose
    // de la retélécharger.
    if (!await _verified()) {
      log('Mise à jour $version en attente écartée : somme');
      await workDir.delete(recursive: true);
      return false;
    }
    // Retenue (place insuffisante) : elle reste là pour plus tard.
    if (allow != null && !await allow(await _apk.length())) return false;
    try {
      await _openInstaller();
    } on PlatformException {
      // Installation impossible (APK refusé, aucun installateur) : place
      // nette, sinon la même erreur reviendrait à chaque démarrage et
      // masquerait les mises à jour suivantes.
      await workDir.delete(recursive: true);
      return false;
    }
    return true;
  }
}
