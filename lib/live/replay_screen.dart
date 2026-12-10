import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../catalog/category_view.dart';
import '../focus_ring.dart';
import '../focus_scroll.dart';
import '../poster_image.dart';
import '../server/status_views.dart';
import '../television.dart';
import 'channel.dart';
import 'channel_list_view.dart';
import 'guide.dart';
import 'live_providers.dart';
import 'replay_day_view.dart';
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

  /// Nœud de chaque programme, par début : le focus le suit quand une
  /// relecture ajoute des programmes en tête.
  final _programmes = <DateTime, FocusNode>{};

  /// Début du premier programme du jour affiché : il prend le focus à
  /// l'ouverture et à chaque changement de jour.
  DateTime? _first;

  FocusNode _programmeNode(DateTime start) => _programmes.putIfAbsent(
    start,
    () => FocusNode(debugLabel: 'programme $start'),
  );

  /// Nœud de chaque puce de jour : ↑ depuis la liste vise celle du jour.
  final _days = <int, FocusNode>{};

  FocusNode _dayNode(int day) =>
      _days.putIfAbsent(day, () => FocusNode(debugLabel: 'jour $day'));

  late final AppLifecycleListener _lifecycle;

  /// La page est devant : ni lecteur ni dialogue par-dessus.
  var _current = true;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: () {
        if (_current) _revisit();
      },
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final current = ModalRoute.of(context)?.isCurrent ?? true;
    if (current && !_current) _revisit();
    _current = current;
  }

  /// La page redevient visible : la liste vieillie est relue.
  void _revisit() => unawaited(
    ref.read(channelReplayProvider(widget.channel).notifier).revisit(),
  );

  @override
  void dispose() {
    _lifecycle.dispose();
    for (final node in [..._programmes.values, ..._days.values]) {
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
      final first = _programmes[_first];
      if (mounted && first?.context != null) first!.requestFocus();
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

  /// Programmes de [day] à montrer, le premier noté pour le focus.
  List<Programme> _shown(List<Programme> all, DateTime day, DateTime now) {
    final shown = replayProgrammesOfDay(
      all,
      day,
      archiveDays: widget.channel.archiveDays,
      now: now,
    );
    _first = shown.firstOrNull?.start;
    return shown;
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
              AsyncValue(:final value?) => ReplayDayList(
                channel: channel,
                programmes: _shown(value, days[day], now),
                now: now,
                node: _programmeNode,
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
