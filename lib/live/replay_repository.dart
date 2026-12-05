import 'dart:convert';
import 'dart:isolate';

import '../logging.dart';
import '../server/json_read.dart';
import '../server/server_client.dart';
import '../server/server_time.dart';
import 'channel.dart';
import 'guide.dart';

/// Programmes d'une réponse de `get_simple_data_table` qui commencent entre
/// [from] (limite de l'archive) et [now] compris : le passé et le programme
/// en cours, triés, sans chevauchement (le premier reste). Dates lues dans
/// `start_timestamp` / `stop_timestamp` (secondes UTC), titres et résumés en
/// base64 (`Docs/REPLAY.md` point 2). Une entrée abîmée est ignorée seule.
/// Lève [FormatException] si ce n'est pas du JSON.
///
/// Fonction de premier niveau : appelée dans un isolate, une archive de 10
/// jours fait ~340 Ko.
List<Programme> parseReplayProgrammes(
  String text, {
  required DateTime from,
  required DateTime now,
}) {
  final entries = [
    for (final entry in asList(asMap(jsonDecode(text))['epg_listings']))
      if (_programme(asMap(entry)) case final p?
          when !p.start.isBefore(from) && !p.start.isAfter(now))
        p,
  ]..sort((a, b) => a.start.compareTo(b.start));
  final result = <Programme>[];
  for (final p in entries) {
    if (result.isNotEmpty && p.start.isBefore(result.last.stop)) continue;
    result.add(p);
  }
  return result;
}

Programme? _programme(Map<String, Object?> map) {
  final start = asDate(map['start_timestamp']);
  final stop = asDate(map['stop_timestamp']);
  final title = _decode(map['title']);
  if (start == null || stop == null || title == null) return null;
  if (!stop.isAfter(start)) return null;
  return Programme(
    start: start,
    stop: stop,
    title: title,
    description: _decode(map['description']),
    serverOffset: serverOffset(map['start'], map['start_timestamp']),
  );
}

/// Texte base64 en UTF-8 ; `null` s'il est absent, vide ou mal encodé.
String? _decode(Object? value) {
  final text = asString(value)?.trim();
  if (text == null || text.isEmpty) return null;
  try {
    final decoded = utf8.decode(base64.decode(text), allowMalformed: true);
    return decoded.trim().isEmpty ? null : decoded.trim();
  } on FormatException {
    return null;
  }
}

/// [programme] peut s'ouvrir en replay à [now] : chaîne à archive
/// ([archiveDays] > 0), programme commencé (fini, ou en cours pour
/// « Reprendre au début ») et pas avant la limite de l'archive. Bornes
/// comprises.
bool canOpenReplay(
  Programme programme, {
  required int archiveDays,
  required DateTime now,
}) =>
    archiveDays > 0 &&
    !programme.start.isAfter(now) &&
    !programme.start.isBefore(now.subtract(Duration(days: archiveDays)));

/// [guide] complété par les programmes passés [past] (par id du guide) :
/// ceux qui finissent avant le premier programme du guide s'ajoutent en
/// tête, le guide garde le reste. Le cache du guide n'est pas touché.
Guide mergeReplays(Guide guide, Map<String, List<Programme>> past) {
  if (past.isEmpty) return guide;
  final programmes = {...guide.programmes};
  for (final MapEntry(key: id, value: list) in past.entries) {
    final known = programmes[id] ?? const <Programme>[];
    final before = known.isEmpty
        ? list
        : [
            for (final p in list)
              if (!p.stop.isAfter(known.first.start)) p,
          ];
    if (before.isNotEmpty) programmes[id] = [...before, ...known];
  }
  return Guide(channels: guide.channels, programmes: programmes);
}

/// Demande abandonnée avant son tour (la chaîne a quitté l'écran).
final class ReplayCancelled implements Exception {
  const ReplayCancelled();
}

/// Programmes passés des chaînes à archive d'un compte, pour la page Replay
/// et la grille (D-098) : une requête `get_simple_data_table` par chaîne,
/// gardée en mémoire [maxAge] (pas de fichier). Une seule requête à la fois :
/// la grille peut en demander plusieurs à la suite, celles qui ne sont plus
/// voulues sont abandonnées avant de partir.
final class ReplayRepository {
  ReplayRepository(this._client, {this._now = DateTime.now});

  static const maxAge = Duration(hours: 1);

  final ServerClient _client;
  final DateTime Function() _now;

  /// Par chaîne : date de la demande et son résultat, en cours ou non.
  final _memory = <String, ({DateTime at, Future<List<Programme>> list})>{};
  final _pending = <String>{};
  Future<void> _queue = Future.value();

  /// Programmes passés et en cours de [channel]. Une demande en cours pour
  /// la chaîne est rendue telle quelle, même à « Actualiser » ([refresh]) ;
  /// [cancelled] vrai quand vient son tour : [ReplayCancelled], rien ne part.
  Future<List<Programme>> programmes(
    Channel channel, {
    bool refresh = false,
    bool Function()? cancelled,
  }) {
    final id = channel.id;
    final kept = _memory[id];
    if (kept != null &&
        (_pending.contains(id) ||
            (!refresh && _now().difference(kept.at) < maxAge))) {
      return kept.list;
    }
    final list = _queue.then((_) {
      if (cancelled?.call() ?? false) throw const ReplayCancelled();
      return _load(channel);
    });
    _queue = list.then((_) {}, onError: (_) {});
    _pending.add(id);
    _memory[id] = (at: _now(), list: list);
    list.then<void>(
      (_) => _pending.remove(id),
      onError: (Object e) {
        _pending.remove(id);
        // Ni un échec ni un abandon ne restent : la prochaine demande part.
        if (identical(_memory[id]?.list, list)) _memory.remove(id);
        if (e is! ReplayCancelled) {
          log(
            'Programmes passés indisponibles',
            error: e is ServerException ? e.message : e.runtimeType,
          );
        }
      },
    );
    return list;
  }

  Future<List<Programme>> _load(Channel channel) async {
    final text = await _client.fetch('get_simple_data_table', {
      'stream_id': channel.id,
    });
    final now = _now();
    try {
      return await _parse(
        text,
        now.subtract(Duration(days: channel.archiveDays)),
        now,
      );
    } on FormatException {
      throw const InvalidResponse('grille illisible');
    }
  }
}

// Fonction de premier niveau : ce qu'elle envoie à l'isolate se limite à ses
// paramètres.
Future<List<Programme>> _parse(String text, DateTime from, DateTime now) =>
    Isolate.run(() => parseReplayProgrammes(text, from: from, now: now));
