import 'package:flutter/material.dart';

import '../focus_scroll.dart';
import 'guide_layout.dart';

/// Décalages qui montrent la case [slot] de [row] depuis les positions [h]
/// et [v] ; [at] impose celui de l'horizontale.
(double, double) guideOffsets(
  GuideLayout layout,
  ScrollPosition h,
  ScrollPosition v,
  int row,
  int slot, {
  double? at,
}) {
  final dx =
      (at ??
              GuideLayout.reveal(
                h.pixels,
                h.viewportDimension,
                layout.left(row, slot),
                layout.right(row, slot),
              ))
          .clamp(h.minScrollExtent, h.maxScrollExtent);
  final dy = GuideLayout.reveal(
    v.pixels,
    v.viewportDimension,
    row * GuideLayout.rowHeight,
    (row + 1) * GuideLayout.rowHeight,
  ).clamp(v.minScrollExtent, v.maxScrollExtent);
  return (dx, dy);
}

/// Mène la grille aux décalages demandés et, avec [focus], donne le focus à
/// la case : en glissant si elle est construite ([node]) et [animate], sinon
/// d'un saut, puis [focusWhenBuilt] à l'image suivante.
void scrollGuide(
  (ScrollPosition, double) horizontal,
  (ScrollPosition, double) vertical, {
  required FocusNode? node,
  required bool focus,
  required bool animate,
  required VoidCallback focusWhenBuilt,
}) {
  final (h, dx) = horizontal;
  final (v, dy) = vertical;
  if (!focus) {
    h.jumpTo(dx);
    v.jumpTo(dy);
    return;
  }
  if (animate && node != null) {
    node.requestFocus();
    for (final (position, to) in [horizontal, vertical]) {
      if (position.pixels != to) {
        position.animateTo(
          to,
          duration: focusScrollDuration,
          curve: focusScrollCurve,
        );
      }
    }
    return;
  }
  // La case n'est pas construite : on y saute, elle prend le focus à
  // l'image suivante.
  h.jumpTo(dx);
  v.jumpTo(dy);
  WidgetsBinding.instance.addPostFrameCallback((_) => focusWhenBuilt());
}
