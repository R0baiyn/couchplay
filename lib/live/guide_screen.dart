import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../server/models.dart';
import '../television.dart';
import 'channel.dart';
import 'guide_cell_view.dart';
import 'guide_detail_dialog.dart';
import 'guide_grid_view.dart';
import 'guide_layout.dart';
import 'guide_scaffold.dart';
import 'guide_scroll.dart';
import 'live_player_screen.dart';
import 'live_providers.dart';

/// Ouvre le guide des chaînes de [category], en grille ou en [columns].
Future<void> openGuide(
  BuildContext context,
  Category category, {
  required bool columns,
}) => Navigator.of(context).push(
  MaterialPageRoute(
    builder: (_) => GuideScreen(category: category, columns: columns),
  ),
);

/// Guide d'une catégorie, en colonnes (`GuideColumnsView`) ou en grille,
/// ouvert sur « maintenant ».
///
/// Dans la grille, à la télécommande, ← → passent au programme voisin de la
/// même chaîne, ↑ ↓ à la chaîne voisine en gardant l'heure ([_anchor]) ; la
/// grille défile pour suivre. Le focus est tenu par la ligne et la case, pas par un nœud :
/// la case visée peut ne pas être construite encore.
class GuideScreen extends ConsumerStatefulWidget {
  const GuideScreen({super.key, required this.category, required this.columns});

  final Category category;

  /// Présentation à l'ouverture : les colonnes, ou la grille.
  final bool columns;

  @override
  ConsumerState<GuideScreen> createState() => _GuideScreenState();
}

class _GuideScreenState extends ConsumerState<GuideScreen> {
  /// Présentation affichée : le bouton du guide la change pour cet écran
  /// seulement (D-137).
  late var _columns = widget.columns;

  final _vertical = ScrollController();
  final _horizontal = ScrollController();

  /// Nœud de focus de chaque case construite, par (ligne, case).
  final _nodes = <(int, int), FocusNode>{};

  var _row = 0;
  var _slot = 0;

  /// Heure que ↑ ↓ gardent ; posée à l'ouverture, par « Maintenant » et par
  /// ← →, jamais par ↑ ↓ (sinon le focus glisserait de ligne en ligne).
  DateTime? _anchor;

  /// Mise en page changée pendant qu'une autre route était au premier plan :
  /// `_restore` au retour.
  var _pending = false;

