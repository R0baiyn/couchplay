import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../catalog/category_view.dart';
import '../server/models.dart';
import '../server/status_views.dart';
import '../television.dart';
import 'channel.dart';
import 'channel_list_view.dart';
import 'guide_screen.dart';
import 'live_player_screen.dart';
import 'live_providers.dart';
import 'replay_screen.dart';

/// Onglet TV : catégories de chaînes visibles, puis les chaînes de celle
/// choisie. Catégories en panneau latéral sur grand écran et sur télévision,
/// sinon un bouton dans un en-tête repliable.
class LiveScreen extends ConsumerStatefulWidget {
  const LiveScreen({super.key, this.headerActions});

  /// Boutons de fin d'en-tête posés par la coquille.
  final Widget? headerActions;

  @override
  ConsumerState<LiveScreen> createState() => _LiveScreenState();
}

class _LiveScreenState extends ConsumerState<LiveScreen> {
  static const _title = 'TV';

  String? _selectedId;
  var _refreshing = false;

  /// Dernière chaîne affichée par le lecteur : elle reprend le focus.
  String? _watched;

  /// Catégorie choisie dans le panneau du bas : sa 1re chaîne prend le focus.
  var _focusFirst = false;

  /// Entrées du panneau à la construction précédente : celle qui remplace
  /// « Favorites » ou « Récentes » disparue s'y calcule.
  var _shown = const <Category>[];

  /// Panneau et chaînes (grand écran) : il sait si le focus est dans l'onglet.
  final _area = FocusNode(debugLabel: 'onglet TV');

  /// Nœuds de focus des entrées du panneau, par id.
  final _categoryNodes = <String, FocusNode>{};

  FocusNode _categoryNode(String id) =>
      _categoryNodes.putIfAbsent(id, () => FocusNode(debugLabel: 'entrée $id'));

