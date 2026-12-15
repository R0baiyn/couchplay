import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../library/library.dart';
import '../player/player_next_up.dart';
import 'channel.dart';
import 'channel_groups.dart';
import 'guide.dart';
import 'live_player_screen.dart';
import 'live_providers.dart';
import 'replay_providers.dart';
import 'replay_repository.dart';

/// Programme qui suit [current] dans [programmes] (sa chaîne, dans
/// n'importe quel ordre) : le premier qui commence à sa fin ou après
/// (D-098). [live] s'il est en cours à [now] (le direct de la chaîne),
/// sinon son replay s'il est ouvrable ; `null` s'il est à venir, inconnu
/// ou hors archive.
({Programme programme, bool live})? nextProgrammeAfter(
  ReplaySlot current,
  Iterable<Programme> programmes, {
  required int archiveDays,
  required DateTime now,
}) {
  final end = current.start.add(current.length);
  Programme? next;
  for (final p in programmes) {
    if (p.start.isBefore(end)) continue;
    if (next == null || p.start.isBefore(next.start)) next = p;
  }
  if (next == null || archiveDays <= 0 || next.start.isAfter(now)) return null;
  if (next.stop.isAfter(now)) return (programme: next, live: true);
  if (!canOpenReplay(next, archiveDays: archiveDays, now: now)) return null;
  return (programme: next, live: false);
}

/// [nextProgrammeProvider] du direct, branché par la composition
/// (`main.dart`). Seulement d'après ce qui est déjà chargé (chaînes, guide,
/// grille de la page Replay) : aucune demande nouvelle, sinon rien.
NextProgramme? Function(PlayItem item) liveNextProgramme(Ref ref) => (item) {
  final slot = item.replay;
  if (slot == null || !ref.read(liveCatalogProvider.exists)) return null;
  final groups = ref.read(liveGroupsProvider).value;
  // La chaîne de la liste, pas sa version : la grille de la page Replay est
  // gardée pour elle.
  final channel = groups?.find(item.id);
  if (groups == null || channel == null) return null;
  final grid = channelReplayProvider(channel);
  final next = nextProgrammeAfter(
    slot,
    [
      if (ref.read(guideProvider.exists))
        ...?ref.read(replayGuideProvider).programmes[channel.epgChannelId],
      if (ref.read(grid.exists)) ...?ref.read(grid).value,
    ],
    archiveDays: channel.archiveDays,
    now: ref.read(guideNowProvider)(),
  );
  if (next == null) return null;
  final p = next.programme;
  final replay = replayItem(
    channel,
    Programme(
      start: p.start,
      stop: p.stop,
      title: p.title,
      // ponytail: un programme du guide n'a pas l'heure du serveur : celle
      // du replay qui finit à son début, fausse seulement au changement
      // d'heure ; prendre celle de la grille ([withServerOffset]) s'il faut.
      serverOffset: p.serverOffset ?? slot.serverOffset,
    ),
  );
  if (!next.live) return (item: replay, live: null);
  final channels =
      groups.channelsOf(channel.categoryId) ??
      groups.catalog.byCategory[channel.categoryId] ??
      [channel];
  return (
    item: replay,
    live: (context) => replaceWithLivePlayer(context, channel, channels),
  );
};

/// Remplace l'écran courant (le lecteur d'un replay) par le lecteur du
/// direct de [channel] : pas de lecteur empilé sur un lecteur. La fermeture
/// du replay arrête son flux ; le direct ferme d'abord le flux courant
/// (`Playback`) : un seul à la fois.
void replaceWithLivePlayer(
  BuildContext context,
  Channel channel,
  List<Channel> channels,
) => unawaited(
  Navigator.of(context).pushReplacement(
    MaterialPageRoute<Channel>(
      builder: (_) => LivePlayerScreen(channel: channel, channels: channels),
    ),
  ),
);
