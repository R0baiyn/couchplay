import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:couchplay/logging.dart';
import 'package:couchplay/update/android_installer.dart';
import 'package:couchplay/update/release_signature.dart';
import 'package:couchplay/update/updater.dart';
import 'package:couchplay/update/windows_installer.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_server.dart';

/// Installation simulée : retient ce qui lui est confié.
final class _FakeInstaller implements Installer {
  _FakeInstaller(
    this.workDir, {
    this.pending = false,
    this.pendingError,
    this.pendingSize,
    this.free,
    this.signed = false,
  });

  @override
  final Directory workDir;

  /// Réponse de [installPending].
  final bool pending;

  /// Levée par [installPending] à la place de sa réponse.
  final Exception? pendingError;

  /// Taille d'un fichier en attente soumis à `allow` avant l'installation.
  final int? pendingSize;

  /// Réponse de [freeSpace].
  final int? free;

  /// Nombre d'appels à [installNow].
  var installs = 0;

  /// Contenu de chaque fichier préparé.
  final received = <String>[];

  /// Somme confiée avec chaque fichier préparé.
  final sums = <String?>[];

  @override
  final bool signed;

  @override
  String get assetSuffix => '-windows-portable.zip';

  @override
  String get later => 'plus tard';

  @override
  String? get closingNotice => null;

  @override
  String get packageName => 'update.zip';

  @override
  Future<void> prepared(Update update, File package, String? sha256) async {
    received.add(await package.readAsString());
    sums.add(sha256);
  }

  @override
  Future<void> installNow({void Function(bool fallback)? onFailed}) async =>
      installs++;

  /// Nombre d'appels à [installOnLeave].
  var leaves = 0;

  @override
  Future<void> installOnLeave() async => leaves++;

  @override
  Future<bool> installPending(
    String current, {
    Future<bool> Function(int size)? allow,
  }) async {
    if (pendingError case final error?) throw error;
    if (pendingSize case final size?) {
      if (allow != null && !await allow(size)) return false;
      await installNow();
      return true;
    }
    return pending;
  }

  @override
  Future<int?> freeSpace() async => free;

  @override
  Future<bool> ready(Update update) async => false;
}

/// Somme de [content], comme dans `SHA256SUMS`.
String _sumOf(String content) =>
    sha256.convert(utf8.encode(content)).toString();

/// APK de la release 0.1.1 des tests Android, de 3 octets.
const _apkName = 'couchplay-0.1.1-android-arm64.apk';

Update _apkUpdate({String file = _apkName, int size = 3}) => Update(
  version: '0.1.1',
  notes: '',
  asset: Uri.parse(
    'https://github.com/R0baiyn/couchplay/releases/download/v0.1.1/$file',
  ),
  size: size,
);

/// Clé de test, sans rapport avec celle des releases.
final _apkSeed = List.filled(keyLength, 7);

/// Répond comme une release Android qui sert [served] et dont la liste
/// signée donne à [listed] la somme de [signed] ; sans signature si
/// [withSignature] est faux.
Future<FakeAdapter> _apkRelease({
  String served = 'new',
  String signed = 'new',
  String listed = _apkName,
  bool withSignature = true,
}) async {
  final sums = formatSums({listed: _sumOf(signed)});
  final signature = await signBytes(utf8.encode(sums), _apkSeed);
  return FakeAdapter(
    (options) async => switch (options.uri.pathSegments.last) {
      sumsName => ResponseBody.fromString(sums, 200),
      signatureName => ResponseBody.fromString(
        withSignature ? signature : '',
        withSignature ? 200 : 404,
      ),
      _ => ResponseBody.fromString(served, 200),
    },
  );
}

