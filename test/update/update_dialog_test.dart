import 'dart:async';
import 'dart:io';

import 'package:couchplay/logging.dart';
import 'package:couchplay/update/update_dialog.dart';
import 'package:couchplay/update/updater.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_server.dart';

/// Installation simulée : compte les installations, échoue sur demande.
final class _FakeInstaller implements Installer {
  _FakeInstaller(
    this.workDir, {
    this.fails = false,
    this.signed = false,
    this.free,
    this.closingNotice,
    this.refused = false,
  });

  @override
  final String? closingNotice;

  /// Réponse de [freeSpace] : `null`, place inconnue.
  final int? free;

  @override
  final Directory workDir;

  /// [installNow] lève l'erreur d'Android sans installateur.
  final bool fails;

  /// [installNow] dit avant de revenir que l'app ne se fermera pas.
  final bool refused;

  /// Reçu par [installNow], à appeler quand Android annonce l'échec.
  void Function(bool fallback)? onFailed;

  var installs = 0;
  var prepares = 0;

  @override
  String get assetSuffix => '-android-arm64.apk';

  @override
  final bool signed;

  @override
  String get later => 'au prochain démarrage de CouchPlay';

  @override
  String get packageName => 'couchplay.apk';

  @override
  Future<void> prepared(Update update, File package, String? sha256) async =>
      prepares++;

  @override
  Future<void> installNow({void Function(bool fallback)? onFailed}) async {
    installs++;
    this.onFailed = onFailed;
    if (refused) onFailed?.call(true);
    if (fails) throw PlatformException(code: 'install');
  }

  /// Nombre d'appels à [installOnLeave].
  var leaves = 0;

  @override
  Future<void> installOnLeave() async => leaves++;

  @override
  Future<bool> installPending(
    String current, {
    Future<bool> Function(int size)? allow,
  }) async => false;

  @override
  Future<int?> freeSpace() async => free;

  @override
  Future<bool> ready(Update update) async => false;
}

/// Message d'une installation refusée ou annulée.
const notInstalled = "La mise à jour n'a pas été installée.";

/// Message de tout échec de la mise à jour (Q-29).
const impossible = "Mise à jour impossible pour l'instant.";

