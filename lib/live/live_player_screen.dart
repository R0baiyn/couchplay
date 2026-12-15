import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../library/library_store.dart';
import '../orientation.dart';
import '../player/audio_focus.dart';
import '../player/mobile_fullscreen.dart';
import '../player/playback.dart';
import '../player/player_request.dart';
import '../player/player_view.dart';
import '../player/stream_holds.dart';
import '../server/status_views.dart';
import '../television.dart';
import 'channel.dart';
import 'channel_favorite.dart';
import 'channel_groups.dart';
import 'channel_version_dialog.dart';
import 'live_banner.dart';
import 'live_controls.dart';
import 'live_tuner.dart';

/// Lecteur du direct : la chaîne [channel], zapping dans [channels] (la liste
/// d'où l'on vient). Chaque chaîne qui démarre va en tête des récentes. Un seul flux à la fois (`Playback`), téléchargements
/// mis en pause si le serveur refuse le flux pendant l'un d'eux (D-036).
/// Fermé, il rend la dernière chaîne affichée à qui l'a ouvert.
class LivePlayerScreen extends ConsumerStatefulWidget {
  const LivePlayerScreen({
    super.key,
    required this.channel,
    required this.channels,
  });

  final Channel channel;
  final List<Channel> channels;

  @override
  ConsumerState<LivePlayerScreen> createState() => _LivePlayerScreenState();
}

class _LivePlayerScreenState extends ConsumerState<LivePlayerScreen> {
  late final Playback _playback = ref.read(playbackProvider);

  /// Lus dans initState : `ref` n'est plus utilisable dans dispose.
  late final StreamHolds _holds;
  late final LiveTuner _tuner;
  late final AudioFocus _audio;
  late final AppLifecycleListener _lifecycle;
  late final StreamSubscription<bool> _completed;

  static final _mobile = Platform.isAndroid || Platform.isIOS;

  /// Ticket de notre dernière ouverture : l'arrêt de cet écran ne coupe que
  /// notre flux.
  int? _ticket;

  /// Dernière version dont le flux a été demandé : au zapping, la chaîne
  /// suivante prend la même qualité.
  Channel? _version;
  var _fill = false;
  var _fullscreen = false;

  @override
  void initState() {
    super.initState();
    _holds = StreamHolds.read(ref);
    _tuner = LiveTuner(
      channels: widget.channels,
      start: widget.channel,
      open: _open,
      connectionsFull: ref.read(connectionsFullProvider),
      // Une chaîne a vraiment démarré, d'où que vienne le lecteur (liste,
      // grille, accueil, recherche) : en tête des récentes du compte.
      onWatched: (channel) {
        if (mounted) recordRecentChannel(ref, channel);
      },
    );
    // Un direct ne finit pas : une fin de fichier est une coupure.
    _completed = _playback.player.stream.completed.listen((completed) {
      if (completed && _ticket == _playback.ticket) _tuner.lost();
    });
    _audio = AudioFocus(
      playing: _playback.player.stream.playing,
      pause: _playback.player.pause,
    );
    _lifecycle = AppLifecycleListener(onHide: _onHide);
    _tuner.start();
  }

  /// Version à ouvrir de [channel]. Lue à chaque fois, sans rien enregistrer.
  Channel _versionOf(Channel channel) =>
      versionToPlay(channel, ref.read(libraryProvider), previous: _version);

  /// Bouton « Version », sur la chaîne affichée : une autre version est
  /// gardée, puis la chaîne rouverte (le flux d'avant fermé d'abord).
  Future<void> _chooseVersion() async {
    final channel = _tuner.channel;
    final id = await showVersionDialog(
      context,
      channel,
      current: _versionOf(channel),
      playing: !_tuner.previewing,
    );
    if (id == null || !mounted || id == _versionOf(channel).id) return;
    unawaited(
      ref
          .read(libraryProvider.notifier)
          .chooseChannelVersion(id, channel.versionIds),
    );
    _tuner.retry();
  }

  Future<void> _open(Channel channel, bool Function() current) async {
    final version = _versionOf(channel);
    final request = await streamRequest(
      ref,
      title: channel.name,
      uri: (client) => client.liveStreamUri(version.id),
    );
    // La résolution de l'adresse peut durer plus que l'attente du zapping :
    // une chaîne quittée entre-temps n'ouvre plus rien.
    if (!mounted || !current()) throw const PlaybackAbandoned();
    if (request == null) {
      _exit();
      throw const PlaybackAbandoned();
    }
    _version = version;
    await _holds.open(_playback, request, opened: (ticket) => _ticket = ticket);
  }

  /// Sur mobile, passer l'app en arrière-plan arrête le flux tout de suite,
  /// puis quitte le lecteur (comme pour un film).
  void _onHide() {
    if (!_mobile || !mounted) return;
    // Plus de zapping ni de reconnexion en attente : rien ne rouvre le flux
    // en arrière-plan avant la fin de la fermeture.
    _tuner.stop();
    if (_ticket case final ticket?) unawaited(_holds.stop(_playback, ticket));
    final route = ModalRoute.of(context);
    final navigator = Navigator.of(context);
    if (route != null && route.isActive) {
      navigator.popUntil((r) => r == route);
      _exit();
    }
  }

