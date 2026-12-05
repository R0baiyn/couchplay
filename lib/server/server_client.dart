import 'dart:convert';
import 'dart:io';
import 'dart:math' show max;

import 'package:dio/dio.dart';

import '../logging.dart';
import 'json_read.dart';
import 'models.dart';

/// Échec d'un appel au serveur, avec un message prêt à afficher.
sealed class ServerException implements Exception {
  const ServerException();

  String get message;

  @override
  String toString() => message;
}

final class CredentialsRejected extends ServerException {
  const CredentialsRejected();

  @override
  String get message => 'Identifiants refusés';
}

final class AccessDenied extends ServerException {
  const AccessDenied();

  @override
  String get message =>
      'Accès refusé par le serveur : essaie un autre User-Agent';
}

final class ServerUnreachable extends ServerException {
  const ServerUnreachable([this.details]);

  /// Cause système (connexion refusée, réinitialisée, adresse introuvable…).
  final String? details;

  @override
  String get message => details == null
      ? 'Serveur injoignable'
      : 'Serveur injoignable ($details)';
}

final class TooManyRequests extends ServerException {
  const TooManyRequests();

  @override
  String get message =>
      'Trop de tentatives : le serveur bloque, réessaie dans quelques minutes';
}

final class ServerTimeout extends ServerException {
  const ServerTimeout();

  @override
  String get message => 'Le serveur ne répond pas';
}

final class InvalidResponse extends ServerException {
  const InvalidResponse(this.details);

  /// Pour les logs : code HTTP ou nature du problème.
  final String details;

  @override
  // Le code http aide à comprendre un refus inattendu (404, 500…) ; il ne
  // contient jamais d'identifiant.
  String get message => 'Réponse du serveur illisible ($details)';
}

/// Appels à l'API du serveur pour un compte.
///
/// Les identifiants voyagent dans l'URL, imposé par le protocole : toute URL
/// loggée passe par [log], qui les masque.
final class ServerClient {
  ServerClient({
    required this.host,
    required this.username,
    required this.password,
    required String userAgent,
    HttpClientAdapter? adapter,
  }) : _dio = Dio(
         BaseOptions(
           connectTimeout: const Duration(seconds: 10),
           receiveTimeout: const Duration(seconds: 30),
           headers: {'User-Agent': userAgent},
           // Texte brut : certains serveurs annoncent du HTML pour du JSON.
           responseType: ResponseType.plain,
           // Les codes d'erreur sont traduits plus bas, pas par dio.
           validateStatus: (_) => true,
         ),
       ) {
    if (adapter != null) _dio.httpClientAdapter = adapter;
  }

  /// `http(s)://hôte:port`, sans `/` final.
  final String host;
  final String username;
  final String password;
  final Dio _dio;

  /// Écart minimal entre deux requêtes à l'API de ce compte : ouvrir des
  /// fiches à la chaîne ne bombarde pas le serveur et son pare-feu (4
  /// requêtes par seconde au plus).
  static const minInterval = Duration(milliseconds: 250);

  /// Horloge monotone : une heure système qui recule ne fait pas attendre.
  final _clock = Stopwatch()..start();
  var _nextSlot = Duration.zero;

  /// Attend le tour de cette requête : chacune part au moins [minInterval]
  /// après la précédente. Sans attente, aucune minuterie n'est créée.
  Future<void> _waitTurn() async {
    final now = _clock.elapsed;
    final start = _nextSlot > now ? _nextSlot : now;
    _nextSlot = start + minInterval;
    if (start > now) await Future<void>.delayed(start - now);
  }

  /// Vérifie les identifiants et renvoie l'état de l'abonnement.
  Future<AccountInfo> accountInfo() async {
    final body = _tryDecode(await fetch());
    if (body == null) {
      _log('Infos du compte', 'JSON invalide');
      throw const InvalidResponse('JSON invalide');
    }
    final userInfo = asMap(asMap(body)['user_info']);
    // Mauvais identifiants : `auth: 0`, ou parfois une liste vide.
    if (asInt(userInfo['auth']) != 1) throw const CredentialsRejected();
    return AccountInfo.fromJson(userInfo);
  }

