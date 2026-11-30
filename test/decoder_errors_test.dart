import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/features/player/decoder_errors.dart';

void main() {
  group('playbackOutlived', () {
    test('no position yet is not playback', () {
      expect(playbackOutlived(at: null, now: null), isFalse);
    });

    test('a stream that stood still did not survive', () {
      const at = Duration(minutes: 5);
      expect(playbackOutlived(at: at, now: at), isFalse);
      expect(
        playbackOutlived(at: at, now: at + const Duration(milliseconds: 400)),
        isFalse,
      );
    });

    test('a reconnect that kept playing survived', () {
      const at = Duration(minutes: 5);
      expect(
        playbackOutlived(at: at, now: at + const Duration(seconds: 2)),
        isTrue,
      );
    });

    test('an error before the first tick is outlived by later playback', () {
      expect(
        playbackOutlived(at: null, now: const Duration(seconds: 1)),
        isTrue,
      );
    });

    test('a seek backwards is not playback', () {
      expect(
        playbackOutlived(
          at: const Duration(minutes: 5),
          now: const Duration(minutes: 1),
        ),
        isFalse,
      );
    });
  });
}
