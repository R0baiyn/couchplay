import '../server/item_name.dart';

/// Nom d'une chaîne tel que le serveur l'écrit, décomposé : « FR | Une FHD
/// [H265] » donne le nom « Une » et la qualité « FHD H265 ».
///
/// Calculé une fois, au décodage des chaînes (dans l'isolate), comme
/// `ItemName` pour les films : le regroupement ne fait que comparer des
/// textes.
final class ChannelName {
  const ChannelName({
    required this.display,
    required this.text,
    this.country,
    this.quality,
  });

  factory ChannelName.parse(String name) {
    final prefix = countryPrefix.firstMatch(name)?[0];
    final (:title, :labels) = splitQuality(name.substring(prefix?.length ?? 0));
    return ChannelName(
      display: title.isEmpty ? name.trim() : title,
      // Le « + » compte : « CANAL+ » n'est pas « CANAL ».
      text: normalize(title.replaceAll('+', ' plus ')),
      country: prefix?.replaceAll(_notLetters, ''),
      quality: labels.isEmpty ? null : labels.join(' '),
    );
  }

  /// Nom à afficher quand une chaîne a plusieurs versions.
  final String display;

  /// Le même pour toutes les versions d'une chaîne ; vide si le nom n'a ni
  /// lettre ni chiffre hors étiquettes.
  final String text;

  /// Pays en tête du nom (`FR`), `null` s'il n'y en a pas.
  final String? country;

  /// Étiquettes de qualité en majuscules, l'image puis le codec : `HD`,
  /// `FHD H265` ; `null` si le nom ne dit rien.
  final String? quality;
}

/// [name] sans ses étiquettes de qualité, et celles-ci, sans doublon, l'image
/// avant le codec. Sert aussi aux noms de catégories.
({String title, List<String> labels}) splitQuality(String name) {
  final picture = <String>{};
  final codec = <String>{};
  final title = _uncircled(name).replaceAllMapped(_label, (match) {
    final label = match[0]!.toUpperCase().replaceAll(_spacesAndDots, '');
    switch (label) {
      case 'H265' || 'HEVC':
        codec.add('H265');
      case 'H264':
        codec.add(label);
      default:
        picture.add(label);
    }
    return ' ';
  });
  return (title: tidyTitle(title), labels: [...picture, ...codec]);
}

/// Lettres cerclées (Ⓐ à Ⓩ, ⓐ à ⓩ) ramenées à des lettres simples : Dart n'a
/// pas de normalisation de compatibilité Unicode.
String _uncircled(String text) => text.replaceAllMapped(_circled, (match) {
  final code = match[0]!.codeUnitAt(0);
  return String.fromCharCode(
    code < 0x24d0 ? code - 0x24b6 + 0x41 : code - 0x24d0 + 0x61,
  );
});

final _circled = RegExp('[Ⓐ-ⓩ]');
final _notLetters = RegExp('[^A-Z]');
final _spacesAndDots = RegExp(r'[\s.]');

// En mots entiers : ni « HDTV », ni « HD+ » (une marque).
final _label = RegExp(
  r'(?<![\p{L}\p{N}])(?:8K|4K|UHD|2160P|FHD|1080P|SUPER ?HD|HDR|HD|720P|SD|'
  r'HEVC|H\.?26[45])(?![\p{L}\p{N}+])',
  caseSensitive: false,
  unicode: true,
);
