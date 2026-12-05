import 'dart:async';

import 'package:flutter/widgets.dart';

import '../library/library.dart';
import '../library/library_store.dart';
import 'audio_focus.dart';
import 'playback.dart';
import 'stream_holds.dart';

/// Ce que le lecteur écrit hors de l'écran : la position (toutes les 10 s, à
/// la pause et à la sortie) et l'arrêt du flux ; il tient aussi le focus
/// audio d'Android ([AudioFocus]). Les dépendances sont lues
/// par l'écran dans `initState` : `ref` n'est plus utilisable dans `dispose`,
/// et une erreur là sauterait l'arrêt du flux.
class PlayerSession {
  PlayerSession({
    required this.playback,
    required this._library,
    required this._holds,
    required this._item,
    required this._ready,
  }) {
    _playing = playback.player.stream.playing.listen((playing) {
      if (!playing) save();
    });
    _timer = Timer.periodic(_saveEvery, (_) {
      if (playback.player.state.playing) save();
    });
    _audio = AudioFocus(
      playing: playback.player.stream.playing,
      pause: playback.player.pause,
    );
  }

  static const _saveEvery = Duration(seconds: 10);

  final Playback playback;
  final LibraryNotifier _library;
  final StreamHolds _holds;
  final PlayItem Function() _item;

  /// Vrai quand ce flux est le nôtre et bien démarré.
  final bool Function() _ready;
  late final StreamSubscription<bool> _playing;
  late final Timer _timer;
  late final AudioFocus _audio;

  /// Dernière position enregistrée d'un replay, et sa clé.
  ({String key, Duration position})? _saved;

  /// Un saut a été demandé depuis : la position peut reculer exprès.
  var _seeked = false;

  /// Un saut est demandé (± 10 s, barre).
  void seeked() => _seeked = true;

  /// Enregistre où on en est, seulement sur un flux bien démarré : quitter
  /// pendant le chargement ou après un échec (position à 0) ne doit pas
  /// effacer la position enregistrée. À appeler avant tout arrêt du flux.
  ///
  /// Un replay est enregistré sur la durée de son programme (D-105), pas
  /// sur celle du fichier : le fichier d'un programme en cours
  /// s'arrête à l'heure de sa requête. Sa position ne recule pas sans saut
  /// demandé : au raccord d'un fichier, mpv peut la faire reculer d'environ
  /// 29 s (`Docs/REPLAY.md` point 6).
  void save() {
    if (!_ready()) return;
    final state = playback.player.state;
    if (state.position <= Duration.zero) return;
    final item = _item();
    var position = state.position;
    var duration = state.duration;
    if (item.replay case final slot?) {
      duration = slot.length;
      if (position > duration) position = duration;
      final saved = _saved;
      if (saved != null && saved.key == item.key && position < saved.position) {
        // ponytail: le premier recul après un saut est cru voulu, même si le
        // saut allait en avant ; viser le sens du saut s'il faut mieux.
        if (_seeked) {
          _seeked = false;
        } else {
          position = saved.position;
        }
      }
      _saved = (key: item.key, position: position);
    }
    // Écrit juste après : appelé depuis dispose, modifier la bibliothèque
    // pendant le démontage de l'écran est interdit.
    scheduleMicrotask(
      () => unawaited(
        _library.saveProgress(item, position: position, duration: duration),
      ),
    );
  }

  /// Sur mobile, passer l'app en arrière-plan arrête le flux tout de suite
  /// (l'animation de sortie ne tourne pas en arrière-plan, donc on n'attend
  /// pas la fermeture de l'écran), puis quitte le lecteur de [context], menu
  /// ouvert ou non. Sans [ticket], rien n'a été ouvert ici : le flux en
  /// cours n'est pas le nôtre.
  void leave(BuildContext context, int? ticket) {
    save();
    if (ticket != null) unawaited(stopStream(ticket));
    final route = ModalRoute.of(context);
    final navigator = Navigator.of(context);
    if (route != null && route.isActive) {
      navigator.popUntil((r) => r == route);
      navigator.pop();
    }
  }

  /// Arrête notre flux ([StreamHolds.stop]).
  Future<void> stopStream(int ticket) => _holds.stop(playback, ticket);

  void dispose() {
    _timer.cancel();
    unawaited(_playing.cancel());
    unawaited(_audio.dispose());
  }
}
