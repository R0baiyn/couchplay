import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../accounts/app_settings.dart';
import '../logging.dart';
import '../television.dart';

/// Ce que le lecteur doit ouvrir.
final class PlayRequest {
  const PlayRequest({
    required this.title,
    required this.url,
    required this.userAgent,
    this.secrets = const [],
    this.headers = const {},
    this.audioLanguage,
    this.subtitleLanguage,
    this.start,
  });

  final String title;

  /// Porte les identifiants dans son chemin : jamais loggée sans masquage.
  final Uri url;
  final String userAgent;

  /// En-têtes HTTP en plus du User-Agent (Host quand l'URL porte l'adresse
  /// IP résolue par Cloudflare).
  final Map<String, String> headers;

  /// Identifiants du compte, masqués dans tout message du lecteur.
  final List<String> secrets;

  /// Langues des pistes à choisir si elles existent (code du fichier, `fre`
  /// par exemple) : celles de l'épisode précédent. Sinon, audio français et
  /// pas de sous-titres.
  final String? audioLanguage;
  final String? subtitleLanguage;

  /// Position de départ, appliquée par mpv dès le chargement du fichier.
  final Duration? start;
}

/// Sans lecture de l'abonnement : le compte n'est jamais dit à sa limite.
Future<bool> neverFull() async => false;

/// Après un refus du serveur : le compte est-il à sa limite de connexions ?
/// Le lecteur ne lit pas l'abonnement : la composition (`main.dart`) branche
/// la lecture (D-113).
final connectionsFullProvider = Provider<Future<bool> Function()>(
  (_) => neverFull,
);

/// Le flux n'a pas pu démarrer, nouvelles tentatives comprises.
final class PlaybackFailed implements Exception {
  /// Phrase en plus d'un refus quand le compte est à sa limite (D-113).
  static const inUse = 'Ton abonnement est déjà utilisé sur un autre appareil.';

  const PlaybackFailed({
    this.unreadable = false,
    this.network = false,
    this.decoderRefused = false,
    this.byApi = false,
  });

  /// D'après une erreur de mpv : fichier reçu mais illisible (format ou
  /// codec non pris en charge), connexion coupée ou sans réponse, sinon
  /// refus du serveur.
  factory PlaybackFailed.fromMpv(String reason) {
    // Une ligne du journal arrive ici sous la forme « préfixe: texte ».
    final colon = reason.indexOf(': ');
    final refused =
        colon > 0 &&
        isDecoderRefusal(
          reason.substring(0, colon),
          reason.substring(colon + 2),
        );
    return PlaybackFailed(
      unreadable: refused || _unreadable.hasMatch(reason),
      network: _network.hasMatch(reason),
      decoderRefused: refused,
    );
  }

  static final _unreadable = RegExp(
    r'codec|decoder|unsupported|unrecognized|recognize file format|'
    r'no video or audio streams',
    caseSensitive: false,
  );

  // Sous Windows, ffmpeg ne nomme pas l'erreur de connexion (« tcp:
  // Connection to tcp://… failed: Error number -138 occurred ») : c'est la
  // forme de la ligne qui compte. Un refus du serveur, lui, ne donne au
  // niveau error que « Failed to open ».
  static final _network = RegExp(
    r'connection to \S+ failed|timed out|timeout|connection refused|'
    r'connection reset|unreachable|broken pipe|resolve',
    caseSensitive: false,
  );

  /// Le serveur a bien envoyé le fichier, mais cet appareil ne sait pas le
  /// lire : réessayer n'y change rien.
  final bool unreadable;

  /// Pas de réponse à temps, ou connexion coupée : le serveur n'a rien
  /// refusé.
  final bool network;

  /// Le décodeur matériel refuse la vidéo ([isDecoderRefusal]) : une autre
  /// version (moins lourde) peut passer.
  final bool decoderRefused;

  String get message => decoderRefused
      ? 'Vidéo trop lourde pour cet appareil : son décodeur ne la lit pas. '
            'Essayez une autre version du film ou de la série.'
      : unreadable
      ? 'Cette vidéo ne peut pas être lue sur cet appareil : son format '
            'n\'est pas pris en charge.'
      : network
      ? 'La connexion au serveur a échoué (délai dépassé ou réseau coupé). '
            'Vérifie ta connexion, puis réessaie.'
      : 'Le serveur refuse cette vidéo. Réessaie dans un moment.';

