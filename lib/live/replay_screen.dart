import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../catalog/category_view.dart';
import '../catalog/player_launch.dart';
import '../focus_ring.dart';
import '../focus_scroll.dart';
import '../format.dart';
import '../library/library_store.dart';
import '../poster_image.dart';
import '../server/status_views.dart';
import '../television.dart';
import 'channel.dart';
import 'channel_list_view.dart';
import 'guide.dart';
import 'live_providers.dart';
import 'replay_providers.dart';
import 'replay_repository.dart';

/// Ouvre la page Replay de [channel] ; rend la chaîne au retour, pour lui
/// rendre le focus dans la liste.
Future<Channel?> openReplay(BuildContext context, Channel channel) async {
  await Navigator.of(context).push(
    MaterialPageRoute<void>(builder: (_) => ReplayScreen(channel: channel)),
  );
  return channel;
}

/// Programmes passés d'une chaîne à archive, jour par jour (D-098) :
/// aujourd'hui (le programme en cours en tête), hier, puis les jours d'avant
/// jusqu'à la limite de l'archive. À la télécommande, ← → changent de jour.
class ReplayScreen extends ConsumerStatefulWidget {
  const ReplayScreen({super.key, required this.channel});

  final Channel channel;

  @override
  ConsumerState<ReplayScreen> createState() => _ReplayScreenState();
}

class _ReplayScreenState extends ConsumerState<ReplayScreen> {
  var _day = 0;
  var _refreshing = false;

  /// Premier programme du jour affiché : il prend le focus à l'ouverture et
  /// à chaque changement de jour.
  final _first = FocusNode(debugLabel: 'premier programme');

  /// Nœud de chaque puce de jour : ↑ depuis la liste vise celle du jour.
  final _days = <int, FocusNode>{};

  FocusNode _dayNode(int day) =>
      _days.putIfAbsent(day, () => FocusNode(debugLabel: 'jour $day'));

  @override
  void dispose() {
    _first.dispose();
    for (final node in _days.values) {
      node.dispose();
    }
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      await ref.read(channelReplayProvider(widget.channel).notifier).refresh();
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  void _select(int day) {
    setState(() => _day = day);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _first.context != null) _first.requestFocus();
    });
  }

  /// ← → dans la liste : jour suivant (plus ancien) ou précédent.
  KeyEventResult _arrows(FocusNode _, KeyEvent event, int count) {
    final step = switch (arrowDirection(event)) {
      TraversalDirection.right => 1,
      TraversalDirection.left => -1,
      _ => 0,
    };
    if (step == 0) return KeyEventResult.ignored;
    final day = _day + step;
    if (day >= 0 && day < count) _select(day);
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final channel = widget.channel;
    final now = ref.watch(guideNowProvider)();
    final days = replayDays(now, channel.archiveDays);
    final day = _day.clamp(0, days.length - 1);
    final replay = ref.watch(channelReplayProvider(channel));
    return Scaffold(
      key: const ValueKey('live.replay'),
      appBar: AppBar(
        title: Row(
          spacing: 12,
          children: [
            SizedBox(
              width: 48,
              height: 32,
              child: PosterImage(
                url: channel.logo,
                icon: Icons.live_tv,
                fit: BoxFit.contain,
              ),
            ),
            Flexible(
              child: Text(
                channel.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const ReplayMark(),
          ],
        ),
        actions: [
          IconButton(
            key: const ValueKey('live.replay.refresh'),
            tooltip: 'Actualiser',
            icon: const Icon(Icons.refresh),
            onPressed: replay.isLoading || _refreshing ? null : _refresh,
          ),
        ],
        bottom: _refreshing ? refreshProgress : null,
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: FocusSelectedOnEntry(
              selected: _dayNode(day),
              child: Row(
                spacing: 8,
                children: [
                  for (final (i, date) in days.indexed)
                    ChoiceChip(
                      key: ValueKey('live.replay.day.$i'),
                      focusNode: _dayNode(i),
                      label: FocusRing(child: Text(replayDayLabel(date, now))),
                      selected: i == day,
                      showCheckmark: false,
                      onSelected: (_) => _select(i),
                    ),
                ],
              ),
            ),
          ),
          Expanded(
            child: switch (replay) {
              AsyncValue(:final value?) => _ReplayDay(
                channel: channel,
                programmes: replayProgrammesOfDay(
                  value,
                  days[day],
                  archiveDays: channel.archiveDays,
                  now: now,
                ),
                now: now,
                first: _first,
                onKey: (node, event) => _arrows(node, event, days.length),
              ),
              AsyncError(:final error) => ErrorView(
                key: const ValueKey('live.replay.error'),
                error: error,
                onRetry: () => ref.invalidate(channelReplayProvider(channel)),
              ),
              _ => const Align(
                alignment: Alignment.topCenter,
                child: LinearProgressIndicator(
                  key: ValueKey('live.replay.loading'),
                ),
              ),
            },
          ),
        ],
      ),
    );
  }
}

/// Programmes d'un jour, du plus récent au plus ancien.
class _ReplayDay extends StatelessWidget {
  const _ReplayDay({
    required this.channel,
    required this.programmes,
    required this.now,
    required this.first,
    required this.onKey,
  });

  final Channel channel;
  final List<Programme> programmes;
  final DateTime now;
  final FocusNode first;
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
        itemBuilder: (context, i) => _ProgrammeTile(
          key: ObjectKey(programmes[i]),
          channel: channel,
          programme: programmes[i],
          current: programmes[i].stop.isAfter(now),
          focusNode: i == 0 ? first : null,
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
    this.focusNode,
  });

  final Channel channel;
  final Programme programme;
  final bool current;
  final FocusNode? focusNode;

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
      autofocus: focusNode != null,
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
