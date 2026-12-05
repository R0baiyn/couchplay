import 'json_read.dart';

/// Décalage de l'heure locale du serveur sur UTC à un instant : écart entre
/// l'heure texte (`AAAA-MM-JJ hh:mm:ss`, heure du serveur) et l'horodatage
/// (secondes UTC) d'un même programme de `get_simple_data_table`.
///
/// Celui de l'instant voulu, pas celui de maintenant : une archive remonte
/// jusqu'à 10 jours, parfois avant un changement d'heure. Aucun paquet de
/// fuseaux (D-099). `null` si illisible, si l'écart n'est pas un multiple de
/// 15 min (horloges désaccordées) ou s'il dépasse ± 14 h.
Duration? serverOffset(Object? localText, Object? timestamp) {
  final text = asString(localText)?.trim();
  final seconds = asInt(timestamp);
  if (text == null || seconds == null || !_localDate.hasMatch(text)) {
    return null;
  }
  final utc = asDate(seconds);
  // Lue comme UTC : on veut l'heure murale telle quelle.
  final wall = DateTime.tryParse('${text.replaceFirst(' ', 'T')}Z');
  // Mois 13 ou 30 février : `DateTime` déborde au lieu de refuser.
  if (utc == null || wall == null || _format(wall) != text) return null;
  final offset = wall.difference(utc);
  return offset.inSeconds % (15 * 60) == 0 && offset.abs() <= _maxOffset
      ? offset
      : null;
}

const _maxOffset = Duration(hours: 14);

final _localDate = RegExp(r'^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d$');

String _format(DateTime t) =>
    '${t.year.toString().padLeft(4, '0')}-${_two(t.month)}-${_two(t.day)} '
    '${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}';

String _two(int n) => n.toString().padLeft(2, '0');