  /// Erreur de l'API avant tout flux (redirection d'un replay) : le lecteur
  /// n'a rien essayé.
  final bool byApi;

  /// Le flux est refusé au lecteur : ni erreur de l'API, ni fichier
  /// illisible, ni réseau, ni décodeur. Seul ce cas fait relire l'abonnement :
  /// jamais après une erreur de l'API (pare-feu du serveur).
  bool get refused => !byApi && !unreadable && !network && !decoderRefused;

  @override
  String toString() => message;
}

/// L'ouverture a été remplacée (arrêt, autre ouverture) avant de démarrer :
/// rien à signaler, le flux n'est plus le nôtre.
final class PlaybackAbandoned implements Exception {
  const PlaybackAbandoned();
}

/// Lance [attempt] ; en cas d'échec, réessaie après [delay], au plus
/// [retries] fois. La dernière erreur remonte, et tout de suite une vidéo
/// illisible ou un abandon : réessayer n'y changerait rien.
Future<T> withRetries<T>(
  Future<T> Function() attempt, {
  int retries = 2,
  Duration delay = const Duration(seconds: 1),
  Future<void> Function(Duration) sleep = Future<void>.delayed,
}) async {
  for (var tried = 0; ; tried++) {
    try {
      return await attempt();
    } on Exception catch (e) {
      if (tried >= retries ||
          e is PlaybackAbandoned ||
          (e is PlaybackFailed && e.unreadable)) {
        rethrow;
      }
      await sleep(delay);
    }
  }
}

/// D'où vient ce qu'on regarde.
enum PlaySource { local, stream }

/// Ouvre un contenu par [open] : son fichier téléchargé [file] s'il existe
/// (requête [local], sans rien demander au serveur), sinon le flux
/// ([stream] ; `null` sans compte : rien n'est ouvert, `null` renvoyé).
///
/// - Fichier absent : [dropFile], puis le flux.
/// - Fichier qui ne s'ouvre pas : le flux ; [dropFile] seulement si le flux
///   démarre (le fichier était abîmé). Si le flux échoue aussi (hors ligne,
///   format non pris en charge), le fichier reste.
/// - D-036 : [streaming] passe à `true` avant d'ouvrir un flux, à `false`
///   après une ouverture locale (une lecture locale ne met rien en pause).
///   Un flux refusé par le serveur alors que [downloading] : [pauseDownloads]
///   puis une seule nouvelle ouverture.
Future<PlaySource?> openContent({
  required File? file,
  required PlayRequest Function(File) local,
  required Future<PlayRequest?> Function() stream,
  required Future<void> Function(PlayRequest) open,
  required Future<void> Function() dropFile,
  required void Function(bool) streaming,
  required bool Function() downloading,
  required void Function() pauseDownloads,
}) async {
  var broken = false;
  if (file != null) {
    if (await file.exists()) {
      try {
        await open(local(file));
        streaming(false);
        return PlaySource.local;
      } on PlaybackFailed {
        log('Vidéo téléchargée illisible : lecture par le flux');
        broken = true;
      }
    } else {
      log('Vidéo téléchargée absente : lecture par le flux');
      await dropFile();
    }
  }
  final request = await stream();
  if (request == null) return null;
  await openStream(
    request,
    open: open,
    streaming: streaming,
    downloading: downloading,
    pauseDownloads: pauseDownloads,
  );
  if (broken) await dropFile();
  return PlaySource.stream;
}

/// Ouvre le flux [request] par [open] (D-036) : [streaming] passe à `true`
/// avant ; refusé par le serveur alors que [downloading] : [pauseDownloads]
/// puis une seule nouvelle ouverture.
Future<void> openStream(
  PlayRequest request, {
  required Future<void> Function(PlayRequest) open,
  required void Function(bool) streaming,
  required bool Function() downloading,
  required void Function() pauseDownloads,
}) async {
  streaming(true);
  try {
    await open(request);
  } on PlaybackFailed catch (e) {
    if (e.unreadable || e.network || !downloading()) rethrow;
    log('Flux refusé pendant un téléchargement : téléchargement en pause');
    pauseDownloads();
    await open(request);
  }
}

/// Propriétés mpv des pistes pour [request], dans l'ordre où les poser :
/// langue audio demandée, sinon le français ; sous-titres de la langue
/// demandée, sinon aucun.
Map<String, String> trackProperties(PlayRequest request) {
  final subtitles = request.subtitleLanguage;
  return {
    'alang': request.audioLanguage ?? 'fr,fre,fra,fr-FR',
    'aid': 'auto',
    'slang': ?subtitles,
    'sid': subtitles == null ? 'no' : 'auto',
  };
}

