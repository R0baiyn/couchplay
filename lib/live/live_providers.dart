import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show immutable, mapEquals, setEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../accounts/account_files.dart';
import '../accounts/account_store.dart';
import '../accounts/server_session.dart';
import '../catalog/catalog_cache.dart';
import '../catalog/catalog_repository.dart';
import '../library/library.dart';
import '../library/library_store.dart';
import '../logging.dart';
import '../server/models.dart';
import '../server/server_client.dart';
import 'channel.dart';
import 'channel_groups.dart';
import 'guide.dart';
import 'guide_layout.dart';
import 'guide_repository.dart';
import 'live_repository.dart';
import 'replay_providers.dart';

/// Cache du direct du compte actif, `accounts/<id>/live/`, effacé avec le
/// compte. Un seul pour les chaînes et le guide : deux caches sur un même
/// dossier pourraient l'effacer l'un après l'autre au premier accès.
final _liveCacheProvider = Provider.autoDispose<CatalogCache>((ref) {
  final access = ref.watch(
    activeAccountProvider.select(
      (a) => a == null ? null : (a.id, a.host, a.username),
    ),
  );
  if (access == null) throw StateError('Aucun compte actif');
  final (id, host, username) = access;
  return CatalogCache(
    Directory(ref.watch(accountFilesProvider).path(id, 'live')),
    serverKey: serverKeyOf(host, username),
  );
});

ServerClient _client(Ref ref) =>
    ref.watch(serverClientProvider) ?? (throw StateError('Aucun compte actif'));

/// Direct du compte actif ; change avec le compte ou ses accès.
final liveRepositoryProvider = Provider.autoDispose<LiveRepository>(
  (ref) => LiveRepository(_client(ref), ref.watch(_liveCacheProvider)),
);

/// Guide des programmes du compte actif, dans le même dossier.
final guideRepositoryProvider = Provider.autoDispose<GuideRepository>(
  (ref) => GuideRepository(_client(ref), ref.watch(_liveCacheProvider)),
);

/// Catégories et chaînes d'un compte, telles que le serveur les donne.
final class LiveCatalog {
  LiveCatalog(this.categories, this.channels);

  final List<Category> categories;

  /// Triées par `num`.
  final List<Channel> channels;

  /// Chaînes de chaque catégorie, dans l'ordre de [channels] : calculé une
  /// fois, pas à chaque catégorie affichée.
  late final Map<String, List<Channel>> byCategory = () {
    final groups = <String, List<Channel>>{};
    for (final channel in channels) {
      if (channel.categoryId case final id?) {
        (groups[id] ??= []).add(channel);
      }
    }
    return groups;
  }();

  /// Chaînes par id : pour retrouver une favorite.
  late final Map<String, Channel> byId = {
    for (final channel in channels) channel.id: channel,
  };
}

final liveCatalogProvider =
    AsyncNotifierProvider.autoDispose<LiveCatalogNotifier, Loaded<LiveCatalog>>(
      LiveCatalogNotifier.new,
      retry: noRetry,
    );

final class LiveCatalogNotifier extends AsyncNotifier<Loaded<LiveCatalog>> {
  @override
  Future<Loaded<LiveCatalog>> build() =>
      _load(ref.watch(liveRepositoryProvider));

  /// « Actualiser » : ignore le cache, même récent. Comme pour le catalogue,
  /// un résultat arrivé après un changement de compte est jeté.
  Future<void> refresh() async {
    final repository = ref.read(liveRepositoryProvider);
    final result = await AsyncValue.guard(
      () => _load(repository, refresh: true),
    );
    if (ref.mounted) state = result;
  }
}

