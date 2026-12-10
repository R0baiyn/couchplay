import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../downloads/downloads.dart';
import '../library/library.dart';
import '../server/models.dart';
import 'playback.dart';
import 'player_next_up.dart';
import 'player_request.dart';
import 'player_session.dart';
import 'replay_edge.dart';

/// Ce que le lecteur regarde, la fin de son fichier et l'enchaînement :
/// coupure, replay rouvert au bord du direct, épisode ou programme suivant.
/// L'écran fournit le lecteur, la session, l'ouverture et la fermeture, et
/// libère [nextUp] et [edge].
mixin PlayerEnding<W extends ConsumerStatefulWidget> on ConsumerState<W> {
  Playback get playback;
  PlayerSession get session;
  FutureProvider<SeriesDetails> Function(String seriesId) get seriesDetails;
  Future<void> open();
  void close();

  /// Ce qu'on regarde : change quand l'épisode suivant s'enchaîne.
  late PlayItem item;
  var opening = true;
  String? error;

  /// Position où reprendre après une coupure.
  Duration? resumeAt;
  final nextUp = NextUp();
  final edge = ReplayEdge();

  /// Fin du fichier bien avant la fin du film : le serveur a coupé (autre
  /// appareil, réseau). On le dit au lieu de laisser une image figée. Fin
  /// normale d'un replay d'un programme en cours : la suite se rouvre
  /// ([ReplayEdge]).
  void onCompleted(bool completed) {
    final state = playback.player.state;
    final cutShort = endedEarly(state.position, state.duration);
    if (!mounted) return;
    // Retour en arrière pendant le compte à rebours : on regarde encore.
    if (!completed) {
      if (nextUp.next != null) cancelNext();
      if (edge.cancel()) setState(() => opening = false);
      return;
    }
    if (opening) return;
    session.save();
    if (cutShort) {
      resumeAt = state.position;
      setState(
        () => error =
            'La lecture s\'est interrompue : le serveur a coupé la connexion.',
      );
    } else if (item.replay case final slot?
        when edge.atEnd(slot, state.position, () {
          resumeAt = state.position;
          open();
        })) {
      setState(() => opening = true);
    } else if (item.seriesId case final seriesId? when nextUp.next == null) {
      _offerNext(seriesId);
    } else if (item.isReplay && nextUp.next == null) {
      // Programme suivant de la chaîne, comme un épisode (D-098) ; sans lui,
      // le lecteur reste sur la fin.
      final next = ref.read(nextProgrammeProvider)(item);
      if (next != null) _offer((item: next.item, image: null), live: next.live);
    }
  }

  void _offer(
    ({PlayItem item, String? image}) next, {
    void Function(BuildContext context)? live,
  }) => setState(
    () => nextUp.offer(
      next,
      live: live,
      onTick: () => setState(() {}),
      onElapsed: playNext,
    ),
  );

  /// Fin d'un épisode : propose le suivant, lancé seul après 10 s. Au
  /// dernier de la série, le lecteur se ferme. Sans fiche de la série (hors
  /// ligne), le suivant vient des téléchargements ; s'il n'y en a pas, le
  /// lecteur reste simplement sur la fin.
  void _offerNext(String seriesId) {
    final series = ref.read(seriesDetails(seriesId)).value;
    final next = nextUpFor(
      series,
      ref.read(downloadsProvider).entries.values,
      item,
    );
    if (next == null) {
      if (series != null) close();
      return;
    }
    _offer(next);
  }

  void cancelNext() => setState(nextUp.cancel);

  /// Enchaîne sur l'épisode suivant dans le même écran, avec les mêmes
  /// langues de pistes. `Playback.open` ferme le flux courant avant d'ouvrir
  /// le suivant : une seule connexion à la fois.
  void playNext() {
    final next = nextUp.next;
    if (next == null) return;
    // Programme en cours : le direct remplace cet écran, dont la fermeture
    // arrête le flux du replay.
    if (nextUp.live case final live?) {
      cancelNext();
      live(context);
      return;
    }
    setState(() {
      nextUp.cancel();
      item = next.item;
      resumeAt = null;
    });
    open();
  }
}
