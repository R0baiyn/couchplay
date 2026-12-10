import 'dart:async';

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
  Future<void> refresh() => _reload(refresh: true);

  /// La page redevient visible : relit la chaîne si sa liste date de plus
  /// d'une heure ([ReplayRepository.maxAge]), sinon aucune requête (D-113).
  Future<void> revisit() => _reload(refresh: false);

  Future<void> _reload({required bool refresh}) async {
    final result = await AsyncValue.guard(
      () => _load(ref.read(replayRepositoryProvider), refresh: refresh),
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

/// Chaînes dont la grille demande le passé (« Chargement… ») : celles à
/// archive dont elle montre le passé d'avant le guide (D-098). Une demande
/// par chaîne au plus, quand la vue s'est posée ([settle]) ; abandonnée si
/// la chaîne quitte l'écran avant son tour ; après une réponse, réussie ou
/// non, la chaîne n'est redemandée qu'au bout de [ReplayRepository.maxAge].
final guidePastProvider = NotifierProvider.autoDispose<GuidePast, Set<String>>(
  GuidePast.new,
);

final class GuidePast extends Notifier<Set<String>> {
  /// Défilement rapide : pas une demande par image, seulement pour la vue
  /// où il s'arrête.
  static const settle = Duration(milliseconds: 400);

  Timer? _timer;

  /// Chaînes écoutées, par id : tant qu'elles le sont, leur demande vit.
  final _held = <String, ProviderSubscription<AsyncValue<List<Programme>>>>{};

  /// Heure de la dernière réponse, par id de chaîne.
  final _answered = <String, DateTime>{};

  @override
  Set<String> build() {
    ref.onDispose(() {
      _timer?.cancel();
      for (final held in _held.values) {
        held.close();
      }
    });
    return const {};
  }

  /// Chaînes dont la grille montre le passé sans programme ; appliqué quand
  /// plus rien n'est montré pendant [settle].
  void show(List<Channel> channels) {
    _timer?.cancel();
    _timer = Timer(settle, () => _apply(channels));
  }

  void _apply(List<Channel> channels) {
    if (!ref.mounted) return;
    final now = ref.read(guideNowProvider)();
    final wanted = {
      for (final channel in channels)
        if (channel.archiveDays > 0 &&
            channel.epgChannelId != null &&
            !_fresh(channel.id, now))
          channel.id: channel,
    };
    for (final id in [..._held.keys]) {
      if (!wanted.containsKey(id)) _held.remove(id)!.close();
    }
    final done = <String>[];
    for (final MapEntry(key: id, value: channel) in wanted.entries) {
      if (_held.containsKey(id)) continue;
      final held = ref.listen(channelReplayProvider(channel), (_, next) {
        if (!next.isLoading) _answer(id);
      });
      _held[id] = held;
      if (!held.read().isLoading) done.add(id);
    }
    done.forEach(_answer);
    state = {..._held.keys};
  }

  bool _fresh(String id, DateTime now) => switch (_answered[id]) {
    final at? => now.difference(at) < ReplayRepository.maxAge,
    null => false,
  };

  void _answer(String id) {
    final held = _held.remove(id);
    if (held == null || !ref.mounted) return;
    held.close();
    _answered[id] = ref.read(guideNowProvider)();
    state = {..._held.keys};
  }
}
