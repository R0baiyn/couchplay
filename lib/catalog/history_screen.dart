import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'catalog_screen.dart';
import 'player_launch.dart';
import 'versions.dart';
import '../confirm.dart';
import '../focus_ring.dart';
import '../format.dart';
import '../library/library.dart';
import '../library/library_store.dart';
import '../poster_image.dart';

/// « Historique » : une ligne par film, épisode ou replay lu, du plus récent
/// au plus ancien, retirés de « Continuer à regarder » et vus compris.
class HistoryScreen extends ConsumerWidget {
  const HistoryScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // La progression seule (même map tant qu'elle ne change pas) : un favori
    // ajouté ne refait ni l'écran ni le tri.
    final progress = ref.watch(libraryProvider.select((l) => l.progress));
    final entries = Library(progress: progress)
        .history(ref.watch(libraryClockProvider)());
    // Des chaînes récentes seules s'effacent aussi.
    final recentChannels = ref.watch(
      libraryProvider.select((l) => l.recentChannels.isNotEmpty),
    );
    return Scaffold(
      appBar: AppBar(
        title: const Text('Historique'),
        actions: [
          if (entries.isNotEmpty || recentChannels)
            TextButton(
              key: const ValueKey('library.historyClear'),
              onPressed: () => _confirmClear(context, ref),
              child: const Text('Effacer l\'historique'),
            ),
        ],
      ),
      body: entries.isEmpty
          ? const Center(
              child: Text(
                'Rien regardé pour l\'instant',
                key: ValueKey('library.historyEmpty'),
              ),
            )
          : ListView.builder(
              itemCount: entries.length,
              itemBuilder: (context, i) =>
                  _HistoryRow(key: ValueKey(entries[i].item.key), entries[i]),
            ),
    );
  }

  Future<void> _confirmClear(BuildContext context, WidgetRef ref) async {
    final clear = await confirm(
      context,
      title: 'Effacer l\'historique ?',
      content:
          'Les reprises, les marques « vu » et les chaînes récentes sont '
          'perdues. Ma liste et les chaînes favorites restent intactes.',
      action: 'Effacer',
      focusCancel: true,
    );
    if (clear) await ref.read(libraryProvider.notifier).clearHistory();
  }
}

class _HistoryRow extends ConsumerWidget {
  const _HistoryRow(this.entry, {super.key});

  final Progress entry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final item = entry.item;
    final state = entry.finished
        ? 'Vu'
        : '${formatTime(entry.position)}'
              '${entry.duration > Duration.zero ? ' / ${formatTime(entry.duration)}' : ''}';
    // La ✕ à côté de la ligne et non en `trailing` : dedans, elle serait
    // dans le rectangle de la ligne, et → ne la trouverait pas (télécommande).
    return Row(
      children: [
        Expanded(
          child: ListTile(
            leading: item.isReplay
                ? SizedBox(
                    width: 56,
                    height: 40,
                    child: PosterImage.logo(url: item.poster),
                  )
                : null,
            title: FocusRing(
              child: Text(
                item.shortTitle,
                key: ValueKey('library.historyRow.${item.key}'),
              ),
            ),
            subtitle: Text(
              '${item.detail == null ? '' : '${item.detail} · '}'
              '${formatDate(entry.updatedAt)} · $state',
            ),
            // Un replay n'a pas de fiche : il reprend, ou repart du début
            // s'il est fini. Sinon la fiche : celle du film, ou celle de la
            // série pour un épisode, qui recharge le reste depuis le serveur.
            onTap: () => item.isReplay
                ? openPlayer(
                    context,
                    ref,
                    item,
                    resume: entry.resumeAt ?? Duration.zero,
                  )
                : openDetails(
                    context,
                    CatalogEntry([item.catalogItem]),
                    episode: item.isEpisode ? item : null,
                  ),
          ),
        ),
        IconButton(
          key: ValueKey('library.historyRemove.${item.key}'),
          tooltip: 'Retirer de l\'historique',
          icon: const Icon(Icons.close),
          onPressed: () =>
              ref.read(libraryProvider.notifier).removeProgress(item.key),
        ),
        const SizedBox(width: 8),
      ],
    );
  }
}
