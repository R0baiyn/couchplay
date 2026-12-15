import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../focus_ring.dart';
import '../format.dart';
import '../library/library.dart';
import '../library/library_store.dart';
import '../remote_keys.dart';
import 'channel.dart';
import 'guide.dart';
import 'guide_cell_view.dart';
import 'guide_columns.dart';
import 'guide_grid_view.dart';
import 'live_providers.dart';
import 'replay_providers.dart';

/// Ce que les cartes et les en-têtes demandent au guide en colonnes.
final class ColumnSpots {
  ColumnSpots({
    required this.onFocused,
    required this.onOpen,
    required this.toHeader,
  });

  /// Nœud de focus de chaque place construite.
  final nodes = <ColumnSpot, FocusNode>{};

  final void Function(ColumnSpot spot) onFocused;

  /// Toucher ou OK : le lecteur depuis l'en-tête (ou « Pas de programme »),
  /// sinon le détail du programme.
  final void Function(ColumnSpot spot, Channel channel, Programme? programme)
  onOpen;

  /// OK maintenu ou Menu sur une carte : l'en-tête de sa chaîne.
  final void Function(Channel channel) toHeader;
}

/// Haut d'une colonne : logo et nom de la chaîne, OK ouvre le lecteur. OK
/// maintenu n'y fait rien : il peut finir là en venant d'une carte.
class GuideColumnHeader extends StatelessWidget {
  const GuideColumnHeader({
    super.key,
    required this.channel,
    required this.spots,
  });

  final Channel channel;
  final ColumnSpots spots;

  static const height = 64.0;

  @override
  Widget build(BuildContext context) {
    final spot = headerSpot(channel);
    return SizedBox(
      height: height,
      child: _Spot(
        spot: spot,
        spots: spots,
        color: Theme.of(context).colorScheme.surfaceContainer,
        onTap: () => spots.onOpen(spot, channel, null),
        onHold: () {},
        child: GuideChannelLabel(channel: channel),
      ),
    );
  }
}

/// Un programme d'une colonne : heure de début (et jour, hors
/// d'aujourd'hui), titre, avancement s'il est
/// en cours, mêmes marques que la grille (⟲, coche, petite barre d'un replay
/// commencé, grisé sans replay). Sans programme : « Pas de programme ».
/// Toutes les cartes ont la même taille ([heightOf]).
class GuideColumnCard extends ConsumerWidget {
  const GuideColumnCard({
    super.key,
    required this.channel,
    required this.programme,
    required this.spots,
  });

  final Channel channel;
  final Programme? programme;
  final ColumnSpots spots;