  /// Texte brut de la réponse à [action] (rien = infos du compte).
  ///
  /// Le texte n'est pas décodé ici : les grosses listes se décodent hors du
  /// thread de l'interface (règle 5), et partent telles quelles en cache.
  Future<String> fetch([
    String? action,
    Map<String, String> params = const {},
  ]) async {
    final uri = _apiUri('player_api.php', {'action': ?action, ...params});
    await _waitTurn();
    final Response<String> response;
    try {
      response = await _dio.getUri<String>(uri);
    } on DioException catch (e) {
      throw _failure(uri, e);
    }

    final status = response.statusCode ?? 0;
    final text = response.data ?? '';
    if (status == 200) {
      // Identifiants révoqués : certains serveurs répondent 200 avec
      // `{"user_info":{"auth":0}}`, même pour une liste. Sans ce contrôle,
      // l'app mettrait en cache un catalogue vide. Les listes commencent par
      // `[` : seul un petit objet est décodé ici.
      if (text.length < 4096 && text.trimLeft().startsWith('{')) {
        _checkAuth(_tryDecode(text));
      }
      return text;
    }

    _refuse(uri, status, text);
  }

  /// Guide des programmes (`xmltv.php`, plus de 30 Mo chez certains
  /// fournisseurs) écrit dans [path] au fil de la réception, déjà décompressé
  /// (gzip du transport) : jamais en mémoire. Mêmes erreurs que [fetch] ; rien
  /// ne reste à [path] après une erreur.
  Future<void> downloadGuide(String path) async {
    final uri = _apiUri('xmltv.php', const {});
    await _waitTurn();
    final Response<dynamic> response;
    try {
      response = await _dio.downloadUri(uri, path);
    } on DioException catch (e) {
      throw _failure(uri, e);
    }
    final status = response.statusCode ?? 0;
    if (status == 200) return;
    final file = File(path);
    // Corps d'erreur, petit : relu pour y chercher `auth: 0`.
    final text = await file.length() < 4096 ? await file.readAsString() : '';
    await file.delete();
    _refuse(uri, status, text);
  }

  Uri _apiUri(String file, Map<String, String> params) =>
      Uri.parse('$host/$file').replace(
        queryParameters: {
          'username': username,
          'password': password,
          ...params,
        },
      );

  /// Échec réseau de [uri], journalisé sans l'URL de dio.
  ServerException _failure(Uri uri, DioException e) {
    // Seulement le type : le message de dio recopie l'URL complète.
    _log('Échec GET $uri', e.type);
    return switch (e.type) {
      DioExceptionType.connectionTimeout ||
      DioExceptionType.sendTimeout ||
      DioExceptionType.receiveTimeout => const ServerTimeout(),
      // L'erreur système ne contient que l'hôte et le port, jamais l'URL.
      _ => ServerUnreachable(switch (e.error) {
        SocketException(:final message, :final osError) =>
          osError?.message ?? message,
        // Autre erreur : son seul type, son message peut citer l'URL.
        final Object error => error.runtimeType.toString(),
        null => null,
      }),
    };
  }

  /// Réponse [status] ≠ 200 de [uri], traduite en exception.
  Never _refuse(Uri uri, int status, String text) {
    // Corps d'erreur, petit : décodé ici. Mauvais identifiants : `auth: 0`
    // avec un code d'erreur chez certains serveurs (404). Le contenu prime.
    _checkAuth(_tryDecode(text));
    switch (status) {
      case 401:
        throw const CredentialsRejected();
      // Filtrage par User-Agent ou par adresse IP, pas les identifiants.
      case 403:
        throw const AccessDenied();
      // Pare-feu du serveur après trop de requêtes ou d'essais ratés.
      case 429:
        throw const TooManyRequests();
      default:
        _log('GET $uri', 'HTTP $status');
        throw InvalidResponse('HTTP $status');
    }
  }

  /// Lève [CredentialsRejected] si [body] porte un `user_info` sans
  /// `auth: 1`.
  static void _checkAuth(Object? body) {
    final userInfo = body is Map ? body['user_info'] : null;
    if (userInfo != null && asInt(asMap(userInfo)['auth']) != 1) {
      throw const CredentialsRejected();
    }
  }

  static Object? _tryDecode(String text) {
    try {
      return jsonDecode(text);
    } on FormatException {
      return null;
    }
  }

