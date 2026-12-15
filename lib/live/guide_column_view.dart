import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../focus_scroll.dart';
import 'channel.dart';
import 'guide.dart';
import 'guide_column_card.dart';
import 'guide_columns.dart';
import 'live_providers.dart';

/// Une chaîne du guide en colonnes : son en-tête, figé, puis ses programmes.
///
/// La liste est ancrée ([_anchor]) sur le programme en cours à la
/// construction : le passé est une liste à part qui grandit vers le haut,
/// donc un passé qui arrive ne déplace rien. L'ancre ne suit pas l'heure :
/// au changement de programme, seule la mise en avant avance d'une carte.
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
  static const _now = ValueKey('en cours et à venir');

  final _scroll = ScrollController();

  /// Début du programme en haut de la liste à venir ; `null` tant que le
  /// guide ne dit rien de la chaîne.
  DateTime? _anchor;
  var _cardHeight = 0.0;

  List<Programme> get _programmes => widget.programmes;

  /// Nombre de programmes au-dessus de l'ancre.
  int get _before => switch (_anchor) {
    final at? => firstEndingAfter(_programmes, at),
    null => 0,
  };

  @override
  void initState() {
    super.initState();
    widget.built[widget.channel.id] = this;
    _setAnchor();
  }

  @override
  void didUpdateWidget(GuideColumn oldWidget) {
    super.didUpdateWidget(oldWidget);
    final list = _programmes;
    // L'ancre a quitté le guide (relu un autre jour) : de nouveau l'heure
    // qu'il est, en haut.
    if (_anchor case final at? when !list.any((p) => p.start == at)) {
      _setAnchor();
      if (_scroll.hasClients) _scroll.jumpTo(0);
    }
    _anchor ?? _setAnchor();
  }

  void _setAnchor() {
    final list = _programmes;
    _anchor = list.isEmpty
        ? null
        : list[GuideColumns.currentIndex(list, ref.read(guideNowProvider)())]
              .start;
  }

  @override
  void dispose() {
    if (identical(widget.built[widget.channel.id], this)) {
      widget.built.remove(widget.channel.id);
    }
    _scroll.dispose();
    super.dispose();
  }

  /// Le haut du passé connu est à moins d'un écran : il est temps de
  /// demander la suite.
  bool get nearTop {
    if (!_scroll.hasClients) return false;
    final p = _scroll.position;
    return p.pixels + _before * _cardHeight < p.viewportDimension;
  }

  /// Montre le programme d'indice [index], tout en haut avec [top], sinon en
  /// bougeant le moins possible.
  void show(int index, {required bool top, required bool animate}) {
    if (!_scroll.hasClients) return;
    final p = _scroll.position;
    final start = (index - _before) * _cardHeight;
    final to =
        (top
                ? start
                : revealBand(
                    p.pixels,
                    p.viewportDimension,
                    start,
                    start + _cardHeight,
                  ))
            .clamp(p.minScrollExtent, p.maxScrollExtent)
            .toDouble();
    scrollTo(p, to, animate: animate);
  }

  Widget _card(Programme? programme) => GuideColumnCard(
    key: ValueKey(
      'live.columns.${widget.channel.id}.'
      '${programme == null ? 'empty' : startSeconds(programme)}',
    ),
    channel: widget.channel,
    programme: programme,
    spots: widget.spots,
  );

  @override
  Widget build(BuildContext context) {
    _cardHeight = GuideColumnCard.heightOf(context);
    final list = _programmes;
    final before = _before;
    return Column(
      children: [
        GuideColumnHeader(
          key: ValueKey('live.columns.channel.${widget.channel.id}'),
          channel: widget.channel,
          spots: widget.spots,
        ),
        Expanded(
          child: CustomScrollView(
            controller: _scroll,
            center: _now,
            slivers: [
              // Vers le haut : le premier est le plus proche de l'ancre.
              SliverFixedExtentList.builder(
                itemExtent: _cardHeight,
                itemCount: before,
                itemBuilder: (_, i) => _card(list[before - 1 - i]),
              ),
              SliverFixedExtentList.builder(
                key: _now,
                itemExtent: _cardHeight,
                itemCount: max(1, list.length - before),
                itemBuilder: (_, i) =>
                    _card(list.isEmpty ? null : list[before + i]),
              ),
            ],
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
