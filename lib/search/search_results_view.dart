import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../catalog/catalog_screen.dart';
import '../catalog/poster_grid.dart';
import '../catalog/versions.dart';
import '../focus_ring.dart';
import '../focus_scroll.dart';
import '../live/channel.dart';
import '../live/channel_list_view.dart';
import '../live/live_player_screen.dart';
import 'search_index.dart';

/// Puces « Tout / Films / Séries / TV », en haut des résultats.
class SearchFilterBar extends StatefulWidget {
  const SearchFilterBar({
    super.key,
    required this.selected,
    required this.onSelected,
  });

  final SearchFilter selected;
  final ValueChanged<SearchFilter> onSelected;

  @override
  State<SearchFilterBar> createState() => _SearchFilterBarState();
}

class _SearchFilterBarState extends State<SearchFilterBar> {
  /// Un nœud par puce : ↓ depuis le champ vise celui de la puce choisie.
  final _nodes = {
    for (final filter in SearchFilter.values)
      filter: FocusNode(debugLabel: 'puce ${filter.name}'),
  };

  @override
  void dispose() {
    for (final node in _nodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SmoothFocusGroup(
    child: FocusSelectedOnEntry(
      selected: _nodes[widget.selected]!,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final filter in SearchFilter.values)
                ChoiceChip(
                  key: ValueKey('search.filter.${filter.name}'),
                  focusNode: _nodes[filter],
                  label: FocusRing(
                    child: Text(switch (filter) {
                      SearchFilter.all => 'Tout',
                      SearchFilter.movies => 'Films',
                      SearchFilter.series => 'Séries',
                      SearchFilter.live => 'TV',
                    }),
                  ),
                  selected: filter == widget.selected,
                  onSelected: (_) => widget.onSelected(filter),
                ),
            ],
          ),
        ),
      ),
    ),
  );
}

/// Résultats en sections, dans l'ordre de [sections] (voir [searchSections]),
/// en une seule liste qui défile ; les affiches et les rangées ne sont
/// construites qu'à l'écran. Une chaîne ouvre le lecteur, zapping dans les
/// chaînes trouvées.
class SearchResults extends ConsumerWidget {
  const SearchResults({
    super.key,
    required this.sections,
    required this.movies,
    required this.series,
    required this.channels,
  });

  final List<SearchFilter> sections;
  final List<CatalogEntry> movies;
  final List<CatalogEntry> series;
  final List<Channel> channels;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    void open(CatalogEntry entry) => openDetails(context, entry);
    Widget title(Key key, String title, int count) => SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
        child: Text(
          key: key,
          '$title ($count)',
          style: Theme.of(context).textTheme.titleLarge,
        ),
      ),
    );
    Widget posters(Key key, String name, List<CatalogEntry> entries) =>
        SliverMainAxisGroup(
          slivers: [
            title(key, name, entries.length),
            SliverPadding(
              padding: const EdgeInsets.all(16),
              sliver: SliverPosterGrid(entries: entries, onOpen: open),
            ),
          ],
        );
    Widget live() => SliverMainAxisGroup(
      slivers: [
        title(
          const ValueKey('search.sectionChannels'),
          'Chaînes',
          channels.length,
        ),
        SliverPadding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          sliver: SliverFixedExtentList.builder(
            itemExtent: ChannelTile.height,
            itemCount: channels.length,
            itemBuilder: (context, i) => ChannelTile(
              key: ObjectKey(channels[i]),
              channel: channels[i],
              guide: false,
              onOpen: () => openLivePlayer(context, ref, channels[i], channels),
            ),
          ),
        ),
      ],
    );
    return SmoothFocusGroup(
      child: CustomScrollView(
        key: const ValueKey('search.results'),
        slivers: [
          for (final section in sections)
            switch (section) {
              SearchFilter.movies => posters(
                const ValueKey('search.sectionMovies'),
                'Films',
                movies,
              ),
              SearchFilter.series => posters(
                const ValueKey('search.sectionSeries'),
                'Séries',
                series,
              ),
              SearchFilter.live || SearchFilter.all => live(),
            },
        ],
      ),
    );
  }
}