/// L'un après l'autre : une erreur du serveur remonte telle quelle (pas
/// enveloppée comme avec `Future.wait`), et le client espace déjà ses
/// requêtes.
Future<Loaded<LiveCatalog>> _load(
  LiveRepository repository, {
  bool refresh = false,
}) async {
  final categories = await repository.categories(refresh: refresh);
  final channels = await repository.channels(refresh: refresh);
  return Loaded(
    LiveCatalog(categories.value, channels.value),
    offline: categories.offline || channels.offline,
    savedAt: channels.savedAt ?? categories.savedAt,
  );
}

/// Catégories du direct que le filtre du compte laisse voir (pays, adulte,
/// exceptions `live:<id>`), les semblables réunies ([LiveGroups]).
final visibleLiveCategoriesProvider =
    Provider.autoDispose<AsyncValue<List<Category>>>(
      (ref) =>
          ref.watch(liveGroupsProvider).whenData((groups) => groups.categories),
    );

/// Chaînes d'une catégorie, une fois chacune, triées par `num` ; vide pour
/// une catégorie inconnue ou masquée. [favoritesCategory], [recentCategory]
/// et [replayCategory] : les chaînes favorites, récentes ou à archive (liste,
/// grille et zapping restent dedans).
final liveChannelsProvider = Provider.autoDispose
    .family<AsyncValue<List<Channel>>, String>((ref, categoryId) {
      if (categoryId == favoritesCategory.id) {
        return ref.watch(favoriteChannelsProvider);
      }
      if (categoryId == recentCategory.id) {
        return ref.watch(recentChannelsProvider);
      }
      if (categoryId == replayCategory.id) {
        return ref.watch(replayChannelsProvider);
      }
      return ref
          .watch(liveGroupsProvider)
          .whenData((groups) => groups.channelsOf(categoryId) ?? const []);
    });

/// Entrées des deux guides, « Favorites », « Récentes » puis « Replay » en
/// tête du choix de catégorie de l'onglet TV. Leurs id ne sont pas des
/// nombres : aucune catégorie du serveur ne les prend. Un guide n'est pas
/// une catégorie : son entrée ouvre celui de la catégorie affichée (D-137).
const guideGridCategory = Category(id: 'guide', name: 'Guide en grille');
const guideColumnsCategory = Category(
  id: 'guideColumns',
  name: 'Guide en colonnes',
);
const favoritesCategory = Category(id: 'favorites', name: 'Favorites');
const recentCategory = Category(id: 'recent', name: 'Récentes');
const replayCategory = Category(id: 'replay', name: 'Replay');

/// Chaînes à archive des catégories visibles, triées par `num` (D-098).
final replayChannelsProvider = Provider.autoDispose<AsyncValue<List<Channel>>>(
  (ref) => ref
      .watch(visibleChannelsProvider)
      .whenData(
        (channels) => sortedByNumber([
          for (final channel in channels)
            if (channel.archiveDays > 0) channel,
        ]),
      ),
);

/// Chaînes favorites du compte, triées par `num` (sans numéro à la fin, dans
/// l'ordre d'ajout) ; voir [_resolved]. Sans valeur pendant un rechargement
/// ou après un échec (`whenData`) : jamais les favorites d'un compte
/// complétées par le catalogue de l'ancien.
final favoriteChannelsProvider =
    Provider.autoDispose<AsyncValue<List<Channel>>>((ref) {
      final saved = ref.watch(
        libraryProvider.select((l) => l.channelFavorites),
      );
      return ref
          .watch(liveGroupsProvider)
          .whenData((groups) => sortedByNumber(_resolved(groups, saved)));
    });

/// Chaînes récentes du compte, la plus récente en premier ; voir [_resolved].
final recentChannelsProvider = Provider.autoDispose<AsyncValue<List<Channel>>>((
  ref,
) {
  final saved = ref.watch(libraryProvider.select((l) => l.recentChannels));
  return ref
      .watch(liveGroupsProvider)
      .whenData((groups) => _resolved(groups, saved));
});

