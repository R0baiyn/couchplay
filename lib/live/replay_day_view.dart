import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../catalog/player_launch.dart';
import '../focus_ring.dart';
import '../format.dart';
import '../library/library_store.dart';
import 'channel.dart';
import 'guide.dart';
import 'replay_repository.dart';

/// Programmes d'un jour, du plus récent au plus ancien.
class ReplayDayList extends StatelessWidget {
  const ReplayDayList({
    super.key,
    required this.channel,
    required this.programmes,
    required this.now,
    required this.node,
    required this.onKey,
  });

  final Channel channel;
  final List<Programme> programmes;
  final DateTime now;
  final FocusNode Function(DateTime start) node;
  final FocusOnKeyEventCallback onKey;

  @override
  Widget build(BuildContext context) {
    if (programmes.isEmpty) {
      return const Center(
        child: Text(
          'Pas de programme ce jour-là.',
          key: ValueKey('live.replay.empty'),
        ),
      );
    }
    // Voit passer les flèches de la liste, sans être un arrêt.
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: onKey,
      child: ListView.builder(
        itemCount: programmes.length,
        findChildIndexCallback: (key) {
          final start = (key as ValueKey<DateTime>).value;
          final i = programmes.indexWhere((p) => p.start == start);
          return i < 0 ? null : i;
        },
        itemBuilder: (context, i) => _ProgrammeTile(
          key: ValueKey(programmes[i].start),
          channel: channel,
          programme: programmes[i],
          current: programmes[i].stop.isAfter(now),
          focusNode: node(programmes[i].start),
          first: i == 0,
        ),
      ),
    );
  }
}

/// Heure, titre, durée et résumé d'un programme ; « Reprendre au début »
/// s'il est en cours ; « N min vues » ou la coche « vu ». Toucher, clic ou
/// OK : le lecteur, qui propose de reprendre un replay commencé.
class _ProgrammeTile extends ConsumerWidget {
  const _ProgrammeTile({
    super.key,
    required this.channel,
    required this.programme,
    required this.current,
    required this.focusNode,
    required this.first,
  });

  final Channel channel;
  final Programme programme;
  final bool current;
  final FocusNode focusNode;

  /// En tête de la liste : il prend le focus quand rien ne l'a.
  final bool first;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final item = replayItem(channel, programme);
    final progress = ref.watch(
      libraryProvider.select((l) => l.progress[item.key]),
    );
    final watched = progress?.watched ?? false;
    final seen = watched ? 0 : (progress?.position.inMinutes ?? 0);
    return ListTile(
      key: ValueKey(
        'live.replay.programme.'
        '${programme.start.millisecondsSinceEpoch ~/ 1000}',
      ),
      focusNode: focusNode,
      autofocus: first,
      leading: Text(formatClock(programme.start)),
      title: FocusRing(
        child: Text(
          programme.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      // Une seule ligne, coupée au bout : marques, durée, résumé.
      subtitle: Text(
        [
          if (current) 'Reprendre au début',
          if (seen > 0) '$seen min vues',
          formatRuntime(programme.stop.difference(programme.start)),
          ?programme.description,
        ].join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: watched
          ? const Icon(Icons.check_circle, semanticLabel: 'Vu')
          : null,
      onTap: () => openPlayer(context, ref, item),
    );
  }
}
