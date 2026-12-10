import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../focus_ring.dart';
import '../focus_scroll.dart';
import '../poster_image.dart';
import '../poster_tile.dart';
import '../server/status_views.dart';
import 'channel.dart';
import 'channel_favorite.dart';
import 'live_providers.dart';
import 'on_air_view.dart';

/// Chaînes d'une catégorie, avec son éventuel en-tête repliable. La tirer vers
/// le bas l'actualise (toucher).
class ChannelList extends ConsumerStatefulWidget {
  const ChannelList({
    super.key,
    required this.categoryId,
    required this.onOpen,
    required this.onRefresh,
    this.header,
    this.focusId,
    this.focusFirst = false,
  });

  final String categoryId;

  /// Chaîne choisie, avec la liste affichée (pour le zapping).
  final void Function(Channel channel, List<Channel> channels) onOpen;
  final RefreshCallback onRefresh;

  /// En-tête qui défile avec la liste (écran étroit).
  final Widget? header;

  /// Chaîne à montrer et à remettre sous le focus (retour du lecteur) : à
  /// chaque nouvelle valeur.
  final String? focusId;

  /// La 1re chaîne prend le focus à l'ouverture (catégorie choisie dans le
  /// panneau du bas).
  final bool focusFirst;

  @override
  ConsumerState<ChannelList> createState() => _ChannelListState();
}

class _ChannelListState extends ConsumerState<ChannelList> {
  final _scroll = ScrollController();

  /// Nœud de focus de chaque rangée construite, par id de chaîne.
  final _tiles = <String, FocusNode>{};

  @override
  void initState() {
    super.initState();
    if (!widget.focusFirst) return;
    final channels = ref.read(liveChannelsProvider(widget.categoryId)).value;
    if (channels case [final first, ...]) _reveal(first.id);
  }

