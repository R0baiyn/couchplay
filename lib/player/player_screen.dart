import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../downloads/downloads.dart';
import '../library/library.dart';
import '../library/library_store.dart';
import '../orientation.dart';
import '../server/models.dart';
import '../television.dart';
import 'playback.dart';
import 'player_bars.dart';
import 'player_ending.dart';
import 'player_request.dart';
import 'player_session.dart';
import 'player_track_memory.dart';
import 'mobile_fullscreen.dart';
import 'player_view.dart';
import 'stream_holds.dart';

export 'player_request.dart' show endedEarly, localRequest;

/// Lecture plein cadre. La position est enregistrée toutes les 10 s, à la
/// pause et à la sortie. Quitter l'écran arrête le flux.
class PlayerScreen extends ConsumerStatefulWidget {
  const PlayerScreen({
    super.key,
    required this.item,
    required this.seriesDetails,
    this.startAt,
  });

  final PlayItem item;

  /// Fiche d'une série, pour proposer l'épisode suivant : fournie par le
  /// catalogue, qui la charge (le lecteur est sous lui, D-050).
  final FutureProvider<SeriesDetails> Function(String seriesId) seriesDetails;

  /// Position où démarrer, sinon le début.
  final Duration? startAt;

  @override
  ConsumerState<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends ConsumerState<PlayerScreen> with PlayerEnding {
  @override
  late final Playback playback = ref.read(playbackProvider);

  @override
  FutureProvider<SeriesDetails> Function(String seriesId) get seriesDetails =>
      widget.seriesDetails;

  /// Lus dans initState : `ref` n'est plus utilisable dans dispose.
  late final DownloadsNotifier _downloads;
  late final DownloadHoldsNotifier _holds;
  late final StreamHolds _streams;
  @override
  late final PlayerSession session;
  late final AppLifecycleListener _lifecycle;
  StreamSubscription<bool>? _completed;

  /// Pistes choisies à la main, gardées pour l'épisode suivant et « Réessayer ».
  late final TrackMemory _tracks = TrackMemory(playback.player);

  // Sur mobile, le lecteur est toujours en plein écran paysage
  // (`MobileFullscreen`).
  static final _mobile = Platform.isAndroid || Platform.isIOS;

  /// Ticket de notre ouverture : l'arrêt de cet écran ne coupe que notre flux.
  int? _ticket;
  var _fill = false;
  var _fullscreen = false;

  @override
  void initState() {
    super.initState();
    item = widget.item;
    _downloads = ref.read(downloadsProvider.notifier);
    _holds = ref.read(downloadHoldsProvider.notifier);
    _streams = StreamHolds(_downloads, _holds);
    _downloads.playerOpened();
    _lifecycle = AppLifecycleListener(onHide: _onHide);
    _completed = playback.player.stream.completed.listen(onCompleted);
    session = PlayerSession(
      playback: playback,
      library: ref.read(libraryProvider.notifier),
      holds: _streams,
      item: () => item,
      // Pas pendant le chargement ni après un échec ; pas si un autre
      // lecteur a déjà pris le flux (sa position n'est pas la nôtre).
      ready: () => _ticket == playback.ticket && !opening && error == null,
    );
    final start = widget.startAt;
    if (start != null && start > Duration.zero) resumeAt = start;
    open();
  }

  /// Sur mobile, l'app passée en arrière-plan quitte le lecteur.
  void _onHide() {
    if (_mobile && mounted) session.leave(context, _ticket);
  }

  @override
  Future<void> open() async {
    setState(() {
      opening = true;
      error = null;
    });
    final item = this.item;
    final audioLanguage = _tracks.audioLanguage;
    final subtitleLanguage = _tracks.subtitleLanguage;
    final start = resumeAt;
    int? ticket;
    // Une ouverture remplacée (écran fermé, épisode suivant lancé) ne touche
    // plus à l'écran ni au flux : ils ne sont plus les siens.
    bool current() => mounted && ticket == _ticket;
    // Sans ticket, l'échec vient d'avant mpv (nom introuvable, redirection
    // d'un replay) : il est le nôtre.
    bool shown() => mounted && (ticket == null || current());
    try {
      final source = await _streams.openItem(
        playback,
        item,
        local: (file) => localRequest(
          item,
          file,
          audioLanguage: audioLanguage,
          subtitleLanguage: subtitleLanguage,
          start: start,
        ),
        stream: () async {
          if (item.isReplay) edge.requested();
          final request = await requestFor(
            ref,
            item,
            audioLanguage: audioLanguage,
            subtitleLanguage: subtitleLanguage,
            start: start,
          );
          // Écran fermé pendant la résolution : rien à ouvrir.
          if (!mounted) throw const PlaybackAbandoned();
          return request;
        },
        opened: (opened) => ticket = _ticket = opened,
        // Avant l'ouverture d'un flux, le ticket n'est pas encore connu.
        mine: (open) => open ? mounted : current(),
      );
      if (source == null) {
        if (mounted) close();
        return;
      }
      resumeAt = null;
      if (current()) _tracks.matchByTitle();
    } on PlaybackAbandoned {
      return;
    } on NameNotResolved catch (e) {
      if (shown()) setState(() => error = e.message);
    } on PlaybackFailed catch (e) {
      if (!shown()) return;
      setState(() => error = e.message);
      if (e.refused) unawaited(_explainRefusal(e.message));
    } finally {
      if (shown()) setState(() => opening = false);
    }
  }

  /// Refus : l'abonnement est lu une fois, la phrase en plus s'il est pris et
  /// si [refusal] est toujours montré.
  Future<void> _explainRefusal(String refusal) async {
    final full = await ref.read(connectionsFullProvider)();
    if (full && mounted && error == refusal) {
      setState(() => error = '$refusal ${PlaybackFailed.inUse}');
    }
  }

  Future<void> _setFullscreen(bool on) async {
    setState(() => _fullscreen = on);
    await (on ? defaultEnterNativeFullscreen() : defaultExitNativeFullscreen());
  }

  @override
  void close() => Navigator.maybePop(context);

  /// Échap hors des contrôles : quitte d'abord le plein écran sur
  /// ordinateur (sur mobile, `_fullscreen` reste faux), comme dans les
  /// contrôles, puis le lecteur.
  void _back() => _fullscreen ? _setFullscreen(false) : close();

  @override
  void dispose() {
    _lifecycle.dispose();
    session.dispose();
    nextUp.dispose();
    edge.dispose();
    unawaited(_completed?.cancel());
    _tracks.dispose();
    session.save();
    final ticket = _ticket;
    final stopped = ticket == null
        ? Future<void>.value()
        : session.stopStream(ticket);
    // Fichier fermé : une vidéo vue peut être effacée.
    unawaited(stopped.whenComplete(_downloads.playerClosed));
    if (_fullscreen) unawaited(defaultExitNativeFullscreen());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Fiche de la série gardée chargée pendant un épisode, pour connaître le
    // suivant à la fin, même lancé depuis l'accueil.
    if (item.seriesId case final seriesId?) {
      ref.watch(widget.seriesDetails(seriesId));
    }
    final phone = ref.watch(phoneProvider);
    final (title, subtitle) = playerTitle(item, phone: phone);
    final view = PlayerView(
      playback: playback,
      title: title,
      subtitle: subtitle,
      fill: _fill,
      // Sur mobile, toujours en plein écran : pas de bouton.
      fullscreen: _mobile ? null : _fullscreen,
      volume: !ref.watch(televisionProvider),
      opening: opening,
      error: error,
      next: nextUp.next,
      secondsLeft: nextUp.secondsLeft,
      playNowFocus: nextUp.focus,
      onToggleFill: () => setState(() => _fill = !_fill),
      onToggleFullscreen: () {
        if (!_mobile) _setFullscreen(!_fullscreen);
      },
      onExit: close,
      onBack: _back,
      onRetry: open,
      onPlayNext: playNext,
      onCancelNext: cancelNext,
      length: item.replay?.length,
      onSeek: session.seeked,
    );
    return _mobile ? MobileFullscreen(phone: phone, child: view) : view;
  }
}
