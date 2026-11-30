// This file is part of Kumo.
// Copyright (C) 2026 Nam <namicedtea@gmail.com>
// SPDX-License-Identifier: GPL-3.0-or-later
// See the LICENSE file at the app root for the full notice.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_library_source.dart';

import 'package:kumo/app/app.dart';
import 'package:kumo/app/router.dart';
import 'package:kumo/features/servers/server_library.dart';
import 'package:kumo/servers/media_library_source.dart';

/// A long-running series opened part-way through: the season it opens on
/// sits past the right edge of a phone's tab bar, and the bar has to have
/// scrolled to it, or the selected tab is one nobody can see.
void main() {
  testWidgets('the tab bar is scrolled to the season it opens on', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(400, 900);
    addTearDown(tester.view.reset);

    final router = buildRouter();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeServerProvider.overrideWithValue(const _LongSeriesServer()),
        ],
        child: KumoApp(router: router),
      ),
    );
    await tester.pumpAndSettle();

    router.push('/library/series', extra: 's1');
    await tester.pumpAndSettle();

    final tabBar = find.byType(TabBar);
    expect(tabBar, findsOneWidget);
    final controller = tester.widget<TabBar>(tabBar).controller!;
    expect(controller.index, _LongSeriesServer.resumingSeason - 1);

    final bar = tester.getRect(tabBar);
    final tab = tester.getRect(
      find.descendant(
        of: tabBar,
        matching: find.text('Season ${_LongSeriesServer.resumingSeason}'),
      ),
    );
    expect(
      tab.left >= bar.left && tab.right <= bar.right,
      isTrue,
      reason: 'Season ${_LongSeriesServer.resumingSeason} is at $tab, '
          'outside the tab bar at $bar',
    );
  });
}

/// Fifteen seasons of two episodes, everything before season 12 watched and
/// season 12's first episode left halfway.
class _LongSeriesServer extends FakeLibrarySource {
  const _LongSeriesServer();

  static const resumingSeason = 12;

  static const _series = ServerItem(
    id: 's1',
    title: 'A Very Long Show',
    kind: ServerItemKind.series,
  );

  @override
  Future<ServerItem> item(String itemId) async => _series;

  @override
  Future<List<ServerItem>> episodes(String seriesId, {String? seasonId}) async {
    return <ServerItem>[
      for (var s = 1; s <= 15; s++)
        for (var e = 1; e <= 2; e++)
          ServerItem(
            id: 's${s}e$e',
            title: 'Episode $e',
            kind: ServerItemKind.episode,
            seriesId: 's1',
            seriesTitle: _series.title,
            seasonNumber: s,
            episodeNumber: e,
            runtime: const Duration(minutes: 23),
            played: s < resumingSeason,
            position: s == resumingSeason && e == 1
                ? const Duration(minutes: 10)
                : null,
          ),
    ];
  }
}
