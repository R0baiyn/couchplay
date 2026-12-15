import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:couchplay/logging.dart';
import 'package:couchplay/update/android_installer.dart';
import 'package:couchplay/update/updater.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Somme de l'APK simulé, gardée à côté de lui une fois vérifié.
final _sum = sha256.convert('apk'.codeUnits).toString();

void main() {
  group('androidAssetSuffixFor', () {
    test('téléphone 64 bits dont l\'app tourne en armv7 : arm64', () {
      expect(
        androidAssetSuffixFor(['arm64-v8a'], Abi.androidArm),
        '-android-arm64.apk',
      );
    });

    test('TV 32 bits (aucune architecture 64 bits) : armv7', () {
      expect(androidAssetSuffixFor([], Abi.androidArm), '-android-armv7.apk');
    });

    test('émulateur x86_64 : aucun APK publié', () {
      expect(androidAssetSuffixFor(['x86_64'], Abi.androidX64), isNull);
    });

    test('x86_64 qui traduit l\'arm64 (émulateur, Chromebook) : aucun', () {
      expect(
        androidAssetSuffixFor(['x86_64', 'arm64-v8a'], Abi.androidX64),
        isNull,
      );
    });

    test('liste inconnue (canal muet) sur un processus arm64 : arm64', () {
      expect(androidAssetSuffixFor([], Abi.androidArm64), '-android-arm64.apk');
    });
  });

  group('deviceAssetSuffix', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('couchplay/update');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    test('lit les architectures 64 bits par le canal', () async {
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return ['arm64-v8a'];
      });
      expect(
        await AndroidInstaller.deviceAssetSuffix(current: Abi.androidArm),
        '-android-arm64.apk',
      );
      expect(calls, ['supported64BitAbis']);
    });

    test("erreur du canal : l'architecture du processus seule", () async {
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => throw PlatformException(code: 'x'),
      );
      expect(
        await AndroidInstaller.deviceAssetSuffix(current: Abi.androidArm),
        '-android-armv7.apk',
      );
    });

    test("canal absent : l'architecture du processus seule", () async {
      expect(
        await AndroidInstaller.deviceAssetSuffix(current: Abi.androidArm64),
        '-android-arm64.apk',
      );
    });
  });

  group('installPending', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('couchplay/update');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late Directory dir;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('couchplay_apk_');
      File('${dir.path}/version').writeAsStringSync('9.9.9');
      File('${dir.path}/couchplay.apk').writeAsStringSync('apk');
      File('${dir.path}/sha256').writeAsStringSync(_sum);
    });
    tearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    test(
      'installation refusée par le canal : place nette, pas de levée',
      () async {
        messenger.setMockMethodCallHandler(
          channel,
          (call) async => throw PlatformException(code: 'no_installer'),
        );
        final installer = AndroidInstaller(assetSuffix: '', workDir: dir);

        expect(await installer.installPending('1.0.0'), isFalse);
        expect(dir.existsSync(), isFalse);
      },
    );

    test('installation lancée : le dossier reste', () async {
      messenger.setMockMethodCallHandler(channel, (call) async => null);
      final installer = AndroidInstaller(assetSuffix: '', workDir: dir);

      expect(await installer.installPending('1.0.0'), isTrue);
      expect(dir.existsSync(), isTrue);
    });
  });

  group('mise à jour sans confirmation', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('couchplay/update');
    const codec = StandardMethodCodec();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late Directory dir;
    late File journal;

    /// Hors de [dir] : le démarrage peut effacer [dir] journal ouvert.
    late Directory logs;

    /// Appels reçus par le canal simulé : `méthode(argument)`.
    late List<String> calls;

    /// Méthodes du canal qui lèvent l'erreur d'Android.
    late Set<String> failing;

    /// Retient la première préparation d'une session, à partir de [asked].
    Completer<void>? held;
    late Completer<void> asked;

    /// Id de la prochaine session préparée.
    late int nextId;

    File session() => File('${dir.path}/session');

    AndroidInstaller installer({int sdk = 31}) =>
        AndroidInstaller(assetSuffix: '', workDir: dir, sdk: sdk);

    /// Statut de la session [id] envoyé par `MainActivity.kt` au retour
    /// d'Android ; laisse finir ce qu'il déclenche.
    Future<void> status(int id, int status) async {
      await messenger.handlePlatformMessage(
        channel.name,
        codec.encodeMethodCall(
          MethodCall('sessionStatus', {'id': id, 'status': status}),
        ),
        (_) {},
      );
      await Future<void>.delayed(Duration.zero);
    }

    setUp(() {
      dir = Directory.systemTemp.createTempSync('couchplay_session_');
      File('${dir.path}/couchplay.apk').writeAsStringSync('apk');
      File('${dir.path}/sha256').writeAsStringSync(_sum);
      logs = Directory.systemTemp.createTempSync('couchplay_journal_');
      journal = File('${logs.path}/couchplay.log');
      openJournal(journal);
      calls = [];
      failing = {};
      held = null;
      asked = Completer();
      nextId = 7;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add('${call.method}(${call.arguments})');
        if (call.method == 'prepareSession' && !asked.isCompleted) {
          asked.complete();
          await held?.future;
        }
        if (failing.contains(call.method)) {
          throw PlatformException(code: 'session', message: 'refusée');
        }
        return switch (call.method) {
          'prepareSession' => nextId,
          'install' => 'com.exemple.installateur',
          _ => null,
        };
      });
    });
    tearDown(() async {
      messenger.setMockMethodCallHandler(channel, null);
      channel.setMethodCallHandler(null);
      await closeJournal();
      if (dir.existsSync()) dir.deleteSync(recursive: true);
      logs.deleteSync(recursive: true);
    });

    test('préparée : la session est créée et son id gardé', () async {
      await installer().prepared(
        Update(version: '9.9.9', notes: '', asset: Uri(), size: 3),
        File('${dir.path}/couchplay.apk'),
        _sum,
      );
      expect(calls, ['prepareSession(null)']);
      expect(session().readAsStringSync(), '7');
      expect(File('${dir.path}/version').readAsStringSync(), '9.9.9');
    });

    test('préparée, session refusée : rien ne lève, pas d\'id', () async {
      failing.add('prepareSession');
      await installer().prepared(
        Update(version: '9.9.9', notes: '', asset: Uri(), size: 3),
        File('${dir.path}/couchplay.apk'),
        _sum,
      );
      expect(session().existsSync(), isFalse);
      expect(File('${dir.path}/version').readAsStringSync(), '9.9.9');
    });

    test('installNow : session gardée reprise puis validée', () async {
      session().writeAsStringSync('7');
      await installer().installNow();
      expect(calls, ['prepareSession(7)', 'commitSession(7)']);
      expect(session().existsSync(), isFalse, reason: 'validée une fois');
      await flushJournal();
      expect(journal.readAsStringSync(), contains('session 7 validée'));
    });

    test('installNow sans session gardée : préparée puis validée', () async {
      await installer().installNow();
      expect(calls, ['prepareSession(null)', 'commitSession(7)']);
    });

    // Le test de la ligne de branchement de l'API (D-081) : sans elle,
    // Android 11 prendrait le chemin de la session.
    test(
      "avant Android 12 (API 30) : l'installateur seul, sans session",
      () async {
        session().writeAsStringSync('7');
        await installer(sdk: 30).installNow();
        expect(calls, ['install(null)']);
      },
    );

    test(
      "session refusée à la préparation : l'installateur d'Android",
      () async {
        failing.add('prepareSession');
        await installer().installNow();
        expect(calls, ['prepareSession(null)', 'install(null)']);
        await flushJournal();
        expect(journal.readAsStringSync(), contains('session impossible'));
      },
    );

    test("validation refusée : id oublié, l'installateur d'Android", () async {
      session().writeAsStringSync('7');
      failing.add('commitSession');
      await installer().installNow();
      expect(calls, ['prepareSession(7)', 'commitSession(7)', 'install(null)']);
      expect(session().existsSync(), isFalse);
    });

    test('confirmation demandée : rien d\'autre côté Dart', () async {
      await installer().installNow();
      calls.clear();
      await status(7, -1); // STATUS_PENDING_USER_ACTION
      expect(calls, isEmpty);
      await flushJournal();
      expect(journal.readAsStringSync(), contains('session 7 : statut -1'));
    });

    test("échec de la session : l'installateur d'Android", () async {
      await installer().installNow();
      calls.clear();
      await status(7, 1); // STATUS_FAILURE
      expect(calls, ['install(null)']);
      await flushJournal();
      expect(journal.readAsStringSync(), contains('session 7 : statut 1'));
    });

    test("annulée sur l'écran d'Android : pas de second écran", () async {
      await installer().installNow();
      calls.clear();
      await status(7, 3); // STATUS_FAILURE_ABORTED
      expect(calls, isEmpty);
    });

    // `onFailed` : l'app ne se fermera pas, le dialogue retire son message.
    // 2 : bloquée (vérificateur de paquets, dont Play Protect) ; 3 :
    // annulée ou refusée.
    for (final code in [1, 2, 3, 4, 5, 6, 7]) {
      test('statut $code : onFailed une seule fois', () async {
        final failed = <bool>[];
        await installer().installNow(onFailed: failed.add);
        await status(7, -1); // STATUS_PENDING_USER_ACTION
        expect(failed, isEmpty, reason: "l'écran d'Android attend la réponse");
        await status(7, code);
        await status(7, code);
        expect(failed, [code != 3], reason: "vrai : l'installateur s'ouvre");
      });
    }

    test("échec, installateur introuvable : onFailed sans suite", () async {
      failing.add('install');
      final failed = <bool>[];
      await installer().installNow(onFailed: failed.add);
      await status(7, 1); // STATUS_FAILURE
      expect(failed, [false]);
    });

    test('statut 0 (réussite) : pas de onFailed', () async {
      var failed = 0;
      await installer().installNow(onFailed: (_) => failed++);
      await status(7, 0);
      expect(failed, 0);
    });

    test("session impossible, installateur d'Android : onFailed", () async {
      failing.add('commitSession');
      final failed = <bool>[];
      await installer().installNow(onFailed: failed.add);
      expect(failed, [true]);
      expect(calls.last, 'install(null)');
    });

    test('« Plus tard » ensuite : aucun onFailed', () async {
      var failed = 0;
      final subject = installer();
      await subject.installNow(onFailed: (_) => failed++);
      await subject.installOnLeave();
      await status(7, 3);
      expect(failed, 0);
    });

    // Préparer une session abandonne celle qui attend une confirmation, et
    // Android peut l'annoncer (statut 3) : ce n'est pas la réponse attendue.
    test('session remplacée par une autre : son statut ne dit rien', () async {
      final subject = installer();
      await subject.installNow();
      nextId = 8;
      final failed = <bool>[];
      await subject.installNow(onFailed: failed.add);
      await status(7, 3);
      expect(failed, isEmpty);
      await status(8, 3);
      expect(failed, [false]);
    });

    test('session abandonnée par « Plus tard » : onFailed muet', () async {
      final subject = installer();
      final failed = <bool>[];
      await subject.installNow(onFailed: failed.add);
      held = Completer();
      asked = Completer();
      final later = subject.installOnLeave();
      await asked.future;
      await status(7, 3);
      held!.complete();
      await later;
      expect(failed, isEmpty);
    });

    // « Plus tard », puis « Mettre à jour » avant la fin du téléchargement :
    // la même préparation libère les deux, et « Plus tard » finit après.
    test('« Plus tard » dépassé par « Mettre à jour » : sans effet', () async {
      held = Completer();
      var failed = 0;
      final subject = installer();
      final later = subject.installOnLeave();
      await asked.future;
      await subject.installNow(onFailed: (_) => failed++);
      held!.complete();
      await later;
      expect(calls, isNot(contains('armSession(null)')));
      expect(File('${dir.path}/leave').existsSync(), isFalse);

      await status(7, 1); // STATUS_FAILURE
      expect(failed, 1);
      expect(calls.last, 'install(null)', reason: 'pas silencieuse');
    });

    // D-111 remplace D-109 : au démarrage, plus d'installateur ouvert de
    // lui-même ; la vérification qui suit propose de nouveau le dialogue.
    test(
      'au démarrage (API 31), en attente : rien ouvert, tout gardé',
      () async {
        File('${dir.path}/version').writeAsStringSync('9.9.9');
        session().writeAsStringSync('7');
        expect(await installer().installPending('1.0.0'), isFalse);
        expect(calls, isEmpty);
        expect(session().readAsStringSync(), '7');
        expect(File('${dir.path}/couchplay.apk').existsSync(), isTrue);
      },
    );

    test("au démarrage (API 30), en attente : l'installateur", () async {
      File('${dir.path}/version').writeAsStringSync('9.9.9');
      expect(await installer(sdk: 30).installPending('1.0.0'), isTrue);
      expect(calls, ['install(null)']);
    });

    File leave() => File('${dir.path}/leave');

    test('en quittant : armée, id de la session dans le marqueur', () async {
      session().writeAsStringSync('7');
      await installer().installOnLeave();
      // `armSession` : `MainActivity.kt` valide aussitôt si l'app est déjà
      // partie, sinon à son `onStop` (D-118).
      expect(calls, ['prepareSession(7)', 'armSession(null)']);
      expect(leave().readAsStringSync(), '7');
      expect(session().readAsStringSync(), '7');
    });

    test(
      'armée, confirmation demandée puis échec : rien ouvert, gardée',
      () async {
        File('${dir.path}/version').writeAsStringSync('9.9.9');
        await installer().installOnLeave();
        calls.clear();
        await status(7, -1); // STATUS_PENDING_USER_ACTION
        await status(7, 1); // STATUS_FAILURE
        expect(calls, isEmpty);
        expect(File('${dir.path}/couchplay.apk').existsSync(), isTrue);
        expect(File('${dir.path}/version').existsSync(), isTrue);
      },
    );

    test('session refusée : pas armée', () async {
      failing.add('prepareSession');
      await installer().installOnLeave();
      expect(calls, ['prepareSession(null)']);
      expect(leave().existsSync(), isFalse);
    });

    test('armement refusé : marqueur effacé', () async {
      failing.add('armSession');
      await installer().installOnLeave();
      expect(leave().existsSync(), isFalse);
    });

    test('avant Android 12 (API 30) : jamais armée', () async {
      session().writeAsStringSync('7');
      await installer(sdk: 30).installOnLeave();
      expect(calls, isEmpty);
      expect(leave().existsSync(), isFalse);
    });

    test(
      "« Mettre à jour » après « Plus tard » : désarmée, repli revenu",
      () async {
        final subject = installer();
        await subject.installOnLeave();
        await subject.installNow();
        expect(leave().existsSync(), isFalse);
        calls.clear();
        await status(7, 1); // STATUS_FAILURE
        expect(calls, ['install(null)']);
      },
    );

    test('nouvelle préparation : désarmée', () async {
      leave().writeAsStringSync('5');
      await installer().prepared(
        Update(version: '9.9.9', notes: '', asset: Uri(), size: 3),
        File('${dir.path}/couchplay.apk'),
        _sum,
      );
      expect(leave().existsSync(), isFalse);
    });

    // Un marqueur resté d'un plantage n'arme jamais sans nouveau « Plus
    // tard » (D-118).
    test('au démarrage, en attente : désarmée', () async {
      File('${dir.path}/version').writeAsStringSync('9.9.9');
      leave().writeAsStringSync('7');
      expect(await installer().installPending('1.0.0'), isFalse);
      expect(leave().existsSync(), isFalse);
      expect(File('${dir.path}/couchplay.apk').existsSync(), isTrue);
    });

    test('au démarrage, sessions abandonnées : désarmée', () async {
      File('${dir.path}/version').writeAsStringSync('1.0.0');
      leave().writeAsStringSync('7');
      await installer().installPending('1.0.0');
      expect(leave().existsSync(), isFalse);
    });

    test('« Plus tard » : en quittant dès Android 12', () {
      expect(installer().later, 'en quittant CouchPlay');
      expect(installer(sdk: 30).later, 'au prochain démarrage de CouchPlay');
    });

    test(
      'au démarrage (API 31), déjà installée : sessions abandonnées',
      () async {
        File('${dir.path}/version').writeAsStringSync('1.0.0');
        expect(await installer().installPending('1.0.0'), isFalse);
        expect(calls, ['abandonSessions(null)']);
        expect(dir.existsSync(), isFalse);
      },
    );

    test('au démarrage (API 30) : aucune session à abandonner', () async {
      File('${dir.path}/version').writeAsStringSync('1.0.0');
      expect(await installer(sdk: 30).installPending('1.0.0'), isFalse);
      expect(calls, isEmpty);
    });

    test('message de fermeture seulement sans confirmation', () {
      expect(installer().closingNotice, contains('va se fermer'));
      expect(installer(sdk: 30).closingNotice, isNull);
    });
  });
}
