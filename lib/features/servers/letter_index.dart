// This file is part of Kumo.
// Copyright (C) 2026 Nam <namicedtea@gmail.com>
// SPDX-License-Identifier: GPL-3.0-or-later
// See the LICENSE file at the app root for the full notice.

/// The `#`, A–Z strip beside a listing sorted by name, and the arithmetic
/// that turns a letter into a place in that listing.
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show HapticFeedback;

import '../../app/tokens.dart';
import '../../l10n/app_localizations.dart';
import '../../servers/media_library_source.dart';

/// A place a grid is asked to scroll to. The serial makes a second request
/// for the same index a new one.
typedef GridReveal = ({int index, int serial});

/// A letter a listing is asked to scroll to, with the same kind of serial.
typedef LetterJump = ({String letter, int serial});

/// The strip's letters, in the order a name sort puts them.
const List<String> indexLetters = <String>[
  '#', 'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'K', 'L', 'M', //
  'N', 'O', 'P', 'Q', 'R', 'S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z',
];

/// Where [name] falls on the strip: 1–26 for a leading A–Z, 0 (`#`) for
/// anything else — a digit, a symbol, a letter outside A–Z.
int letterRank(String name) {
  if (name.isEmpty) return 0;
  final c = name.codeUnitAt(0) | 0x20; // ASCII lower case
  return c >= 0x61 && c <= 0x7a ? c - 0x60 : 0;
}

/// The name the server sorted [item] by: its `SortName`, which drops a
/// leading "The" and pads numbers, so "The Witcher" sits under W. The title
/// stands in when the server sent none — and always under [keepArticles],
/// where the server sorted by the title as written.
String sortKeyOf(ServerItem item, {bool keepArticles = false}) =>
    keepArticles ? item.title : item.sortName ?? item.title;

/// The first of [items] at or past [letter] in the listing's direction, or
/// null when none of those loaded so far is — the place may be on a page
/// not fetched yet.
int? letterIndexIn(
  List<ServerItem> items,
  String letter, {
  bool descending = false,
  bool keepArticles = false,
}) {
  final target = indexLetters.indexOf(letter);
  for (var i = 0; i < items.length; i++) {
    final rank = letterRank(sortKeyOf(items[i], keepArticles: keepArticles));
    if (descending ? rank <= target : rank >= target) return i;
  }
  return null;
}

/// Scrolls [controller] until the child holding [key] is built, then brings
/// it to the top. Rows are built lazily, so a far one has no context until
/// the list is near it: the first jumps are estimates from its share of the
/// list, each one closer, and the last is exact.
Future<void> revealKeyed(
  ScrollController controller,
  GlobalKey key, {
  required int index,
  required int count,
}) async {
  for (var attempt = 0; attempt < 6; attempt++) {
    final target = key.currentContext;
    if (target != null && target.mounted) {
      await Scrollable.ensureVisible(target);
      return;
    }
    if (!controller.hasClients) return;
    final position = controller.position;
    final whole = position.maxScrollExtent + position.viewportDimension;
    position.jumpTo(
      (whole * index / count).clamp(0.0, position.maxScrollExtent),
    );
    await WidgetsBinding.instance.endOfFrame;
  }
}

/// The `#`, A–Z strip down the right of a listing sorted by name. A tap
/// scrolls to the first title under that letter, and a drag runs down the
/// strip scrolling as it goes, the way a phone's contacts list does.
class LetterIndexBar extends StatefulWidget {
  const LetterIndexBar({super.key, required this.onLetter});

  /// Called with the letter touched, and again each time a drag reaches
  /// another one.
  final ValueChanged<String> onLetter;

  static const double _width = 28;

  /// How much of the window's right edge the strip takes, its margin
  /// included — what floating buttons over the same corner step left by.
  static double footprint(BuildContext context) => _width + context.spacing.xs;

  @override
  State<LetterIndexBar> createState() => _LetterIndexBarState();
}

class _LetterIndexBarState extends State<LetterIndexBar> {
  /// The letter under the finger, lit while it is there.
  String? _touched;

  String _letterAt(double dy, double height) {
    final i = (dy / height * indexLetters.length).floor().clamp(
      0,
      indexLetters.length - 1,
    );
    return indexLetters[i];
  }

  void _touch(String letter) {
    if (letter == _touched) return;
    HapticFeedback.selectionClick();
    setState(() => _touched = letter);
    widget.onLetter(letter);
  }

  void _release() => setState(() => _touched = null);

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;
    final spacing = context.spacing;
    final l10n = AppLocalizations.of(context);

    return Padding(
      padding: EdgeInsets.fromLTRB(
        0,
        spacing.xs,
        spacing.xs,
        spacing.sm + context.systemBottomInset,
      ),
      child: Semantics(
        label: l10n.letterIndex,
        container: true,
        child: DecoratedBox(
          decoration: ShapeDecoration(
            color: scheme.surfaceContainerHighest,
            shape: const StadiumBorder(),
          ),
          child: SizedBox(
            width: LetterIndexBar._width,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final height = constraints.maxHeight;
                return GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapDown: (d) =>
                      _touch(_letterAt(d.localPosition.dy, height)),
                  onTapUp: (_) => _release(),
                  onTapCancel: _release,
                  onVerticalDragStart: (d) =>
                      _touch(_letterAt(d.localPosition.dy, height)),
                  onVerticalDragUpdate: (d) =>
                      _touch(_letterAt(d.localPosition.dy, height)),
                  onVerticalDragEnd: (_) => _release(),
                  onVerticalDragCancel: _release,
                  child: Padding(
                    padding: EdgeInsets.symmetric(vertical: spacing.xs),
                    child: Column(
                      children: <Widget>[
                        for (final String letter in indexLetters)
                          Expanded(
                            child: _LetterCell(
                              letter: letter,
                              lit: letter == _touched,
                            ),
                          ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _LetterCell extends StatelessWidget {
  const _LetterCell({required this.letter, required this.lit});

  final String letter;
  final bool lit;

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;
    final style = Theme.of(context).textTheme.labelMedium;

    return Semantics(
      button: true,
      child: Center(
        child: FittedBox(
          child: DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: lit ? scheme.primary : Colors.transparent,
            ),
            child: SizedBox.square(
              dimension: 22,
              child: Center(
                child: Text(
                  letter,
                  style: style?.copyWith(
                    color: lit ? scheme.onPrimary : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
