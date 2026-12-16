import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../focus_ring.dart';
import '../format.dart';
import '../remote_keys.dart';
import 'channel.dart';
import 'guide.dart';
import 'guide_cell_view.dart';
import 'guide_columns.dart';
import 'guide_grid_view.dart';
import 'live_providers.dart';

/// Ce que les cartes et les en-têtes demandent au guide en colonnes.
final class ColumnSpots {
  ColumnSpots({required this.onFocused, required this.onOpen});

  /// Nœud de focus de chaque place construite.
  final nodes = <ColumnSpot, FocusNode>{};

  final void Function(ColumnSpot spot) onFocused;

  /// Toucher ou OK : le lecteur depuis l'en-tête (ou « Pas de programme »),
  /// sinon le détail du programme.
  final void Function(ColumnSpot spot, Channel channel, Programme? programme)
  onOpen;
}

/// Haut d'une colonne : logo et nom de la chaîne, OK ouvre le lecteur.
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
        child: GuideChannelLabel(channel: channel, archive: false),
      ),
    );
  }
}

/// Un programme d'une colonne : heure de début (et jour, hors
/// d'aujourd'hui), titre, avancement s'il est en cours ; grisé s'il a fini
/// depuis l'ouverture du guide. Sans programme : « Pas de programme ».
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
    // Sans axe des heures, plusieurs jours de guide se liraient mal : le jour
    // aussi, hors d'aujourd'hui.
    final today =
        programme == null ||
        ref.watch(
          guideClockProvider.select(
            (at) =>
                DateUtils.isSameDay(programme.start.toLocal(), at.toLocal()),
          ),
        );
    final scheme = Theme.of(context).colorScheme;
    final greyed = state != AiringState.onAir && state != AiringState.future;
    final title = scheme.onSurface.withValues(alpha: greyed ? 0.45 : 1);
    return _Spot(
      spot: spot,
      spots: spots,
      color: switch (state) {
        AiringState.onAir => scheme.primaryContainer,
        AiringState.future => scheme.surfaceContainerHigh,
        _ => scheme.surfaceContainerLow,
      },
      onTap: () => spots.onOpen(spot, channel, programme),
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
              child: Text(
                programme?.title ?? 'Pas de programme',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: title),
              ),
            ),
            if (programme != null && state == AiringState.onAir)
              _OnAirBar(programme: programme),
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
    required this.child,
  });

  final ColumnSpot spot;
  final ColumnSpots spots;
  final Color color;

  /// Toucher ou OK ; OK maintenu ou Menu : la même chose, une seule fois.
  final VoidCallback onTap;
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
        onMenu: widget.onTap,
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
