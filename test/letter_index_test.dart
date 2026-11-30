// This file is part of Kumo.
// Copyright (C) 2026 Nam <namicedtea@gmail.com>
// SPDX-License-Identifier: GPL-3.0-or-later
// See the LICENSE file at the app root for the full notice.

import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/features/servers/letter_index.dart';
import 'package:kumo/servers/media_library_source.dart';

ServerItem _item(String title, [String? sortName]) => ServerItem(
  id: title,
  title: title,
  kind: ServerItemKind.movie,
  sortName: sortName,
);

void main() {
  test('a leading A–Z ranks 1–26, anything else is #', () {
    expect(letterRank('apple'), 1);
    expect(letterRank('Zelda'), 26);
    expect(letterRank('86'), 0);
    expect(letterRank('[oshi no ko]'), 0);
    expect(letterRank(''), 0);
  });

  test('the server sort name wins over the title', () {
    // "The Witcher" is filed under W by the server.
    final items = <ServerItem>[
      _item('Arcane', 'arcane'),
      _item('The Witcher', 'witcher'),
    ];
    expect(letterIndexIn(items, 'T'), 1);
    expect(letterIndexIn(items, 'W'), 1);
  });

  group('ascending', () {
    final items = <ServerItem>[
      _item('86'),
      _item('Akira'),
      _item('Bleach'),
      _item('Dororo'),
    ];

    test('lands on the first title under the letter', () {
      expect(letterIndexIn(items, '#'), 0);
      expect(letterIndexIn(items, 'B'), 2);
    });

    test('an empty letter lands on the next one along', () {
      expect(letterIndexIn(items, 'C'), 3);
    });

    test('a letter past everything loaded is not found yet', () {
      expect(letterIndexIn(items, 'Z'), isNull);
    });
  });

  test('descending counts from Z down', () {
    final items = <ServerItem>[
      _item('Dororo'),
      _item('Bleach'),
      _item('Akira'),
      _item('86'),
    ];
    expect(letterIndexIn(items, 'Z', descending: true), 0);
    expect(letterIndexIn(items, 'C', descending: true), 1);
    expect(letterIndexIn(items, '#', descending: true), 3);
  });
}
