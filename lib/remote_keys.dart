import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'television.dart';

/// Télécommande : OK maintenu ouvre le menu de la tuile (les répétitions de
/// la touche ne sont plus des clics), OK appuyé ouvre la fiche au relâchement,
/// la touche Menu ouvre le menu. Sans menu, OK reste un appui court et ses
/// répétitions sont ignorées. Sert aussi aux rangées de chaînes.
///
/// Un clavier d'ordinateur (émulateur) peut répéter une touche tenue en
/// paires relâchement et appui : un appui qui suit aussitôt un maintien
/// n'ouvre pas la fiche.
class RemoteKeys extends StatefulWidget {
  const RemoteKeys({
    super.key,
    required this.onTap,
    required this.onMenu,
    required this.child,
  });

  final VoidCallback onTap;
  final VoidCallback? onMenu;
  final Widget child;

  @override
  State<RemoteKeys> createState() => _RemoteKeysState();
}

class _RemoteKeysState extends State<RemoteKeys> {
  /// OK enfoncé, ni relâché ni maintenu : la fiche s'ouvre au relâchement.
  var _pressed = false;

  /// Cet appui fait partie d'un maintien : son relâchement n'ouvre rien.
  var _held = false;

  /// Court après le relâchement d'un maintien : un appui qui arrive pendant
  /// en fait encore partie (sa répétition rouvre quand même le menu).
  Timer? _release;

  @override
  void dispose() {
    _release?.cancel();
    super.dispose();
  }

  /// Focus parti (le menu a ouvert un dialogue) : la fin du maintien ira
  /// ailleurs, le prochain appui ici est un nouveau. Focus arrivé pendant
  /// qu'OK est enfoncé (le guide en colonnes mène d'une carte à son
  /// en-tête) : la fin de ce maintien n'ouvre rien ici.
  void _onFocusChange(bool focused) {
    _release?.cancel();
    _pressed = false;
    _held = focused && HardwareKeyboard.instance.logicalKeysPressed.any(_isOk);
  }

  static bool _isOk(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.select ||
      key == LogicalKeyboardKey.enter ||
      key == LogicalKeyboardKey.numpadEnter;

  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    final onMenu = widget.onMenu;
    final key = event.logicalKey;
    if (onMenu != null &&
        key == LogicalKeyboardKey.contextMenu &&
        event is KeyDownEvent) {
      onMenu();
      return KeyEventResult.handled;
    }
    if (!_isOk(key)) return KeyEventResult.ignored;
    if (onMenu == null) {
      // Un appui court reste celui d'InkWell ; ses répétitions sont avalées.
      return event is KeyRepeatEvent
          ? KeyEventResult.handled
          : KeyEventResult.ignored;
    }
    switch (event) {
      case KeyDownEvent():
        _pressed = true;
        _held = _release?.isActive ?? false;
      case KeyRepeatEvent():
        // Maintenu : le menu s'ouvre sans attendre le relâchement. Son
        // dialogue avale la fin du maintien (voir `confirm`).
        if (_pressed) {
          _pressed = false;
          _held = true;
          onMenu();
        }
      case KeyUpEvent():
        final tap = _pressed && !_held;
        _pressed = false;
        if (_held) {
          _release?.cancel();
          _release = Timer(heldKeyGap, () {});
        }
        if (tap) widget.onTap();
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onKeyEvent: _onKey,
    onFocusChange: _onFocusChange,
    child: widget.child,
  );
}
