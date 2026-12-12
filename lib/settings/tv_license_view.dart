import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// La page « Licences » de Flutter, utilisable à la télécommande. À deux
/// volets (dès 840 dp, donc sur une TV), rien dans le texte ne prend le focus :
/// il ne défile pas. Sous 840 dp, elle passe en pages successives, et haut et
/// bas font défiler le texte quand le focus n'a plus où aller.
class TvLicensePage extends StatelessWidget {
  const TvLicensePage({super.key, required this.child});

  /// La [LicensePage].
  final Widget child;

  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    final direction = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => TraversalDirection.up,
      LogicalKeyboardKey.arrowDown => TraversalDirection.down,
      _ => null,
    };
    final focus = FocusManager.instance.primaryFocus;
    if (event is KeyUpEvent || direction == null || focus == null) {
      return KeyEventResult.ignored;
    }
    if (focus.focusInDirection(direction)) return KeyEventResult.handled;
    final controller = PrimaryScrollController.maybeOf(focus.context!);
    if (controller == null || !controller.hasClients) {
      return KeyEventResult.ignored;
    }
    final position = controller.position;
    final step = direction == TraversalDirection.up ? -1 : 1;
    position.jumpTo(
      (position.pixels + step * position.viewportDimension / 3).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      ),
    );
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 800),
          child: Focus(
            canRequestFocus: false,
            skipTraversal: true,
            onKeyEvent: _onKey,
            child: child,
          ),
        ),
      ),
    );
  }
}