/// Chaînes de `library.json`, une fois chacune : un id enregistré mène à sa
/// chaîne, quelle que soit la version (la première place gardée) ; une chaîne
/// encore au catalogue en garde toutes les données (guide, catégorie), même
/// masquée par le filtre ; une chaîne qui n'y est plus reste affichée telle
/// qu'enregistrée (sans guide), pour pouvoir la lire ou la retirer.
List<Channel> _resolved(LiveGroups groups, List<SavedChannel> saved) {
  final seen = <String>{};
  return [
    for (final SavedChannel(:id, :name, :number, :logo) in saved)
      if (groups.find(id) ??
              Channel(id: id, name: name, number: number, logo: logo)
          case final channel when seen.add(channel.id))
        channel,
  ];
}

/// Entrée qui prend la place de [id] quand elle disparaît de [before] à
/// [after] : celle de même rang, sinon la dernière. Null si [id] n'était pas
/// dans [before], ou n'a pas disparu.
Category? replacementCategory(
  List<Category> before,
  List<Category> after,
  String id,
) {
  final index = before.indexWhere((c) => c.id == id);
  if (index < 0 || after.isEmpty || after.any((c) => c.id == id)) return null;
  return after[index.clamp(0, after.length - 1)];
}

/// Vrai pour l'entrée d'un des deux guides.
bool isGuideEntry(String id) =>
    id == guideGridCategory.id || id == guideColumnsCategory.id;

/// Catégories de l'onglet TV : les deux guides, puis « Favorites »,
/// « Récentes » et « Replay » s'il y en a, puis les visibles. Rien du tout
/// sans catégorie à montrer (un guide seul n'aurait rien à montrer).
final liveTabCategoriesProvider =
    Provider.autoDispose<AsyncValue<List<Category>>>((ref) {
      final hasFavorites = ref.watch(
        libraryProvider.select((l) => l.channelFavorites.isNotEmpty),
      );
      final hasRecent = ref.watch(
        libraryProvider.select((l) => l.recentChannels.isNotEmpty),
      );
      final hasReplay =
          ref.watch(replayChannelsProvider).value?.isNotEmpty ?? false;
      return ref.watch(visibleLiveCategoriesProvider).whenData((visible) {
        final all = [
          if (hasFavorites) favoritesCategory,
          if (hasRecent) recentCategory,
          if (hasReplay) replayCategory,
          ...visible,
        ];
        return all.isEmpty
            ? all
            : [guideGridCategory, guideColumnsCategory, ...all];
      });
    });

/// Toutes les chaînes visibles, catégorie après catégorie : pour la
/// recherche et le zapping.
final visibleChannelsProvider = Provider.autoDispose<AsyncValue<List<Channel>>>(
  (ref) => ref
      .watch(liveGroupsProvider)
      .whenData(
        (groups) => [
          for (final category in groups.categories)
            ...?groups.channelsOf(category.id),
        ],
      ),
);

/// Ids du guide (`epg_channel_id`) des chaînes et jours d'archive de
/// celles qui en ont ; égaux si les deux le sont : un catalogue rechargé à
/// l'identique ne relit pas le guide.
@immutable
final class _GuideChannels {
  const _GuideChannels(this.ids, this.archiveDays);

  final Set<String> ids;

  /// Par id du guide, les jours d'archive les plus longs des chaînes qui le
  /// partagent (D-098 : passé gardé dans le cache).
  final Map<String, int> archiveDays;

  @override
  bool operator ==(Object other) =>
      other is _GuideChannels &&
      setEquals(other.ids, ids) &&
      mapEquals(other.archiveDays, archiveDays);

  @override
  int get hashCode => Object.hash(
    Object.hashAllUnordered(ids),
    Object.hashAllUnordered(archiveDays.entries.map((e) => (e.key, e.value))),
  );
}

