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
import 'player_next_up.dart';
import 'player_request.dart';
import 'player_session.dart';
import 'player_track_memory.dart';
import 'mobile_fullscreen.dart';
import 'player_view.dart';
import 'replay_edge.dart';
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

class _PlayerScreenState extends ConsumerState<PlayerScreen> {
  late final Playback _playback = ref.read(playbackProvider);

  /// Lus dans initState : `ref` n'est plus utilisable dans dispose.
  late final DownloadsNotifier _downloads;
  late final DownloadHoldsNotifier _holds;
  late final StreamHolds _streams;
  late final PlayerSession _session;
  late final AppLifecycleListener _lifecycle;
  StreamSubscription<bool>? _completed;

  /// Ce qu'on regarde : change quand l'épisode suivant s'enchaîne.
  late PlayItem _item = widget.item;

  /// Pistes choisies à la main, gardées pour l'épisode suivant et « Réessayer ».
  late final TrackMemory _tracks = TrackMemory(_playback.player);
  final _nextUp = NextUp();
  final _edge = ReplayEdge();

  /// Position où reprendre après une coupure.
  Duration? _resumeAt;

  // Sur mobile, le lecteur est toujours en plein écran paysage
  // (`MobileFullscreen`).
  static final _mobile = Platform.isAndroid || Platform.isIOS;

  /// Ticket de notre ouverture : l'arrêt de cet écran ne coupe que notre flux.
  int? _ticket;
  var _opening = true;
  String? _error;
  var _fill = false;
  var _fullscreen = false;

  @override
  void initState() {
    super.initState();
    _downloads = ref.read(downloadsProvider.notifier);
    _holds = ref.read(downloadHoldsProvider.notifier);
    _streams = StreamHolds(_downloads, _holds);
    _downloads.playerOpened();
    _lifecycle = AppLifecycleListener(onHide: _onHide);
    _completed = _playback.player.stream.completed.listen(_onCompleted);
    _session = PlayerSession(
      playback: _playback,
      library: ref.read(libraryProvider.notifier),
      holds: _streams,
      item: () => _item,
      // Pas pendant le chargement ni après un échec ; pas si un autre
      // lecteur a déjà pris le flux (sa position n'est pas la nôtre).
      ready: () => _ticket == _playback.ticket && !_opening && _error == null,
    );
    final start = widget.startAt;
    if (start != null && start > Duration.zero) _resumeAt = start;
    _open();
  }

  /// Sur mobile, l'app passée en arrière-plan quitte le lecteur.
  void _onHide() {
    if (_mobile && mounted) _session.leave(context, _ticket);
  }

  /// Fin du fichier bien avant la fin du film : le serveur a coupé (autre
  /// appareil, réseau). On le dit au lieu de laisser une image figée. Fin
  /// normale d'un replay d'un programme en cours : la suite se rouvre
  /// ([ReplayEdge]).
  void _onCompleted(bool completed) {
    final state = _playback.player.state;
    final cutShort = endedEarly(state.position, state.duration);
    if (!mounted) return;
    // Retour en arrière pendant le compte à rebours : on regarde encore.
    if (!completed) {
      if (_nextUp.next != null) _cancelNext();
      if (_edge.cancel()) setState(() => _opening = false);
      return;
    }
    if (_opening) return;
    _session.save();
    if (cutShort) {
      _resumeAt = state.position;
      setState(
        () => _error =
            'La lecture s\'est interrompue : le serveur a coupé la connexion.',
      );
    } else if (_item.replay case final slot?
        when _edge.atEnd(slot, state.position, () {
          _resumeAt = state.position;
          _open();
        })) {
      setState(() => _opening = true);
    } else if (_item.seriesId case final seriesId? when _nextUp.next == null) {
      _offerNext(seriesId);
    } else if (_item.isReplay && _nextUp.next == null) {
      // Programme suivant de la chaîne, comme un épisode (D-098) ; sans lui,
      // le lecteur reste sur la fin.
      final next = ref.read(nextProgrammeProvider)(_item);
      if (next != null) _offer((item: next.item, image: null), live: next.live);
    }
  }

  void _offer(
    ({PlayItem item, String? image}) next, {
    void Function(BuildContext context)? live,
  }) => setState(
    () => _nextUp.offer(
      next,
      live: live,
      onTick: () => setState(() {}),
      onElapsed: _playNext,
    ),
  );

  /// Fin d'un épisode : propose le suivant, lancé seul après 10 s. Au
  /// dernier de la série, le lecteur se ferme. Sans fiche de la série (hors
  /// ligne), le suivant vient des téléchargements ; s'il n'y en a pas, le
  /// lecteur reste simplement sur la fin.
  void _offerNext(String seriesId) {
    final series = ref.read(widget.seriesDetails(seriesId)).value;
    final next = nextUpFor(
      series,
      ref.read(downloadsProvider).entries.values,
      _item,
    );
    if (next == null) {
      if (series != null) _exit();
      return;
    }
    _offer(next);
  }