  @override
  void didUpdateWidget(ChannelList old) {
    super.didUpdateWidget(old);
    if (widget.focusId case final id? when id != old.focusId) _reveal(id);
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// La liste est paresseuse : la rangée de [id] n'existe peut-être pas
  /// encore. On défile jusqu'à elle, puis elle prend le focus.
  void _reveal(String id) {
    final channels = ref.read(liveChannelsProvider(widget.categoryId)).value;
    final index = channels?.indexWhere((c) => c.id == id) ?? -1;
    if (index < 0) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final position = _scroll.position;
      _scroll.jumpTo(
        (index * ChannelTile.height).clamp(
          position.minScrollExtent,
          position.maxScrollExtent,
        ),
      );
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final node = _tiles[id];
        final context = node?.context;
        if (!mounted || node == null || context == null) return;
        node.requestFocus();
        Scrollable.ensureVisible(context);
      });
    });
  }

  /// Récente retirée : sa voisine prend le focus, que la rangée disparue
  /// emporterait (télécommande).
  Future<void> _removeRecent(List<Channel> channels, int index) async {
    final next =
        channels.elementAtOrNull(index + 1) ??
        (index > 0 ? channels[index - 1] : null);
    final removed = await removeRecentChannelWithConfirm(
      context,
      ref,
      channels[index],
    );
    if (removed && mounted && next != null) _reveal(next.id);
  }

  @override
  Widget build(BuildContext context) {
    final recent = widget.categoryId == recentCategory.id;
    final loaded = ref.watch(liveCatalogProvider).value;
    final channels =
        ref.watch(liveChannelsProvider(widget.categoryId)).value ??
        const <Channel>[];
    final header = widget.header;
    return SmoothFocusGroup(
      child: RefreshIndicator(
        onRefresh: widget.onRefresh,
        child: CustomScrollView(
          key: const ValueKey('live.list'),
          controller: _scroll,
          // Une catégorie courte ou vide se tire aussi.
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            ?header,
            if (loaded != null && loaded.offline)
              SliverToBoxAdapter(
                child: OfflineBanner(
                  key: const ValueKey('live.offlineBanner'),
                  savedAt: loaded.savedAt,
                ),
              ),
            if (channels.isEmpty)
              const SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Text(
                    'Cette catégorie est vide.',
                    key: ValueKey('live.empty'),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                sliver: SliverFixedExtentList.builder(
                  itemExtent: ChannelTile.height,
                  itemCount: channels.length,
                  itemBuilder: (context, i) => ChannelTile(
                    key: ObjectKey(channels[i]),
                    channel: channels[i],
                    tiles: _tiles,
                    onOpen: () => widget.onOpen(channels[i], channels),
                    onRemove: recent ? () => _removeRecent(channels, i) : null,
                    replayMark: widget.categoryId == replayCategory.id,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// ⟲ d'une chaîne à archive : une marque, pas un bouton (D-098).
class ReplayMark extends StatelessWidget {
  const ReplayMark({super.key});

  @override
  Widget build(BuildContext context) =>
      const Icon(Icons.replay, size: 18, semanticLabel: 'Replay');
}

/// Numéro, logo (ou icône de repli) et nom d'une chaîne, puis ce qu'elle
/// passe si le guide le dit, et son cœur. OK maintenu, appui long ou touche
/// Menu : [onRemove] (dans les récentes), sinon favorite ajoutée ou retirée.
/// Son nœud de focus est inscrit dans [tiles] tant qu'elle est construite.
class ChannelTile extends ConsumerStatefulWidget {
  const ChannelTile({
    super.key,
    required this.channel,
    this.tiles,
    required this.onOpen,
    this.onRemove,
    this.guide = true,
    this.replayMark = false,
  });

  final Channel channel;
  final Map<String, FocusNode>? tiles;
  final VoidCallback onOpen;
  final VoidCallback? onRemove;

  /// Faux dans la recherche : pas de « en cours », qui chargerait le guide
  /// (plusieurs Mo) à chaque fois que la section des chaînes apparaît.
  final bool guide;

  /// ⟲ d'une chaîne à archive : seulement dans « Replay » (D-108).
  final bool replayMark;

  /// Hauteur fixe d'une rangée : certaines catégories comptent des centaines
  /// de chaînes. Laisse la place d'une seconde ligne sous le nom.
  static const height = 72.0;

  @override
  ConsumerState<ChannelTile> createState() => _ChannelTileState();
}

class _ChannelTileState extends ConsumerState<ChannelTile> {
  late final _focus = FocusNode(debugLabel: 'chaîne ${widget.channel.id}');

  @override
  void initState() {
    super.initState();
    widget.tiles?[widget.channel.id] = _focus;
  }

  @override
  void dispose() {
    // Une rangée plus récente de la même chaîne a pu prendre la place.
    if (widget.tiles case final tiles?
        when identical(tiles[widget.channel.id], _focus)) {
      tiles.remove(widget.channel.id);
    }
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final channel = widget.channel;
    final onAir = switch (channel.epgChannelId) {
      final id? when widget.guide => ref.watch(onAirProvider(id)),
      _ => null,
    };
    final menu =
        widget.onRemove ??
        () => toggleChannelFavoriteWithMessage(context, ref, channel);
    return RemoteKeys(
      onTap: widget.onOpen,
      onMenu: menu,
      child: ListTile(
        key: ValueKey('live.channel.${channel.id}'),
        focusNode: _focus,
        leading: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 12,
          children: [
            SizedBox(
              width: 44,
              child: Text(
                '${channel.number ?? ''}',
                textAlign: TextAlign.end,
                maxLines: 1,
              ),
            ),
            SizedBox(
              width: 56,
              height: 40,
              child: PosterImage(
                url: channel.logo,
                icon: Icons.live_tv,
                fit: BoxFit.contain,
                deferred: true,
              ),
            ),
          ],
        ),
        title: FocusRing(
          child: Row(
            spacing: 6,
            children: [
              Flexible(
                child: Text(
                  channel.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (widget.replayMark && channel.archiveDays > 0)
                const ReplayMark(),
            ],
          ),
        ),
        // Chaîne sans programme : pas de sous-titre du tout, pas de texte vide.
        subtitle: onAir == null ? null : OnAirView(onAir: onAir),
        trailing: ChannelFavoriteButton(channel: channel, focusable: false),
        onTap: widget.onOpen,
        onLongPress: menu,
      ),
    );
  }
}
