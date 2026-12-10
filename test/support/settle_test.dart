import 'dart:io';
import 'dart:isolate';

import 'package:couchplay/accounts/account_files.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'settle.dart';

// Fonction de premier niveau : l'isolate ne reçoit que ses paramètres.
// Une écriture lente, comme sur un runner chargé de la CI.
Future<FileSystemException?> _slowWrite(String path, String text) =>
    Isolate.run(() {
      sleep(const Duration(milliseconds: 500));
      return writeAtomically(path, text);
    });

void main() {
  late Directory root;

  setUp(() => root = Directory.systemTemp.createTempSync('couchplay_settle_'));
  tearDown(() => root.deleteSync(recursive: true));

  testWidgets('settle attend la fin des écritures de fichiers en cours', (
    tester,
  ) async {
    await tester.pumpWidget(const SizedBox());
    final file = File('${root.path}/library.json');
    final writer = SerialFileWriter(
      failure: 'non écrit',
      writeFile: _slowWrite,
    );
    var written = false;
    writer.write(file, 'vu').then((_) => written = true).ignore();

    await settle(tester);

    expect(
      written,
      isTrue,
      reason: 'le test finirait avec une écriture en vol',
    );
  });
}