/// Ligne du journal de mpv qui signale un flux refusé ou coupé (un refus
/// http n'arrive parfois que là).
bool isStreamFailure(String level, String prefix) =>
    level == 'error' &&
    (prefix == 'stream' || prefix == 'ffmpeg' || prefix == 'demux');

/// Ligne du journal de mpv où le décodeur matériel d'Android refuse la
/// vidéo (souvent trop lourde pour lui : 4K sur un appareil qui ne la lit
/// pas). Limite de l'appareil : seul le message change.
bool isDecoderRefusal(String prefix, String text) =>
    prefix == 'ffmpeg' && text.startsWith('amediacodec:');

/// Propriétés de mpv lues à la fin d'une lecture, pour [playedLine].
const playedProperties = [
  'hwdec-current',
  'video-format',
  'container-fps',
  'estimated-vf-fps',
  'frame-drop-count',
  'decoder-frame-drop-count',
  'vo-delayed-frame-count',
];

/// Ligne du journal à la fin d'une lecture de [played] : décodeur, cadence
/// du flux et cadence en sortie du décodage, images perdues, puis [stalls]
/// attentes du cache, [stalled] en tout (D-090 : l'image ralentit parfois
/// sur un PC, jamais sur le banc). Valeur absente ou illisible : `?`.
String playedLine(
  Duration played,
  Map<String, String> values, {
  required int stalls,
  required Duration stalled,
}) {
  String text(String name) => switch (values[name]) {
    final v? when v.isNotEmpty => v,
    _ => '?',
  };
  String decimal(double v, int digits) =>
      v.toStringAsFixed(digits).replaceAll('.', ',');
  String number(String name, int digits) =>
      switch (double.tryParse(values[name] ?? '')) {
        final v? => decimal(v, digits),
        null => '?',
      };
  final hwdec = text('hwdec-current');
  return 'Fin de lecture : ${played.inSeconds} s, '
      'décodage ${hwdec == 'no' ? 'logiciel' : hwdec}, '
      '${text('video-format')} ${number('container-fps', 0)} i/s '
      '(décodées ${number('estimated-vf-fps', 1)}), images perdues : '
      '${number('frame-drop-count', 0)} à l\'affichage, '
      '${number('decoder-frame-drop-count', 0)} au décodage, '
      '${number('vo-delayed-frame-count', 0)} en retard, attentes du cache : '
      '$stalls (${decimal(stalled.inMilliseconds / 1000, 1)} s)';
}

/// Attentes du cache pendant une lecture : `paused-for-cache` de mpv, la
/// lecture arrêtée faute de données reçues (réseau trop lent).
final class CacheStalls {
  CacheStalls([this._now = DateTime.now]);

  final DateTime Function() _now;
  var count = 0;
  var _done = Duration.zero;
  DateTime? _since;

  /// Nouvelle valeur de `paused-for-cache` ; une valeur redite ne compte pas.
  void update(bool paused) {
    final since = _since;
    if (paused && since == null) {
      count++;
      _since = _now();
    } else if (!paused && since != null) {
      _done += _now().difference(since);
      _since = null;
    }
  }

  /// Durée de toutes les attentes, celle en cours comprise.
  Duration get total => switch (_since) {
    final since? => _done + _now().difference(since),
    null => _done,
  };
}

/// Rendu vidéo : sur TV avec la lecture directe, MediaCodec affiche
/// directement sur la surface, sans copie ni rendu OpenGL (trop lourds pour
/// les SoC faibles : saccades sur un projecteur, D-065). Réglage éteint par
/// défaut (D-068 : certains décodeurs bloquent après une avance) ; sinon,
/// les défauts de media_kit.
VideoControllerConfiguration videoConfiguration({
  required bool television,
  required bool direct,
}) => television && direct
    ? const VideoControllerConfiguration(
        vo: 'mediacodec_embed',
        hwdec: 'mediacodec',
      )
    : const VideoControllerConfiguration();

