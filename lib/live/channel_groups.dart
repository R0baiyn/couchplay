import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../catalog/catalog_settings.dart';
import '../catalog/category_filter.dart';
import '../library/library.dart';
import '../server/item_name.dart';
import '../server/models.dart';
import 'channel.dart';
import 'channel_name.dart';
import 'live_providers.dart';

/// Direct tel que l'app le montre : les catégories visibles qui se
/// ressemblent n'en font qu'une, et une chaîne n'y est qu'une fois (D-132).
///
/// Les objets [Channel] sont faits une fois par catalogue et par filtre : la
/// liste, la grille et le lecteur s'échangent les mêmes.
final class LiveGroups {
  LiveGroups(this.catalog, Iterable<Category> visible) {
    for (final similar in similarCategories(visible, catalog.byCategory)) {
      categories.add(mergedCategory(similar, catalog.byCategory));
      final channels = groupedChannels([
        for (final category in similar) ...?catalog.byCategory[category.id],
      ]);
      for (final category in similar) {
        _byCategory[category.id] = channels;
      }
      for (final channel in channels) {
        for (final id in channel.versionIds) {
          _byId[id] ??= channel;
        }
      }
    }
  }

  /// Le direct du serveur, visible ou non.
  final LiveCatalog catalog;

  /// Catégories à montrer.
  final categories = <Category>[];
  final _byCategory = <String, List<Channel>>{};
  final _byId = <String, Channel>{};

  /// Chaînes d'une catégorie visible, par `num` ; l'id d'une catégorie
  /// fusionnée ou de n'importe laquelle de celles qui la composent.
  List<Channel>? channelsOf(String? categoryId) => _byCategory[categoryId];

  /// Chaîne visible dont une version a cet id, sinon celle du serveur (d'une
  /// catégorie masquée), sinon `null`.
  Channel? find(String id) => _byId[id] ?? catalog.byId[id];
}

/// [LiveGroups] du compte et de son filtre : toutes les listes de chaînes en
/// viennent.
final liveGroupsProvider = Provider.autoDispose<AsyncValue<LiveGroups>>((ref) {
  final filter = ref.watch(catalogFilterProvider);
  return ref
      .watch(liveCatalogProvider)
      .whenData(
        (loaded) =>
            LiveGroups(loaded.value, filter.applyLive(loaded.value.categories)),
      );
});

/// Noms en commun au minimum pour fusionner deux catégories (D-132).
const _minShared = 2;

/// [categories] réunies quand elles contiennent les mêmes chaînes, chaque
/// groupe à la place de sa première : au moins [_minShared] noms en commun,
/// et la moitié des noms de la plus petite. De proche en proche, sans jamais
/// réunir deux pays différents, même par une catégorie sans pays.
List<List<Category>> similarCategories(
  Iterable<Category> categories,
  Map<String, List<Channel>> byCategory,
) {
  final all = categories.toList();
  final names = [
    for (final category in all)
      {
        for (final channel in byCategory[category.id] ?? const <Channel>[])
          if (channel.parsedName.text.isNotEmpty) channel.parsedName.text,
      },
  ];
  // Noms communs par paire, comptés depuis les catégories de chaque nom :
  // comparer toutes les paires coûterait bien plus.
  final owners = <String, List<int>>{};
  final shared = [for (final _ in all) <int, int>{}];
  for (final (i, texts) in names.indexed) {
    for (final text in texts) {
      final before = owners[text] ??= [];
      for (final j in before) {
        shared[i][j] = (shared[i][j] ?? 0) + 1;
      }
      before.add(i);
    }
  }
  // Groupe de chaque catégorie, et pays de chaque groupe.
  final groups = [
    for (var i = 0; i < all.length; i++) [i],
  ];
  final tags = [for (final category in all) categoryTag(category.name)];
  for (final (i, counts) in shared.indexed) {
    for (final MapEntry(key: j, value: count) in counts.entries) {
      final smallest = names[i].length < names[j].length ? i : j;
      if (count < _minShared || count * 2 < names[smallest].length) continue;
      final (from, to) = (groups[i], groups[j]);
      if (identical(from, to)) continue;
      final (a, b) = (tags[from.first], tags[to.first]);
      if (a != null && b != null && a != b) continue;
      to.addAll(from);
      for (final k in from) {
        groups[k] = to;
      }
      for (final k in to) {
        tags[k] = a ?? b;
      }
    }
  }
  return [
    for (final (i, group) in groups.indexed)
      if (group.every((k) => k >= i)) [for (final k in group..sort()) all[k]],
  ];
}