  void _cancelNext() => setState(_nextUp.cancel);

  /// Enchaîne sur l'épisode suivant dans le même écran, avec les mêmes
  /// langues de pistes. `Playback.open` ferme le flux courant avant d'ouvrir
  /// le suivant : une seule connexion à la fois.
  void _playNext() {
    final next = _nextUp.next;
    if (next == null) return;
    // Programme en cours : le direct remplace cet écran, dont la fermeture
    // arrête le flux du replay.
    if (_nextUp.live case final live?) {
      _cancelNext();
      live(context);
      return;
    }
    setState(() {
      _nextUp.cancel();
      _item = next.item;
      _resumeAt = null;
    });
    _open();
  }

  Future<void> _open() async {
    setState(() {
      _opening = true;
      _error = null;
    });
    final item = _item;
    final audioLanguage = _tracks.audioLanguage;
    final subtitleLanguage = _tracks.subtitleLanguage;
    final start = _resumeAt;
    int? ticket;
    // Une ouverture remplacée (écran fermé, épisode suivant lancé) ne touche
    // plus à l'écran ni au flux : ils ne sont plus les siens.
    bool current() => mounted && ticket == _ticket;
    // Sans ticket, l'échec vient d'avant mpv (nom introuvable, redirection
    // d'un replay) : il est le nôtre.
    bool shown() => mounted && (ticket == null || current());
    try {
      final source = await _streams.openItem(
        _playback,
        item,
        local: (file) => localRequest(
          item,
          file,
          audioLanguage: audioLanguage,
          subtitleLanguage: subtitleLanguage,
          start: start,
        ),
        stream: () async {
          if (item.isReplay) _edge.requested();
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
        if (mounted) _exit();
        return;
      }
      _resumeAt = null;
      if (current()) _tracks.matchByTitle();
    } on PlaybackAbandoned {
      return;
    } on NameNotResolved catch (e) {
      if (shown()) setState(() => _error = e.message);
    } on PlaybackFailed catch (e) {
      if (!shown()) return;
      setState(() => _error = e.message);
      if (e.refused) unawaited(_explainRefusal(e.message));
    } finally {
      if (shown()) setState(() => _opening = false);
    }
  }

  /// Refus : l'abonnement est lu une fois, la phrase en plus s'il est pris et
  /// si [refusal] est toujours montré.
  Future<void> _explainRefusal(String refusal) async {
    final full = await ref.read(connectionsFullProvider)();
    if (full && mounted && _error == refusal) {
      setState(() => _error = '$refusal ${PlaybackFailed.inUse}');
    }
  }

  Future<void> _setFullscreen(bool on) async {
    setState(() => _fullscreen = on);
    await (on ? defaultEnterNativeFullscreen() : defaultExitNativeFullscreen());
  }

  void _exit() => Navigator.maybePop(context);

  /// Échap hors des contrôles : quitte d'abord le plein écran sur
  /// ordinateur (sur mobile, `_fullscreen` reste faux), comme dans les
  /// contrôles, puis le lecteur.
  void _back() => _fullscreen ? _setFullscreen(false) : _exit();

  @override
  void dispose() {
    _lifecycle.dispose();
    _session.dispose();
    _nextUp.dispose();
    _edge.dispose();
    unawaited(_completed?.cancel());
    _tracks.dispose();
    _session.save();
    final ticket = _ticket;
    final stopped = ticket == null
        ? Future<void>.value()
        : _session.stopStream(ticket);
    // Fichier fermé : une vidéo vue peut être effacée.
    unawaited(stopped.whenComplete(_downloads.playerClosed));
    if (_fullscreen) unawaited(defaultExitNativeFullscreen());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Fiche de la série gardée chargée pendant un épisode, pour connaître le
    // suivant à la fin, même lancé depuis l'accueil.
    if (_item.seriesId case final seriesId?) {
      ref.watch(widget.seriesDetails(seriesId));
    }
    final phone = ref.watch(phoneProvider);
    final (title, subtitle) = playerTitle(_item, phone: phone);
    final view = PlayerView(
      playback: _playback,
      title: title,
      subtitle: subtitle,
      fill: _fill,
      // Sur mobile, toujours en plein écran : pas de bouton.
      fullscreen: _mobile ? null : _fullscreen,
      volume: !ref.watch(televisionProvider),
      opening: _opening,
      error: _error,
      next: _nextUp.next,
      secondsLeft: _nextUp.secondsLeft,
      playNowFocus: _nextUp.focus,
      onToggleFill: () => setState(() => _fill = !_fill),
      onToggleFullscreen: () {
        if (!_mobile) _setFullscreen(!_fullscreen);
      },
      onExit: _exit,
      onBack: _back,
      onRetry: _open,
      onPlayNext: _playNext,
      onCancelNext: _cancelNext,
      length: _item.replay?.length,
      onSeek: _session.seeked,
    );
    return _mobile ? MobileFullscreen(phone: phone, child: view) : view;
  }
}