  void _exit() => Navigator.maybePop(context);

  Future<void> _setFullscreen(bool on) async {
    setState(() => _fullscreen = on);
    await (on ? defaultEnterNativeFullscreen() : defaultExitNativeFullscreen());
  }

  void _toggleFullscreen() {
    if (!_mobile) unawaited(_setFullscreen(!_fullscreen));
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _tuner.dispose();
    unawaited(_completed.cancel());
    unawaited(_audio.dispose());
    if (_ticket case final ticket?) unawaited(_holds.stop(_playback, ticket));
    if (_fullscreen) unawaited(defaultExitNativeFullscreen());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final phone = ref.watch(phoneProvider);
    final television = ref.watch(televisionProvider);
    final view = Scaffold(
      key: const ValueKey('live.player'),
      backgroundColor: Colors.black,
      body: ListenableBuilder(
        listenable: _tuner,
        builder: (context, _) {
          final error = _tuner.error;
          final channel = _tuner.channel;
          final several = channel.versions.length > 1;
          // Pendant l'aperçu, la chaîne affichée ne joue pas encore.
          final version = several && !_tuner.previewing
              ? versionLabels(channel)[_versionOf(channel).id]
              : null;
          return Stack(
            fit: StackFit.expand,
            children: [
              PlayerVideo(playback: _playback, fill: _fill),
              if (error != null)
                // On zappe aussi depuis le message, et Échap quitte.
                // ↑ ↓ aussi : ses boutons sont côte à côte, et une
                // télécommande n'a souvent pas de touches CH.
                CallbackShortcuts(
                  bindings: {
                    const SingleActivator(LogicalKeyboardKey.channelUp): () =>
                        _tuner.zap(1),
                    const SingleActivator(LogicalKeyboardKey.channelDown): () =>
                        _tuner.zap(-1),
                    const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
                        _tuner.zap(1),
                    const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
                        _tuner.zap(-1),
                    const SingleActivator(LogicalKeyboardKey.escape): _exit,
                  },
                  child: DefaultTextStyle.merge(
                    style: const TextStyle(color: Colors.white),
                    child: ErrorView(
                      key: const ValueKey('live.player.error'),
                      message:
                          '${channelLabel(channel, version: version)}'
                          '\n\n$error',
                      onRetry: _tuner.retry,
                      onExit: _exit,
                      // Sinon, une version choisie que le serveur refuse ne
                      // pourrait plus être changée.
                      action: several
                          ? VersionButton(onPressed: _chooseVersion, text: true)
                          : null,
                    ),
                  ),
                )
              else ...[
                LiveControls(
                  tuner: _tuner,
                  player: _playback.player,
                  television: television,
                  version: version,
                  onVersion: several ? _chooseVersion : null,
                  fill: _fill,
                  onToggleFill: () => setState(() => _fill = !_fill),
                  fullscreen: _mobile ? null : _fullscreen,
                  onToggleFullscreen: _toggleFullscreen,
                  // La flèche retour quitte la chaîne, même en plein écran
                  // (dispose en sort) ; Échap quitte d'abord le plein écran.
                  onExit: _exit,
                ),
                if (_tuner.opening)
                  const IgnorePointer(
                    child: Center(
                      child: CircularProgressIndicator(
                        key: ValueKey('live.player.opening'),
                      ),
                    ),
                  ),
              ],
            ],
          );
        },
      ),
    );
    return PopScope<Channel>(
      canPop: false,
      // Toute sortie (retour, Échap, bouton) rend la chaîne affichée.
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) Navigator.pop(context, _tuner.channel);
      },
      child: _mobile ? MobileFullscreen(phone: phone, child: view) : view,
    );
  }
}

/// Ouvre le lecteur du direct sur [channel], zapping dans [channels] ; rend
/// la dernière chaîne affichée. Une chaîne à plusieurs versions, sans choix
/// gardé, demande d'abord laquelle (D-131) ; fermée sans choisir, rien ne
/// s'ouvre (`null`).
Future<Channel?> openLivePlayer(
  BuildContext context,
  WidgetRef ref,
  Channel channel,
  List<Channel> channels,
) async {
  final library = ref.read(libraryProvider);
  final ids = channel.versionIds;
  if (ids.length > 1 && library.chosenVersion(ids) == null) {
    final id = await showVersionDialog(
      context,
      channel,
      current: versionToPlay(channel, library),
    );
    if (id == null || !context.mounted) return null;
    unawaited(ref.read(libraryProvider.notifier).chooseChannelVersion(id, ids));
  }
  return Navigator.of(context).push<Channel>(
    MaterialPageRoute(
      builder: (_) => LivePlayerScreen(channel: channel, channels: channels),
    ),
  );
}