  /// Adresse du flux d'un film ou d'un épisode : `/movie/U/P/<id>.<ext>`.
  ///
  /// Les identifiants sont dans le chemin, imposé par le protocole : cette
  /// URL ne doit passer par aucun log sans [redact].
  Uri streamUri(ContentKind kind, String id, String extension) {
    final path = switch (kind) {
      ContentKind.movies => 'movie',
      ContentKind.series => 'series',
    };
    return _stream(path, '$id.$extension');
  }

  /// Adresse d'une chaîne du direct : `/live/U/P/<id>.ts` (flux sans fin).
  /// Mêmes précautions que [streamUri].
  Uri liveStreamUri(String id) => _stream('live', '$id.ts');

  /// Adresse du replay d'une chaîne à archive, de [start] (UTC ou local)
  /// pendant [duration] : `/timeshift/U/P/<min>/<AAAA-MM-JJ:HH-MM>/<id>.ts`.
  /// Le serveur lit le début à **son** heure locale : [serverOffset] est son
  /// décalage sur UTC à cet instant (`serverOffset` de `server_time.dart`).
  /// Début arrondi à la minute inférieure, minutes comptées pour couvrir la
  /// fin. Mêmes précautions que [streamUri] ; le serveur répond par une
  /// redirection vers un autre hôte, à jeton (`redact` masque les deux).
  Uri replayUri(
    String channelId,
    DateTime start,
    Duration duration,
    Duration serverOffset,
  ) {
    final utc = start.toUtc();
    final from = DateTime.utc(
      utc.year,
      utc.month,
      utc.day,
      utc.hour,
      utc.minute,
    );
    final seconds = utc.add(duration).difference(from).inSeconds;
    final minutes = max(1, (seconds / 60).ceil());
    final t = from.add(serverOffset);
    // Date en chiffres seulement : pas encodée, `:` y reste tel quel.
    final date =
        '${t.year.toString().padLeft(4, '0')}-${_two(t.month)}-${_two(t.day)}'
        ':${_two(t.hour)}-${_two(t.minute)}';
    return _stream('timeshift', '$channelId.ts', before: '$minutes/$date/');
  }

  static String _two(int n) => n.toString().padLeft(2, '0');

  /// Où mène [url] : la `Location` de sa redirection, résolue contre [url],
  /// sinon [url] elle-même. L'adresse d'un replay redirige vers un autre
  /// hôte (`Docs/REPLAY.md` point 3) : la redirection est lue ici, par ce
  /// client (DNS de Cloudflare), pas suivie par le lecteur, qui renverrait
  /// l'en-tête `Host` du serveur à l'autre hôte (D-103). Le corps n'est
  /// jamais lu : la réponse est fermée tout de suite, le compte n'a qu'une
  /// connexion. Mêmes erreurs que [fetch] ; ni la `Location` ni son jeton
  /// ne sont journalisés.
  Future<Uri> redirectTarget(Uri url) async {
    await _waitTurn();
    final close = CancelToken();
    final Response<ResponseBody> response;
    try {
      response = await _dio.getUri<ResponseBody>(
        url,
        cancelToken: close,
        options: Options(
          followRedirects: false,
          responseType: ResponseType.stream,
        ),
      );
    } on DioException catch (e) {
      throw _failure(url, e);
    }
    // Seule l'annulation ferme la connexion chez dio ; l'erreur qu'elle
    // pose sur le corps est ignorée.
    response.data?.stream.listen(null, onError: (Object _) {});
    close.cancel();
    final status = response.statusCode ?? 0;
    final location = response.headers.value('location');
    if (status >= 300 && status < 400 && location != null) {
      return url.resolve(location);
    }
    if (status == 200 || status == 206) return url;
    _refuse(url, status, '');
  }

  Uri _stream(String path, String file, {String before = ''}) {
    final credentials = [username, password].map(Uri.encodeComponent).join('/');
    return Uri.parse(
      '$host/$path/$credentials/$before${Uri.encodeComponent(file)}',
    );
  }

  /// Libère les connexions. Le client n'est plus utilisable ensuite.
  void close() => _dio.close(force: true);

  /// Le nom d'hôte est masqué comme les identifiants : le journal se copie.
  void _log(String message, Object error) => log(
    message,
    error: error,
    secrets: [username, password, Uri.tryParse(host)?.host ?? ''],
  );
}
