import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../accounts/server_session.dart';
import 'channel.dart';
import 'guide.dart';
import 'live_providers.dart';
import 'replay_repository.dart';

/// Programmes passés du compte actif, en mémoire tant que le compte reste
/// actif : refaire la page Replay d'une chaîne dans l'heure ne relance rien.
final replayRepositoryProvider = Provider.autoDispose<ReplayRepository>((ref) {
  final client =
      ref.watch(serverClientProvider) ??
      (throw StateError('Aucun compte actif'));
  ref.keepAlive();
  return ReplayRepository(client);
});

/// Programmes passés et en cours d'une chaîne à archive, à la demande (page
/// Replay, grille qui montre son passé au-delà du guide) : une requête au
/// plus par chaîne et par heure. Abandonnée avant de partir si plus personne
/// ne l'écoute ; échec : en erreur pour cette chaîne seule.
final channelReplayProvider = AsyncNotifierProvider.autoDispose
    .family<ChannelReplay, List<Programme>, Channel>(
      ChannelReplay.new,
      retry: noRetry,
    );

final class ChannelReplay extends AsyncNotifier<List<Programme>> {
  ChannelReplay(this.channel);

  final Channel channel;

  @override
  Future<List<Programme>> build() =>
      _load(ref.watch(replayRepositoryProvider), refresh: false);

  /// « Actualiser » : relit la chaîne, même dans l'heure ; la liste affichée
  /// reste pendant ce temps, et en cas d'échec.
  Future<void> refresh() async {
    final result = await AsyncValue.guard(
      () => _load(ref.read(replayRepositoryProvider), refresh: true),
    );
    if (ref.mounted && result.hasValue) state = result;
  }

  Future<List<Programme>> _load(
    ReplayRepository repository, {
    required bool refresh,
  }) async {
    // Pris avant l'attente : une liste arrivée après le départ de la chaîne
    // (grille défilée) sert quand même à la grille.
    final loaded = ref.read(_loadedReplaysProvider.notifier);
    final list = await repository.programmes(
      channel,
      refresh: refresh,
      cancelled: () => !ref.mounted,
    );
    if (channel.epgChannelId case final id?) loaded.put(id, list);
    return list;
  }
}

/// Programmes passés déjà chargés, par id du guide : la grille les montre
/// sans jamais en demander elle-même (lire [channelReplayProvider] lance la
/// requête). Vidé au changement de compte.
final _loadedReplaysProvider =
    NotifierProvider.autoDispose<_LoadedReplays, Map<String, List<Programme>>>(
      _LoadedReplays.new,
    );

final class _LoadedReplays extends Notifier<Map<String, List<Programme>>> {
  @override
  Map<String, List<Programme>> build() {
    ref.watch(replayRepositoryProvider);
    ref.keepAlive();
    return const {};
  }

  /// Sans effet après un changement de compte : la liste était de l'ancien.
  void put(String epgChannelId, List<Programme> programmes) {
    if (ref.mounted) state = {...state, epgChannelId: programmes};
  }
}

/// Guide des programmes complété par le passé des chaînes déjà chargées
/// (page Replay ou grille), sans réécrire le cache du guide.
final replayGuideProvider = Provider.autoDispose<Guide>(
  (ref) => mergeReplays(
    ref.watch(guideProvider).value?.value ?? Guide.empty,
    ref.watch(_loadedReplaysProvider),
  ),
);
