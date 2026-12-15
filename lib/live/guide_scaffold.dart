import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../accounts/app_settings.dart';
import '../server/models.dart';
import '../television.dart';
import 'guide_columns_view.dart';

/// Écran du guide de [category] : ses boutons, et la présentation choisie
/// (`AppSettings.guideColumns`), les colonnes ou la [grid].
class GuideScaffold extends ConsumerStatefulWidget {
  const GuideScaffold({
    super.key,
    required this.category,
    required this.grid,
    required this.onGridNow,
  });

  final Category category;

  /// La grille, ou `null` : les colonnes.
  final Widget? grid;

  /// Ramène la grille à maintenant et lui donne le focus.
  final VoidCallback onGridNow;

  @override
  ConsumerState<GuideScaffold> createState() => _GuideScaffoldState();
}

class _GuideScaffoldState extends ConsumerState<GuideScaffold> {
  final _nowFocus = FocusNode();
  final _columns = GlobalKey<GuideColumnsViewState>();

  @override
  void dispose() {
    _nowFocus.dispose();
    super.dispose();
  }

  /// L'autre présentation, ouverte sur maintenant (les colonnes s'y ouvrent
  /// d'elles-mêmes).
  void _changeLayout() {
    final columns = widget.grid != null;
    ref.read(appSettingsProvider.notifier).setGuideColumns(columns);
    if (columns) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onGridNow();
    });
  }

  /// ↓ depuis les boutons : la colonne quittée, pas la plus proche.
  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    final columns = _columns.currentState;
    if (columns == null || arrowDirection(event) != TraversalDirection.down) {
      return KeyEventResult.ignored;
    }
    columns.restore();
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final grid = widget.grid;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: _onKey,
      child: Scaffold(
        key: const ValueKey('live.guide'),
        appBar: AppBar(
          title: Text('Guide · ${widget.category.name}'),
          actions: [
            _Actions(
              columns: grid == null,
              nowFocus: _nowFocus,
              onNow: () => grid == null
                  ? _columns.currentState?.goNow()
                  : widget.onGridNow(),
              onLayout: _changeLayout,
            ),
          ],
        ),
        body:
            grid ??
            GuideColumnsView(
              key: _columns,
              categoryId: widget.category.id,
              above: _nowFocus,
            ),
      ),
    );
  }
}

/// Boutons du guide : « Maintenant » (l'icône seule sur téléphone, le titre
/// garde sa place) et celui qui change de présentation, qui dit laquelle il
/// ouvre.
class _Actions extends StatelessWidget {
  const _Actions({
    required this.columns,
    required this.nowFocus,
    required this.onNow,
    required this.onLayout,
  });

  /// Présentation affichée : les colonnes, ou la grille.
  final bool columns;
  final FocusNode nowFocus;
  final VoidCallback onNow;
  final VoidCallback onLayout;

  @override
  Widget build(BuildContext context) {
    const nowKey = ValueKey('live.guide.now');
    const nowIcon = Icon(Icons.schedule);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        MediaQuery.sizeOf(context).width < railMinWidth
            ? IconButton(
                key: nowKey,
                focusNode: nowFocus,
                tooltip: 'Maintenant',
                onPressed: onNow,
                icon: nowIcon,
              )
            : TextButton.icon(
                key: nowKey,
                focusNode: nowFocus,
                onPressed: onNow,
                icon: nowIcon,
                label: const Text('Maintenant'),
              ),
        TextButton.icon(
          key: const ValueKey('live.guide.layout'),
          onPressed: onLayout,
          icon: Icon(columns ? Icons.view_timeline : Icons.view_column),
          label: Text(columns ? 'Grille' : 'Colonnes'),
        ),
      ],
    );
  }
}
