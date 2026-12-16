import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../focus_scroll.dart';
import 'channel.dart';
import 'guide.dart';
import 'guide_column_card.dart';
import 'guide_columns.dart';
import 'live_providers.dart';

/// Une chaîne du guide en colonnes : son en-tête, figé, puis ses programmes à
/// partir de celui en cours.
///
/// Le premier ([_first]) est choisi à la construction et ne suit pas
/// l'heure : au changement de programme, seule la mise en avant avance d'une
/// carte, la vue ne bouge pas.
class GuideColumn extends ConsumerStatefulWidget {
  const GuideColumn({
    super.key,
    required this.channel,
    required this.programmes,
    required this.spots,
    required this.built,
  });

  final Channel channel;
  final List<Programme> programmes;
  final ColumnSpots spots;

  /// Colonnes construites, par id de chaîne : celle-ci s'y inscrit.
  final Map<String, GuideColumnState> built;

  @override
  ConsumerState<GuideColumn> createState() => GuideColumnState();
}

class GuideColumnState extends ConsumerState<GuideColumn> {
  final _scroll = ScrollController();

  /// Indice du premier programme montré : la colonne peut être construite
  /// bien après l'ouverture du guide.
  late int _first;
  var _cardHeight = 0.0;

  int _current() => GuideColumns.currentIndex(
    widget.programmes,
    ref.read(guideNowProvider)(),
  );

  @override
  void initState() {
    super.initState();
    widget.built[widget.channel.id] = this;
    _first = _current();
  }

  /// Guide relu : les programmes finis depuis s'en vont du haut, les autres
  /// gardent leur place à l'écran. Un tout autre guide se montre d'en haut.
  @override
  void didUpdateWidget(GuideColumn old) {
    super.didUpdateWidget(old);
    if (identical(old.programmes, widget.programmes)) return;
    final before = _first;
    _first = _current();
    if (!_scroll.hasClients) return;
    final start = widget.programmes.elementAtOrNull(_first)?.start;
    final index = old.programmes.indexWhere((p) => p.start == start);
    final p = _scroll.position;
    p.correctPixels(
      index < 0 ? 0 : max(0, p.pixels - (index - before) * _cardHeight),
    );
  }

  @override
  void dispose() {
    if (identical(widget.built[widget.channel.id], this)) {
      widget.built.remove(widget.channel.id);
    }
    _scroll.dispose();
    super.dispose();
  }

  /// Montre le programme d'indice [index], tout en haut avec [top], sinon en
  /// bougeant le moins possible.
  void show(int index, {required bool top, required bool animate}) {
    if (!_scroll.hasClients) return;
    final p = _scroll.position;
    final start = (index - _first) * _cardHeight;
    final to = top
        ? start
        : revealBand(p.pixels, p.viewportDimension, start, start + _cardHeight);
    scrollTo(
      p,
      to.clamp(p.minScrollExtent, p.maxScrollExtent),
      animate: animate,
    );
  }

  @override
  Widget build(BuildContext context) {
    _cardHeight = GuideColumnCard.heightOf(context);
    final id = widget.channel.id;
    return Column(
      children: [
        GuideColumnHeader(
          key: ValueKey('live.columns.channel.$id'),
          channel: widget.channel,
          spots: widget.spots,
        ),
        Expanded(
          child: ListView.builder(
            controller: _scroll,
            padding: EdgeInsets.zero,
            itemExtent: _cardHeight,
            itemCount: max(1, widget.programmes.length - _first),
            itemBuilder: (_, i) {
              final programme = widget.programmes.elementAtOrNull(_first + i);
              return GuideColumnCard(
                key: ValueKey(
                  'live.columns.$id.'
                  '${programme == null ? 'empty' : startSeconds(programme)}',
                ),
                channel: widget.channel,
                programme: programme,
                spots: widget.spots,
              );
            },
          ),
        ),
      ],
    );
  }
}

/// Mène [position] à [to] : en glissant si [animate], sinon d'un saut.
void scrollTo(ScrollPosition position, double to, {required bool animate}) {
  if (!animate) {
    position.jumpTo(to);
  } else if (position.pixels != to) {
    position.animateTo(
      to,
      duration: focusScrollDuration,
      curve: focusScrollCurve,
    );
  }
}