/// La catégorie qui remplace [similar] : l'id de la plus grande, et les mots
/// communs à tous les noms, sans étiquettes de qualité ; le nom de la plus
/// grande s'il n'en reste rien.
Category mergedCategory(
  List<Category> similar,
  Map<String, List<Channel>> byCategory,
) {
  if (similar.length == 1) return similar.single;
  int size(Category c) => byCategory[c.id]?.length ?? 0;
  final largest = similar.reduce((a, b) => size(b) > size(a) ? b : a);
  final [first, ...others] = [
    for (final c in similar) splitQuality(c.name).title.split(' '),
  ];
  final words = [
    for (final other in others) {for (final word in other) word.toUpperCase()},
  ];
  final name = tidyTitle(
    first
        .where((w) => words.every((o) => o.contains(w.toUpperCase())))
        .join(' '),
  );
  return Category(
    id: largest.id,
    name: normalize(name).isEmpty ? largest.name : name,
  );
}

/// [channels] d'une même catégorie, une fois chacune, par `num` : celles de
/// même nom sont les versions d'une seule. Un nom vide ne se regroupe pas, ni
/// deux pays écrits en tête des noms : ce sont deux chaînes.
List<Channel> groupedChannels(List<Channel> channels) {
  final sorted = sortedByNumber(channels);
  final countries = <String, Set<String>>{};
  for (final channel in sorted) {
    final ChannelName(:text, :country) = channel.parsedName;
    if (country != null) (countries[text] ??= {}).add(country);
  }
  final groups = <Object, List<Channel>>{};
  for (final channel in sorted) {
    final ChannelName(:text, :country) = channel.parsedName;
    final several = (countries[text]?.length ?? 0) > 1;
    final key = text.isEmpty
        ? (channel.id, null)
        : (text, several ? country ?? '' : '');
    (groups[key] ??= []).add(channel);
  }
  return sortedByNumber([
    for (final versions in groups.values)
      versions.length == 1
          ? versions.single
          : Channel.grouped(mainVersion(versions), versions),
  ]);
}

/// Version qui représente la chaîne : celle qui a l'archive, sinon un id de
/// guide, sinon la première.
Channel mainVersion(List<Channel> versions) {
  int rank(Channel c) =>
      (c.archiveDays > 0 ? 2 : 0) + (c.epgChannelId != null ? 1 : 0);
  return versions.reduce((best, v) => rank(v) > rank(best) ? v : best);
}

/// Version de [channel] à jouer (D-131) : celle choisie ([library]), sinon
/// [previous] si c'en est une (chaîne rouverte), sinon la qualité exacte de
/// [previous], la version regardée avant un zapping, sinon « HD », sinon la
/// principale. À qualité égale, la principale d'abord, puis par `num`.
Channel versionToPlay(Channel channel, Library library, {Channel? previous}) {
  final ids = channel.versionIds;
  final known =
      library.chosenVersion(ids) ??
      (ids.contains(previous?.id) ? previous!.id : null);
  final versions = channel.versions;
  if (known != null) return versions.firstWhere((v) => v.id == known);
  final main = versions.firstWhere((v) => v.id == channel.id);
  for (final quality in [?previous?.parsedName.quality, 'HD']) {
    for (final version in [main, ...versions]) {
      if (version.parsedName.quality == quality) return version;
    }
  }
  return main;
}

/// Nom de chaque version de [channel], par id, tous différents : sa qualité,
/// numérotée si plusieurs l'ont (« FHD 1 », « FHD 2 ») ; sans qualité, sa
/// place (« Version 2 »).
Map<String, String> versionLabels(Channel channel) {
  final ranks = <String, int>{};
  final counts = <String, int>{};
  for (final version in channel.versions) {
    if (version.parsedName.quality case final quality?) {
      counts[quality] = (counts[quality] ?? 0) + 1;
    }
  }
  return {
    for (final (i, version) in channel.versions.indexed)
      version.id: switch (version.parsedName.quality) {
        null => 'Version ${i + 1}',
        final quality when counts[quality] == 1 => quality,
        final quality =>
          '$quality ${ranks[quality] = (ranks[quality] ?? 0) + 1}',
      },
  };
}