  @override
  void dispose() {
    _area.dispose();
    for (final node in _categoryNodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  /// Dernière favorite ou récente retirée depuis sa liste : la rangée qui
  /// avait le focus disparaît avec l'entrée. Le focus va à l'entrée qui prend
  /// sa place, si le focus vient d'être perdu ou reste dans l'onglet (pas
  /// depuis un autre onglet ni depuis le lecteur).
  void _replaceVanished(List<Category> visible) {
    final id = _selectedId;
    if (id != favoritesCategory.id && id != recentCategory.id) return;
    final next = replacementCategory(_shown, visible, id!);
    if (next == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (FocusManager.instance.primaryFocus == null || _area.hasFocus) {
        _categoryNodes[next.id]?.requestFocus();
      }
    });
  }

  /// Catégorie choisie ; « Guide » ouvre la grille de celle affichée, sans
  /// la changer (au retour, le focus revient sur l'entrée).
  void _select(String id, Category current) {
    if (id == guideCategory.id) {
      openGuide(context, current);
    } else {
      _focusFirst = false;
      setState(() => _selectedId = id);
    }
  }

  /// Icône des entrées qui ne sont pas des catégories du serveur.
  static Widget? _categoryIcon(String id) =>
      id == guideCategory.id ? const Icon(Icons.view_timeline) : null;

  /// Chaîne choisie (toucher, clic ou OK) : le lecteur, zapping dans la
  /// liste affichée ; dans « Replay », la page de ses programmes passés.
  Future<void> _open(Channel channel, List<Channel> channels) async {
    // Remis à zéro : la même chaîne au retour suivant reprend aussi le focus.
    setState(() => _watched = null);
    final last = _selectedId == replayCategory.id
        ? await openReplay(context, channel)
        : await openLivePlayer(context, ref, channel, channels);
    if (last != null && mounted) setState(() => _watched = last.id);
  }

  Future<void> _refresh() async {
    // Tirer la liste pendant un rechargement ne le relance pas.
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      await ref.read(liveCatalogProvider.notifier).refresh();
      // Le guide (plusieurs Mo) suit sans retenir la liste : ses programmes
      // apparaissent quand il est lu.
      unawaited(ref.read(guideProvider.notifier).refresh());
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  /// Flutter garde l'historique des flèches par groupe de focus : passé des
  /// chaînes aux catégories, ← rejouerait un ancien → au lieu de rejoindre le
  /// rail, et → ramènerait sur une ancienne chaîne. Oublié avant chaque ← →.
  static KeyEventResult _forgetArrows(FocusNode _, KeyEvent event) {
    final direction = arrowDirection(event);
    final focused = FocusManager.instance.primaryFocus;
    if (focused != null &&
        (direction == TraversalDirection.left ||
            direction == TraversalDirection.right)) {
      FocusTraversalGroup.maybeOfNode(focused)
          ?.invalidateScopeData(focused.nearestScope!);
    }
    return KeyEventResult.ignored;
  }

  Future<void> _pickCategory(
    List<Category> categories,
    Category current,
  ) async {
    final id = await pickCategory(
      context,
      categories: categories,
      selectedId: current.id,
      tileKey: (id) => ValueKey('live.categorySheetTile.$id'),
      leading: _categoryIcon,
    );
    if (id != null && id != current.id && mounted) {
      _select(id, current);
      _focusFirst = true;
    }
  }

  @override
  Widget build(BuildContext context) {
    final catalog = ref.watch(liveCatalogProvider);
    final television = ref.watch(televisionProvider);
    final scheme = Theme.of(context).colorScheme;
    final visible =
        ref.watch(liveTabCategoriesProvider).value ?? const <Category>[];
    // Après un changement de compte ou de filtre, l'ancienne sélection peut
    // avoir disparu : la première catégorie visible la remplace. Jamais
    // « Replay » : à l'arrivée, une chaîne touchée ouvre le direct. Jamais
    // « Guide », qui n'est pas une catégorie.
    _replaceVanished(visible);
    if (visible.isNotEmpty) _shown = visible;
    final choices = visible.where((c) => c.id != guideCategory.id);
    final selected =
        choices.where((c) => c.id == _selectedId).firstOrNull ??
        choices.where((c) => c.id != replayCategory.id).firstOrNull ??
        choices.firstOrNull;
    // Gardée : la première favorite ou la première chaîne regardée ajoute
    // une entrée en tête, sans changer la liste affichée.
    _selectedId = selected?.id ?? _selectedId;
    final actions = [
      // Avec son texte : l'icône seule n'était pas claire (D-098).
      TextButton.icon(
        key: const ValueKey('live.guide.open'),
        style: TextButton.styleFrom(
          backgroundColor: scheme.secondaryContainer,
          foregroundColor: scheme.onSecondaryContainer,
        ),
        icon: const Icon(Icons.view_timeline),
        label: const Text('Guide TV'),
        onPressed: selected == null ? null : () => openGuide(context, selected),
      ),
      IconButton(
        key: const ValueKey('live.refresh'),
        tooltip: 'Actualiser',
        icon: const Icon(Icons.refresh),
        onPressed: catalog.isLoading || _refreshing ? null : _refresh,
      ),
      ?widget.headerActions,
    ];

    // Barre fixe, quand il n'y a pas de liste sous laquelle replier l'en-tête
    // (chargement, erreur, grand écran).
    Widget plain(Widget body) => Scaffold(
      appBar: AppBar(
        title: const Text(_title),
        actions: actions,
        bottom: _refreshing ? refreshProgress : null,
      ),
      body: body,
    );

    Widget list(Category category, {Widget? header}) => ChannelList(
      // Une autre catégorie repart en haut.
      key: ValueKey(category.id),
      categoryId: category.id,
      onOpen: _open,
      onRefresh: _refresh,
      focusId: _watched,
      focusFirst: _focusFirst,
      header: header,
    );

    return switch (catalog) {
      AsyncValue(isLoading: true) => plain(
        const Center(child: CircularProgressIndicator()),
      ),
      AsyncError(:final error) => plain(
        ErrorView(
          key: const ValueKey('live.error'),
          error: error,
          onRetry: () => ref.invalidate(liveCatalogProvider),
        ),
      ),
      AsyncData(:final value) when selected == null => plain(
        Column(
          children: [
            if (value.offline)
              OfflineBanner(
                key: const ValueKey('live.offlineBanner'),
                savedAt: value.savedAt,
              ),
            const Expanded(
              child: Center(
                child: Text(
                  key: ValueKey('live.noCategory'),
                  'Aucune catégorie de chaînes à afficher.\n'
                  'Elles se choisissent dans les réglages, sous « Catalogue ».',
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          ],
        ),
      ),
      AsyncData() => LayoutBuilder(
        builder: (context, constraints) {
          final current = selected!;
          // Le seuil de Films et Séries ; une télé Full HD (960 de large)
          // prend aussi la disposition du PC (D-095).
          if (television || constraints.maxWidth >= 1000) {
            return plain(
              // Voit passer les flèches des deux listes, sans être un arrêt.
              Focus(
                focusNode: _area,
                canRequestFocus: false,
                skipTraversal: true,
                onKeyEvent: _forgetArrows,
                child: Row(
                  children: [
                    SizedBox(
                      width: 260,
                      child: CategoryList(
                        categories: visible,
                        selectedId: current.id,
                        onSelect: (id) => _select(id, current),
                        tileKey: (id) => ValueKey('live.categoryTile.$id'),
                        leading: _categoryIcon,
                        focusNode: _categoryNode,
                      ),
                    ),
                    const VerticalDivider(width: 1),
                    Expanded(child: list(current)),
                  ],
                ),
              ),
            );
          }
          return Scaffold(
            body: list(
              current,
              header: CategoryHeader(
                title: _title,
                actions: actions,
                category: current,
                refreshing: _refreshing,
                pickerKey: const ValueKey('live.categoryPicker'),
                onPick: () => _pickCategory(visible, current),
              ),
            ),
          );
        },
      ),
      _ => plain(const SizedBox.shrink()),
    };
  }
}
