import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'channel.dart';
import 'guide.dart';
import 'live_providers.dart';

/// Place dans le guide en colonnes : l'en-tête d'une chaîne, ou un de ses
/// programmes par son début ([start], en secondes UTC ; `null` : la carte
/// « Pas de programme »). Ni nœud ni indice : la carte peut ne pas être
/// construite, et un guide relu décale les indices.
typedef ColumnSpot = ({String channel, bool header, int? start});

ColumnSpot headerSpot(Channel channel) =>
    (channel: channel.id, header: true, start: null);

ColumnSpot programmeSpot(Channel channel, Programme? programme) => (
  channel: channel.id,
  header: false,
  start: programme == null ? null : startSeconds(programme),
);

int startSeconds(Programme p) => p.start.millisecondsSinceEpoch ~/ 1000;

/// Colonnes du guide : une par chaîne, du programme en cours au plus
/// lointain, sans passé (D-137). Calculs purs, les widgets ne font que poser
/// les cartes.
final class GuideColumns {
  GuideColumns(this.channels, {required this.guide, required this.now});

  final List<Channel> channels;
  final Guide guide;

  /// Heure du calcul : elle ne suit pas l'horloge, les programmes finis
  /// depuis restent en tête des listes.
  final DateTime now;

  final _programmes = <int, List<Programme>>{};

  /// Programmes de la colonne [column] : celui en cours à [now], ou le
  /// prochain, et les suivants. Vide : tout est fini, ou le guide ne dit rien
  /// de la chaîne. Calculés à la première demande.
  List<Programme> programmes(int column) =>
      _programmes[column] ??= _build(channels[column]);

  List<Programme> _build(Channel channel) {
    final all = guide.programmes[channel.epgChannelId] ?? const <Programme>[];
    return all.sublist(firstEndingAfter(all, now));
  }

  /// Programme de la colonne [column] en cours à [at], sinon le prochain,
  /// sinon le dernier ; `null` sans programme.
  Programme? current(int column, DateTime at) {
    final list = programmes(column);
    return list.isEmpty ? null : list[currentIndex(list, at)];
  }

  static int currentIndex(List<Programme> list, DateTime at) {
    final i = firstEndingAfter(list, at);
    return i == list.length && i > 0 ? i - 1 : i;
  }

  /// Où est [held] à présent : la même place si elle existe toujours et que
  /// son programme n'est pas fini à [at], sinon le programme en cours de sa
  /// chaîne, ou de celle qui a pris son rang [column]. `null` sans aucune
  /// chaîne.
  ({int column, ColumnSpot spot})? locate(
    ColumnSpot? held,
    int column,
    DateTime at,
  ) {
    if (channels.isEmpty) return null;
    final found = channels.indexWhere((c) => c.id == held?.channel);
    final i = found < 0 ? column.clamp(0, channels.length - 1) : found;
    if (found >= 0) {
      final index = indexOf(i, held!.start);
      if (held.header ||
          (index != null && index >= currentIndex(programmes(i), at))) {
        return (column: i, spot: held);
      }
    }
    return (column: i, spot: programmeSpot(channels[i], current(i, at)));
  }

  /// Indice dans [programmes] de celui qui commence à [start], ou `null`.
  int? indexOf(int column, int? start) {
    final i = programmes(column).indexWhere((p) => startSeconds(p) == start);
    return i < 0 ? null : i;
  }
}

/// Décalage qui montre en entier la bande de [start] à [end] dans une
/// fenêtre de [extent] décalée de [offset] ; inchangé si elle s'y voit déjà.
double revealBand(double offset, double extent, double start, double end) {
  if (start < offset) return start;
  if (end > offset + extent) return end - extent;
  return offset;
}

/// Décalage horizontal quand la vue et ses colonnes changent de taille : la
/// colonne [held] reste en vue si elle y était, sinon la première visible le
/// reste.
double resizedOffset(
  double offset, {
  required ({double extent, double width}) from,
  required ({double extent, double width}) to,
  required int held,
  required int columns,
}) {
  final before = held * from.width;
  final inView = before + from.width > offset && before < offset + from.extent;
  final first = offset / from.width * to.width;
  final left = held * to.width;
  return (inView ? revealBand(first, to.extent, left, left + to.width) : first)
      .clamp(0.0, max(0.0, columns * to.width - to.extent));
}

/// Colonnes des chaînes d'une catégorie ; refaites quand le guide ou les
/// chaînes changent, pas à chaque minute.
final guideColumnsProvider = Provider.autoDispose.family<GuideColumns, String>(
  (ref, categoryId) => GuideColumns(
    ref.watch(liveChannelsProvider(categoryId)).value ?? const [],
    guide: ref.watch(guideProvider).value?.value ?? Guide.empty,
    now: ref.read(guideNowProvider)(),
  ),
);
