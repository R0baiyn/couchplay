import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../logging.dart';
import '../trusted_roots.dart';
import 'doh_root.dart';

/// Résout les noms d'hôte par Cloudflare (1.1.1.1, puis 1.0.0.1 en secours),
/// en DNS sur HTTPS : jamais par le DNS du système ni du fournisseur
/// d'accès, qui peut bloquer ou détourner certains noms. Pas de repli sur le
/// DNS du système : si Cloudflare ne répond pas, la connexion échoue.
final class CloudflareDns {
  CloudflareDns({
    Future<String> Function(String server, String host)? query,
    Duration Function()? elapsed,
  }) : _query = query ?? https,
       _elapsed = elapsed ?? _monotonic();

  static const _servers = ['1.1.1.1', '1.0.0.1'];
  static const _service = 'cloudflare-dns.com';

  final Future<String> Function(String server, String host) _query;

  /// Horloge monotone : une heure système qui recule ne prolonge ni un
  /// échec gardé ni une adresse au-delà de son TTL.
  final Duration Function() _elapsed;

  static Duration Function() _monotonic() {
    final clock = Stopwatch()..start();
    return () => clock.elapsed;
  }

  /// Adresse de chaque nom ; `null` : échec récent, gardé [_failureDelay]
  /// pour qu'un hôte mort ne coûte pas deux requêtes par affiche.
  final _cache = <String, ({InternetAddress? address, Duration until})>{};

  /// Court : un réseau revenu doit resservir vite.
  static const _failureDelay = Duration(seconds: 10);
  final _pending = <String, Future<InternetAddress>>{};

  /// Adresse IPv4 de [host]. Une adresse IP est rendue telle quelle.
  Future<InternetAddress> lookup(String host) {
    if (InternetAddress.tryParse(host) case final address?) {
      return Future.value(address);
    }
    if (host == 'localhost') return Future.value(InternetAddress.loopbackIPv4);
    final cached = _cache[host];
    if (cached != null && _elapsed() < cached.until) {
      return switch (cached.address) {
        final address? => Future.value(address),
        null => Future.error(_notFound(host)),
      };
    }
    // Plusieurs connexions simultanées : une seule requête.
    // Accolades : rendre la valeur retirée ferait attendre la requête par
    // elle-même.
    return _pending[host] ??= _resolve(host).whenComplete(() {
      _pending.remove(host);
    });
  }

  Future<InternetAddress> _resolve(String host) async {
    for (final server in _servers) {
      try {
        final (address, ttl) = parseAnswer(await _query(server, host));
        _cache[host] = (
          address: address,
          until: _elapsed() + Duration(seconds: ttl.clamp(60, 3600)),
        );
        return address;
      } on Exception catch (e) {
        // Sans le nom : un journal qu'on copie ne doit pas nommer le serveur.
        log('DNS Cloudflare $server', error: e.runtimeType);
      }
    }
    _cache[host] = (address: null, until: _elapsed() + _failureDelay);
    throw _notFound(host);
  }

  static SocketException _notFound(String host) =>
      SocketException('Nom introuvable par Cloudflare : $host');

  /// Première adresse IPv4 d'une réponse JSON de Cloudflare, et sa durée de
  /// validité en secondes. Les alias (CNAME) qui la précèdent sont sautés.
  static (InternetAddress, int) parseAnswer(String body) {
    final json = jsonDecode(body);
    if (json is Map && json['Answer'] is List) {
      for (final record in json['Answer'] as List) {
        if (record is Map && record['type'] == 1 && record['data'] is String) {
          final address = InternetAddress.tryParse(record['data'] as String);
          if (address != null) {
            final ttl = record['TTL'];
            return (address, ttl is int ? ttl : 300);
          }
        }
      }
    }
    throw const FormatException('Aucune adresse IPv4 dans la réponse');
  }

  /// Contexte TLS de la connexion DoH, et d'elle seule : racines du système
  /// plus [sslComRootEcc] (voir `doh_root.dart`). Les autres connexions de
  /// l'app prennent [appContext] (`trusted_roots.dart`) quand elles n'ont pas
  /// de contexte à elles.
  static SecurityContext dohContext({bool withTrustedRoots = true}) =>
      SecurityContext(withTrustedRoots: withTrustedRoots)
        ..setTrustedCertificatesBytes(utf8.encode(sslComRootEcc));

