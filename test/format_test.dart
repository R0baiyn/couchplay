import 'package:couchplay/format.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('formatTime', () {
    expect(formatTime(const Duration(seconds: 9)), '0:09');
    expect(formatTime(const Duration(minutes: 5, seconds: 9)), '5:09');
    expect(
      formatTime(const Duration(hours: 1, minutes: 50, seconds: 30)),
      '1:50:30',
    );
  });

  test('formatRuntime', () {
    expect(formatRuntime(const Duration(minutes: 45)), '45 min');
    expect(formatRuntime(const Duration(minutes: 60)), '1 h 00');
    expect(formatRuntime(const Duration(hours: 2, minutes: 5)), '2 h 05');
  });

  test('formatDate, en heure locale', () {
    expect(formatDate(DateTime(2026, 3, 7, 12)), '07/03/2026');
  });

  test('formatClock, en heure locale', () {
    expect(formatClock(DateTime(2026, 3, 7, 9, 5)), '09:05');
    expect(formatClock(DateTime(2026, 3, 7, 21, 30)), '21:30');
    final utc = DateTime.utc(2026, 3, 7, 12);
    final local = utc.toLocal();
    expect(
      formatClock(utc),
      '${twoDigits(local.hour)}:${twoDigits(local.minute)}',
    );
  });

  test('formatDayClock, en heure locale, jour et mois abrégés', () {
    expect(formatDayClock(DateTime(2026, 12, 3, 20)), 'jeu. 3 déc. 20:00');
    expect(formatDayClock(DateTime(2026, 6, 7, 9, 5)), 'dim. 7 juin 09:05');
    expect(formatDayClock(DateTime(2026, 3, 2, 23, 59)), 'lun. 2 mars 23:59');
  });

  test('formatDay, en heure locale', () {
    expect(formatDay(DateTime(2026, 12, 2, 23, 59)), 'mer. 2 déc.');
  });

  test('formatSize', () {
    expect(formatSize(0), '0 o');
    expect(formatSize(999), '999 o');
    expect(formatSize(1500), '1,5 Ko');
    expect(formatSize(350000000), '350 Mo');
    expect(formatSize(1400000000), '1,4 Go');
    expect(formatSize(12000000000), '12 Go');
    expect(formatSize(2000000000), '2 Go');
  });
}