Future<Updater> _apkUpdater(Directory workDir, FakeAdapter adapter) async =>
    Updater(
      version: '0.1.0',
      installer: AndroidInstaller(
        assetSuffix: '-android-arm64.apk',
        workDir: workDir,
        sdk: 31,
      ),
      adapter: adapter,
      publicKey: await publicKeyOf(_apkSeed),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('spaceShortfall', () {
    // Fire TV, essai du 2026-11-21 (D-059) : l'APK armv7 de la 1.3.0 et la
    // place libre mesurée avant « Mettre à jour », puis au redémarrage, où
    // l'installation a échoué (INSUFFICIENT_STORAGE).
    const apk = 29450459;
    const freeBefore = 650940416;
    const freeAtStartup = 601075712;
    // Cible `freeCache` d'installd.
    const target = 1048576000;

    test('Fire TV, avant le téléchargement : avertissement', () {
      final short = spaceShortfall(freeBefore, apk, downloaded: false);
      expect(short?.free, freeBefore);
      expect(short?.needed, target + 2 * apk);
    });

    test('Fire TV, APK déjà téléchargé : avertissement', () {
      final short = spaceShortfall(freeAtStartup, apk, downloaded: true);
      expect(short?.free, freeAtStartup);
      expect(short?.needed, target + apk);
    });

    test('place suffisante : rien', () {
      expect(spaceShortfall(target + 2 * apk, apk, downloaded: false), isNull);
      expect(spaceShortfall(target + apk, apk, downloaded: true), isNull);
      expect(spaceShortfall(4000000000, apk, downloaded: false), isNull);
      expect(spaceShortfall(4000000000, apk, downloaded: true), isNull);
    });

    test('un octet de moins que le besoin : avertissement', () {
      expect(
        spaceShortfall(target + 2 * apk - 1, apk, downloaded: false),
        isNotNull,
      );
      expect(
        spaceShortfall(target + apk - 1, apk, downloaded: true),
        isNotNull,
      );
    });

    test('place inconnue : rien', () {
      expect(spaceShortfall(null, apk, downloaded: false), isNull);
    });

    test('Updater.shortfall compte le téléchargement à venir', () async {
      final update = Update(
        version: '0.2.0',
        notes: '',
        asset: Uri(),
        size: apk,
      );
      Updater with_(int? free) => Updater(
        version: '0.1.0',
        installer: _FakeInstaller(Directory.systemTemp, free: free),
      );
      expect(
        (await with_(freeBefore).shortfall(update))?.needed,
        1048576000 + 2 * apk,
      );
      expect(await with_(null).shortfall(update), isNull);
      expect(await with_(4000000000).shortfall(update), isNull);
    });
  });

  group('isNewer', () {
    test('compare chaque numéro, pas le texte', () {
      expect(isNewer('0.1.10', '0.1.9'), isTrue);
      expect(isNewer('0.1.9', '0.1.10'), isFalse);
      expect(isNewer('1.0.0', '0.9.9'), isTrue);
    });

    test('ignore le préfixe v et le suffixe +build', () {
      expect(isNewer('v0.1.1', '0.1.0+1'), isTrue);
      expect(isNewer('v0.1.0', '0.1.0+7'), isFalse);
    });

    test('une version illisible n\'est jamais plus récente', () {
      expect(isNewer('latest', '0.1.0'), isFalse);
      expect(isNewer('v0.2', '0.1.0'), isFalse);
    });
  });

  group('updateFrom', () {
    Map<String, Object?> release({String tag = 'v0.1.1'}) => {
      'tag_name': tag,
      'body': '- Nouvelle icône\n',
      'assets': [
        {
          'name': 'couchplay-0.1.1-linux-x64.tar.gz',
          'browser_download_url': 'https://github.com/R0baiyn/couchplay/releases/download/v0.1.1/couchplay-0.1.1-linux-x64.tar.gz',
          'size': 40,
        },
        {
          'name': 'couchplay-0.1.1-windows-portable.zip',
          'browser_download_url': 'https://github.com/R0baiyn/couchplay/releases/download/v0.1.1/couchplay-0.1.1-windows-portable.zip',
          'size': 30,
        },
        {
          'name': 'couchplay-0.1.1-windows-setup.exe',
          'browser_download_url': 'https://github.com/R0baiyn/couchplay/releases/download/v0.1.1/couchplay-0.1.1-windows-setup.exe',
          'size': 20,
        },
        {
          'name': 'couchplay-0.1.1-android-armv7.apk',
          'browser_download_url': 'https://github.com/R0baiyn/couchplay/releases/download/v0.1.1/couchplay-0.1.1-android-armv7.apk',
          'size': 28,
        },
        {
          'name': 'couchplay-0.1.1-android-arm64.apk',
          'browser_download_url': 'https://github.com/R0baiyn/couchplay/releases/download/v0.1.1/couchplay-0.1.1-android-arm64.apk',
          'size': 31,
        },
      ],
    };

    const setup = '-windows-setup.exe';

    test('installée : l\'installateur', () {
      final update = updateFrom(release(), current: '0.1.0', suffix: setup)!;
      expect(update.version, '0.1.1');
      expect(update.notes, '- Nouvelle icône');
      expect(update.asset.path, endsWith('-windows-setup.exe'));
      expect(update.size, 20);
    });

    test('portable : le zip', () {
      final update = updateFrom(
        release(),
        current: '0.1.0',
        suffix: '-windows-portable.zip',
      )!;
      expect(update.asset.path, endsWith('-windows-portable.zip'));
      expect(update.size, 30);
    });

    test('Android : l\'APK de son architecture', () {
      Update? forAbi(Abi abi) => updateFrom(
        release(),
        current: '0.1.0',
        suffix: androidAssetSuffix(abi)!,
      );
      expect(forAbi(Abi.androidArm64)!.asset.path, endsWith('-arm64.apk'));
      expect(forAbi(Abi.androidArm64)!.size, 31);
      expect(forAbi(Abi.androidArm)!.asset.path, endsWith('-armv7.apk'));
      // Pas d'APK publié pour un émulateur x86_64 : pas de mise à jour.
      expect(androidAssetSuffix(Abi.androidX64), isNull);
    });

    test('rien si la version n\'est pas plus récente', () {
      expect(updateFrom(release(), current: '0.1.1', suffix: setup), isNull);
    });

    test('rien si le fichier vient d\'un autre hôte', () {
      final json = release();
      for (final asset in json['assets'] as List) {
        (asset as Map)['browser_download_url'] = 'https://example.com/x.exe';
      }
      expect(updateFrom(json, current: '0.1.0', suffix: setup), isNull);
    });

    test('la liste et sa signature ne passent jamais pour un fichier', () {
      // Une 1.2.1, qui ne vérifie rien, doit continuer à trouver son fichier.
      final json = release();
      json['assets'] = [
        for (final name in [sumsName, signatureName])
          {
            'name': name,
            'browser_download_url':
                'https://github.com/R0baiyn/couchplay/releases/download/v0.1.1/$name',
            'size': 10,
          },
        ...json['assets'] as List,
      ];
      for (final suffix in [
        setup,
        '-windows-portable.zip',
        '-android-arm64.apk',
        '-android-armv7.apk',
        '-linux-x64.tar.gz',
      ]) {
        final update = updateFrom(json, current: '0.1.0', suffix: suffix)!;
        expect(update.asset.path, endsWith(suffix));
      }
    });

    test('réponse inattendue : rien, sans exception', () {
      expect(updateFrom(null, current: '0.1.0', suffix: setup), isNull);
      expect(
        updateFrom({'tag_name': 'v9.0.0'}, current: '0.1.0', suffix: setup),
        isNull,
      );
    });
  });

  group('WindowsInstaller.forApp', () {
    late Directory app;
    setUp(() => app = Directory.systemTemp.createTempSync('couchplay-app'));
    tearDown(() => app.deleteSync(recursive: true));

    WindowsInstaller? installer() => WindowsInstaller.forApp(app);

    test('marqueur du zip : portable', () {
      File('${app.path}\\portable').createSync();
      expect(installer()?.portable, isTrue);
      expect(installer()?.assetSuffix, '-windows-portable.zip');
    });

    test('désinstalleur d\'Inno Setup : installée', () {
      File('${app.path}\\unins000.exe').createSync();
      expect(installer()?.portable, isFalse);
      expect(installer()?.assetSuffix, '-windows-setup.exe');
    });

    test('ni l\'un ni l\'autre (build local) : pas de mise à jour', () {
      expect(installer(), isNull);
    });

    test(
      'au démarrage, un fichier préparé sans vérification n\'est pas lancé',
      () async {
        // Comme après « Plus tard » dans une version qui ne vérifiait rien.
        final work = Directory('${app.path}\\couchplay-update')..createSync();
        File('${work.path}\\update.exe').writeAsStringSync('exe');
        final windows = WindowsInstaller(
          portable: false,
          appDir: app,
          workDir: work,
        );
        expect(await windows.installPending('0.1.0'), isFalse);
        expect(await windows.freeSpace(), isNull, reason: 'rien à signaler');
        expect(work.listSync(), hasLength(1), reason: 'rien de lancé');
      },
    );
  });

  group('prepare', () {
    late Directory work;
    setUp(() => work = Directory.systemTemp.createTempSync('couchplay-test'));
    tearDown(() {
      try {
        work.deleteSync(recursive: true);
      } on FileSystemException {
        // Fichier encore ouvert par un téléchargement annulé (Windows) : le
        // dossier temporaire reste, sans effet sur les tests.
      }
    });

    final update = Update(
      version: '0.1.1',
      notes: '',
      asset: Uri.parse('https://github.com/R0baiyn/couchplay/x.zip'),
      size: 3,
    );

    late _FakeInstaller installer;

    Updater updater(FakeAdapter adapter) => Updater(
      version: '0.1.0',
      installer: installer = _FakeInstaller(
        Directory('${work.path}${Platform.pathSeparator}update'),
      ),
      adapter: adapter,
    );

    test('fichier complet : confié à l\'installation', () async {
      await updater(FakeAdapter.replying('abc')).prepare(update);
      expect(installer.received, ['abc']);
      // Sans liste signée, aucune somme vérifiée à transmettre.
      expect(installer.sums, [null]);
    });

    test('une redirection vers un autre hôte est refusée', () async {
      final adapter = FakeAdapter(
        (_) async => ResponseBody.fromString(
          '',
          302,
          headers: {
            'location': ['https://example.com/x.zip'],
          },
        ),
      );
      await expectLater(
        updater(adapter).prepare(update),
        throwsA(isA<HttpException>()),
      );
      expect(adapter.calls, 1);
    });

    test('plus gros qu\'annoncé : coupé sans attendre la fin', () async {
      // 6 octets pour 3 annoncés, et le serveur ne termine jamais : seule la
      // coupure fait aboutir le test.
      final body = StreamController<Uint8List>()..add(Uint8List(6));
      addTearDown(body.close);
      await expectLater(
        updater(FakeAdapter((_) async => ResponseBody(body.stream, 200)))
            .prepare(update),
        throwsA(isA<HttpException>()),
      );
    });

    test('« Annuler » arrête un téléchargement qui traîne', () async {
      // Le serveur envoie un octet puis plus rien, sans fermer.
      final body = StreamController<Uint8List>()..add(Uint8List(1));
      addTearDown(body.close);
      final subject = updater(
        FakeAdapter((_) async => ResponseBody(body.stream, 200)),
      );
      final done = subject.prepare(update);
      // Annuler une fois le premier octet reçu : le téléchargement a commencé.
      for (var i = 0; i < 250 && subject.progress.value == 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(subject.progress.value, greaterThan(0));
      subject.cancel();
      await expectLater(
        done,
        throwsA(
          isA<DioException>().having(CancelToken.isCancel, 'annulé', true),
        ),
      );
    });

    test('redirection GitHub suivie, puis fichier tronqué refusé', () async {
      final adapter = FakeAdapter(
        (options) async => options.uri.host == 'github.com'
            ? ResponseBody.fromString(
                '',
                302,
                headers: {
                  'location': [
                    'https://release-assets.githubusercontent.com/x',
                  ],
                },
              )
            : ResponseBody.fromString('ab', 200),
      );
      await expectLater(
        updater(adapter).prepare(update),
        throwsA(isA<HttpException>()),
      );
      expect(adapter.calls, 2);
    });

    test('une seule préparation par version', () async {
      // Le serveur ne répond jamais : la préparation reste en cours.
      final body = StreamController<Uint8List>();
      addTearDown(body.close);
      final adapter = FakeAdapter((_) async => ResponseBody(body.stream, 200));
      final subject = updater(adapter);
      final first = subject.prepare(update);
      final second = subject.prepare(update);
      expect(identical(first, second), isTrue);
      for (var i = 0; i < 250 && adapter.calls == 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(adapter.calls, 1);
      subject.cancel();
      await expectLater(first, throwsA(isA<DioException>()));
    });

    test('un échec se retente au prochain appel', () async {
      final adapter = FakeAdapter.replying('', status: 404);
      final subject = updater(adapter);
      for (var i = 0; i < 2; i++) {
        await expectLater(subject.prepare(update), throwsA(anything));
      }
      expect(adapter.calls, 2);
    });
  });

  // D-111, D-118 : « Plus tard » arme la mise à jour, que le natif valide
  // quand l'app part (Android 12+ ; ailleurs, `installOnLeave` ne fait rien).
  group('« Plus tard » : armée pour le départ', () {
    late Directory work;
    setUp(() => work = Directory.systemTemp.createTempSync('couchplay-test'));
    tearDown(() => work.deleteSync(recursive: true));

    final update = Update(
      version: '0.1.1',
      notes: '',
      asset: Uri.parse('https://github.com/R0baiyn/couchplay/x.zip'),
      size: 3,
    );

    late _FakeInstaller installer;

    Updater updater({FakeAdapter? adapter}) => Updater(
      version: '0.1.0',
      installer: installer = _FakeInstaller(
        Directory('${work.path}${Platform.pathSeparator}update'),
      ),
      adapter: adapter ?? FakeAdapter.replying('abc'),
    );

    test('« Plus tard » : armée une fois préparée, une fois', () async {
      final subject = updater();
      await subject.later(update);
      expect(installer.received, ['abc'], reason: 'préparée avant');
      expect(installer.leaves, 1);
    });

    test('« Mettre à jour » : jamais armée', () async {
      final subject = updater();
      await subject.installNow(update);
      expect(installer.installs, 1);
      expect(installer.leaves, 0);
    });

    test('téléchargement en échec : pas armée', () async {
      final subject = updater(adapter: FakeAdapter.replying('', status: 404));
      await expectLater(subject.later(update), throwsA(anything));
      expect(installer.leaves, 0);
    });
  });

  // Démarrage sur Android 12+ avec une mise à jour en attente : le dialogue
  // revient (D-111) ; son APK, déjà là et toujours conforme à la somme
  // vérifiée au téléchargement, n'est pas retéléchargé.
  group('Android 12+ : déjà téléchargée', () {
    const channel = MethodChannel('couchplay/update');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late Directory work;
    late List<String> calls;

    /// Place libre annoncée par le canal : assez pour installer un APK déjà
    /// là, pas pour en télécharger un 2e.
    const free = 1048576000 + 4;

    File file(String name) => File('${work.path}/$name');

    setUp(() {
      work = Directory.systemTemp.createTempSync('couchplay-apk');
      file('version').writeAsStringSync('0.1.1');
      file('couchplay.apk').writeAsStringSync('apk');
      file('sha256').writeAsStringSync(_sumOf('apk'));
      file('session').writeAsStringSync('7');
      calls = [];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add('${call.method}(${call.arguments})');
        return switch (call.method) {
          // Comme Android : la session gardée, sinon une nouvelle.
          'prepareSession' => call.arguments ?? 8,
          'freeSpace' => free,
          _ => null,
        };
      });
    });
    tearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      channel.setMethodCallHandler(null);
      if (work.existsSync()) work.deleteSync(recursive: true);
    });

    Future<(Updater, FakeAdapter)> updater({String served = 'new'}) async {
      final adapter = await _apkRelease(served: served);
      return (await _apkUpdater(work, adapter), adapter);
    }

    test(
      '« Plus tard » : rien retéléchargé, session reprise et armée',
      () async {
        final (subject, adapter) = await updater();
        await subject.later(_apkUpdate());
        expect(adapter.calls, 0);
        expect(file('couchplay.apk').readAsStringSync(), 'apk');
        expect(calls, [
          'prepareSession(7)',
          'prepareSession(7)',
          'armSession(null)',
        ]);
        expect(file('leave').readAsStringSync(), '7');
        expect(
          file('sha256').readAsStringSync(),
          _sumOf('apk'),
          reason: 'gardée pour le démarrage suivant',
        );
      },
    );

    test('« Plus tard » puis « Mettre à jour » pendant la préparation : '
        "l'échec est dit, rien n'est armé", () async {
      final (subject, _) = await updater();
      var failed = 0;
      await Future.wait([
        subject.later(_apkUpdate()),
        subject.installNow(_apkUpdate(), onFailed: (_) => failed++),
      ]);
      expect(calls, isNot(contains('armSession(null)')));
      expect(file('leave').existsSync(), isFalse);
      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(
          const MethodCall('sessionStatus', {'id': 7, 'status': 3}),
        ),
        (_) {},
      );
      expect(failed, 1);
    });

    test('« Mettre à jour » : rien retéléchargé, session validée', () async {
      final (subject, adapter) = await updater();
      await subject.installNow(_apkUpdate());
      expect(adapter.calls, 0);
      expect(calls, contains('commitSession(7)'));
    });

    test("place : l'APK déjà là compte une fois", () async {
      final (subject, _) = await updater();
      expect(await subject.shortfall(_apkUpdate()), isNull);
      // 2 × APK si rien n'est là : trop peu de place.
      file('couchplay.apk').deleteSync();
      expect(await subject.shortfall(_apkUpdate()), isA<ShortOfSpace>());
    });

    // Tout ce qui ne vaut plus la somme vérifiée : l'APK et sa session sont
    // oubliés, la release est retéléchargée et revérifiée.
    final broken = <String, void Function()>{
      'APK incomplet': () => file('couchplay.apk').writeAsStringSync('ap'),
      'APK modifié, même taille': () =>
          file('couchplay.apk').writeAsStringSync('apq'),
      "sans somme (préparé par une version d'avant)": () =>
          file('sha256').deleteSync(),
      'somme vide (écriture coupée)': () =>
          file('sha256').writeAsStringSync(''),
      'somme illisible': () => file('sha256').writeAsBytesSync([0xff, 0xfe]),
    };
    for (final MapEntry(key: name, value: damage) in broken.entries) {
      test('$name : retéléchargé et revérifié, nouvelle session', () async {
        damage();
        final (subject, adapter) = await updater();
        expect(await subject.installer.ready(_apkUpdate()), isFalse);
        await subject.later(_apkUpdate());
        expect(adapter.calls, 3, reason: 'liste, signature, APK');
        expect(file('couchplay.apk').readAsStringSync(), 'new');
        expect(file('sha256').readAsStringSync(), _sumOf('new'));
        expect(calls, [
          'prepareSession(null)',
          'prepareSession(8)',
          'armSession(null)',
        ]);
        expect(
          await subject.installer.ready(_apkUpdate()),
          isTrue,
          reason: 'pas de 2e téléchargement au démarrage suivant',
        );
      });
    }

    test(
      'sans somme, puis release refusée : ancienne session oubliée',
      () async {
        file('sha256').deleteSync();
        final (subject, _) = await updater(served: 'neq');
        await expectLater(
          subject.installNow(_apkUpdate()),
          throwsA(isA<UnsignedUpdate>()),
        );
        expect(calls, isEmpty);
        expect(work.existsSync(), isFalse);
      },
    );
  });

  // Même règle que sous Windows : la signature de l'APK ne suffit pas, un
  // vieil APK de l'app la porte aussi.
  group('prepare signé (Android)', () {
    const channel = MethodChannel('couchplay/update');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late Directory work;
    late Directory updateDir;
    late List<String> calls;

    setUp(() {
      work = Directory.systemTemp.createTempSync('couchplay-apk');
      updateDir = Directory('${work.path}/update');
      calls = [];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return call.method == 'prepareSession' ? 7 : null;
      });
    });
    tearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      channel.setMethodCallHandler(null);
      work.deleteSync(recursive: true);
    });

    /// « Mettre à jour » puis « Plus tard » : [error], rien confié à Android.
    Future<void> expectRefused(
      FakeAdapter adapter, {
      Update? of,
      Matcher error = const TypeMatcher<UnsignedUpdate>(),
    }) async {
      final subject = await _apkUpdater(updateDir, adapter);
      final update = of ?? _apkUpdate();
      await expectLater(subject.installNow(update), throwsA(error));
      await expectLater(subject.later(update), throwsA(error));
      expect(calls, isEmpty, reason: 'ni session ni installateur');
      expect(updateDir.existsSync(), isFalse, reason: 'fichier effacé');
    }

    test('APK dans la liste signée : préparé, somme gardée', () async {
      final subject = await _apkUpdater(updateDir, await _apkRelease());
      await subject.prepare(_apkUpdate());
      expect(calls, ['prepareSession']);
      String read(String name) =>
          File('${updateDir.path}/$name').readAsStringSync();
      expect(read('couchplay.apk'), 'new');
      expect(read('version'), '0.1.1');
      expect(read('sha256'), _sumOf('new'));
    });

    test('APK remplacé (même taille) : refusé et effacé', () async {
      await expectRefused(await _apkRelease(served: 'old'));
    });

    test('APK absent de la liste : refusé', () async {
      await expectRefused(
        await _apkRelease(listed: 'couchplay-0.1.1-android-armv7.apk'),
      );
    });

    test("APK signé d'une autre version : refusé", () async {
      // Une release 0.1.1 qui ressert l'APK et la liste de la 0.1.0.
      const old = 'couchplay-0.1.0-android-arm64.apk';
      await expectRefused(
        await _apkRelease(listed: old),
        of: _apkUpdate(file: old),
      );
    });

    test('signature absente : refusé', () async {
      await expectRefused(
        await _apkRelease(withSignature: false),
        error: isA<DioException>(),
      );
    });
  });

  // D-111 : « CouchPlay est à jour : version X. » au lancement qui suit une
  // mise à jour, d'après la version notée au lancement précédent.
  group('« Mise à jour faite »', () {
    late Directory work;
    late File marker;
    setUp(() {
      work = Directory.systemTemp.createTempSync('couchplay-lancement');
      marker = File('${work.path}${Platform.pathSeparator}last-version');
    });
    tearDown(() => work.deleteSync(recursive: true));

    Future<StartupOffer?> start(
      String version,
      String build, {
      Installer? installer,
      FakeAdapter? adapter,
    }) => Updater(
      version: version,
      build: build,
      lastLaunch: marker,
      installer: installer ?? _FakeInstaller(work),
      adapter: adapter ?? FakeAdapter.replying('{}'),
    ).startup();

    test('1re installation : rien, la version est notée', () async {
      expect(await start('0.1.0', '5'), isNull);
      expect(marker.readAsStringSync(), '0.1.0+5');
    });

    test('après une mise à jour : dit une seule fois, sans vérifier', () async {
      marker.writeAsStringSync('0.1.0+4');
      final adapter = FakeAdapter.replying('{}');
      final offer = await start('0.1.1', '5', adapter: adapter);
      expect(offer, isA<UpdateDone>());
      expect((offer! as UpdateDone).version, '0.1.1');
      expect(adapter.calls, 0, reason: 'une boîte à la fois');
      expect(await start('0.1.1', '5'), isNull);
    });

    test('même version : rien', () async {
      marker.writeAsStringSync('0.1.1+5');
      expect(await start('0.1.1', '5'), isNull);
    });

    test('seul le build change (candidat 1.5.1+23 → +24) : dit', () async {
      marker.writeAsStringSync('0.1.1+4');
      expect(await start('0.1.1', '5'), isA<UpdateDone>());
    });

    // Copie portable plus ancienne lancée à côté de l'app installée (D-124).
    for (final (label, version, build) in [
      ('version plus ancienne', '0.1.0', '4'),
      ('build plus petit à version égale', '0.1.1', '4'),
      ('build illisible', '0.1.1', ''),
    ]) {
      test('$label : rien, notée, mise à jour vérifiée', () async {
        marker.writeAsStringSync('0.1.1+5');
        final adapter = FakeAdapter.replying('{}');
        expect(await start(version, build, adapter: adapter), isNull);
        expect(marker.readAsStringSync(), '$version+$build');
        expect(adapter.calls, 1);
      });
    }

    for (final last in ['abc', '0.1.1+x']) {
      test('marqueur illisible « $last » : rien, réécrit', () async {
        marker.writeAsStringSync(last);
        expect(await start('0.1.1', '5'), isNull);
        expect(marker.readAsStringSync(), '0.1.1+5');
      });
    }

    test('marqueur vide (écriture coupée) : comme une 1re fois', () async {
      marker.writeAsStringSync('');
      expect(await start('0.1.1', '5'), isNull);
      expect(marker.readAsStringSync(), '0.1.1+5');
    });

    test('Windows : dit après la relance', () async {
      marker.writeAsStringSync('0.1.0+4');
      final app = Directory('${work.path}${Platform.pathSeparator}app')
        ..createSync();
      final offer = await start(
        '0.1.1',
        '5',
        installer: WindowsInstaller(
          portable: false,
          appDir: app,
          workDir: Directory('${work.path}${Platform.pathSeparator}maj'),
        ),
      );
      expect(offer, isA<UpdateDone>());
    });

    test('Android : dit, et le dossier de la mise à jour est vidé', () async {
      const channel = MethodChannel('couchplay/update');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async => null);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final apk = Directory('${work.path}${Platform.pathSeparator}update')
        ..createSync();
      File('${apk.path}/version').writeAsStringSync('0.1.1');
      File('${apk.path}/couchplay.apk').writeAsStringSync('apk');
      marker.writeAsStringSync('0.1.0+4');
      final offer = await start(
        '0.1.1',
        '5',
        installer: AndroidInstaller(assetSuffix: '', workDir: apk, sdk: 31),
      );
      expect(offer, isA<UpdateDone>());
      expect(apk.existsSync(), isFalse);
    });
  });

  group('prepare signé (Windows)', () {
    late Directory work;
    late Directory updateDir;
    late List<int> seed;
    late List<int> publicKey;
    late _FakeInstaller installer;
    setUp(() async {
      work = Directory.systemTemp.createTempSync('couchplay-signed');
      updateDir = Directory('${work.path}${Platform.pathSeparator}update');
      // Clé de test tirée à chaque exécution, jamais écrite en dur.
      final random = Random.secure();
      seed = [for (var i = 0; i < keyLength; i++) random.nextInt(256)];
      publicKey = await publicKeyOf(seed);
    });
    tearDown(() => work.deleteSync(recursive: true));

    const name = 'couchplay-0.1.1-windows-portable.zip';
    Update updateOf(String file) => Update(
      version: '0.1.1',
      notes: '',
      asset: Uri.parse(
        'https://github.com/R0baiyn/couchplay/releases/download/v0.1.1/$file',
      ),
      size: 3,
    );
    final update = updateOf(name);

    /// Liste de la release, avec la somme de [content] pour [listed].
    Future<(String, String)> signedList(
      String content, {
      String listed = name,
      List<int>? key,
    }) async {
      final sums = formatSums({
        listed: sha256.convert(utf8.encode(content)).toString(),
        'couchplay-0.1.1-windows-setup.exe': '0' * 64,
      });
      return (sums, await signBytes(utf8.encode(sums), key ?? seed));
    }

    /// Répond comme la release : la liste, sa signature et le fichier.
    FakeAdapter release({
      String? sums,
      String? signature,
      String package = 'abc',
    }) => FakeAdapter((options) async {
      final body = switch (options.uri.pathSegments.last) {
        sumsName => sums,
        signatureName => signature,
        _ => package,
      };
      return ResponseBody.fromString(body ?? '', body == null ? 404 : 200);
    });

    Updater updater(FakeAdapter adapter) => Updater(
      version: '0.1.0',
      installer: installer = _FakeInstaller(updateDir, signed: true),
      adapter: adapter,
      publicKey: publicKey,
    );

    Future<void> expectRefused(FakeAdapter adapter, {Update? of}) async {
      await expectLater(
        updater(adapter).prepare(of ?? update),
        throwsA(isA<UnsignedUpdate>()),
      );
      expect(installer.received, isEmpty);
      expect(updateDir.existsSync(), isFalse, reason: 'fichier effacé');
    }

    test('fichier dans la liste signée : confié à l\'installation', () async {
      final (sums, signature) = await signedList('abc');
      final adapter = release(sums: sums, signature: signature);
      await updater(adapter).prepare(update);
      expect(installer.received, ['abc']);
      // La somme de la liste signée, pour la revérifier à l'installation.
      expect(installer.sums, [sha256.convert(utf8.encode('abc')).toString()]);
      expect(adapter.calls, 3);
    });

    test('fichier remplacé (même taille) : refusé et effacé', () async {
      final (sums, signature) = await signedList('abc');
      await expectRefused(
        release(sums: sums, signature: signature, package: 'abd'),
      );
    });

    test('liste modifiée après signature : refusée', () async {
      final (_, signature) = await signedList('abc');
      final (forged, _) = await signedList('abd');
      await expectRefused(
        release(sums: forged, signature: signature, package: 'abd'),
      );
    });

    test('signée par une autre clé : refusée', () async {
      final (sums, signature) = await signedList(
        'abc',
        key: List.filled(keyLength, 7),
      );
      await expectRefused(release(sums: sums, signature: signature));
    });

    test('signature illisible : refusée', () async {
      final (sums, _) = await signedList('abc');
      await expectRefused(release(sums: sums, signature: 'ÿþ'));
    });

    test('fichier absent de la liste : refusé', () async {
      final (sums, signature) = await signedList(
        'abc',
        listed: 'couchplay-0.1.1-windows-other.zip',
      );
      await expectRefused(release(sums: sums, signature: signature));
    });

    test('fichier signé d\'une autre version : refusé', () async {
      // Une release 0.1.1 qui ressert le zip signé de la 0.1.0.
      const old = 'couchplay-0.1.0-windows-portable.zip';
      final (sums, signature) = await signedList('abc', listed: old);
      await expectRefused(
        release(sums: sums, signature: signature),
        of: updateOf(old),
      );
    });

    test('signature absente : échec avant le gros téléchargement', () async {
      final (sums, _) = await signedList('abc');
      final adapter = release(sums: sums);
      await expectLater(
        updater(adapter).prepare(update),
        throwsA(isA<DioException>()),
      );
      expect(installer.received, isEmpty);
      expect(adapter.calls, 2, reason: 'fichier jamais demandé');
    });

    test('erreur en route : aucun fichier non vérifié ne reste', () async {
      final (sums, signature) = await signedList('abc');
      // Le fichier arrive tronqué après la liste et sa signature.
      final adapter = FakeAdapter((options) async {
        final body = switch (options.uri.pathSegments.last) {
          sumsName => sums,
          signatureName => signature,
          _ => 'ab',
        };
        return ResponseBody.fromString(body, 200);
      });
      await expectLater(
        updater(adapter).prepare(update),
        throwsA(isA<HttpException>()),
      );
      expect(updateDir.existsSync(), isFalse);
    });

    test('liste démesurée : coupée', () async {
      final (_, signature) = await signedList('abc');
      await expectLater(
        updater(release(sums: 'a' * (128 * 1024), signature: signature))
            .prepare(update),
        throwsA(isA<HttpException>()),
      );
      expect(installer.received, isEmpty);
    });
  });

  group('AndroidInstaller', () {
    late Directory work;
    late List<String> calls;
    const channel = MethodChannel('couchplay/update');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    setUp(() {
      work = Directory.systemTemp.createTempSync('couchplay-apk');
      calls = [];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return call.method == 'freeSpace' ? 572723200 : null;
      });
    });
    tearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      if (work.existsSync()) work.deleteSync(recursive: true);
    });

    AndroidInstaller installer() =>
        AndroidInstaller(assetSuffix: '-android-arm64.apk', workDir: work);

    /// Comme après un téléchargement « Plus tard » de la 0.2.1.
    Future<void> prepare() async {
      final apk = File('${work.path}/couchplay.apk')..writeAsStringSync('apk');
      await installer().prepared(
        Update(version: '0.2.1', notes: '', asset: Uri(), size: 3),
        apk,
        _sumOf('apk'),
      );
    }

    test(
      'remise à plus tard : l\'installateur s\'ouvre au démarrage',
      () async {
        await prepare();
        expect(await installer().installPending('0.2.0'), isTrue);
        expect(calls, ['install']);
      },
    );

    test('retenue par allow : ni installateur ni effacement', () async {
      await prepare();
      final sizes = <int>[];
      final started = await installer().installPending(
        '0.2.0',
        allow: (size) async {
          sizes.add(size);
          return false;
        },
      );
      expect(started, isFalse);
      expect(sizes, [3]);
      expect(calls, isEmpty);
      expect(File('${work.path}/couchplay.apk').existsSync(), isTrue);
      expect(File('${work.path}/version').existsSync(), isTrue);
    });

    for (final (name, damage) in [
      (
        'APK modifié, même taille',
        (Directory work) =>
            File('${work.path}/couchplay.apk').writeAsStringSync('apq'),
      ),
      (
        "sans somme (préparé par une version d'avant)",
        (Directory work) => File('${work.path}/sha256').deleteSync(),
      ),
    ]) {
      test('$name : rien ouvert, allow pas consulté, dossier vidé', () async {
        await prepare();
        damage(work);
        var asked = false;
        final started = await installer().installPending(
          '0.2.0',
          allow: (_) async => asked = true,
        );
        expect(started, isFalse);
        expect(
          asked,
          isFalse,
          reason: "« Continuer » ouvrirait l'installateur",
        );
        expect(calls, isEmpty);
        expect(work.existsSync(), isFalse);
      });
    }

    test('acceptée par allow : l\'installateur s\'ouvre', () async {
      await prepare();
      final started = await installer().installPending(
        '0.2.0',
        allow: (_) async => true,
      );
      expect(started, isTrue);
      expect(calls, ['install']);
    });

    test('déjà installée : allow n\'est pas consulté', () async {
      await prepare();
      var asked = false;
      await installer().installPending(
        '0.2.1',
        allow: (_) async => asked = true,
      );
      expect(asked, isFalse);
    });

    for (final (answer, logged) in [
      ('com.exemple.installateur', 'installateur com.exemple.installateur'),
      ('', 'installateur du système introuvable'),
    ]) {
      test('installateur « $answer » écrit au journal', () async {
        final journal = File('${work.path}/couchplay.log');
        openJournal(journal);
        addTearDown(closeJournal);
        messenger.setMockMethodCallHandler(channel, (_) async => answer);

        await installer().installNow();
        await flushJournal();

        expect(journal.readAsStringSync(), contains(logged));
      });
    }

    test('place libre lue par le canal', () async {
      expect(await installer().freeSpace(), 572723200);
      expect(calls, ['freeSpace']);
    });

    test('canal sans réponse : place inconnue', () async {
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => throw PlatformException(code: 'freeSpace'),
      );
      expect(await installer().freeSpace(), isNull);
      messenger.setMockMethodCallHandler(channel, null);
      expect(await installer().freeSpace(), isNull);
    });

    test('déjà installée : rien, et le dossier est vidé', () async {
      await prepare();
      expect(await installer().installPending('0.2.1'), isFalse);
      expect(calls, isEmpty);
      expect(work.existsSync(), isFalse);
    });

    test('téléchargement inachevé (sans version) : rien', () async {
      File('${work.path}/couchplay.apk').writeAsStringSync('ap');
      expect(await installer().installPending('0.2.0'), isFalse);
      expect(calls, isEmpty);
    });

    for (final version in ['', 'abc']) {
      test(
        'fichier version illisible (« $version ») : rien, dossier vidé',
        () async {
          File('${work.path}/couchplay.apk').writeAsStringSync('apk');
          File('${work.path}/version').writeAsStringSync(version);
          expect(await installer().installPending('0.2.0'), isFalse);
          expect(calls, isEmpty);
          expect(work.existsSync(), isFalse);
        },
      );
    }

    test('APK effacé avec le cache : rien', () async {
      await prepare();
      File('${work.path}/couchplay.apk').deleteSync();
      expect(await installer().installPending('0.2.0'), isFalse);
      expect(calls, isEmpty);
    });

    test('« Mettre à jour » ouvre l\'installateur', () async {
      await installer().installNow();
      expect(calls, ['install']);
    });
  });

  group('au démarrage', () {
    Future<StartupOffer?> startup(Updater updater) {
      final container = ProviderContainer(
        overrides: [updaterProvider.overrideWithValue(updater)],
      );
      addTearDown(container.dispose);
      return container.read(startupUpdateProvider.future);
    }

    test('hors ligne : pas de mise à jour, sans erreur', () async {
      final updater = Updater(
        version: '0.1.0',
        installer: _FakeInstaller(Directory.systemTemp),
        adapter: FakeAdapter.failing(DioExceptionType.connectionError),
      );
      expect(await startup(updater), isNull);
    });

    test(
      'une mise à jour remise à plus tard s\'installe, sans vérifier',
      () async {
        final adapter = FakeAdapter.replying('{}');
        final updater = Updater(
          version: '0.1.0',
          installer: _FakeInstaller(Directory.systemTemp, pending: true),
          adapter: adapter,
        );
        expect(await startup(updater), isNull);
        expect(adapter.calls, 0);
      },
    );

    test(
      'trop peu de place : l\'installateur attend l\'accord, sans vérifier',
      () async {
        final adapter = FakeAdapter.replying('{}');
        final installer = _FakeInstaller(
          Directory.systemTemp,
          pendingSize: 29450459,
          free: 572723200,
        );
        final updater = Updater(
          version: '0.1.0',
          installer: installer,
          adapter: adapter,
        );
        final offer = await startup(updater);
        expect(offer, isA<ShortOfSpace>());
        expect((offer! as ShortOfSpace).free, 572723200);
        expect(installer.installs, 0);
        expect(adapter.calls, 0);
      },
    );

    test('place suffisante : l\'installateur s\'ouvre seul', () async {
      final installer = _FakeInstaller(
        Directory.systemTemp,
        pendingSize: 29450459,
        free: 4000000000,
      );
      final updater = Updater(
        version: '0.1.0',
        installer: installer,
        adapter: FakeAdapter.replying('{}'),
      );
      expect(await startup(updater), isNull);
      expect(installer.installs, 1);
    });

    test('Android 12+, en attente : de nouveau proposée, rien installé', () async {
      const channel = MethodChannel('couchplay/update');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final work = Directory.systemTemp.createTempSync('couchplay-apk');
      addTearDown(() => work.deleteSync(recursive: true));
      File('${work.path}/version').writeAsStringSync('0.1.1');
      File('${work.path}/couchplay.apk').writeAsStringSync('apk');
      final updater = Updater(
        version: '0.1.0',
        installer: AndroidInstaller(
          assetSuffix: '-android-arm64.apk',
          workDir: work,
          sdk: 31,
        ),
        adapter: FakeAdapter(
          (_) async => ResponseBody.fromString(
            jsonEncode({
              'tag_name': 'v0.1.1',
              'assets': [
                {
                  'name': 'couchplay-0.1.1-android-arm64.apk',
                  'browser_download_url':
                      'https://github.com/R0baiyn/couchplay/releases/download/'
                      'v0.1.1/couchplay-0.1.1-android-arm64.apk',
                  'size': 3,
                },
              ],
            }),
            200,
            headers: {
              Headers.contentTypeHeader: [Headers.jsonContentType],
            },
          ),
        ),
      );
      final offer = await startup(updater);
      expect(offer, isA<Update>());
      expect((offer! as Update).version, '0.1.1');
      expect(calls, isNot(contains('install')));
      expect(calls, isNot(contains('abandonSessions')));
    });

    test(
      'installateur introuvable : pas de mise à jour, sans erreur',
      () async {
        final updater = Updater(
          version: '0.1.0',
          installer: _FakeInstaller(
            Directory.systemTemp,
            pendingError: PlatformException(code: 'install'),
          ),
          adapter: FakeAdapter.replying('{}'),
        );
        expect(await startup(updater), isNull);
      },
    );
  });

  test('téléchargement : HTTPS chez GitHub seulement', () {
    expect(
      isAllowedDownload(Uri.parse('https://github.com/R0baiyn/couchplay')),
      isTrue,
    );
    expect(
      isAllowedDownload(
        Uri.parse('https://release-assets.githubusercontent.com/x'),
      ),
      isTrue,
    );
    expect(isAllowedDownload(Uri.parse('http://github.com/x')), isFalse);
    expect(
      isAllowedDownload(Uri.parse('https://github.com.evil.io/x')),
      isFalse,
    );
  });
}
