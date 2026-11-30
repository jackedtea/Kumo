// This file is part of Kumo.
// Copyright (C) 2026 Nam <namicedtea@gmail.com>
// SPDX-License-Identifier: GPL-3.0-or-later
// See the LICENSE file at the app root for the full notice.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kumo/app/theme.dart';
import 'package:kumo/l10n/app_localizations.dart';
import 'package:kumo/widgets/expandable_overview.dart';

Future<int> _pump(WidgetTester tester, String text) async {
  var toggles = 0;
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(Brightness.light),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: SizedBox(
          width: 300,
          child: ExpandableOverview(
            text: text,
            expanded: false,
            onToggle: () => toggles++,
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.byType(ExpandableOverview));
  return toggles;
}

void main() {
  testWidgets('a summary that fits draws no More and ignores a tap', (
    tester,
  ) async {
    final toggles = await _pump(tester, 'A short summary.');

    expect(find.text('More'), findsNothing);
    expect(toggles, 0);
  });

  testWidgets('a summary past the limit offers More', (tester) async {
    final toggles = await _pump(
      tester,
      List<String>.filled(60, 'Something happens at some length.').join(' '),
    );

    expect(find.text('More'), findsOneWidget);
    expect(toggles, 1);
  });
}
