import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../television.dart';
import 'channel.dart';
import 'guide.dart';
import 'guide_column_card.dart';
import 'guide_column_view.dart';
import 'guide_columns.dart';
import 'guide_detail_dialog.dart';
import 'live_player_screen.dart';
import 'live_providers.dart';
import 'replay_providers.dart';

/// Le guide en colonnes (D-131) : une colonne par chaîne, des cartes de même
/// taille, chaque colonne ouverte sur son programme en cours.
///
/// À la télécommande, ↑ ↓ passent au programme d'avant ou d'après, ↑ finit
/// à l'en-tête de la chaîne puis à [above] ; ← → vont à la chaîne voisine,
/// sur son programme en cours. Le focus est tenu par la place ([ColumnSpot]),
/// pas par un nœud : la carte visée peut ne pas être construite encore.
class GuideColumnsView extends ConsumerStatefulWidget {
  const GuideColumnsView({
    super.key,
    required this.categoryId,
    required this.above,
  });

  final String categoryId;

  /// Bouton du guide où mène ↑ depuis un en-tête.
  final FocusNode above;

  static const _width = 220.0;

  /// Deux colonnes entières sur un téléphone en portrait.
  static double widthIn(double available) =>
      available < railMinWidth ? available / 2 : _width;

  @override
  ConsumerState<GuideColumnsView> createState() => GuideColumnsViewState();
}

class GuideColumnsViewState extends ConsumerState<GuideColumnsView> {
  final _horizontal = ScrollController();
  final _built = <String, GuideColumnState>{};
  late final _spots = ColumnSpots(
    onFocused: _hold,
    onOpen: _open,
    toHeader: (channel) => _show(headerSpot(channel)),
  );

  /// Place tenue, et le rang de sa colonne (si la chaîne disparaît).
  ColumnSpot? _held;
  var _column = 0;
  var _width = GuideColumnsView._width;

  GuideColumns get _guide => ref.read(guideColumnsProvider(widget.categoryId));
  DateTime _now() => ref.read(guideNowProvider)();
  FocusNode? get _heldNode => _spots.nodes[_held];
  bool get _hasFocus => _heldNode?.hasPrimaryFocus ?? false;

  @override
  void initState() {
    super.initState();
    _afterFrame(() {
      goNow();
      _askPast();
    });
  }

  @override
  void dispose() {
    _horizontal.dispose();
    super.dispose();
  }

  void _afterFrame(VoidCallback action) {
    WidgetsBinding.instance
      ..addPostFrameCallback((_) {
        if (mounted) action();
      })
      ..ensureVisualUpdate();
  }

  void _hold(ColumnSpot spot) {
    _held = spot;
    final i = _guide.channels.indexWhere((c) => c.id == spot.channel);
    if (i >= 0) _column = i;
  }

  /// « Maintenant » (et l'ouverture) : le programme en cours de la colonne
  /// tenue, en haut.
  void goNow() {
    final at = _guide.locate(_held, _column, _now());
    if (at != null) _showCurrent(at.column, animate: false);
  }

  /// Le focus revient à la place tenue (↓ depuis les boutons), à [spot]
  /// (retour d'un détail ou du lecteur), ou à celle qui l'a remplacée.
  void restore([ColumnSpot? spot]) {
    final at = _guide.locate(spot ?? _held, _column, _now());
    if (at != null) _show(at.spot, animate: false);
  }

  void _showCurrent(int column, {bool animate = true}) {
    final guide = _guide;
    final spot = programmeSpot(
      guide.channels[column],
      guide.current(column, _now()),
    );
    _show(spot, top: true, animate: animate);
  }

  /// Tient [spot], le montre et lui donne le focus : en glissant si sa carte
  /// est construite et [animate], sinon d'un saut.
  void _show(ColumnSpot spot, {bool top = false, bool animate = true}) {
    _hold(spot);
    final node = _heldNode;
    final glide = animate && node != null;
    if (_horizontal.hasClients) {
      final h = _horizontal.position;
      final left = _column * _width;
      scrollTo(
        h,
        revealBand(
          h.pixels,
          h.viewportDimension,
          left,
          left + _width,
        ).clamp(h.minScrollExtent, h.maxScrollExtent),
        animate: glide,
      );
    }
    _scrollColumn(top: top, animate: glide);
    glide ? node.requestFocus() : _afterFrame(() => _focus(spot, top: top));
  }

  /// Largeur des colonnes pour [available], qui change quand l'appareil
  /// tourne, même sous le lecteur (en paysage). Replacées pendant la mise en
  /// page : aucune image décalée, et la carte tenue garde le focus.
  void _resize(double available, int columns) {
    final before = _width;
    _width = GuideColumnsView.widthIn(available);
    if (!_horizontal.hasClients) return;
    final h = _horizontal.position;
    if (!h.haveDimensions || h.viewportDimension == available) return;
    h.correctPixels(
      resizedOffset(
        h.pixels,
        from: (extent: h.viewportDimension, width: before),
        to: (extent: available, width: _width),
        held: _column,
        columns: columns,
      ),
    );
  }