/// Seul propriétaire du lecteur de l'app (règle 3) : un seul flux à la fois.
/// Ouvrir un flux remplace le précédent, qui est fermé d'abord.
final class Playback {
  Playback({bool television = false, bool direct = false})
    : player = Player(
        configuration: const PlayerConfiguration(
          title: 'CouchPlay',
          // Explicite : `_start` lit les erreurs du journal de mpv (refus
          // http qui n'arrivent que là).
          logLevel: MPVLogLevel.error,
        ),
      ) {
    final native = player.platform! as NativePlayer;
    if (Platform.isLinux) {
      // Sans interop de décodage matériel : libmpv chargerait VA-API en
      // créant le rendu OpenGL, et `vaInitialize` plante sans pilote VA
      // (WSL, compositeur sans périphérique DRM). La vidéo reste rendue en
      // OpenGL. Posé avant le contrôleur, qui attend la même initialisation
      // (`then` passe avant lui) ; `setProperty` attendrait sinon le
      // contrôleur, déjà attaché.
      unawaited(
        native.waitForPlayerInitialization.then(
          (_) => native.setProperty(
            'gpu-hwdec-interop',
            'no',
            waitForInitialization: false,
          ),
        ),
      );
    }
    if (Platform.environment.containsKey('COUCHPLAY_TEST_HIDDEN')) {
      // Parcours de test (integration_test) seulement, comme la fenêtre hors
      // de l'écran (windows/runner/main.cpp) : aucun son.
      unawaited(
        native.waitForPlayerInitialization.then(
          (_) => native.setProperty('ao', 'null', waitForInitialization: false),
        ),
      );
    }
    // Lu à chaque changement : compté seulement pendant une lecture démarrée.
    unawaited(
      native
          .observeProperty(
            'paused-for-cache',
            (value) async => _stalls?.update(value == 'yes'),
          )
          .catchError((Object e) => log('Attentes du cache', error: e)),
    );
    controller = VideoController(
      player,
      configuration: videoConfiguration(television: television, direct: direct),
    );
  }

  /// Lecteur et contrôleur fournis (tests : sans libmpv).
  @visibleForTesting
  Playback.withPlayer(this.player, this.controller);

  final Player player;
  late final VideoController controller;

  /// Délai maximal pour que le flux démarre (en-têtes reçus, lecture
  /// commencée). Trois essais au pire : moins d'une minute avant le message.
  static const startTimeout = Duration(seconds: 15);

  var _generation = 0;
  Completer<void>? _starting;

  /// Temps de lecture du flux démarré, jusqu'à son arrêt ([_logPlayed]).
  Stopwatch? _played;

  /// Attentes du cache du flux démarré, comptées de son démarrage à son arrêt.
  CacheStalls? _stalls;

  /// Ticket de l'ouverture en cours, à lire juste après l'appel à [open] :
  /// [stop] avec un ticket périmé ne fait rien. Ainsi l'arrêt tardif d'un
  /// écran qu'on quitte (fin de son animation) ne coupe pas le film suivant,
  /// déjà lancé.
  int get ticket => _generation;

  /// Ouvre [request] ; lève [PlaybackFailed] si le flux ne démarre pas
  /// après les nouvelles tentatives (refus du serveur, réseau coupé…).
  /// Rien ne reste alors en cours de chargement. Lève [PlaybackAbandoned]
  /// si une ouverture plus récente, ou un arrêt, prend la main entre-temps.
  Future<void> open(PlayRequest request) async {
    final generation = ++_generation;
    _abandonStart();
    await _logPlayed();
    // Une ouverture plus récente a pris la main pendant la lecture du bilan.
    if (generation != _generation) throw const PlaybackAbandoned();
    await player.stop();
    await _tracks(request);
    final media = Media(
      request.url.toString(),
      httpHeaders: {'User-Agent': request.userAgent, ...request.headers},
      start: request.start,
    );
    try {
      await withRetries(() async {
        // Une ouverture plus récente, ou un arrêt, a pris la main.
        if (generation != _generation) throw const PlaybackAbandoned();
        await _start(media, request.secrets);
      });
      if (generation == _generation) {
        _played = Stopwatch()..start();
        _stalls = CacheStalls();
      }
    } on Exception catch (e) {
      if (generation != _generation) throw const PlaybackAbandoned();
      // mpv peut encore être en train de se connecter : on coupe, pour ne
      // pas garder l'unique connexion derrière le message d'erreur.
      await player.stop();
      throw e is PlaybackFailed ? e : const PlaybackFailed();
    }
  }