void main() {
  late Directory work;
  setUp(() => work = Directory.systemTemp.createTempSync('couchplay-dialog'));
  tearDown(() {
    try {
      work.deleteSync(recursive: true);
    } on FileSystemException {
      // Fichier encore ouvert par un téléchargement annulé (Windows).
    }
  });

  final update = Update(
    version: '0.1.1',
    notes: 'Nouveautés',
    asset: Uri.parse('https://github.com/R0baiyn/couchplay/x.apk'),
    size: 3,
  );

  /// La fenêtre « Version 0.1.1 disponible », ouverte.
  Future<(Updater, _FakeInstaller)> open(
    WidgetTester tester, {
    bool fails = false,
    bool signed = false,
    int? free,
    FakeAdapter? adapter,
    String? closingNotice,
    bool refused = false,
  }) async {
    final installer = _FakeInstaller(
      Directory('${work.path}${Platform.pathSeparator}update'),
      fails: fails,
      signed: signed,
      free: free,
      closingNotice: closingNotice,
      refused: refused,
    );
    final updater = Updater(
      version: '0.1.0',
      installer: installer,
      adapter: adapter ?? FakeAdapter.replying('abc'),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              key: const ValueKey('test.open'),
              onPressed: () => showUpdateDialog(context, updater, update),
              child: const Text('Ouvrir'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('test.open')));
    await tester.pumpAndSettle();
    expect(find.text('Version 0.1.1 disponible'), findsOneWidget);
    return (updater, installer);
  }

  /// Le téléchargement écrit un vrai fichier : il avance hors du temps
  /// simulé des tests, jusqu'à [done].
  Future<void> waitFor(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 150 && !done(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue);
    await tester.pumpAndSettle();
  }

  testWidgets('« Mettre à jour » : installé, la progression se ferme', (
    tester,
  ) async {
    final (_, installer) = await open(tester);
    await tester.tap(find.byKey(const ValueKey('update.install')));
    await tester.pump();
    expect(find.text('Téléchargement : 0 %'), findsOneWidget);
    expect(find.byKey(const ValueKey('update.progress')), findsOneWidget);
    expect(find.byKey(const ValueKey('update.cancel')), findsOneWidget);

    await waitFor(tester, () => installer.installs > 0);
    expect(installer.installs, 1);
    expect(find.textContaining('Téléchargement'), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets("message de fermeture : lu avant, redit après la validation", (
    tester,
  ) async {
    final (_, installer) = await open(tester, closingNotice: 'Va se fermer.');
    expect(find.text('Mettre à jour : Va se fermer.'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('update.install')));
    await waitFor(tester, () => installer.installs > 0);
    expect(find.textContaining('Téléchargement'), findsNothing);
    expect(
      find.descendant(
        of: find.byType(SnackBar),
        matching: find.text('Va se fermer.'),
      ),
      findsOneWidget,
    );
  });

  testWidgets('message de fermeture : retiré dès que la session échoue', (
    tester,
  ) async {
    final (_, installer) = await open(tester, closingNotice: 'Va se fermer.');
    await tester.tap(find.byKey(const ValueKey('update.install')));
    await waitFor(tester, () => installer.installs > 0);
    expect(find.byType(SnackBar), findsOneWidget);

    installer.onFailed!(true);
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets("refus sans suite : dit que rien n'a été installé", (
    tester,
  ) async {
    final (_, installer) = await open(tester, closingNotice: 'Va se fermer.');
    await tester.tap(find.byKey(const ValueKey('update.install')));
    await waitFor(tester, () => installer.installs > 0);

    installer.onFailed!(false);
    await tester.pumpAndSettle();
    expect(find.text('Va se fermer.'), findsNothing);
    expect(find.text(notInstalled), findsOneWidget);
  });

  testWidgets('échec sous un autre message : lui reste, le sien se ferme', (
    tester,
  ) async {
    final (_, installer) = await open(tester, closingNotice: 'Va se fermer.');
    final other = tester
        .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
        .showSnackBar(
          const SnackBar(
            content: Text('Autre message'),
            duration: Duration(minutes: 5),
          ),
        );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('update.install')));
    await waitFor(tester, () => installer.installs > 0);

    installer.onFailed!(true);
    await tester.pumpAndSettle();
    expect(find.text('Autre message'), findsOneWidget);

    other.close();
    await tester.pumpAndSettle();
    expect(find.text('Va se fermer.'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('échec annoncé avant le message : jamais affiché', (
    tester,
  ) async {
    final (_, installer) = await open(
      tester,
      closingNotice: 'Va se fermer.',
      refused: true,
    );
    await tester.tap(find.byKey(const ValueKey('update.install')));
    await waitFor(tester, () => installer.installs > 0);
    expect(find.textContaining('Téléchargement'), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('message de fermeture : reste tant que rien n\'échoue', (
    tester,
  ) async {
    final (_, installer) = await open(tester, closingNotice: 'Va se fermer.');
    await tester.tap(find.byKey(const ValueKey('update.install')));
    await waitFor(tester, () => installer.installs > 0);
    await tester.pump(const Duration(seconds: 30));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsOneWidget);
  });

  testWidgets('échec après la fin du message : sans erreur', (tester) async {
    final (_, installer) = await open(tester, closingNotice: 'Va se fermer.');
    await tester.tap(find.byKey(const ValueKey('update.install')));
    await waitFor(tester, () => installer.installs > 0);
    await tester.pump(const Duration(minutes: 1, seconds: 1));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);

    installer.onFailed!(true);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('sans message de fermeture : ni avant, ni après', (tester) async {
    final (_, installer) = await open(tester);
    expect(find.textContaining('Mettre à jour :'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('update.install')));
    await waitFor(tester, () => installer.installs > 0);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('« Mettre à jour » : un échec ferme la progression et le dit', (
    tester,
  ) async {
    final (_, installer) = await open(tester, fails: true);
    await tester.tap(find.byKey(const ValueKey('update.install')));
    await waitFor(tester, () => installer.installs > 0);
    expect(find.textContaining('Téléchargement'), findsNothing);
    expect(find.text(impossible), findsOneWidget);
  });

  testWidgets("« Mettre à jour » : le journal dit l'erreur, pas son type", (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('couchplay_journal_');
    final journal = File('${dir.path}${Platform.pathSeparator}couchplay.log');
    openJournal(journal);
    addTearDown(
      () => tester.runAsync(() async {
        await closeJournal();
        dir.deleteSync(recursive: true);
      }),
    );
    final (_, installer) = await open(tester, fails: true);
    await tester.tap(find.byKey(const ValueKey('update.install')));
    await waitFor(tester, () => installer.installs > 0);

    // Écrit en vraies E/S, hors du temps simulé : comme le téléchargement.
    const line =
        'Mise à jour : PlatformException: '
        'PlatformException(install, null, null, null)';
    await waitFor(
      tester,
      () => journal.existsSync() && journal.readAsStringSync().contains(line),
    );
    // La ligne est lisible avant la fermeture du fichier, et l'écriture
    // n'avance que pendant les pompes du test : sans cette attente, l'effacement
    // échoue sous Windows (fichier encore ouvert).
    var flushed = false;
    unawaited(
      flushJournal(timeout: const Duration(minutes: 1))
          .then((_) => flushed = true),
    );
    await waitFor(tester, () => flushed);
  });

  testWidgets('« Mettre à jour » : signature refusée, rien installé, dit', (
    tester,
  ) async {
    // La liste de la release n'est pas signée : refus net.
    final (_, installer) = await open(tester, signed: true);
    await tester.tap(find.byKey(const ValueKey('update.install')));
    await waitFor(tester, () => find.byType(SnackBar).evaluate().isNotEmpty);
    expect(find.textContaining('Téléchargement'), findsNothing);
    expect(find.text(impossible), findsOneWidget);
    expect(installer.prepares, 0);
    expect(installer.installs, 0);
  });

  testWidgets('« Annuler » : la progression se ferme, rien d\'installé', (
    tester,
  ) async {
    // Le serveur envoie un octet puis plus rien, sans fermer.
    final body = StreamController<Uint8List>()..add(Uint8List(1));
    addTearDown(body.close);
    final (updater, installer) = await open(
      tester,
      adapter: FakeAdapter((_) async => ResponseBody(body.stream, 200)),
    );
    await tester.tap(find.byKey(const ValueKey('update.install')));
    await waitFor(tester, () => updater.progress.value > 0);

    await tester.tap(find.byKey(const ValueKey('update.cancel')));
    await waitFor(tester, () => find.byType(SnackBar).evaluate().isNotEmpty);
    expect(find.textContaining('Téléchargement'), findsNothing);
    expect(find.text('Mise à jour annulée.'), findsOneWidget);
    expect(installer.installs, 0);
  });

  testWidgets('« Plus tard » : téléchargée une fois, puis le message', (
    tester,
  ) async {
    final (_, installer) = await open(tester);
    await tester.tap(find.byKey(const ValueKey('update.later')));
    await waitFor(tester, () => installer.prepares > 0);
    expect(installer.prepares, 1);
    expect(installer.installs, 0);
    expect(
      find.text(
        'Mise à jour prête : elle s\'installera au prochain démarrage '
        'de CouchPlay.',
      ),
      findsOneWidget,
    );
  });

  // Le test de l'armement (D-081) : sans lui, « Plus tard » n'installe
  // jamais quand l'app part (D-118).
  testWidgets('« Plus tard » : armée pour le départ de l\'app', (tester) async {
    final (_, installer) = await open(tester);
    await tester.tap(find.byKey(const ValueKey('update.later')));
    await waitFor(tester, () => installer.leaves > 0);
    expect(installer.prepares, 1);
    expect(installer.leaves, 1);
  });

  testWidgets('« Mettre à jour » : pas armée', (tester) async {
    final (_, installer) = await open(tester);
    await tester.tap(find.byKey(const ValueKey('update.install')));
    await waitFor(tester, () => installer.installs > 0);
    expect(installer.leaves, 0);
  });

  testWidgets('« Plus tard » puis échec du téléchargement : dit', (
    tester,
  ) async {
    final (_, installer) = await open(
      tester,
      adapter: FakeAdapter.replying('', status: 404),
    );
    await tester.tap(find.byKey(const ValueKey('update.later')));
    await waitFor(tester, () => find.byType(SnackBar).evaluate().isNotEmpty);
    expect(find.text(impossible), findsOneWidget);
    expect(installer.prepares, 0);
  });

  testWidgets('« Plus tard » puis signature refusée : dit', (tester) async {
    final (_, installer) = await open(tester, signed: true);
    await tester.tap(find.byKey(const ValueKey('update.later')));
    await waitFor(tester, () => find.byType(SnackBar).evaluate().isNotEmpty);
    expect(find.text(impossible), findsOneWidget);
    expect(installer.prepares, 0);
  });

  group('place insuffisante', () {
    // Moins que la réserve d'installd (1 Gio) + 2 APK de 3 octets (D-059).
    const low = 1000;

    // D-068 : seul « Mettre à jour » avertit ; « Plus tard » abandonne.
    for (final (button, label) in [('update.install', 'Mettre à jour')]) {
      testWidgets('« $label » : avertit, « Continuer quand même » télécharge', (
        tester,
      ) async {
        final adapter = FakeAdapter.replying('abc');
        final (_, installer) = await open(tester, free: low, adapter: adapter);
        await tester.tap(find.byKey(ValueKey(button)));
        await tester.pumpAndSettle();
        expect(find.text('Place insuffisante'), findsOneWidget);
        expect(find.textContaining('1 Ko libres'), findsOneWidget);
        expect(adapter.calls, 0, reason: 'rien avant le choix');

        await tester.tap(find.byKey(const ValueKey('update.spaceContinue')));
        await waitFor(tester, () => installer.prepares > 0);
        expect(find.text('Place insuffisante'), findsNothing);
        expect(installer.installs, button == 'update.install' ? 1 : 0);
      });

      testWidgets('« $label » puis « Annuler » : rien téléchargé ni dit', (
        tester,
      ) async {
        final adapter = FakeAdapter.replying('abc');
        final (_, installer) = await open(tester, free: low, adapter: adapter);
        await tester.tap(find.byKey(ValueKey(button)));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('update.spaceCancel')));
        await tester.pumpAndSettle();
        expect(find.text('Place insuffisante'), findsNothing);
        expect(find.textContaining('Téléchargement'), findsNothing);
        expect(find.byType(SnackBar), findsNothing);
        expect(adapter.calls, 0);
        expect(installer.prepares, 0);
        expect(installer.installs, 0);
      });
    }

    for (final (label, choose)
        in <(String, Future<void> Function(WidgetTester))>[
          (
            'Plus tard',
            (tester) => tester.tap(find.byKey(const ValueKey('update.later'))),
          ),
          ('Retour', (tester) => tester.binding.handlePopRoute()),
        ]) {
      testWidgets('« $label » : abandonnée, sans boîte ni téléchargement', (
        tester,
      ) async {
        final adapter = FakeAdapter.replying('abc');
        final (_, installer) = await open(tester, free: low, adapter: adapter);
        await choose(tester);
        await tester.pumpAndSettle();
        expect(find.text('Version 0.1.1 disponible'), findsNothing);
        expect(find.text('Place insuffisante'), findsNothing);
        // Un téléchargement en fond aurait le temps d'avancer ici.
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)),
        );
        await tester.pumpAndSettle();
        expect(find.byType(SnackBar), findsNothing);
        expect(adapter.calls, 0);
        expect(installer.prepares, 0);
        expect(installer.installs, 0);
      });
    }

    testWidgets('place suffisante : aucune boîte, téléchargé', (tester) async {
      final (_, installer) = await open(tester, free: 10000000000);
      await tester.tap(find.byKey(const ValueKey('update.install')));
      await tester.pump();
      expect(find.text('Place insuffisante'), findsNothing);
      await waitFor(tester, () => installer.installs > 0);
      expect(find.text('Place insuffisante'), findsNothing);
    });

    /// Au démarrage : la boîte d'une mise à jour en attente, ouverte.
    Future<_FakeInstaller> openHeld(WidgetTester tester) async {
      final installer = _FakeInstaller(work);
      final updater = Updater(version: '0.1.0', installer: installer);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                key: const ValueKey('test.open'),
                onPressed: () => showHeldUpdateDialog(
                  context,
                  updater,
                  const ShortOfSpace(free: 572723200, needed: 583188918),
                ),
                child: const Text('Ouvrir'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('test.open')));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('573 Mo libres, environ 583 Mo'),
        findsOneWidget,
      );
      return installer;
    }

    testWidgets('au démarrage, « Continuer quand même » installe', (
      tester,
    ) async {
      final installer = await openHeld(tester);
      expect(installer.installs, 0);
      await tester.tap(find.byKey(const ValueKey('update.spaceContinue')));
      await tester.pumpAndSettle();
      expect(installer.installs, 1);
    });

    testWidgets('au démarrage, « Annuler » n\'installe rien', (tester) async {
      final installer = await openHeld(tester);
      await tester.tap(find.byKey(const ValueKey('update.spaceCancel')));
      await tester.pumpAndSettle();
      expect(installer.installs, 0);
      expect(find.byType(SnackBar), findsNothing);
    });
  });
}
