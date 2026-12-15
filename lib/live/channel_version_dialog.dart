import 'package:flutter/material.dart';

import '../confirm.dart';
import '../focus_ring.dart';
import 'channel.dart';
import 'channel_groups.dart';

/// Demande quelle version de [channel] regarder ; rend son id, `null` si
/// la fenêtre est fermée sans choisir (Retour, Échap). Le focus va sur
/// [current], cochée si elle [playing] (ouverte depuis le lecteur).
Future<String?> showVersionDialog(
  BuildContext context,
  Channel channel, {
  required Channel current,
  bool playing = false,
}) => showDialog<String>(
  context: context,
  builder: (context) => IgnoreHeldOk(
    child: SimpleDialog(
      key: const ValueKey('live.version'),
      title: Text(channel.name),
      children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(24, 0, 24, 8),
          child: Text('Ton choix est gardé pour cette chaîne.'),
        ),
        for (final MapEntry(key: id, value: label) in versionLabels(
          channel,
        ).entries)
          ListTile(
            key: ValueKey('live.version.$id'),
            autofocus: id == current.id,
            contentPadding: const EdgeInsets.symmetric(horizontal: 24),
            title: FocusRing(child: Text(label)),
            trailing: playing && id == current.id
                ? const Icon(Icons.check, semanticLabel: 'En cours')
                : null,
            onTap: () => Navigator.pop(context, id),
          ),
      ],
    ),
  ),
);

/// Bouton « Version » du lecteur : dans les barres, et en toutes lettres
/// ([text]) à côté de « Réessayer » quand la version choisie est refusée.
/// [onClosed] suit la fin de [onPressed] si le bouton est toujours là : les
/// barres ont pu se masquer sous la fenêtre, qui lui rend le focus.
class VersionButton extends StatelessWidget {
  const VersionButton({
    super.key,
    required this.onPressed,
    this.onClosed,
    this.text = false,
  });

  final Future<void> Function() onPressed;
  final VoidCallback? onClosed;
  final bool text;

  Future<void> _press(BuildContext context) async {
    await onPressed();
    if (context.mounted) onClosed?.call();
  }

  @override
  Widget build(BuildContext context) => text
      ? OutlinedButton(
          key: const ValueKey('live.player.version'),
          onPressed: () => _press(context),
          child: const Text('Version'),
        )
      : IconButton(
          key: const ValueKey('live.player.version'),
          tooltip: 'Version',
          icon: const Icon(Icons.high_quality),
          onPressed: () => _press(context),
        );
}