/// Toutes les chaînes du catalogue, visibles ou non : le filtre des
/// catégories ne fait que choisir quoi afficher, sans jamais retélécharger
/// le guide (un guide entier par case cochée, chez un fournisseur qui peut
/// bannir). Mesuré sur un vrai guide : 2 711 ids, cache de 7,4 Mo, lu en
/// 1 s. `null` tant que les chaînes du compte ne sont pas là (chargement ou
/// erreur) : riverpod y garde la valeur d'avant, celle de l'ancien compte
/// après un changement de compte, et le guide du nouveau serait demandé
/// avec les chaînes de l'ancien.
final _guideChannelsProvider = Provider.autoDispose<_GuideChannels?>((ref) {
  final channels = ref
      .watch(liveCatalogProvider)
      .unwrapPrevious()
      .value
      ?.value
      .channels;
  if (channels == null) return null;
  final archiveDays = <String, int>{};
  for (final Channel(:epgChannelId, archiveDays: days) in channels) {
    if (epgChannelId != null && days > (archiveDays[epgChannelId] ?? 0)) {
      archiveDays[epgChannelId] = days;
    }
  }
  return _GuideChannels({
    for (final channel in channels) ?channel.epgChannelId,
  }, archiveDays);
});

/// Guide des chaînes du catalogue. Ne finit jamais en erreur : sans guide
/// (serveur muet, pas de guide, guide illisible), une ligne de journal et un
/// guide vide ; les chaînes restent utilisables.
final guideProvider =
    AsyncNotifierProvider.autoDispose<GuideNotifier, Loaded<Guide>>(
      GuideNotifier.new,
      // Pas de nouvel essai automatique : 30 Mo par essai.
      retry: noRetry,
    );

class GuideNotifier extends AsyncNotifier<Loaded<Guide>> {
  /// Écart minimal entre deux rechargements automatiques : hors ligne, un
  /// cache vieux de plusieurs jours ne relance pas un essai à chaque instant.
  static const _minReload = Duration(hours: 1);

  /// Relit le guide quand il a 24 h, même si l'écran reste ouvert (une TV
  /// laissée allumée), ou réessaie après un échec.
  Timer? _reload;

  @override
  Future<Loaded<Guide>> build() async {
    ref.onDispose(() => _reload?.cancel());
    final shown = state.value;
    final channels = ref.watch(_guideChannelsProvider);
    if (channels == null) return const Loaded(Guide.empty);
    final repository = ref.watch(guideRepositoryProvider);
    final loaded = await _loadGuide(repository, channels);
    if (loaded != null) {
      if (ref.mounted) _scheduleReload(loaded);
      return loaded;
    }
    // Échec (1er chargement, rechargement des 24 h) : le guide affiché
    // reste, et un nouvel essai part dans une heure. Jamais celui d'un autre
    // compte : au changement de compte, les chaînes passent par `null`, qui
    // vide le guide avant le chargement du nouveau.
    if (ref.mounted) _arm(_minReload);
    return shown ?? const Loaded(Guide.empty);
  }

  /// « Actualiser » : retélécharge, même avec un cache récent. En cas
  /// d'échec, le guide affiché reste.
  Future<void> refresh() async {
    final channels = ref.read(_guideChannelsProvider);
    if (channels == null) return;
    final repository = ref.read(guideRepositoryProvider);
    final loaded = await _loadGuide(repository, channels, refresh: true);
    if (loaded == null || !ref.mounted) return;
    state = AsyncData(loaded);
    _scheduleReload(loaded);
  }

  /// Rechargement quand le guide aura l'âge du cache (24 h depuis son
  /// téléchargement), au plus tôt dans [_minReload].
  void _scheduleReload(Loaded<Guide> loaded) {
    final now = ref.read(guideNowProvider)();
    final delay = (loaded.savedAt ?? now)
        .add(CatalogRepository.maxAge)
        .difference(now);
    _arm(delay < _minReload ? _minReload : delay);
  }

  void _arm(Duration delay) {
    _reload?.cancel();
    _reload = Timer(delay, ref.invalidateSelf);
  }
}

