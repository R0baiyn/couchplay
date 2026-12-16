import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../catalog/player_launch.dart';
import '../confirm.dart';
import '../format.dart';
import 'channel.dart';
import 'guide.dart';
import 'replay_providers.dart';
import 'replay_repository.dart';

/// Choix fait dans le détail d'un programme.
enum ProgrammeAction {
  /// La chaîne en direct.
  live,

  /// Le replay du programme : depuis son début, ou la reprise s'il est
  /// commencé (proposée par le lecteur).
  replay,
}

/// Détail d'un programme de la grille, et ce qui s'ouvre (`null` : « Fermer »
/// ou Retour). Passé ouvrable en replay : « Regarder le replay » ; en cours
/// sur une chaîne à archive : « Regarder en direct » et « Reprendre au
/// début » ; sinon (passé sans replay, à venir) : « Regarder la chaîne ».
/// L'OK maintenu qui l'a ouvert n'y choisit rien ([IgnoreHeldOk]).
Future<ProgrammeAction?> showProgrammeDetail(
  BuildContext context,
  Channel channel,
  Programme programme, {
  required DateTime now,
}) {
  final replay = canOpenReplay(
    programme,
    archiveDays: channel.archiveDays,
    now: now,
  );
  final onAir = programme.stop.isAfter(now);
  return showDialog<ProgrammeAction>(
    context: context,
    builder: (context) {
      Widget button(String key, String text, ProgrammeAction action) =>
          FilledButton(
            key: ValueKey('live.guide.$key'),
            autofocus: true,
            onPressed: () => Navigator.pop(context, action),
            child: Text(text),
          );
      return IgnoreHeldOk(
        child: AlertDialog(
          key: const ValueKey('live.guide.detail'),
          title: Text(programme.title),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 12,
              children: [
                Text(
                  '${channel.name} · ${formatDate(programme.start)} · '
                  '${programmeHours(programme)}',
                ),
                if (programme.description case final text?) Text(text),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Fermer'),
            ),
            ...switch ((replay, onAir)) {
              (true, false) => [
                button('replay', 'Regarder le replay', ProgrammeAction.replay),
              ],
              (true, true) => [
                TextButton(
                  key: const ValueKey('live.guide.restart'),
                  onPressed: () =>
                      Navigator.pop(context, ProgrammeAction.replay),
                  child: const Text('Reprendre au début'),
                ),
                button('live', 'Regarder en direct', ProgrammeAction.live),
              ],
              _ => [
                button('watch', 'Regarder la chaîne', ProgrammeAction.live),
              ],
            },
          ],
        ),
      );
    },
  );
}

/// Détail de [programme], puis son replay s'il est choisi. Vrai si c'est la
/// chaîne en direct qui est choisie (à ouvrir par l'appelant).
Future<bool> openProgramme(
  BuildContext context,
  WidgetRef ref,
  Channel channel,
  Programme programme,
  DateTime now,
) async {
  final action = await showProgrammeDetail(
    context,
    channel,
    programme,
    now: now,
  );
  if (action == ProgrammeAction.replay && context.mounted) {
    await openGuideReplay(context, ref, channel, programme);
  }
  return action == ProgrammeAction.live;
}

/// Heures d'un programme : « 20:00 – 21:00 ».
String programmeHours(Programme p) =>
    '${formatClock(p.start)} – ${formatClock(p.stop)}';

/// Ouvre le replay de [programme] dans le lecteur. Un programme du guide n'a
/// pas l'heure du serveur, qui fait son adresse : elle est prise dans la
/// grille de la chaîne (une requête au plus par heure). Sans elle, un
/// message, rien d'ouvert.
Future<void> openGuideReplay(
  BuildContext context,
  WidgetRef ref,
  Channel channel,
  Programme programme,
) async {
  var ready = programme.serverOffset == null ? null : programme;
  if (ready == null) {
    final provider = channelReplayProvider(channel);
    // Écoutée le temps de la demande : sans écouteur, elle serait abandonnée.
    final keep = ref.listenManual(provider, (_, _) {});
    try {
      ready = withServerOffset(programme, await ref.read(provider.future));
    } on Exception {
      ready = null;
    } finally {
      keep.close();
    }
  }
  if (!context.mounted) return;
  if (ready == null) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Replay indisponible pour le moment.')),
    );
    return;
  }
  await openPlayer(context, ref, replayItem(channel, ready));
}
