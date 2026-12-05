import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../server/status_views.dart';
import '../library/library.dart';
import 'next_episode_panel.dart';
import 'playback.dart';
import 'player_controls.dart';

/// Ce que le lecteur montre : la vidéo, puis les contrôles, le chargement et
/// l'encart de l'épisode suivant, ou l'erreur. L'état reste dans
/// `PlayerScreen`, qui crée et libère les nœuds de focus.
class PlayerView extends StatelessWidget {
  const PlayerView({
    super.key,
    required this.playback,
    required this.title,
    this.subtitle,
    required this.fill,
    required this.fullscreen,
    required this.volume,
    required this.opening,
    required this.error,
    required this.next,
    required this.secondsLeft,
    required this.playNowFocus,
    required this.onToggleFill,
    required this.onToggleFullscreen,
    required this.onExit,
    required this.onBack,
    required this.onRetry,
    required this.onPlayNext,
    required this.onCancelNext,
    this.length,
    this.onSeek,
  });

  final Playback playback;
  final String title;

  /// Seconde partie du titre (`playerTitle`).
  final String? subtitle;
  final bool fill;

  /// `null` : pas de bouton plein écran (mobile).
  final bool? fullscreen;
  final bool volume;
  final bool opening;
  final String? error;
  final ({PlayItem item, String? image})? next;
  final int secondsLeft;
  final FocusNode playNowFocus;
  final VoidCallback onToggleFill;
  final VoidCallback onToggleFullscreen;
  final VoidCallback onExit;

  /// Échap hors des contrôles : plein écran d'abord, puis le lecteur.
  final VoidCallback onBack;
  final VoidCallback onRetry;
  final VoidCallback onPlayNext;
  final VoidCallback onCancelNext;

  /// Durée affichée par la barre (`PlayerProgressBar.length`).
  final Duration? length;

  /// Un saut demandé (`PlayerControls.onSeek`).
  final VoidCallback? onSeek;

  @override
  Widget build(BuildContext context) {
    final error = this.error;
    final next = this.next;
    final escape = <ShortcutActivator, VoidCallback>{
      const SingleActivator(LogicalKeyboardKey.escape): onBack,
    };
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          PlayerVideo(playback: playback, fill: fill),
          if (error != null)
            CallbackShortcuts(
              bindings: escape,
              // Texte blanc sur le fond noir du lecteur.
              child: DefaultTextStyle.merge(
                style: const TextStyle(color: Colors.white),
                child: ErrorView(
                  key: const ValueKey('player.error'),
                  message: error,
                  onRetry: onRetry,
                  onExit: onExit,
                ),
              ),
            )
          else ...[
            PlayerControls(
              player: playback.player,
              title: title,
              subtitle: subtitle,
              fill: fill,
              onToggleFill: onToggleFill,
              fullscreen: fullscreen,
              onToggleFullscreen: onToggleFullscreen,
              onExit: onExit,
              volume: volume,
              length: length,
              onSeek: onSeek,
            ),
            // Aussi pendant un saut lointain : l'image peut mettre ~10 s à
            // revenir (`Docs/REPLAY.md` point 5).
            StreamBuilder<bool>(
              stream: playback.player.stream.buffering,
              initialData: playback.player.state.buffering,
              builder: (context, buffering) =>
                  opening || (buffering.data ?? false)
                  ? const IgnorePointer(
                      child: Center(child: CircularProgressIndicator()),
                    )
                  : const SizedBox.shrink(),
            ),
            if (next != null)
              Align(
                alignment: Alignment.bottomRight,
                // Le focus est sur l'encart, hors des contrôles : Échap doit
                // quand même quitter.
                child: CallbackShortcuts(
                  bindings: escape,
                  child: NextEpisodePanel(
                    label: next.item.isReplay
                        ? 'Programme suivant'
                        : 'Épisode suivant',
                    title: next.item.title,
                    image: next.image ?? next.item.poster,
                    secondsLeft: secondsLeft,
                    playNowFocus: playNowFocus,
                    onPlayNow: onPlayNext,
                    onCancel: onCancelNext,
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }
}

/// L'image de [playback], sans contrôles de media_kit ; [fill] : remplit
/// l'écran, quitte à rogner. Partagée avec le lecteur du direct.
class PlayerVideo extends StatelessWidget {
  const PlayerVideo({super.key, required this.playback, required this.fill});

  final Playback playback;
  final bool fill;

  @override
  Widget build(BuildContext context) => Video(
    controller: playback.controller,
    controls: NoVideoControls,
    fit: fill ? BoxFit.cover : BoxFit.contain,
    // Le lecteur gère lui-même l'arrière-plan (`_onHide` des écrans).
    pauseUponEnteringBackgroundMode: false,
  );
}
