import 'package:flutter_test/flutter_test.dart';
import 'package:kumo/features/servers/series_page.dart';
import 'package:kumo/servers/media_library_source.dart';

ServerItem _ep(
  int season,
  int number, {
  Duration? position,
  bool played = false,
}) => ServerItem(
  id: 's${season}e$number',
  title: 'Episode $number',
  kind: ServerItemKind.episode,
  seriesId: 's1',
  seasonNumber: season,
  episodeNumber: number,
  position: position,
  played: played,
);

void main() {
  const halfway = Duration(minutes: 10);

  group('the episode marked as resuming', () {
    test('is the part-watched one Play resumes', () {
      final episodes = <ServerItem>[
        _ep(1, 1, played: true),
        _ep(1, 2, position: halfway),
        _ep(1, 3),
      ];
      expect(resumingEpisodeOf(episodes)?.id, 's1e2');
    });

    test('is none when nothing is part way through', () {
      expect(
        resumingEpisodeOf(<ServerItem>[
          _ep(1, 1, played: true),
          _ep(1, 2),
        ]),
        isNull,
      );
      // A position on a watched episode is a leftover, not a place to resume.
      expect(
        resumingEpisodeOf(<ServerItem>[
          _ep(1, 1, played: true, position: halfway),
        ]),
        isNull,
      );
      expect(resumingEpisodeOf(const <ServerItem>[]), isNull);
    });
  });

  test('opens on the season holding a part-watched episode', () {
    final bySeason = <List<ServerItem>>[
      [_ep(0, 1)],
      [_ep(1, 1, played: true), _ep(1, 2, played: true)],
      [_ep(2, 1, played: true), _ep(2, 2, position: halfway)],
      [_ep(3, 1)],
    ];
    expect(initialSeasonIndex(bySeason), 2);
  });

  test('a part-watched special opens the specials', () {
    final bySeason = <List<ServerItem>>[
      [_ep(0, 1, position: halfway)],
      [_ep(1, 1)],
    ];
    expect(initialSeasonIndex(bySeason), 0);
  });

  test('a position on a watched episode does not count', () {
    final bySeason = <List<ServerItem>>[
      [_ep(0, 1)],
      [_ep(1, 1)],
      [_ep(2, 1, position: halfway, played: true)],
    ];
    expect(initialSeasonIndex(bySeason), 1);
  });

  test('with nothing part-watched, opens the next unwatched season', () {
    final bySeason = <List<ServerItem>>[
      [_ep(0, 1)],
      [_ep(1, 1, played: true), _ep(1, 2, played: true)],
      [_ep(2, 1, played: true), _ep(2, 2)],
      [_ep(3, 1)],
    ];
    expect(initialSeasonIndex(bySeason), 2);
  });

  test('unwatched specials do not count as the next season', () {
    final bySeason = <List<ServerItem>>[
      [_ep(0, 1)],
      [_ep(1, 1, played: true)],
      [_ep(2, 1)],
    ];
    expect(initialSeasonIndex(bySeason), 2);
  });

  test('everything watched opens the first numbered season', () {
    final bySeason = <List<ServerItem>>[
      [_ep(0, 1, played: true)],
      [_ep(1, 1, played: true)],
      [_ep(2, 1, played: true)],
    ];
    expect(initialSeasonIndex(bySeason), 1);
  });

  test('with nothing started, skips the specials', () {
    final bySeason = <List<ServerItem>>[
      [_ep(0, 1)],
      [_ep(1, 1)],
    ];
    expect(initialSeasonIndex(bySeason), 1);
  });

  test('specials alone, or no specials, open the first tab', () {
    expect(
      initialSeasonIndex(<List<ServerItem>>[
        [_ep(0, 1)],
      ]),
      0,
    );
    expect(
      initialSeasonIndex(<List<ServerItem>>[
        [_ep(1, 1)],
        [_ep(2, 1)],
      ]),
      0,
    );
    expect(initialSeasonIndex(const <List<ServerItem>>[]), 0);
  });
}
