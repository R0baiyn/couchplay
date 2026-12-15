import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../focus_ring.dart';
import '../library/library.dart';
import '../library/library_store.dart';
import '../remote_keys.dart';
import 'channel.dart';
import 'guide.dart';
import 'guide_detail_dialog.dart';
import 'guide_layout.dart';
import 'live_providers.dart';
import 'replay_providers.dart';
import 'replay_repository.dart';

/// Une case de la grille : titre et heures du programme, mis en avant
/// pendant qu'il passe ; « Pas de programme » dans un trou du guide,
/// « Chargement… » quand la grille demande ce passé. Programme passé : ⟲
/// s'il s'ouvre en replay (coche s'il est vu, petite barre s'il est
/// commencé), grisé sinon (toujours focalisable). Son nœud de focus est
/// inscrit dans [nodes] tant qu'elle est construite.
class GuideCell extends ConsumerStatefulWidget {
  const GuideCell({
    super.key,
    required this.slot,
    required this.channel,
    required this.past,
    required this.vicinity,
    required this.nodes,
    required this.onOpen,
    required this.onFocused,
    this.onDetail,
  });

  /// La case [vicinity] (ligne, case) de [layout], sur [channel] : Key
  /// `live.guide.<chaîne>.<début en s>`. [onOpen] : toucher ou OK ; avec
  /// `detail`, appui long, Menu ou OK maintenu sur un programme.
  factory GuideCell.at(
    GuideLayout layout,
    Channel channel,
    (int, int) vicinity, {
    required Map<(int, int), FocusNode> nodes,
    required VoidCallback onFocused,
    required void Function({bool detail}) onOpen,
  }) {
    final slot = layout.slots(vicinity.$1)[vicinity.$2];
    return GuideCell(
      key: ValueKey(
        'live.guide.${channel.id}.${slot.start.millisecondsSinceEpoch ~/ 1000}',
      ),
      slot: slot,
      channel: channel,
      past: slot.start.isBefore(layout.recent),
      vicinity: vicinity,
      nodes: nodes,
      onFocused: onFocused,
      onOpen: onOpen,
      onDetail: slot.programme == null ? null : () => onOpen(detail: true),
    );
  }

  final GuideSlot slot;
  final Channel channel;

  /// Temps d'avant le guide récent (maintenant − 2 h) : une case vide y
  /// montre « Chargement… » pendant que la grille demande ce passé.
  final bool past;

  /// Ligne et case : où la grille la cherche pour lui donner le focus.
  final (int, int) vicinity;
  final Map<(int, int), FocusNode> nodes;
  final VoidCallback onOpen;
  final VoidCallback onFocused;

  /// Appui long, clic droit, Menu ou OK maintenu : le détail (programme en
  /// cours compris, D-107).
  final VoidCallback? onDetail;

  @override
  ConsumerState<GuideCell> createState() => _GuideCellState();
}

class _GuideCellState extends ConsumerState<GuideCell> {
  final _focus = FocusNode(debugLabel: 'case du guide');

  @override
  void initState() {
    super.initState();
    widget.nodes[widget.vicinity] = _focus;
  }

  @override
  void didUpdateWidget(GuideCell old) {
    super.didUpdateWidget(old);
    if (old.vicinity == widget.vicinity) return;
    _unregister(old.vicinity);
    widget.nodes[widget.vicinity] = _focus;
  }

  /// Une case plus récente a pu prendre la place.
  void _unregister((int, int) vicinity) {
    if (identical(widget.nodes[vicinity], _focus)) {
      widget.nodes.remove(vicinity);
    }
  }

  @override
  void dispose() {
    _unregister(widget.vicinity);
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final slot = widget.slot;
    final channel = widget.channel;
    final programme = slot.programme;
    final when = ref.watch(
      guideClockProvider.select((at) => airingState(programme, channel, at)),
    );
    final loading =
        when == AiringState.empty &&
        widget.past &&
        ref.watch(guidePastProvider.select((ids) => ids.contains(channel.id)));
    final progress = programme != null && when == AiringState.replay
        ? ref.watch(
            libraryProvider.select(
              (l) =>
                  l.progress[PlayItem.replayKey(channel.id, programme.start)],
            ),
          )
        : null;
    final watched = progress?.watched ?? false;
    final seen = watched ? 0 : progress?.position.inSeconds ?? 0;
    final scheme = Theme.of(context).colorScheme;
    TextStyle faint(double alpha) => TextStyle(
      fontSize: 12,
      color: scheme.onSurface.withValues(alpha: alpha),
    );
    final muted = faint(0.7);
    final greyed = when == AiringState.past;
    return Padding(
      padding: const EdgeInsets.all(1),
      child: Material(
        color: switch (when) {
          AiringState.empty || AiringState.past => scheme.surfaceContainerLow,
          AiringState.onAir => scheme.primaryContainer,
          _ => scheme.surfaceContainerHigh,
        },
        borderRadius: BorderRadius.circular(6),
        child: RemoteKeys(
          onTap: widget.onOpen,
          onMenu: widget.onDetail,
          child: InkWell(
            focusNode: _focus,
            borderRadius: BorderRadius.circular(6),
            onTap: widget.onOpen,
            onLongPress: widget.onDetail,
            onSecondaryTap: widget.onDetail,
            onFocusChange: (focused) {
              if (focused) widget.onFocused();
            },
            child: FocusRing(
              radius: 6,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    // Les marques dans le texte : une case coupée au bord
                    // de l'écran peut n'avoir que quelques pixels.
                    Text.rich(
                      TextSpan(
                        children: [
                          if (when == AiringState.replay)
                            programmeMark(Icons.replay, 'Replay'),
                          if (watched) programmeMark(Icons.check_circle, 'Vu'),
                          TextSpan(
                            text:
                                programme?.title ??
                                (loading ? 'Chargement…' : 'Pas de programme'),
                          ),
                        ],
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: switch (when) {
                        AiringState.empty => muted,
                        AiringState.past => TextStyle(
                          color: scheme.onSurface.withValues(alpha: 0.45),
                        ),
                        _ => null,
                      },
                    ),
                    if (programme != null)
                      Text(
                        programmeHours(programme),
                        maxLines: 1,
                        overflow: TextOverflow.clip,
                        style: greyed ? faint(0.45) : muted,
                      ),
                    if (programme != null && seen > 0)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: LinearProgressIndicator(
                          value:
                              seen /
                              programme.stop
                                  .difference(programme.start)
                                  .inSeconds,
                          minHeight: 2,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Marque devant le titre d'un programme (⟲, coche), dans la grille et dans
/// les colonnes.
WidgetSpan programmeMark(IconData icon, String label) => WidgetSpan(
  alignment: PlaceholderAlignment.middle,
  child: Padding(
    padding: const EdgeInsets.only(right: 4),
    child: Icon(icon, size: 14, semanticLabel: label),
  ),
);

/// Ce qu'est un programme du guide à une heure donnée (`empty` : aucun).
enum AiringState { empty, past, replay, onAir, future }

AiringState airingState(Programme? p, Channel channel, DateTime at) {
  if (p == null) return AiringState.empty;
  if (p.start.isAfter(at)) return AiringState.future;
  if (p.stop.isAfter(at)) return AiringState.onAir;
  return canOpenReplay(p, archiveDays: channel.archiveDays, now: at)
      ? AiringState.replay
      : AiringState.past;
}
