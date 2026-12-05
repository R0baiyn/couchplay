import 'dart:convert';
import 'dart:io';

import 'package:couchplay/server/json_read.dart';
import 'package:couchplay/server/server_time.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('serverOffset', () {
    test('grille de la fixture : UTC + 1 (hiver), sur chaque entrée', () {
      final listings = asList(
        asMap(
          jsonDecode(
            File('test/fixtures/simple_data_table.json').readAsStringSync(),
          ),
        )['epg_listings'],
      );
      expect(listings, isNotEmpty);
      for (final entry in listings.map(asMap)) {
        expect(
          serverOffset(entry['start'], entry['start_timestamp']),
          const Duration(hours: 1),
          reason: '${entry['start']}',
        );
      }
    });

    test('été, UTC, ouest d\'UTC, quart d\'heure ; texte ou nombre', () {
      // 2026-07-14 20:00:00 UTC = 1784059200.
      const summer = 1784059200;
      expect(
        serverOffset('2026-07-14 22:00:00', summer),
        const Duration(hours: 2),
      );
      expect(serverOffset('2026-07-14 20:00:00', '$summer'), Duration.zero);
      expect(
        serverOffset('2026-07-14 15:00:00', summer),
        const Duration(hours: -5),
      );
      expect(
        serverOffset('2026-07-15 01:45:00', summer),
        const Duration(hours: 5, minutes: 45),
      );
    });

    test('illisible ou invraisemblable : null', () {
      const summer = 1784059200;
      for (final (text, stamp) in <(Object?, Object?)>[
        (null, summer),
        ('2026-07-14 22:00:00', null),
        ('2026-07-14 22:00:00', 0),
        ('2026-07-14 22:00:00', 'abc'),
        ('', summer),
        ('14/07/2026 22:00', summer),
        ('2026-07-14T22:00:00Z', summer),
        ('2026-13-14 22:00:00', summer),
        // Pas un multiple de 15 min : horloges désaccordées.
        ('2026-07-14 22:07:00', summer),
        // Au-delà de ± 14 h.
        ('2026-07-15 11:00:00', summer),
        ('2026-07-14 22:00:00', 9223372036854775807),
      ]) {
        expect(serverOffset(text, stamp), isNull, reason: '$text, $stamp');
      }
    });
  });
}