  void _scrollColumn({required bool top, required bool animate}) {
    final held = _held!;
    final index = _guide.indexOf(_column, held.start);
    if (held.header || index == null) return;
    _built[held.channel]?.show(index, top: top, animate: animate);
  }

  /// Le focus à [spot] dès qu'elle est construite : sa colonne peut l'être à
  /// l'image suivante, et sa carte à celle d'après. Elle est tenue de
  /// nouveau : un écran qui se ferme rend d'abord le focus à l'ancienne.
  void _focus(ColumnSpot spot, {required bool top, int tries = 3}) {
    _hold(spot);
    if (_heldNode case final node?) return node.requestFocus();
    if (tries == 0) return;
    _scrollColumn(top: top, animate: false);
    _afterFrame(() => _focus(spot, top: top, tries: tries - 1));
  }

  /// Guide relu, chaînes changées ou passé arrivé : la place tenue garde le
  /// focus si elle l'avait. Sinon rien ne bouge : au doigt, la vue peut être
  /// loin d'elle.
  void _changed(GuideColumns? before, GuideColumns after) {
    final focused = _hasFocus;
    // Le passé s'ajoute au-dessus, hors de la vue : rien à replacer.
    final sameGuide =
        before != null &&
        identical(before.guide, after.guide) &&
        identical(before.channels, after.channels);
    _afterFrame(() {
      _askPast();
      // Sous un autre écran, `restore` suivra son retour.
      if (!focused || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
      if (sameGuide && _hasFocus) return;
      restore();
    });
  }

  /// Demande le passé des colonnes en vue dont le haut approche, quand la
  /// vue se pose (`GuidePast`).
  void _askPast() {
    if (!_horizontal.hasClients) return;
    final guide = _guide;
    final h = _horizontal.position;
    final first = (h.pixels / _width + 0.01).floor();
    final end = ((h.pixels + h.viewportDimension) / _width - 0.01).ceil();
    ref.read(guidePastProvider.notifier).show([
      for (final (i, channel) in guide.channels.indexed)
        if (i >= first &&
            i < end &&
            (_built[channel.id]?.nearTop ?? false) &&
            guide.missesPast(i))
          channel,
    ]);
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    final direction = arrowDirection(event);
    if (direction == null) return KeyEventResult.ignored;
    final held = _held;
    // Le focus est en route vers la place tenue.
    if (held == null || !_hasFocus) return KeyEventResult.handled;
    final guide = _guide;
    final channel = guide.channels[_column];
    switch (direction) {
      case TraversalDirection.left || TraversalDirection.right:
        final to = _column + (direction == TraversalDirection.left ? -1 : 1);
        if (to < 0 || to >= guide.channels.length) break;
        held.header ? _show(headerSpot(guide.channels[to])) : _showCurrent(to);
      case TraversalDirection.up when held.header:
        widget.above.requestFocus();
      case TraversalDirection.down when held.header:
        _showCurrent(_column);
      case TraversalDirection.up || TraversalDirection.down:
        final step = direction == TraversalDirection.up ? -1 : 1;
        final to = (guide.indexOf(_column, held.start) ?? 0) + step;
        final list = guide.programmes(_column);
        if (to < 0) {
          _show(headerSpot(channel));
        } else if (to < list.length) {
          _show(programmeSpot(channel, list[to]));
        }
    }
    return KeyEventResult.handled;
  }

  Future<void> _open(
    ColumnSpot spot,
    Channel channel,
    Programme? programme,
  ) async {
    _hold(spot);
    if (programme != null) {
      final live = await openProgramme(
        context,
        ref,
        channel,
        programme,
        _now(),
      );
      if (!mounted) return;
      if (!live) return restore(spot);
    }
    final last = await openLivePlayer(context, ref, channel, _guide.channels);
    if (!mounted) return;
    // La dernière chaîne regardée, si elle est encore dans la liste.
    final watched = last != null && _guide.channels.any((c) => c.id == last.id);
    restore(watched ? headerSpot(last) : spot);
  }

  @override
  Widget build(BuildContext context) {
    // Vit avec la vue : ses demandes s'arrêtent quand elle se ferme.
    ref.listen(guidePastProvider, (_, _) {});
    ref.listen(guideColumnsProvider(widget.categoryId), _changed);
    final guide = ref.watch(guideColumnsProvider(widget.categoryId));
    return LayoutBuilder(
      builder: (context, constraints) {
        _resize(constraints.maxWidth, guide.channels.length);
        return Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: _onKey,
          child: ScrollConfiguration(
            // À la souris aussi, comme la grille.
            behavior: ScrollConfiguration.of(context)
                .copyWith(dragDevices: PointerDeviceKind.values.toSet()),
            child: NotificationListener<ScrollUpdateNotification>(
              onNotification: (_) {
                _askPast();
                return false;
              },
              child: ListView.builder(
                key: const ValueKey('live.columns'),
                controller: _horizontal,
                scrollDirection: Axis.horizontal,
                itemExtent: _width,
                itemCount: guide.channels.length,
                itemBuilder: (_, i) => GuideColumn(
                  key: ValueKey(guide.channels[i].id),
                  channel: guide.channels[i],
                  programmes: guide.programmes(i),
                  spots: _spots,
                  built: _built,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
