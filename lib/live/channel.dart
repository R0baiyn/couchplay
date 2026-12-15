import 'dart:convert';

import '../server/json_read.dart';
import 'channel_name.dart';

/// Une chaîne du direct, telle que `get_live_streams` la décrit.
///
/// Les catégories du direct ont le même format que celles des films :
/// `Category` et `parseCategories` de `server/models.dart` servent tels quels.
final class Channel {
  const Channel({
    required this.id,
    required this.name,
    this.number,
    this.logo,
    this.epgChannelId,
    this.categoryId,
    this.archiveDays = 0,
    this._parsedName,
    this._versions = const [],
  });

  /// Plusieurs [versions] d'une même chaîne (au moins 2) : [main] prête son
  /// id, donc son flux et son archive ; l'id du guide et le logo qui lui
  /// manquent viennent des autres.
  factory Channel.grouped(Channel main, List<Channel> versions) => Channel(
    id: main.id,
    name: main.parsedName.display,
    number: main.number,
    logo: main.logo ?? versions.map((v) => v.logo).nonNulls.firstOrNull,
    epgChannelId:
        main.epgChannelId ??
        versions.map((v) => v.epgChannelId).nonNulls.firstOrNull,
    categoryId: main.categoryId,
    archiveDays: main.archiveDays,
    parsedName: main.parsedName,
    versions: versions,
  );

  /// `stream_id`, en texte comme les autres ids.
  final String id;
  final String name;

  /// `num` : ordre d'affichage voulu par le serveur.
  final int? number;

  /// Adresse http(s) du logo ; souvent absente.
  final String? logo;

  /// Lien avec le guide des programmes (`channel@id` du XML) ; souvent absent.
  final String? epgChannelId;
  final String? categoryId;

  /// Jours d'archive (`tv_archive_duration`) ; 0 = pas de replay.
  final int archiveDays;

  final ChannelName? _parsedName;

  /// Décomposition d'une chaîne faite à la main, calculée une fois : le
  /// constructeur reste `const`, donc pas de champ `late`.
  static final _parsedLater = Expando<ChannelName>();

  /// [name] décomposé, calculé au décodage pour les chaînes du serveur.
  ChannelName get parsedName =>
      _parsedName ?? (_parsedLater[this] ??= ChannelName.parse(name));

  final List<Channel> _versions;

  /// Versions de la chaîne telles que le serveur les donne (nom, qualité
  /// dans [parsedName]), par `num`, celle de cet id comprise ; elle seule
  /// hors d'un groupe.
  List<Channel> get versions => _versions.isEmpty ? [this] : _versions;

  /// Ids de toutes les [versions] : un id enregistré peut être n'importe
  /// lequel.
  Set<String> get versionIds => {for (final v in versions) v.id};
}

/// Chaînes d'une réponse de `get_live_streams`, triées par `num` (tri stable,
/// sans `num` à la fin). Fonction de premier niveau : appelée dans un isolate,
/// la liste fait plusieurs Mo.
List<Channel> parseChannels(String text) {
  return sortedByNumber([
    for (final entry in asList(jsonDecode(text))) ?_channel(asMap(entry)),
  ]);
}

/// [channels] triées par `num`, sans `num` à la fin, l'ordre de départ gardé
/// entre égales.
List<Channel> sortedByNumber(List<Channel> channels) {
  // `List.sort` n'est pas stable : l'index départage les égalités.
  final indexed = channels.indexed.toList()
    ..sort((a, b) {
      final byNumber = _compareNumbers(a.$2.number, b.$2.number);
      return byNumber != 0 ? byNumber : a.$1.compareTo(b.$1);
    });
  return [for (final (_, channel) in indexed) channel];
}

int _compareNumbers(int? a, int? b) => switch ((a, b)) {
  (null, null) => 0,
  (null, _) => 1,
  (_, null) => -1,
  (final int a, final int b) => a.compareTo(b),
};

Channel? _channel(Map<String, Object?> map) {
  // Les radios (`radio_streams`) ne sont pas des chaînes de télévision. Tout
  // autre type est gardé : selon le serveur, une chaîne peut être `live`,
  // `created_live` ou sans `stream_type`.
  if (asString(map['stream_type'])?.trim() == 'radio_streams') return null;
  final id = asId(map['stream_id']);
  final name = asString(map['name'])?.trim();
  if (id == null || name == null) return null;
  return Channel(
    id: id,
    name: name,
    number: asInt(map['num']),
    logo: asUrl(map['stream_icon']),
    epgChannelId: asId(map['epg_channel_id']),
    categoryId: asId(map['category_id']),
    archiveDays: _archiveDays(map),
    parsedName: ChannelName.parse(name),
  );
}

/// `tv_archive_duration` (entier ou texte) d'une chaîne à archive ; une
/// archive sans durée lisible ne compte pas (prudence).
int _archiveDays(Map<String, Object?> map) {
  if (asBool(map['tv_archive']) != true) return 0;
  final days = asInt(map['tv_archive_duration']) ?? 0;
  return days > 0 ? days : 0;
}
