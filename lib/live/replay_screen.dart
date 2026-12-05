import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'channel.dart';

/// Ouvre la page Replay de [channel] ; rend la chaîne au retour, pour lui
/// rendre le focus dans la liste.
Future<Channel?> openReplay(BuildContext context, Channel channel) async {
  await Navigator.of(context).push(
    MaterialPageRoute<void>(builder: (_) => ReplayScreen(channel: channel)),
  );
  return channel;
}

/// Programmes passés d'une chaîne à archive, jour par jour.
class ReplayScreen extends ConsumerStatefulWidget {
  const ReplayScreen({super.key, required this.channel});

  final Channel channel;

  @override
  ConsumerState<ReplayScreen> createState() => _ReplayScreenState();
}

class _ReplayScreenState extends ConsumerState<ReplayScreen> {
  @override
  Widget build(BuildContext context) => Scaffold(
    key: const ValueKey('live.replay'),
    appBar: AppBar(title: Text(widget.channel.name)),
  );
}