  /// Par défaut, piste audio française si elle existe et sous-titres
  /// désactivés : les fichiers marquent souvent une piste anglaise « par
  /// défaut ». Remis à chaque ouverture, sinon le choix fait sur un film
  /// suivrait au suivant. mpv retombe sur sa piste par défaut si la langue
  /// demandée manque.
  Future<void> _tracks(PlayRequest request) async {
    final native = player.platform;
    if (native is! NativePlayer) return;
    for (final MapEntry(:key, :value) in trackProperties(request).entries) {
      await native.setProperty(key, value);
    }
  }

  Future<void> _start(Media media, List<String> secrets) async {
    final done = _starting = Completer<void>();
    // Écouté dès maintenant : une erreur arrivée pendant `open` ne doit pas
    // rester une erreur non écoutée.
    final started = done.future.timeout(startTimeout);
    // Un abandon (arrêt, autre ouverture) peut survenir avant le `await` :
    // cette écoute évite qu'il soit signalé comme erreur non traitée.
    unawaited(started.then<void>((_) {}, onError: (_) {}));
    var opened = false;
    void fail(String reason) {
      log('Lecture', error: reason, secrets: secrets);
      if (!done.isCompleted) {
        done.completeError(PlaybackFailed.fromMpv(reason));
      }
    }

    final subscriptions = [
      // Démarré : durée connue, ou position qui avance (fichier sans durée).
      player.stream.duration.listen((d) {
        if (opened && d > Duration.zero && !done.isCompleted) done.complete();
      }),
      player.stream.position.listen((p) {
        if (opened && p > Duration.zero && !done.isCompleted) done.complete();
      }),
      // Les erreurs d'avant `open` viennent du média précédent : ignorées.
      // Le message de mpv recopie souvent l'URL : loggé masqué.
      player.stream.error.listen((error) {
        if (opened) fail(error);
      }),
      // Un refus http (403, 404…) n'arrive parfois que dans le journal.
      player.stream.log.listen((entry) {
        if (opened && isStreamFailure(entry.level, entry.prefix)) {
          fail('${entry.prefix}: ${entry.text}');
        }
      }),
    ];
    try {
      await player.open(media);
      opened = true;
      await started;
    } on TimeoutException {
      log('Lecture', error: 'le flux ne démarre pas');
      throw const PlaybackFailed(network: true);
    } finally {
      if (identical(_starting, done)) _starting = null;
      for (final subscription in subscriptions) {
        await subscription.cancel();
      }
    }
  }

  /// Un démarrage en attente n'attend pas son délai complet s'il est
  /// remplacé : il se termine aussitôt.
  void _abandonStart() {
    final starting = _starting;
    if (starting != null && !starting.isCompleted) {
      starting.completeError(const PlaybackAbandoned());
    }
    _starting = null;
  }

  /// Arrête le flux : plus aucun trafic réseau. Avec [ticket] (voir
  /// [ticket]), ne fait rien si une autre ouverture a eu lieu depuis.
  Future<void> stop([int? ticket]) async {
    if (ticket != null && ticket != _generation) return;
    final generation = ++_generation;
    _abandonStart();
    await _logPlayed();
    // Une ouverture lancée entre-temps a déjà arrêté l'ancien flux : arrêter
    // maintenant couperait le nouveau.
    if (generation != _generation) return;
    await player.stop();
  }

  /// Une ligne du journal pour la lecture qui finit, film ou direct
  /// ([playedLine]) ; rien si aucun flux n'avait démarré.
  Future<void> _logPlayed() async {
    final played = _played;
    final stalls = _stalls;
    _played = null;
    _stalls = null;
    final native = player.platform;
    if (played == null || stalls == null || native is! NativePlayer) return;
    // Un diagnostic : son échec (lecteur déjà libéré) n'empêche pas l'arrêt.
    try {
      final values = {
        for (final name in playedProperties)
          name: await native.getProperty(name),
      };
      log(
        playedLine(
          played.elapsed,
          values,
          stalls: stalls.count,
          stalled: stalls.total,
        ),
      );
    } on Object catch (e) {
      log('Fin de lecture', error: e);
    }
  }

  Future<void> dispose() => player.dispose();
}

/// Créé à la première lecture, gardé ensuite : un seul lecteur pour l'app.
/// Le réglage de lecture directe est lu ici, une fois (`read`, pas `watch` :
/// changer de réglage ne recrée jamais le lecteur pendant une lecture).
final playbackProvider = Provider<Playback>((ref) {
  final playback = Playback(
    television: ref.read(televisionProvider),
    direct: ref.read(appSettingsProvider).directVideo,
  );
  ref.onDispose(playback.dispose);
  return playback;
});
