import 'dart:async';
import 'dart:io';

import 'package:couchplay/logging.dart';
import 'package:couchplay/server/models.dart';
import 'package:couchplay/server/server_client.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_server.dart';

// Avec & et # : ils doivent être encodés dans l'URL.
const _user = 'jean dupont';
const _pass = 'p&s#1';

ServerClient _client(HttpClientAdapter adapter) => ServerClient(
  host: 'http://example.com:80',
  username: _user,
  password: _pass,
  userAgent: 'TestAgent/1.0',
  adapter: adapter,
);

void main() {
  test('lit l\'état du compte depuis la fixture', () async {
    final body = File('test/fixtures/account.json').readAsStringSync();
    final info = await _client(FakeAdapter.replying(body)).accountInfo();

    expect(info.status, 'Active');
    expect(info.isTrial, isFalse);
    expect(info.maxConnections, 1);
    expect(info.activeConnections, 0);
    // exp_date de la fixture : "1823879381", en secondes.
    expect(info.expiresAt, DateTime.utc(2027, 10, 18, 17, 9, 41));
  });

  test('encode les identifiants et envoie le User-Agent', () async {
    final adapter = FakeAdapter.replying(
      '{"user_info":{"auth":1,"status":"Active"}}',
    );
    await _client(adapter).accountInfo();

    final request = adapter.last!;
    expect(request.uri.path, '/player_api.php');
    expect(request.uri.queryParameters, {'username': _user, 'password': _pass});
    expect(request.headers['User-Agent'], 'TestAgent/1.0');
  });

  test('un abonnement sans date d\'expiration n\'expire pas', () async {
    final info = await _client(
      FakeAdapter.replying(
        '{"user_info":{"auth":"1","status":"Expired","exp_date":null}}',
      ),
    ).accountInfo();

    expect(info.expiresAt, isNull);
    expect(info.status, 'Expired');
  });

  group('erreurs typées', () {
    Future<Object?> errorOf(HttpClientAdapter adapter) async {
      try {
        await _client(adapter).accountInfo();
        return null;
      } on ServerException catch (e) {
        return e;
      }
    }

    test('auth à 0 : identifiants refusés', () async {
      expect(
        await errorOf(FakeAdapter.replying('{"user_info":{"auth":0}}')),
        isA<CredentialsRejected>(),
      );
    });

    // Réponse réelle du serveur de l'étape 1 à de faux identifiants.
    test('auth à 0 avec un HTTP 404 : identifiants refusés', () async {
      expect(
        await errorOf(
          FakeAdapter.replying('{"user_info":{"auth":0}}', status: 404),
        ),
        isA<CredentialsRejected>(),
      );
    });

    test('HTTP 429 du pare-feu : trop de tentatives', () async {
      expect(
        await errorOf(
          FakeAdapter.replying(
            '{"ok":false,"code":429,"reason":"missing_username"}',
            status: 429,
          ),
        ),
        isA<TooManyRequests>(),
      );
    });

    test('liste vide ou HTTP 401 : identifiants refusés', () async {
      expect(
        await errorOf(FakeAdapter.replying('[]')),
        isA<CredentialsRejected>(),
      );
      expect(
        await errorOf(FakeAdapter.replying('', status: 401)),
        isA<CredentialsRejected>(),
      );
    });

    test('panne réseau : serveur injoignable', () async {
      expect(
        await errorOf(FakeAdapter.failing(DioExceptionType.connectionError)),
        isA<ServerUnreachable>(),
      );
    });

    test('panne réseau : la cause système est affichée', () async {
      final error = await errorOf(
        FakeAdapter(
          (options) async => throw DioException(
            requestOptions: options,
            type: DioExceptionType.connectionError,
            error: const SocketException(
              'Failed host lookup',
              osError: OSError('Hôte inconnu', 11001),
            ),
          ),
        ),
      );
      expect(error.toString(), 'Serveur injoignable (Hôte inconnu)');
    });

    test('timeout : le serveur ne répond pas', () async {
      expect(
        await errorOf(FakeAdapter.failing(DioExceptionType.connectionTimeout)),
        isA<ServerTimeout>(),
      );
      expect(
        await errorOf(FakeAdapter.failing(DioExceptionType.receiveTimeout)),
        isA<ServerTimeout>(),
      );
    });

    test('page HTML ou HTTP 500 : réponse illisible', () async {
      expect(
        await errorOf(FakeAdapter.replying('<html>maintenance</html>')),
        isA<InvalidResponse>(),
      );
      expect(
        await errorOf(FakeAdapter.replying('{}', status: 500)),
        isA<InvalidResponse>(),
      );
    });
  });

  test("requêtes espacées d'au moins 250 ms, la première sans attente", () {
    // Minuteries factices : l'attente ne dépend plus de la minuterie Windows.
    fakeAsync((async) {
      final starts = <Duration>[];
      final adapter = FakeAdapter((_) async {
        starts.add(async.elapsed);
        return ResponseBody.fromString(
          '{"user_info":{"auth":1,"status":"Active"}}',
          200,
        );
      });
      final client = _client(adapter);
      Future.wait([for (var i = 0; i < 3; i++) client.accountInfo()]);
      async.elapse(const Duration(seconds: 2));

      expect(starts, hasLength(3));
      expect(starts.first, Duration.zero);
      for (var i = 1; i < starts.length; i++) {
        expect(
          starts[i] - starts[i - 1],
          greaterThanOrEqualTo(const Duration(milliseconds: 240)),
        );
      }
    });
  });

  test('403 : accès refusé, pas identifiants refusés', () async {
    await expectLater(
      _client(FakeAdapter.replying('', status: 403)).accountInfo(),
      throwsA(isA<AccessDenied>()),
    );
  });

  test('les logs d\'erreur ne contiennent ni identifiants ni hôte', () async {
    final lines = <String>[];
    final original = debugPrint;
    debugPrint = (message, {wrapWidth}) => lines.add('$message');
    addTearDown(() => debugPrint = original);

    for (final adapter in [
      FakeAdapter.failing(DioExceptionType.connectionError),
      FakeAdapter.replying('<html>', status: 200),
      FakeAdapter.replying('', status: 500),
    ]) {
      await expectLater(_client(adapter).accountInfo(), throwsA(anything));
    }

    expect(lines, hasLength(3));
    for (final line in lines) {
      for (final secret in [
        _user,
        _pass,
        'example.com',
        Uri.encodeQueryComponent(_user),
        Uri.encodeQueryComponent(_pass),
      ]) {
        expect(line, isNot(contains(secret)), reason: line);
      }
    }
  });

  group('guide des programmes', () {
    late Directory dir;
    late String path;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('couchplay_guide_dl_');
      path = '${dir.path}/guide.part';
    });
    tearDown(() => dir.deleteSync(recursive: true));

    test(
      'xmltv.php, identifiants encodés, écrit tel quel dans le fichier',
      () async {
        final adapter = FakeAdapter.replying('<tv>é</tv>');
        await _client(adapter).downloadGuide(path);
        final uri = adapter.last!.uri;
        expect(uri.path, '/xmltv.php');
        expect(uri.queryParameters, {'username': _user, 'password': _pass});
        expect(adapter.last!.headers['User-Agent'], 'TestAgent/1.0');
        expect(File(path).readAsStringSync(), '<tv>é</tv>');
      },
    );

    test(
      'refus et erreurs : mêmes exceptions que les listes, aucun fichier',
      () async {
        final cases = {
          FakeAdapter.replying('', status: 401): isA<CredentialsRejected>(),
          FakeAdapter.replying('{"user_info":{"auth":0}}', status: 404):
              isA<CredentialsRejected>(),
          FakeAdapter.replying('', status: 403): isA<AccessDenied>(),
          FakeAdapter.replying('x' * 5000, status: 500): isA<InvalidResponse>(),
          FakeAdapter.failing(DioExceptionType.receiveTimeout):
              isA<ServerTimeout>(),
          FakeAdapter.failing(DioExceptionType.connectionError):
              isA<ServerUnreachable>(),
        };
        for (final MapEntry(key: adapter, value: matcher) in cases.entries) {
          await expectLater(
            _client(adapter).downloadGuide(path),
            throwsA(matcher),
          );
          expect(File(path).existsSync(), isFalse);
        }
      },
    );

    test('journal sans identifiants ni hôte', () async {
      final lines = <String>[];
      final original = debugPrint;
      debugPrint = (message, {wrapWidth}) => lines.add('$message');
      addTearDown(() => debugPrint = original);

      for (final adapter in [
        FakeAdapter.failing(DioExceptionType.connectionError),
        FakeAdapter.replying('', status: 500),
      ]) {
        await expectLater(
          _client(adapter).downloadGuide(path),
          throwsA(anything),
        );
      }

      expect(lines, hasLength(2));
      for (final line in lines) {
        expect(line, contains('xmltv.php'));
        for (final secret in [
          _user,
          _pass,
          'example.com',
          Uri.encodeQueryComponent(_user),
          Uri.encodeQueryComponent(_pass),
        ]) {
          expect(line, isNot(contains(secret)), reason: line);
        }
      }
    });
  });

  group('adresses des flux', () {
    test('film et épisode, identifiants encodés dans le chemin', () {
      final client = _client(FakeAdapter.replying(''));
      expect(
        client.streamUri(ContentKind.movies, '144015', 'mkv').toString(),
        'http://example.com/movie/jean%20dupont/p%26s%231/144015.mkv', // pre-push:allow : valeur de test fictive
      );
      expect(
        client.streamUri(ContentKind.series, '6912', 'mkv').path,
        '/series/jean%20dupont/p%26s%231/6912.mkv', // pre-push:allow : valeur de test fictive
      );
    });

    test('la version masquée ne contient pas les identifiants', () {
      final url = _client(FakeAdapter.replying(''))
          .streamUri(ContentKind.movies, '1', 'mp4')
          .toString();
      final masked = redact(url, secrets: [_user, _pass]);
      expect(masked, 'http://***/movie/***/***/1.mp4');
    });

    test('chaîne du direct : `/live/U/P/<id>.ts`, segments encodés', () {
      final client = _client(FakeAdapter.replying(''));
      expect(
        client.liveStreamUri('9001').toString(),
        'http://example.com/live/jean%20dupont/p%26s%231/9001.ts', // pre-push:allow : valeur de test fictive
      );
      expect(client.liveStreamUri('a/b').path, endsWith('/a%2Fb.ts'));
    });

    test('adresse du direct masquée, même sans liste de secrets', () {
      final url = _client(FakeAdapter.replying(''))
          .liveStreamUri('9001')
          .toString();
      // Le motif `live` de `redact` suffit pour le chemin…
      final byPattern = redact(url);
      for (final secret in [
        Uri.encodeComponent(_user),
        Uri.encodeComponent(_pass),
      ]) {
        expect(byPattern, isNot(contains(secret)));
      }
      expect(byPattern, endsWith('/live/***/***/9001.ts'));
      // … et l'hôte part avec les secrets, comme pour les films.
      expect(
        redact(url, secrets: [_user, _pass]),
        'http://***/live/***/***/9001.ts',
      );
    });
  });

  group('adresse d\'un replay', () {
    const hour = Duration(hours: 1);
    final client = _client(FakeAdapter.replying(''));

    test('`/timeshift/U/P/<min>/<AAAA-MM-JJ:HH-MM>/<id>.ts`, heure du '
        'serveur', () {
      // 19:00 UTC en hiver = 20:00 à l'heure d'un serveur en UTC + 1.
      expect(
        client
            .replayUri(
              '9001',
              DateTime.utc(2026, 12, 4, 19),
              const Duration(minutes: 45),
              hour,
            )
            .toString(),
        'http://example.com/timeshift/jean%20dupont/p%26s%231/45/2026-12-04:20-00/9001.ts', // pre-push:allow : valeur de test fictive
      );
    });

    test('hiver et été : le décalage du moment, pas une constante', () {
      String date(DateTime start, Duration offset) =>
          client.replayUri('1', start, hour, offset).pathSegments[4];
      // 18:00 UTC : 19:00 en hiver (UTC + 1), 20:00 en été (UTC + 2).
      expect(date(DateTime.utc(2026, 1, 15, 18), hour), '2026-01-15:19-00');
      expect(
        date(DateTime.utc(2026, 7, 15, 18), const Duration(hours: 2)),
        '2026-07-15:20-00',
      );
      // Le décalage fait changer de jour ; un serveur à l'ouest d'UTC aussi.
      expect(date(DateTime.utc(2026, 3, 1, 23, 30), hour), '2026-03-02:00-30');
      expect(date(DateTime.utc(2026, 3, 1, 2), -hour * 5), '2026-02-28:21-00');
      expect(
        date(DateTime.utc(2026, 3, 1, 2), Duration.zero),
        '2026-03-01:02-00',
      );
    });

    test('début arrondi à la minute, fin du programme couverte', () {
      List<String> segments(DateTime start, Duration length) =>
          client.replayUri('1', start, length, Duration.zero).pathSegments;
      // 20:00:30 → 20:00, et 45 min + 30 s demandées : 46 min.
      expect(
        segments(
          DateTime.utc(2026, 12, 4, 20, 0, 30),
          const Duration(minutes: 45),
        ),
        containsAllInOrder(['46', '2026-12-04:20-00']),
      );
      // Durée exacte : pas de minute en plus ; durée nulle : 1 min.
      expect(
        segments(DateTime.utc(2026, 12, 4, 20), const Duration(minutes: 45))[3],
        '45',
      );
      expect(segments(DateTime.utc(2026, 12, 4, 20), Duration.zero)[3], '1');
      // Date locale à la seconde près : elle est lue en UTC.
      expect(
        segments(DateTime(2026, 12, 4, 20), hour)[4],
        segments(DateTime(2026, 12, 4, 20).toUtc(), hour)[4],
      );
    });

    test('identifiants et id encodés, `:` de la date laissé tel quel', () {
      final uri = client.replayUri(
        'a/b',
        DateTime.utc(2026, 12, 4, 20),
        hour,
        Duration.zero,
      );
      expect(uri.path, endsWith('/60/2026-12-04:20-00/a%2Fb.ts'));
      expect(uri.toString(), isNot(contains('%3A')));
    });

    test('adresse masquée par le motif `timeshift`, hôte compris', () {
      final url = client
          .replayUri('9001', DateTime.utc(2026, 12, 4, 19), hour, hour)
          .toString();
      expect(
        redact(url),
        'http://***/timeshift/***/***/60/2026-12-04:20-00/9001.ts',
      );
    });
  });

  group('redirection d\'un replay (D-103)', () {
    final start = Uri.parse(
      'http://example.com/timeshift/u/p/45/2026-12-04:20-00/9001.ts', // pre-push:allow : valeur de test fictive
    );

    /// Répond [status] avec la `Location` [location] ; le corps ne finit
    /// jamais : le lire ferait attendre le test. [closed] dit s'il a été
    /// abandonné.
    ({FakeAdapter adapter, bool Function() closed}) answer(
      int status, [
      String? location,
    ]) {
      var closed = false;
      final adapter = FakeAdapter(
        (_) async => ResponseBody(
          StreamController<Uint8List>(onCancel: () => closed = true).stream,
          status,
          headers: {
            'location': ?(location == null ? null : [location]),
          },
        ),
      );
      return (adapter: adapter, closed: () => closed);
    }

    for (final (name, location) in [
      ('vers un nom', 'http://flux.example.net:8080/t/v2.1.ab12/9001.ts'),
      ('vers une IP', 'http://192.0.2.9/t/v2.1.ab12/9001.ts'),
    ]) {
      test('302 $name : la `Location`, sans suivre ni lire le corps', () async {
        final (:adapter, :closed) = answer(302, location);
        final target = await _client(adapter).redirectTarget(start);
        expect(target, Uri.parse(location));
        expect(adapter.last!.uri, start);
        expect(adapter.last!.followRedirects, isFalse);
        expect(adapter.last!.headers['User-Agent'], 'TestAgent/1.0');
        // dio ferme la connexion au tour suivant de l'annulation.
        await Future<void>.delayed(Duration.zero);
        expect(closed(), isTrue);
      });
    }

    test('`Location` relative : résolue contre l\'adresse de départ', () async {
      final (:adapter, closed: _) = answer(302, '/t/v2.1.ab12/9001.ts');
      expect(
        await _client(adapter).redirectTarget(start),
        Uri.parse('http://example.com/t/v2.1.ab12/9001.ts'),
      );
    });

    test(
      '200 direct : l\'adresse de départ, corps fermé sans être lu',
      () async {
        final (:adapter, :closed) = answer(200);
        expect(await _client(adapter).redirectTarget(start), start);
        await Future<void>.delayed(Duration.zero);
        expect(closed(), isTrue);
      },
    );

    test('erreur réseau ou refus : les erreurs de l\'API, journal sans '
        'identifiants ni jeton', () async {
      final lines = <String>[];
      final original = debugPrint;
      debugPrint = (message, {wrapWidth}) => lines.add('$message');
      addTearDown(() => debugPrint = original);
      final client = _client(
        FakeAdapter.failing(DioExceptionType.connectionError),
      );
      await expectLater(
        client.redirectTarget(start),
        throwsA(isA<ServerUnreachable>()),
      );
      await expectLater(
        _client(answer(404).adapter).redirectTarget(start),
        throwsA(isA<InvalidResponse>()),
      );
      await _client(
        answer(302, 'http://flux.example.net/t/v2.1.ab12/9001.ts').adapter,
      ).redirectTarget(start);
      expect(lines, isNotEmpty);
      for (final line in lines) {
        expect(line, isNot(contains('example')), reason: line);
        expect(line, isNot(contains('ab12')), reason: line);
        expect(line, isNot(contains('/u/p/')), reason: line);
      }
    });
  });
}
