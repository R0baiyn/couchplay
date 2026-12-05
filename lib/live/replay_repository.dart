import 'dart:convert';
import 'dart:isolate';

import '../format.dart';
import '../library/library.dart';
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

/// [programme] du guide avec l'heure du serveur (`serverOffset`, absente du
/// guide) prise dans [loaded], la grille de sa chaîne : celle du programme
/// de même début, sinon du plus proche (elle ne change qu'au changement
/// d'heure). `null` si [loaded] n'en a aucune.
Programme? withServerOffset(Programme programme, List<Programme> loaded) {
  Programme? best;
  for (final p in loaded) {
    if (p.serverOffset == null) continue;
    if (best == null || _distance(p, programme) < _distance(best, programme)) {
      best = p;
    }
  }
  if (best == null) return null;
  return Programme(
    start: programme.start,
    stop: programme.stop,
    title: programme.title,
    description: programme.description,
    serverOffset: best.serverOffset,
  );
}

Duration _distance(Programme a, Programme b) =>
    a.start.difference(b.start).abs();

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

  /// Par chaîne en cours : ce qui dit si chaque appelant a abandonné (`null` :
  /// jamais). La demande n'est abandonnée que si tous l'ont fait.
  final _pending = <String, List<bool Function()?>>{};
  Future<void> _queue = Future.value();

  /// Programmes passés et en cours de [channel]. Une demande en cours pour
  /// la chaîne est rendue telle quelle, même à « Actualiser » ([refresh]) ;
  /// [cancelled] vrai pour tous ses appelants quand vient son tour :
  /// [ReplayCancelled], rien ne part. Un appelant qui n'a rien abandonné ne
  /// la voit donc jamais.
  Future<List<Programme>> programmes(
    Channel channel, {
    bool refresh = false,
    bool Function()? cancelled,
  }) {
    final id = channel.id;
    final kept = _memory[id];
    final callers = _pending[id];
    if (kept != null && callers != null) {
      callers.add(cancelled);
      return kept.list;
    }
    if (kept != null && !refresh && _now().difference(kept.at) < maxAge) {
      return kept.list;
    }
    final waiting = [cancelled];
    final list = _queue.then((_) {
      if (waiting.every((gone) => gone?.call() ?? false)) {
        throw const ReplayCancelled();
      }
      return _load(channel);
    });
    _queue = list.then((_) {}, onError: (_) {});
    _pending[id] = waiting;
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

/// Jours de la page Replay, en minuit local : aujourd'hui, hier… jusqu'au
/// jour de la limite de l'archive ([archiveDays] jours avant [now]).
List<DateTime> replayDays(DateTime now, int archiveDays) {
  final today = _midnight(now);
  final last = _midnight(now.subtract(Duration(days: archiveDays)));
  return [
    // `DateTime(a, m, j - i)` et non `subtract` : un jour de changement
    // d'heure dure 23 ou 25 h.
    for (
      var i = 0, day = today;
      !day.isBefore(last);
      i++, day = DateTime(today.year, today.month, today.day - i)
    )
      day,
  ];
}

DateTime _midnight(DateTime time) {
  final local = time.toLocal();
  return DateTime(local.year, local.month, local.day);
}

/// « Aujourd'hui », « Hier », puis le jour et la date (« mar. 2 déc. »).
String replayDayLabel(DateTime day, DateTime now) {
  final today = _midnight(now);
  if (day == today) return "Aujourd'hui";
  if (day == DateTime(today.year, today.month, today.day - 1)) return 'Hier';
  return formatDay(day);
}

/// Programmes de [all] à montrer pour le jour [day] (minuit local) : ceux
/// qui commencent ce jour-là et peuvent s'ouvrir en replay, du plus récent
/// au plus ancien. Le programme en cours, même commencé la veille, est en
/// tête d'aujourd'hui seulement. Sans heure du serveur (`serverOffset`),
/// pas d'adresse possible : absent.
List<Programme> replayProgrammesOfDay(
  List<Programme> all,
  DateTime day, {
  required int archiveDays,
  required DateTime now,
}) {
  final today = day == _midnight(now);
  return [
    for (final p in all.reversed)
      if (p.serverOffset != null &&
          canOpenReplay(p, archiveDays: archiveDays, now: now) &&
          (p.stop.isAfter(now) ? today : _midnight(p.start) == day))
        p,
  ];
}

/// Replay de [programme] sur [channel] (D-102). [programme] doit avoir son
/// `serverOffset` ([replayProgrammesOfDay] n'en montre pas d'autre).
PlayItem replayItem(Channel channel, Programme programme) => PlayItem.replay(
  id: channel.id,
  name: channel.name,
  poster: channel.logo,
  replay: ReplaySlot(
    programme: programme.title,
    start: programme.start.toUtc(),
    length: programme.stop.difference(programme.start),
    serverOffset: programme.serverOffset!,
    until: programme.start.toUtc().add(Duration(days: channel.archiveDays)),
  ),
);