  static final _context = dohContext();

  /// Réponse JSON de [server] pour le nom [host].
  static Future<String> https(
    String server,
    String host, [
    SecurityContext? context,
  ]) async {
    // Connexion directe à [server], certificat vérifié pour le nom du
    // service : Dart refuse les certificats présentés pour une adresse IP.
    // Racine embarquée (origine, empreinte, expiration, renouvellement) :
    // `doh_root.dart`.
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5)
      ..connectionFactory = (uri, _, _) async {
        final task = await Socket.startConnect(server, 443);
        return ConnectionTask.fromSocket(
          task.socket.then(
            (s) => SecureSocket.secure(
              s,
              host: _service,
              context: context ?? _context,
            ),
          ),
          task.cancel,
        );
      };
    try {
      final request = await client.getUrl(
        Uri.https(_service, '/dns-query', {'name': host, 'type': 'A'}),
      );
      request.headers.set(HttpHeaders.acceptHeader, 'application/dns-json');
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      if (response.statusCode != 200) {
        throw HttpException('HTTP ${response.statusCode}');
      }
      return await response.transform(utf8.decoder).join();
    } finally {
      client.close();
    }
  }
}

/// Le résolveur de l'app.
final cloudflareDns = CloudflareDns();

/// Fait passer tous les clients HTTP de l'app (API du serveur, affiches)
/// par [cloudflareDns] : la connexion se fait à l'adresse résolue, le nom
/// reste celui de l'URL (en-tête Host, vérification du certificat HTTPS).
final class CloudflareHttpOverrides extends HttpOverrides {
  CloudflareHttpOverrides({this.secure = SecureSocket.secure});

  /// Passage en TLS d'une connexion ouverte : `SecureSocket.secure`, remplacé
  /// dans les tests pour lire le contexte reçu sans réseau.
  final Future<Socket> Function(
    Socket socket, {
    String? host,
    SecurityContext? context,
  })
  secure;

  /// Contexte TLS d'un client : celui qu'il a reçu (DoH, mise à jour), sinon
  /// [appContext], qui ajoute ISRG Root X1 et USERTrust ECC aux racines du
  /// système (absentes d'Android 7.0 ou d'un Windows qui ne les a jamais
  /// téléchargées).
  static SecurityContext contextFor(SecurityContext? context) =>
      context ?? appContext;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final effective = contextFor(context);
    return super.createHttpClient(effective)
      ..connectionFactory = (uri, proxyHost, proxyPort) async {
        final address = await cloudflareDns.lookup(uri.host);
        final task = await Socket.startConnect(address, uri.port);
        if (uri.scheme != 'https') return task;
        return ConnectionTask.fromSocket(
          task.socket.then(
            (socket) => secure(socket, host: uri.host, context: effective),
          ),
          task.cancel,
        );
      };
  }
}

/// [url] avec l'adresse résolue par Cloudflare à la place du nom, et
/// l'en-tête Host à garder : pour le lecteur (mpv), qui a son propre
/// résolveur. En HTTPS, l'URL reste telle quelle (certificat au nom de
/// l'hôte).
///
/// Un replay redirige vers un autre hôte : sa redirection est lue avant
/// d'arriver ici (`ServerClient.redirectTarget`, D-103).
///
/// `ponytail:` pour un film ou le direct, une redirection vers un autre hôte
/// serait suivie par mpv avec le DNS du système et l'en-tête `Host` du
/// serveur ; passer par `redirectTarget` si un fournisseur le fait.
Future<(Uri, Map<String, String>)> resolveForPlayer(Uri url) async {
  if (url.scheme != 'http' || InternetAddress.tryParse(url.host) != null) {
    return (url, const <String, String>{});
  }
  final address = await cloudflareDns.lookup(url.host);
  final host = url.hasPort ? '${url.host}:${url.port}' : url.host;
  return (url.replace(host: address.address), {'Host': host});
}
