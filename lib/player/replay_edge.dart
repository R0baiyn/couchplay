import 'dart:async';

import '../library/library.dart';

/// Gain minimal avant de rouvrir au bord du direct : sans lui, chaque
/// réouverture ne servirait que les quelques secondes de son ouverture.
const replayMinGain = Duration(minutes: 1);

/// Fin du fichier d'un replay arrivée normalement (pas une coupure) : délai
/// avant de le rouvrir plus loin, ou `null` si le programme est fini.
///
/// Le replay d'un programme en cours est un instantané jusqu'à l'heure de
/// sa requête [requestedAt] (`Docs/REPLAY.md` point 6) : arrivé à sa fin,
/// on redemande la même adresse, qui sert désormais jusqu'à [now]. Au bord
/// du direct, on attend que [replayMinGain] de plus soit diffusé. Un fichier
/// demandé après la fin du programme avait tout : sa fin est celle du replay.
Duration? replayReopenDelay(
  ReplaySlot slot,
  Duration position, {
  required DateTime? requestedAt,
  required DateTime now,
}) {
  final end = slot.start.add(slot.length);
  if (requestedAt == null || !requestedAt.isBefore(end)) return null;
  final aired = now.difference(slot.start);
  final gain = (aired < slot.length ? aired : slot.length) - position;
  if (!now.isBefore(end)) return gain > Duration.zero ? Duration.zero : null;
  return gain >= replayMinGain ? Duration.zero : replayMinGain - gain;
}

/// Bord du direct d'un replay ([replayReopenDelay]) : se souvient de l'heure
/// de la dernière requête et programme la réouverture.
final class ReplayEdge {
  ReplayEdge({this._now = DateTime.now});

  final DateTime Function() _now;
  DateTime? _requestedAt;
  Timer? _reopen;

  /// À appeler quand l'adresse du replay est demandée au serveur.
  void requested() {
    _reopen?.cancel();
    _requestedAt = _now();
  }

  /// Fin normale du fichier de [slot] à [position] : programme [reopen] si
  /// le programme n'est pas fini ; vrai alors.
  bool atEnd(ReplaySlot slot, Duration position, void Function() reopen) {
    final delay = replayReopenDelay(
      slot,
      position,
      requestedAt: _requestedAt,
      now: _now(),
    );
    if (delay == null) return false;
    _reopen?.cancel();
    _reopen = Timer(delay, reopen);
    return true;
  }

  /// Annule la réouverture prévue (retour en arrière pendant l'attente) ;
  /// vrai s'il y en avait une.
  bool cancel() {
    final pending = _reopen?.isActive ?? false;
    _reopen?.cancel();
    return pending;
  }

  void dispose() => _reopen?.cancel();
}
