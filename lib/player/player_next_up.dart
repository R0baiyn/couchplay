import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../downloads/download.dart';
import '../downloads/offline_list.dart';
import '../library/library.dart';
import '../server/models.dart';

/// Épisode suivant proposé à la fin de celui-ci, et son compte à rebours.
/// Le nœud de focus est celui du bouton « Lancer maintenant » : créé et
/// libéré ici, avec le compte à rebours.
class NextUp {
  static const delay = 10;

  /// Proposé, ou `null` : rien n'est affiché.
  ({PlayItem item, String? image})? next;
  var secondsLeft = 0;

  /// Programme suivant en cours : son direct s'ouvre à la place de [next].
  void Function(BuildContext context)? live;
  final focus = FocusNode();
  Timer? _timer;

  /// Propose [next] (ou [live]) ; [onTick] à chaque seconde, [onElapsed] à
  /// zéro.
  void offer(
    ({PlayItem item, String? image}) next, {
    void Function(BuildContext context)? live,
    required VoidCallback onTick,
    required VoidCallback onElapsed,
  }) {
    this.next = next;
    this.live = live;
    secondsLeft = delay;
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (secondsLeft <= 1) {
        onElapsed();
      } else {
        secondsLeft--;
        onTick();
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => focus.requestFocus());
  }

  /// Arrête le compte à rebours et retire la proposition.
  void cancel() {
    _timer?.cancel();
    next = null;
    live = null;
  }

  void dispose() {
    _timer?.cancel();
    focus.dispose();
  }
}

/// Épisode à proposer après [current] : d'après la fiche [series] si elle
/// est chargée ; sinon (hors ligne, serveur en échec) le prochain épisode
/// prêt de la série dans [downloads], sans vignette ni appel au serveur.
({PlayItem item, String? image})? nextUpFor(
  SeriesDetails? series,
  Iterable<Download> downloads,
  PlayItem current,
) {
  if (series != null) return nextEpisode(series, current);
  final item = nextDownloadedEpisode(downloads, current);
  return item == null ? null : (item: item, image: null);
}

/// Programme qui suit un replay fini (D-098) : son replay [item], ou, s'il
/// est en cours, [live] qui ouvre le direct de la chaîne à la place du
/// lecteur ([item] le décrit alors dans le panneau).
typedef NextProgramme = ({
  PlayItem item,
  void Function(BuildContext context)? live,
});

/// Sans le direct : rien ne suit un replay.
NextProgramme? noNextProgramme(PlayItem _) => null;

/// Programme qui suit le replay donné, ou `null`. Le lecteur ne connaît pas
/// le direct (D-084) : la composition (`main.dart`) branche celui de `live`.
final nextProgrammeProvider = Provider<NextProgramme? Function(PlayItem item)>(
  (_) => noNextProgramme,
);