/// `null` si le guide n'a pas pu être lu (une ligne de journal).
Future<Loaded<Guide>?> _loadGuide(
  GuideRepository repository,
  _GuideChannels channels, {
  bool refresh = false,
}) async {
  try {
    return await repository.guide(
      channels.ids,
      archiveDays: channels.archiveDays,
      refresh: refresh,
    );
  } on Exception catch (e) {
    // Les messages des erreurs du serveur ne contiennent ni URL ni
    // identifiants ; des autres, seul le type.
    log(
      'Guide des programmes indisponible',
      error: e is ServerException ? e.message : e.runtimeType,
    );
    return null;
  }
}

/// Horloge du guide (tests : horloge factice).
final guideNowProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// Heure à laquelle lire « en cours » : avancée à chaque changement de
/// programme et chaque minute (barres d'avancement). Une seule minuterie pour
/// tous les écrans qui l'écoutent, aucune sans guide.
final guideClockProvider = NotifierProvider.autoDispose<GuideClock, DateTime>(
  GuideClock.new,
);

final class GuideClock extends Notifier<DateTime> {
  static const _tick = Duration(minutes: 1);

  Timer? _timer;

  @override
  DateTime build() {
    final guide = ref.watch(guideProvider).value?.value ?? Guide.empty;
    final now = ref.watch(guideNowProvider);
    ref.onDispose(() => _timer?.cancel());
    final at = now();
    _schedule(guide, now, at);
    return at;
  }

  void _schedule(Guide guide, DateTime Function() now, DateTime at) {
    _timer?.cancel();
    if (guide.programmes.isEmpty) return;
    var delay = _tick;
    if (guide.nextChange(at) case final change?
        when change.difference(at) < delay) {
      delay = change.difference(at);
    }
    _timer = Timer(delay, () {
      final next = now();
      state = next;
      _schedule(guide, now, next);
    });
  }
}

/// Ce que passe une chaîne : programme en cours (et sa part écoulée, de 0 à
/// 1), puis le suivant.
typedef OnAir = ({Programme? current, double progress, Programme? next});

/// Ce que passe la chaîne d'id de guide [epgChannelId] ; `null` si le guide
/// n'en dit rien (pas de programme, guide pas encore lu).
final onAirProvider = Provider.autoDispose.family<OnAir?, String>((
  ref,
  epgChannelId,
) {
  final guide = ref.watch(guideProvider).value?.value;
  if (guide == null) return null;
  final at = ref.watch(guideClockProvider);
  final (:current, :next) = guide.nowNext(epgChannelId, at);
  if (current == null && next == null) return null;
  return (current: current, progress: current?.progress(at) ?? 0, next: next);
});

/// Bornes de la grille d'une catégorie, de la première lecture : maintenant
/// − 2 h, ou la limite de l'archive pour une chaîne à archive (D-098). Elles
/// ne glissent pas à chaque minute, ni quand un replay chargé remplit une
/// ligne, seulement quand le guide ou les chaînes changent.
final _guideAxisProvider = Provider.autoDispose.family<GuideAxis, String>((
  ref,
  categoryId,
) {
  final channels =
      ref.watch(liveChannelsProvider(categoryId)).value ?? const <Channel>[];
  final guide = ref.watch(guideProvider).value?.value ?? Guide.empty;
  return GuideLayout.axis(ref.read(guideNowProvider)(), channels, guide);
});

/// Mise en page de la grille des programmes d'une catégorie : dans ses
/// bornes, le guide complété par les programmes passés déjà chargés.
final guideLayoutProvider = Provider.autoDispose.family<GuideLayout, String>((
  ref,
  categoryId,
) {
  final channels =
      ref.watch(liveChannelsProvider(categoryId)).value ?? const <Channel>[];
  return GuideLayout.on(
    ref.watch(_guideAxisProvider(categoryId)),
    channels,
    ref.watch(replayGuideProvider),
  );
});