  String get _categoryId => widget.category.id;
  GuideLayout get _layout => ref.read(guideLayoutProvider(_categoryId));
  DateTime _now() => ref.read(guideNowProvider)();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _goNow();
    });
  }

  /// L'autre présentation, ouverte sur maintenant (les colonnes s'y ouvrent
  /// d'elles-mêmes).
  void _changeLayout() {
    setState(() => _columns = !_columns);
    if (_columns) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _goNow();
    });
  }

  @override
  void dispose() {
    _vertical.dispose();
    _horizontal.dispose();
    super.dispose();
  }

  /// « Maintenant » (et l'ouverture) : la case en cours de la ligne tenue.
  void _goNow() {
    _anchor = null;
    _restore(force: true);
  }

  bool get _onTop => ModalRoute.of(context)?.isCurrent ?? true;

  /// Seul point d'entrée qui replace la grille après un changement : depuis
  /// la ligne et l'heure tenues seulement, jamais depuis un ancien décalage
  /// en pixels (l'axe a pu repartir d'une autre heure). L'heure tenue sortie
  /// de l'axe (ou aucune) devient maintenant ; la case qui la couvre est mise
  /// au milieu de l'écran et prend le focus à l'image suivante, si le focus
  /// était dans la grille ou perdu, ou si [force].
  void _restore({bool force = false}) {
    final layout = _layout;
    if (layout.rowCount == 0 || !_horizontal.hasClients) return;
    _pending = false;
    final anchor = switch (_anchor) {
      final at? when layout.shows(at) => at,
      _ => _now(),
    };
    _anchor = anchor;
    final row = _row.clamp(0, layout.rowCount - 1);
    final slot = layout.slotAt(row, anchor);
    final x = layout
        .x(anchor)
        .clamp(layout.left(row, slot), layout.right(row, slot));
    _moveTo(
      row,
      slot,
      horizontal: x - _horizontal.position.viewportDimension / 2,
      animate: false,
      focus: force || _focusInGrid,
    );
  }

  /// Le focus est dans la grille, ou perdu (sa case a disparu).
  bool get _focusInGrid {
    final focused = FocusManager.instance.primaryFocus;
    return focused == null ||
        focused is FocusScopeNode ||
        focused.context == null ||
        _nodes.containsValue(focused);
  }

  /// Programmes passés arrivés (axe inchangé) : la vue ne bouge pas, la
  /// case de l'heure tenue reprend le focus s'il était dans la grille (ou
  /// si [force]).
  void _relink({bool force = false}) {
    final layout = _layout;
    if (layout.rowCount == 0 || _row >= layout.rowCount) return;
    _slot = layout.slotAt(_row, _anchor ?? _now());
    if (_onTop && (force || _focusInGrid)) {
      _nodes[(_row, _slot)]?.requestFocus();
    }
  }

  /// Nouvelle mise en page : les mêmes bornes, des programmes passés en
  /// plus (`_relink`) ; sinon (guide relu, chaînes changées) la grille est
  /// replacée à l'image suivante, ou au retour si une route la couvre.
  void _layoutChanged(GuideLayout? before, GuideLayout after) {
    if (before != null &&
        (before.from, before.to, before.rowCount) ==
            (after.from, after.to, after.rowCount)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _relink();
      });
      return;
    }
    _pending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _pending && _onTop) _restore();
    });
  }

  /// Focus sur la case [slot] de [row], la grille défilée pour la montrer
  /// (ou décalée de [horizontal]).
  void _moveTo(
    int row,
    int slot, {
    double? horizontal,
    bool keepAnchor = true,
    bool animate = true,
    bool focus = true,
  }) {
    final layout = _layout;
    final h = _horizontal.position;
    final v = _vertical.position;
    final (dx, dy) = guideOffsets(layout, h, v, row, slot, at: horizontal);
    if (!keepAnchor) _anchor = layout.anchorOf(row, slot, dx);
    _row = row;
    _slot = slot;
    scrollGuide(
      (h, dx),
      (v, dy),
      node: _nodes[(row, slot)],
      focus: focus,
      animate: animate,
      focusWhenBuilt: () {
        if (mounted) _nodes[(_row, _slot)]?.requestFocus();
      },
    );
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    final direction = arrowDirection(event);
    if (direction == null) return KeyEventResult.ignored;
    if (!(_nodes[(_row, _slot)]?.hasPrimaryFocus ?? false)) {
      return KeyEventResult.ignored;
    }
    final layout = _layout;
    // Au bord, la touche passe : ↑ sur la 1re chaîne va aux boutons.
    switch (direction) {
      case TraversalDirection.left || TraversalDirection.right:
        final step = direction == TraversalDirection.left ? -1 : 1;
        final slot = layout.neighbour(_row, _slot, step);
        if (slot == null) return KeyEventResult.ignored;
        _moveTo(_row, slot, keepAnchor: false);
      case TraversalDirection.up || TraversalDirection.down:
        final step = direction == TraversalDirection.up ? -1 : 1;
        final row = layout.neighbourRow(_row, step);
        if (row == null) return KeyEventResult.ignored;
        _moveTo(row, layout.slotAt(row, _anchor ?? _now()));
    }
    return KeyEventResult.handled;
  }

  /// Toucher ou OK : la chaîne si le programme passe (ou rien d'annoncé),
  /// sinon son détail ; avec [detail] (appui long), le détail toujours.
  Future<void> _open(
    int row,
    int slot,
    List<Channel> channels, {
    bool detail = false,
  }) async {
    final layout = _layout;
    if (row >= channels.length || slot >= layout.slots(row).length) return;
    _row = row;
    _slot = slot;
    final channel = channels[row];
    final s = layout.slots(row)[slot];
    final programme = s.programme;
    final now = _now();
    if (programme != null && (detail || !s.playsAt(now))) {
      final live = await openProgramme(context, ref, channel, programme, now);
      if (!mounted) return;
      if (!live) {
        // La grille telle quelle, sauf si le guide a changé entre-temps. Le
        // focus est peut-être encore dans le détail qui se ferme, ou perdu
        // avec sa case : on le reprend (la grille l'avait avant).
        _pending ? _restore(force: true) : _relink(force: true);
        return;
      }
    }
    final last = await openLivePlayer(context, ref, channel, channels);
    if (!mounted) return;
    // Retour du lecteur : la dernière chaîne regardée, à l'heure qu'il est,
    // cherchée dans la liste d'à présent (les récentes se réordonnent).
    final shown = ref.read(liveChannelsProvider(_categoryId)).value;
    final index = last == null
        ? -1
        : shown?.indexWhere((c) => c.id == last.id) ?? -1;
    if (index >= 0) _row = index;
    _goNow();
  }

  @override
  Widget build(BuildContext context) => GuideScaffold(
    category: widget.category,
    onGridNow: _goNow,
    onLayout: _changeLayout,
    grid: _columns ? null : _grid(),
  );

  Widget _grid() {
    ref.listen(guideLayoutProvider(_categoryId), _layoutChanged);
    final layout = ref.watch(guideLayoutProvider(_categoryId));
    final channels =
        ref.watch(liveChannelsProvider(_categoryId)).value ?? const <Channel>[];
    return LayoutBuilder(
      builder: (context, constraints) => Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: _onKey,
        child: GuideGrid(
          layout: layout,
          channels: channels,
          vertical: _vertical,
          horizontal: _horizontal,
          compact: constraints.maxWidth < railMinWidth,
          cell: (row, slot) => GuideCell.at(
            layout,
            channels[row],
            (row, slot),
            nodes: _nodes,
            onFocused: () {
              if ((row, slot) == (_row, _slot)) return;
              // Focus venu d'ailleurs (toucher, Tab) : son heure.
              _row = row;
              _slot = slot;
              _anchor = layout.anchorOf(row, slot, _horizontal.offset);
            },
            onOpen: ({detail = false}) =>
                _open(row, slot, channels, detail: detail),
          ),
        ),
      ),
    );
  }
}
