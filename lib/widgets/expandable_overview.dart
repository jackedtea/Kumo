// This file is part of Kumo.
// Copyright (C) 2026 Nam <namicedtea@gmail.com>
// SPDX-License-Identifier: GPL-3.0-or-later
// See the LICENSE file at the app root for the full notice.

import 'package:flutter/material.dart';

import '../app/tokens.dart';
import '../l10n/app_localizations.dart';

/// An item's summary, cut to [lines] lines until it is tapped, with "More" /
/// "Less" under it — but only when there is more to show.
///
/// The text is measured at the width it is given, with the reader's text
/// scale, so a summary that fits in [lines] lines draws no button and does
/// nothing on a tap: a "More" that reveals nothing reads as broken. Shared by
/// the series, film, episode and book screens, which each kept a copy.
class ExpandableOverview extends StatelessWidget {
  const ExpandableOverview({
    super.key,
    required this.text,
    required this.expanded,
    required this.onToggle,
    this.lines = 3,
  });

  final String text;

  /// How many lines show before "More".
  final int lines;
  final bool expanded;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;
    final l10n = AppLocalizations.of(context);
    final style = context.texts.bodyMedium?.copyWith(
      color: scheme.onSurfaceVariant,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = TextPainter(
          text: TextSpan(text: text, style: style),
          maxLines: lines,
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          locale: Localizations.maybeLocaleOf(context),
        )..layout(maxWidth: constraints.maxWidth);
        final overflows = painter.didExceedMaxLines;
        painter.dispose();

        final body = Text(
          text,
          maxLines: expanded || !overflows ? null : lines,
          overflow: expanded || !overflows ? null : TextOverflow.ellipsis,
          style: style,
        );
        if (!overflows) return body;

        return GestureDetector(
          onTap: onToggle,
          behavior: HitTestBehavior.opaque,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              body,
              Text(
                expanded ? l10n.less : l10n.more,
                style: context.texts.bodyMedium?.copyWith(
                  color: scheme.primary,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
