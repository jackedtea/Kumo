// This file is part of Kumo.
// Copyright (C) 2026 Nam <namicedtea@gmail.com>
// SPDX-License-Identifier: GPL-3.0-or-later
// See the LICENSE file at the app root for the full notice.

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/features/servers/library_view_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the letter bar is on by default', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);

    expect(container.read(letterBarProvider), isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(container.read(letterBarProvider), isTrue);
  });

  test('turning it off is kept for the next launch', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final first = ProviderContainer();
    await first.read(letterBarProvider.notifier).set(false);
    expect(first.read(letterBarProvider), isFalse);
    first.dispose();

    final next = ProviderContainer();
    addTearDown(next.dispose);
    next.read(letterBarProvider);
    await Future<void>.delayed(Duration.zero);
    expect(next.read(letterBarProvider), isFalse);
  });
}