  /// L'heure, deux lignes de titre et une barre, à la taille de texte de
  /// l'appareil.
  static double heightOf(BuildContext context) =>
      30 + MediaQuery.textScalerOf(context).scale(14) / 14 * 62;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final programme = this.programme;
    final spot = programmeSpot(channel, programme);
    final state = ref.watch(
      guideClockProvider.select((at) => airingState(programme, channel, at)),
    );
    // Sans axe des heures, une archive de plusieurs jours se lirait mal : le
    // jour aussi, hors d'aujourd'hui.
    final today =
        programme == null ||
        ref.watch(
          guideClockProvider.select(
            (at) =>
                DateUtils.isSameDay(programme.start.toLocal(), at.toLocal()),
          ),
        );
    final loading =
        programme == null &&
        ref.watch(guidePastProvider.select((ids) => ids.contains(channel.id)));
    final progress = programme != null && state == AiringState.replay
        ? ref.watch(
            libraryProvider.select(
              (l) =>
                  l.progress[PlayItem.replayKey(channel.id, programme.start)],
            ),
          )
        : null;
    final watched = progress?.watched ?? false;
    final seen = watched || programme == null
        ? 0.0
        : (progress?.position.inSeconds ?? 0) /
              programme.stop.difference(programme.start).inSeconds;
    final scheme = Theme.of(context).colorScheme;
    final greyed = state == AiringState.past || state == AiringState.empty;
    final title = scheme.onSurface.withValues(alpha: greyed ? 0.45 : 1);
    return _Spot(
      spot: spot,
      spots: spots,
      color: switch (state) {
        AiringState.empty || AiringState.past => scheme.surfaceContainerLow,
        AiringState.onAir => scheme.primaryContainer,
        _ => scheme.surfaceContainerHigh,
      },
      onTap: () => spots.onOpen(spot, channel, programme),
      onHold: () => spots.toHeader(channel),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (programme != null)
              Text(
                today
                    ? formatClock(programme.start)
                    : '${formatClock(programme.start)} · '
                          '${formatDay(programme.start)}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: greyed
                      ? title
                      : scheme.onSurface.withValues(alpha: 0.7),
                ),
              ),
            Expanded(
              child: Text.rich(
                TextSpan(
                  children: [
                    if (state == AiringState.replay)
                      programmeMark(Icons.replay, 'Replay'),
                    if (watched) programmeMark(Icons.check_circle, 'Vu'),
                    TextSpan(
                      text:
                          programme?.title ??
                          (loading ? 'Chargement…' : 'Pas de programme'),
                    ),
                  ],
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: title),
              ),
            ),
            if (programme != null && state == AiringState.onAir)
              _OnAirBar(programme: programme)
            else if (seen > 0)
              LinearProgressIndicator(value: seen, minHeight: 2),
          ],
        ),
      ),
    );
  }
}

/// Avancement du programme en cours : seul à suivre l'horloge du guide
/// chaque minute.
class _OnAirBar extends ConsumerWidget {
  const _OnAirBar({required this.programme});

  final Programme programme;

  @override
  Widget build(BuildContext context, WidgetRef ref) => LinearProgressIndicator(
    key: const ValueKey('live.columns.progress'),
    value: ref.watch(guideClockProvider.select(programme.progress)),
    minHeight: 3,
    borderRadius: BorderRadius.circular(2),
  );
}

/// Place focalisable d'une colonne, inscrite dans [ColumnSpots.nodes] tant
/// qu'elle est construite.
class _Spot extends StatefulWidget {
  const _Spot({
    required this.spot,
    required this.spots,
    required this.color,
    required this.onTap,
    required this.onHold,
    required this.child,
  });

  final ColumnSpot spot;
  final ColumnSpots spots;
  final Color color;
  final VoidCallback onTap;
  final VoidCallback onHold;
  final Widget child;

  @override
  State<_Spot> createState() => _SpotState();
}

class _SpotState extends State<_Spot> {
  final _focus = FocusNode(debugLabel: 'place du guide en colonnes');

  @override
  void initState() {
    super.initState();
    widget.spots.nodes[widget.spot] = _focus;
  }

  @override
  void didUpdateWidget(_Spot old) {
    super.didUpdateWidget(old);
    if (old.spot == widget.spot) return;
    _unregister(old.spot);
    widget.spots.nodes[widget.spot] = _focus;
  }

  /// Une place plus récente a pu prendre la sienne.
  void _unregister(ColumnSpot spot) {
    if (identical(widget.spots.nodes[spot], _focus)) {
      widget.spots.nodes.remove(spot);
    }
  }

  @override
  void dispose() {
    _unregister(widget.spot);
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(2),
    child: Material(
      color: widget.color,
      borderRadius: BorderRadius.circular(6),
      child: RemoteKeys(
        onTap: widget.onTap,
        onMenu: widget.onHold,
        child: InkWell(
          focusNode: _focus,
          borderRadius: BorderRadius.circular(6),
          onTap: widget.onTap,
          onFocusChange: (focused) {
            if (focused) widget.spots.onFocused(widget.spot);
          },
          child: FocusRing(radius: 6, child: widget.child),
        ),
      ),
    ),
  );
}
