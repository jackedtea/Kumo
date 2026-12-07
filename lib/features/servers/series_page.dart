// This file is part of Kumo.
// Copyright (C) 2026 Nam <namicedtea@gmail.com>
// SPDX-License-Identifier: GPL-3.0-or-later
// See the LICENSE file at the app root for the full notice.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../app/tokens.dart';
import '../../core/models/library_models.dart';
import '../../l10n/app_localizations.dart';
import '../../servers/media_library_source.dart';
import '../../widgets/collapsing_header.dart';
import '../../widgets/detail_header.dart';
import '../../widgets/expandable_overview.dart';
import '../../widgets/gradient_art.dart';
import '../../widgets/poster_tile.dart';
import '../../widgets/remote_art.dart';
import '../downloads/download_ui.dart';
import 'detail_sections.dart';
import 'item_action_row.dart';
import 'item_actions.dart'
    show downloadAllAction, setWatchedAll, showPlaylistSheet;
import 'library_item_menu.dart';
import 'media_images.dart';
import 'media_info_sheet.dart';
import 'server_library.dart';

/// Screen 1g — a series, its seasons as tabs, and the episode list.
class SeriesPage extends ConsumerStatefulWidget {
  const SeriesPage({super.key, this.seriesId});

  /// Null when the route was opened directly rather than from a tile.
  final String? seriesId;

  @override
  ConsumerState<SeriesPage> createState() => _SeriesPageState();
}

class _SeriesPageState extends ConsumerState<SeriesPage>
        // Not the single-ticker mixin: [_controllerFor] replaces the controller
        // once the episodes land, and the replacement needs a ticker of its own.
        with
        TickerProviderStateMixin {
  TabController? _tabs;

  /// One key per season tab, so the tab bar can be scrolled to the one the
  /// screen opens on.
  final _seasonTabKeys = <int, GlobalKey>{};

  bool _overviewExpanded = false;

  /// Episode ids picked in multi-select. Empty is not selecting: clearing
  /// the last one leaves the mode.
  final _selected = <String>{};

  bool get _selecting => _selected.isNotEmpty;

  void _toggle(String id) => setState(() {
    if (!_selected.remove(id)) _selected.add(id);
  });

  void _selectAll(Iterable<ServerItem> items) =>
      setState(() => _selected.addAll(items.map((e) => e.id)));

  void _clearSelection() => setState(_selected.clear);

  /// The picked episodes, in the series' own order.
  List<ServerItem> _picked(List<ServerItem> episodes) => <ServerItem>[
    for (final ServerItem e in episodes)
      if (_selected.contains(e.id)) e,
  ];

  /// What the selection bar acts on.
  Widget _selectionBar(
    List<ServerItem> episodes,
    List<List<ServerItem>> bySeason,
  ) {
    final picked = _picked(episodes);
    final ids = <String>[for (final ServerItem e in picked) e.id];
    final tab = _tabs?.index ?? 0;
    final allWatched =
        picked.isNotEmpty && picked.every((ServerItem e) => e.played);

    return SelectionBar(
      count: picked.length,
      onClear: _clearSelection,
      // The season on screen; the season menu's Select covers another one.
      onSelectAll: () =>
          _selectAll(tab < bySeason.length ? bySeason[tab] : episodes),
      onPlay: () => playLibraryItems(context, ref, picked),
      onShuffle: () => playLibraryItems(context, ref, picked, shuffle: true),
      onAddToCollection: () => showCollectionSheet(context, ref, itemIds: ids),
      onAddToPlaylist: () => showPlaylistSheet(context, ref, itemIds: ids),
      onDownload: () => downloadAllAction(context, ref, picked).onSelected(),
      allWatched: allWatched,
      onMarkWatched: () => _markWatched(ids, watched: !allWatched),
    );
  }

  /// Marks the picked episodes watched or unwatched, then ends the
  /// selection: the ticks on the rows show what changed.
  Future<void> _markWatched(List<String> ids, {required bool watched}) async {
    final l10n = AppLocalizations.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final ok = await setWatchedAll(
      ref,
      ids,
      watched: watched,
      seriesId: widget.seriesId,
    );
    if (!ok) {
      messenger.showSnackBar(SnackBar(content: Text(l10n.actionFailed)));
    }
    if (mounted) _clearSelection();
  }

  @override
  void dispose() {
    _tabs?.dispose();
    super.dispose();
  }

  /// Plays whatever the viewer should see next.
  ///
  /// A series is not a stream: "Continue" on one has to resolve to an
  /// episode. The part-watched one comes first, then the first unwatched,
  /// then the very first — which is also what a fresh series does.
  void _playNext(List<ServerItem> episodes, ServerItem series) {
    final next = nextEpisodeOf(episodes);
    if (next != null) playServerItem(context, ref, next.id);
  }

  /// The overview and the genres, for the column beside the titles. Null
  /// when the series has neither.
  Widget? _aside(ServerItem item) {
    final overview = item.overview ?? '';
    if (overview.isEmpty && item.genres.isEmpty) return null;
    final spacing = context.spacing;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (overview.isNotEmpty)
          ExpandableOverview(
            text: overview,
            // More room up here than in a full-width line under the header,
            // and the titles beside it are taller than three lines anyway.
            lines: 6,
            expanded: _overviewExpanded,
            onToggle: () =>
                setState(() => _overviewExpanded = !_overviewExpanded),
          ),
        if (item.genres.isNotEmpty) ...<Widget>[
          SizedBox(height: spacing.md),
          TagStrip(tags: item.genres),
        ],
      ],
    );
  }

  /// Rebuilt whenever the number of seasons changes, which is once: the
  /// episodes arrive after the first frame, and a controller made for zero
  /// tabs cannot drive the tabs that follow.
  ///
  /// Opens on [initialIndex] — the first numbered season rather than the
  /// specials, which sort first as season 0 but are rarely where anyone
  /// starts watching.
  TabController _controllerFor(int seasons, {int initialIndex = 0}) {
    final existing = _tabs;
    if (existing != null && existing.length == seasons) return existing;

    existing?.dispose();
    final controller = TabController(
      length: seasons,
      initialIndex: initialIndex.clamp(0, seasons - 1),
      vsync: this,
    );
    if (controller.index > 0) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _revealSeasonTab(controller.index),
      );
    }
    return _tabs = controller;
  }

  /// Centres the tab at [index] in the season tab bar. The bar centres its
  /// starting tab on its first layout already, but only once: if the
  /// episodes or the tabs' widths land after that, a season far down a long
  /// series is selected out of sight. Only the bar's own horizontal scroll
  /// moves — `Scrollable.ensureVisible` would also scroll the header.
  void _revealSeasonTab(int index) {
    if (!mounted) return;
    final context = _seasonTabKeys[index]?.currentContext;
    final box = context?.findRenderObject();
    if (context == null || box == null) return;
    final position = Scrollable.maybeOf(context)?.position;
    if (position == null || position.axis != Axis.horizontal) return;
    position.ensureVisible(
      box,
      alignment: 0.5,
      duration: kTabScrollDuration,
      curve: Curves.ease,
    );
  }

  @override
  Widget build(BuildContext context) {
    final spacing = context.spacing;
    final scheme = context.colors;
    final l10n = AppLocalizations.of(context);
    final seriesId = widget.seriesId;

    final item = seriesId == null
        ? null
        : ref.watch(serverItemProvider(seriesId)).value;
    final episodeRequest = seriesId == null
        ? const AsyncValue<List<ServerItem>>.data(<ServerItem>[])
        : ref.watch(seriesEpisodesProvider(seriesId));
    final episodes = episodeRequest.value ?? const <ServerItem>[];

    if (item == null) {
      return Scaffold(
        appBar: AppBar(
          leading: IconButton(
            icon: const Icon(Icons.arrow_back_rounded),
            onPressed: () => context.pop(),
          ),
        ),
        body: Center(
          child: seriesId == null
              ? Text(l10n.nothingToPlay)
              : const CircularProgressIndicator(),
        ),
      );
    }

    final series = seriesDetailFrom(item, episodes, l10n);
    final bySeason = _episodesBySeason(episodes);
    final resumingId = resumingEpisodeOf(episodes)?.id;

    // The seasons are grouped out of the episode list, so until that request
    // lands there are no season tabs to draw — a spinner says the episodes
    // are on their way rather than that the series has none.
    final loadingSeasons = episodeRequest.isLoading && episodes.isEmpty;
    final hasSeasons = series.seasons.isNotEmpty;

    // One tab per season, nothing else. The cast, the studio and what the
    // server suggests belong to the series rather than to any season, so they
    // follow the episode list of every season — below the episodes, which
    // are the reason the screen exists — instead of a tab of their own.
    final tabs = hasSeasons
        ? _controllerFor(
            series.seasons.length,
            initialIndex: initialSeasonIndex(bySeason),
          )
        : null;
    final compact = context.windowSize == WindowSize.compact;

    final scaffold = Scaffold(
      // Play sits at the foot of the screen on a phone. The series header is
      // a poster beside a block of facts, so the glyph row under it is most
      // of a screen down on a tall display — and it scrolls away the moment
      // the user reaches the episode list, which is the reason they came.
      // While episodes are picked, the bar is what acts on them, at any width.
      bottomNavigationBar: _selecting
          ? _selectionBar(episodes, bySeason)
          : compact
          ? ItemPrimaryActionBar(
              // The episode, not the series: it is what has a position, so
              // the label reads "Continue watching" when there is one.
              item: nextEpisodeOf(episodes) ?? item,
              caption: nextEpisodeCaption(nextEpisodeOf(episodes), l10n),
              onPlay: () => _playNext(episodes, item),
            )
          : null,
      body: NestedScrollView(
        headerSliverBuilder: (context, _) => <Widget>[
          CollapsingHeaderSliver(
            title: item.title,
            header: DetailHeader(
              seed: series.title,
              title: item.title,
              originalTitle: item.originalTitle,
              // The seasons and the unwatched count, which the old header
              // carried under the title and this one carries under the facts:
              // the tabs say how many seasons there are, but only after the
              // episodes have arrived.
              caption: series.summary,
              // Full width on a desktop now; 1000 was upscaled there.
              backdropUrl: backdropUrlFor(
                ref,
                item,
                maxWidth: compact ? 1000 : 1920,
              ),
              posterUrl: artUrlFor(ref, item, maxWidth: 400),
              logoUrl: logoUrlFor(ref, item, maxWidth: compact ? 600 : 800),
              facts: <Widget>[
                if (_yearRange(item).isNotEmpty)
                  Text(
                    _yearRange(item),
                    style: context.texts.bodyMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                // A series' runtime is the length of a typical episode.
                if (item.runtime != null)
                  Text(
                    durationLabel(item.runtime!),
                    style: context.texts.bodyMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                if ((item.certificate ?? '').isNotEmpty)
                  CertificateBox(certificate: item.certificate!),
                if (item.rating != null) RatingLabel(rating: item.rating!),
                if (_statusLabel(item, l10n) case final String status)
                  Text(
                    status,
                    style: context.texts.bodyMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
              ],
              // Beside the titles on a wide window; under the header, in the
              // slivers below, on a phone.
              aside: compact ? null : _aside(item),
              // No "More" up here either: everything it would have held is
              // in the row itself, or one tap into its overflow.
              actionBar: ItemActionIcons(
                item: item,
                primary: !compact,
                alignment: compact ? WrapAlignment.center : WrapAlignment.start,
                seriesId: item.id,
                // Continue where the series is, which is whichever episode
                // the server is holding a position for — not the series
                // itself, which has no stream of its own.
                onPlay: () => _playNext(episodes, item),
                shuffleFrom: episodes,
                playlistIds: <String>[
                  for (final ServerItem e in episodes) e.id,
                ],
                downloadAll: episodes,
              ),
            ),
          ),
          if (compact && (item.overview ?? '').isNotEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: spacing
                    .screenPadding(context.windowSize)
                    .copyWith(top: spacing.lg),
                child: ExpandableOverview(
                  text: item.overview!,
                  expanded: _overviewExpanded,
                  onToggle: () =>
                      setState(() => _overviewExpanded = !_overviewExpanded),
                ),
              ),
            ),
          // Genres only. The server's keywords ride along in the same
          // response and there are dozens of them per series — "affectation",
          // "co-workers relationship" — none of which say what the thing is.
          // A row that has to be scrolled past to find "Comedy" is worse than
          // one that only ever holds the four words that matter.
          if (compact && item.genres.isNotEmpty)
            SliverToBoxAdapter(
              child: Padding(
                // Apart from the overview above, as on a wide window.
                padding: EdgeInsets.only(top: spacing.md, bottom: spacing.sm),
                child: TagStrip(
                  tags: item.genres,
                  padding: spacing.screenPadding(context.windowSize),
                ),
              ),
            ),
          if (!loadingSeasons && tabs != null)
            SliverPersistentHeader(
              pinned: true,
              delegate: _TabBarHeader(
                TabBar(
                  controller: tabs,
                  isScrollable: true,
                  tabAlignment: TabAlignment.start,
                  // Pills rather than an underline: the chosen season is a
                  // filled stadium in the primary colour, the rest plain words.
                  // The pill is drawn over the tab's own padded box (label
                  // size), inset vertically so it sits inside the 48dp row.
                  indicatorSize: TabBarIndicatorSize.label,
                  indicatorPadding: EdgeInsets.symmetric(vertical: spacing.sm),
                  indicator: ShapeDecoration(
                    shape: const StadiumBorder(),
                    color: scheme.primary,
                  ),
                  dividerHeight: 0,
                  labelColor: scheme.onPrimary,
                  unselectedLabelColor: scheme.onSurfaceVariant,
                  labelStyle: context.texts.titleSmall,
                  unselectedLabelStyle: context.texts.titleSmall?.copyWith(
                    fontWeight: FontWeight.w400,
                  ),
                  splashBorderRadius: BorderRadius.circular(999),
                  // The first pill's edge on the screen's margin, level with
                  // the episode stills below it.
                  padding: EdgeInsets.symmetric(
                    horizontal:
                        spacing.screenHorizontal(context.windowSize) -
                        spacing.xs / 2,
                  ),
                  // Most of the padding is inside each tab, so a season's
                  // long press covers the whole pill rather than the words
                  // alone; this is only the gap between two pills.
                  labelPadding: EdgeInsets.symmetric(
                    horizontal: spacing.xs / 2,
                  ),
                  tabs: <Widget>[
                    for (final (int i, Season s) in series.seasons.indexed)
                      _SeasonTab(
                        key: _seasonTabKeys.putIfAbsent(i, GlobalKey.new),
                        label: s.name,
                        onMenu: (position) => showSeasonMenu(
                          context,
                          ref,
                          position: position,
                          seasons: bySeason,
                          index: i,
                          onSelect: () => _selectAll(bySeason[i]),
                        ),
                      ),
                  ],
                ),
                background: scheme.surface,
                divider: context.semantic.divider,
                margin: EdgeInsets.symmetric(vertical: spacing.xs),
              ),
            ),
        ],
        body: loadingSeasons
            ? const Center(child: CircularProgressIndicator())
            : tabs == null
            // A series the server lists no episodes for still has a cast,
            // pictures and suggestions worth showing.
            ? ListView(
                padding: EdgeInsets.only(bottom: context.systemBottomInset),
                children: <Widget>[_SeriesInfo(item: item)],
              )
            : TabBarView(
                controller: tabs,
                children: <Widget>[
                  for (final (int s, Season season) in series.seasons.indexed)
                    if (season.episodes.isEmpty && episodeRequest.isLoading)
                      const Center(child: CircularProgressIndicator())
                    else
                      ListView.builder(
                        padding: EdgeInsets.only(
                          top: spacing.sm,
                          bottom: context.systemBottomInset,
                        ),
                        // The episodes, then what is about the series as a
                        // whole.
                        itemCount: season.episodes.length + 1,
                        itemBuilder: (context, i) {
                          if (i == season.episodes.length) {
                            return _SeriesInfo(item: item);
                          }
                          // The rows are grouped copies of the flat list; the item
                          // behind one is found by grouping the flat list the same
                          // way.
                          final source =
                              s < bySeason.length && i < bySeason[s].length
                              ? bySeason[s][i]
                              : null;
                          return _EpisodeRow(
                            episode: season.episodes[i],
                            item: source,
                            selecting: _selecting,
                            selected:
                                source != null && _selected.contains(source.id),
                            resuming: source != null && source.id == resumingId,
                            onToggle: source == null
                                ? null
                                : () => _toggle(source.id),
                            seriesId: item.id,
                            siblings: episodes,
                            // The server holds a still per episode, not just the
                            // series poster: `ImageTags.Primary` on an Episode is
                            // that frame. The row drew the gradient placeholder and
                            // nothing else, so every episode looked alike.
                            artUrl: source == null
                                ? null
                                : artUrlFor(ref, source, maxWidth: 320),
                            // The row opens the episode, where the tracks can be
                            // chosen before anything starts; the glyph beside it
                            // skips that for the common case of just watching.
                            onTap: source == null
                                ? () {}
                                : () => context.push(
                                    '/library/episode',
                                    extra: source.id,
                                  ),
                            onPlay: source == null
                                ? () {}
                                : () => playServerItem(context, ref, source.id),
                          );
                        },
                      ),
                ],
              ),
      ),
    );

    // Back clears a selection before it leaves the series.
    return PopScope(
      canPop: !_selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _clearSelection();
      },
      child: scaffold,
    );
  }
}

/// "Continuing" or "Ended", or the server's own word for anything else.
/// Null where the server did not say.
String? _statusLabel(ServerItem item, AppLocalizations l10n) {
  final status = item.status;
  if (status == null || status.isEmpty) return null;
  return switch (status) {
    'Continuing' => l10n.statusContinuing,
    'Ended' => l10n.statusEnded,
    // Anything the server invents is shown as it wrote it rather than
    // dropped.
    _ => status,
  };
}

/// "2023 - 2026", or "2023" for a series that has not ended.
///
/// The server only dates the end of a series that has one, so a continuing
/// one is a single year rather than an open range — "2023 -" reads as a
/// missing number.
String _yearRange(ServerItem item) {
  final start = item.year;
  if (start == null) return '';

  final end = item.endYear;
  return end == null || end == start ? '$start' : '$start - $end';
}

/// Keeps the season tabs pinned while the episode list scrolls under them —
/// directly below the collapsed toolbar, which is what keeps them clear of
/// the status bar.
class _TabBarHeader extends SliverPersistentHeaderDelegate {
  _TabBarHeader(
    this.tabBar, {
    required this.background,
    required this.divider,
    this.margin = EdgeInsets.zero,
  });

  final TabBar tabBar;
  final Color background;
  final Color divider;

  /// Room above and below the bar, so the pills do not sit against the
  /// header above or the first episode below.
  final EdgeInsets margin;

  @override
  double get minExtent => tabBar.preferredSize.height + margin.vertical;

  @override
  double get maxExtent => minExtent;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlaps) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: background,
        // A hairline only once the episodes are scrolling under it, the cue
        // that the tabs are now holding still.
        border: overlaps ? Border(bottom: BorderSide(color: divider)) : null,
      ),
      child: Padding(padding: margin, child: tabBar),
    );
  }

  @override
  bool shouldRebuild(_TabBarHeader old) =>
      old.margin != margin ||
      old.tabBar != tabBar ||
      old.background != background ||
      old.divider != divider;
}

/// What a series' Play button plays: the episode part-watched, then the first
/// unwatched, then the very first — which is also what a fresh series does.
ServerItem? nextEpisodeOf(List<ServerItem> episodes) {
  if (episodes.isEmpty) return null;

  final started = episodes
      .where((e) => (e.position ?? Duration.zero) > Duration.zero && !e.played)
      .firstOrNull;
  final unwatched = episodes.where((e) => !e.played).firstOrNull;
  return started ?? unwatched ?? episodes.first;
}

/// The season tab the series screen opens on, as a position in
/// [_episodesBySeason]'s grouping: the season holding a part-watched episode
/// (the one Play would resume, specials included), else the first numbered
/// season with an episode still unwatched, else the first numbered season —
/// the specials sort first as season 0 but are rarely where anyone starts —
/// else the first.
@visibleForTesting
int initialSeasonIndex(List<List<ServerItem>> bySeason) {
  bool partWatched(ServerItem e) =>
      (e.position ?? Duration.zero) > Duration.zero && !e.played;

  final resuming = bySeason.indexWhere((s) => s.any(partWatched));
  if (resuming >= 0) return resuming;

  final startsWithSpecials =
      bySeason.length > 1 && (bySeason.first.first.seasonNumber ?? 0) == 0;
  final firstNumbered = startsWithSpecials ? 1 : 0;

  final unwatched = bySeason.indexWhere(
    (s) => s.any((e) => !e.played),
    firstNumbered,
  );
  return unwatched >= 0 ? unwatched : firstNumbered;
}

/// The part-watched episode Play would resume, or null when none is part
/// way through — a series not started, or one between episodes, has no place
/// to mark.
@visibleForTesting
ServerItem? resumingEpisodeOf(List<ServerItem> episodes) {
  final next = nextEpisodeOf(episodes);
  if (next == null || next.played) return null;
  return (next.position ?? Duration.zero) > Duration.zero ? next : null;
}

/// "S1E3 · The Long Night · 41m left" — the line under Play.
String? nextEpisodeCaption(ServerItem? episode, AppLocalizations l10n) {
  if (episode == null) return null;
  final parts = <String>[
    episodeCode(episode),
    episode.title,
    remainingLabel(episode, l10n),
  ].where((p) => p.trim().isNotEmpty).toList();
  return parts.isEmpty ? null : parts.join(' · ');
}

/// The episodes grouped into seasons, the server items behind the rows.
///
/// Grouped exactly as [seriesDetailFrom] groups the rows — by season number,
/// specials as 0, seasons in order, episodes in the order the server listed
/// them — so the same position names the same episode. Matching on episode
/// number and title instead sent every season's "Episode 1" to the first
/// season's: same cover, same play target, same menu.
List<List<ServerItem>> _episodesBySeason(List<ServerItem> episodes) {
  final bySeason = <int, List<ServerItem>>{};
  for (final ServerItem e in episodes) {
    bySeason.putIfAbsent(e.seasonNumber ?? 0, () => <ServerItem>[]).add(e);
  }
  final numbers = bySeason.keys.toList()..sort();
  return <List<ServerItem>>[for (final int n in numbers) bySeason[n]!];
}

/// A season tab that opens the season menu on a long press or a right
/// click. A tap still reaches the tab bar and switches to it.
class _SeasonTab extends StatelessWidget {
  const _SeasonTab({super.key, required this.label, this.onMenu});

  /// Space either side of the words, inside the pill.
  static const double inset = 16;

  final String label;

  /// Opens the menu at a global position; null for a tab with no menu.
  final ValueChanged<Offset>? onMenu;

  @override
  Widget build(BuildContext context) {
    final menu = onMenu;
    final child = SizedBox(
      height: kTextTabBarHeight,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: inset),
        child: Center(child: Text(label, softWrap: false)),
      ),
    );
    if (menu == null) return Tab(child: child);
    return Tab(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onLongPressStart: (d) => menu(d.globalPosition),
        onSecondaryTapUp: (d) => menu(d.globalPosition),
        child: child,
      ),
    );
  }
}

class _EpisodeRow extends StatefulWidget {
  const _EpisodeRow({
    required this.episode,
    required this.onTap,
    required this.onPlay,
    this.item,
    this.seriesId,
    this.siblings = const <ServerItem>[],
    this.artUrl,
    this.selecting = false,
    this.selected = false,
    this.resuming = false,
    this.onToggle,
  });

  final Episode episode;

  /// The part-watched episode Play would resume: drawn tinted, its title in
  /// the primary colour, so the place the viewer left off is found at a
  /// glance in a long season.
  final bool resuming;

  /// Whether the list is in multi-select, where every tap picks.
  final bool selecting;
  final bool selected;

  /// Picks or unpicks this row; also what Select in its menu starts with.
  final VoidCallback? onToggle;

  /// The server item behind this row. Null when the grouped list and the flat
  /// one could not be matched up, which leaves the row readable but inert.
  final ServerItem? item;

  final String? seriesId;

  /// What "shuffle" plays: every episode of the series, not only this season.
  final List<ServerItem> siblings;

  /// The episode's own still, or null where the server has none.
  final Uri? artUrl;

  /// Opens the episode's own screen.
  final VoidCallback onTap;

  /// Resolves the episode through the server and opens the player.
  final VoidCallback onPlay;

  @override
  State<_EpisodeRow> createState() => _EpisodeRowState();
}

class _EpisodeRowState extends State<_EpisodeRow> {
  /// The ⋮ menu, which a long press anywhere on the row also opens.
  final _menu = GlobalKey<PopupMenuButtonState<int>>();

  @override
  Widget build(BuildContext context) {
    final spacing = context.spacing;
    final scheme = context.colors;
    final episode = widget.episode;
    final item = widget.item;

    final selecting = widget.selecting;
    final toggle = widget.onToggle;

    // A pick outranks the resume tint while selecting.
    final background = widget.selected
        ? scheme.secondaryContainer
        : widget.resuming
        ? scheme.primaryContainer.withValues(alpha: 0.45)
        : null;

    return Ink(
      color: background,
      child: InkWell(
        onTap: selecting ? toggle : widget.onTap,
        // The same menu as the ⋮ at the end of the row, for a thumb that is
        // already on the episode rather than at the far edge of the screen.
        // While picking, a long press picks too.
        onLongPress: item == null
            ? null
            : selecting
            ? toggle
            : () => _menu.currentState?.showButtonMenu(),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: spacing.screenHorizontal(context.windowSize),
            vertical: spacing.md,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              // The still carries a play glyph, so it plays. It used to open
              // the episode's screen like the rest of the row — a button that
              // says one thing and does another.
              InkWell(
                onTap: selecting ? toggle : widget.onPlay,
                borderRadius: context.radii.chipAll,
                child: _EpisodeThumb(episode: episode, artUrl: widget.artUrl),
              ),
              SizedBox(width: spacing.md),
              Expanded(
                // Dimmed with the still once watched, so the whole row
                // reads as done rather than only its picture.
                child: Opacity(
                  opacity: episode.watched ? 0.55 : 1,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        '${episode.number}. ${episode.title}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.texts.titleSmall?.copyWith(
                          color: widget.resuming
                              ? scheme.primary
                              : scheme.onSurface,
                        ),
                      ),
                      SizedBox(height: spacing.xs / 2),
                      Text(
                        episode.description,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: context.texts.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      SizedBox(height: spacing.sm),
                      // Length and air date as badges, then the watch state
                      // in words. A Wrap, so a narrow row or a large text
                      // scale drops the tail to a second line rather than
                      // clipping it.
                      Wrap(
                        spacing: spacing.xs,
                        runSpacing: spacing.xs,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: <Widget>[
                          if (episode.runtime.isNotEmpty)
                            _MetaBadge(
                              icon: Icons.schedule_rounded,
                              label: episode.runtime,
                            ),
                          if (episode.airDate case final DateTime aired)
                            _MetaBadge(
                              icon: Icons.calendar_today_rounded,
                              label: DateFormat.yMMMd(
                                Localizations.localeOf(context).toString(),
                              ).format(aired),
                            ),
                          if (episode.meta.isNotEmpty)
                            Padding(
                              padding: EdgeInsets.only(left: spacing.xs / 2),
                              child: Text(
                                episode.meta,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: context.texts.bodySmall?.copyWith(
                                  color: scheme.outline,
                                ),
                              ),
                            ),
                          if (item != null) DownloadBadge(itemId: item.id),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              // No play button here: the still is the play affordance now, and
              // two of them on one row is one too many. This is where the rest
              // of what can be done to an episode lives.
              if (item != null && selecting)
                Checkbox(
                  value: widget.selected,
                  onChanged: toggle == null ? null : (_) => toggle(),
                )
              else if (item != null)
                ItemActionMenu(
                  menuKey: _menu,
                  onSelect: toggle,
                  item: item,
                  seriesId: widget.seriesId,
                  shuffleFrom: widget.siblings,
                  onMediaInfo: () => showMediaInfo(context, item.id),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A small tonal pill on an episode row: its length, its air date.
class _MetaBadge extends StatelessWidget {
  const _MetaBadge({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final spacing = context.spacing;
    final scheme = context.colors;
    final style = context.texts.labelSmall?.copyWith(
      color: scheme.onSurfaceVariant,
    );

    return DecoratedBox(
      decoration: ShapeDecoration(
        shape: const StadiumBorder(),
        color: scheme.surfaceContainerHighest,
      ),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: spacing.sm,
          vertical: spacing.xs / 2,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, size: 12, color: scheme.onSurfaceVariant),
            SizedBox(width: spacing.xs),
            Text(label, maxLines: 1, style: style),
          ],
        ),
      ),
    );
  }
}

class _EpisodeThumb extends StatelessWidget {
  const _EpisodeThumb({required this.episode, this.artUrl});

  final Episode episode;
  final Uri? artUrl;

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;

    return ClipRRect(
      borderRadius: context.radii.chipAll,
      child: SizedBox(
        width: 108,
        height: 62,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            GradientArt(seed: '${episode.number}${episode.title}'),
            // Over the gradient, which stays the picture for an episode the
            // server has no still for. Same arrangement as `PosterTile`:
            // `RemoteArt` draws nothing while it loads and nothing on
            // failure, so there is always something underneath it.
            RemoteArt(url: artUrl),
            // A watched still is dimmed under its tick, so a season reads as
            // seen-and-not at a glance down the list.
            if (episode.watched)
              ColoredBox(color: Colors.black.withValues(alpha: 0.38)),
            Center(
              child: Icon(
                Icons.play_circle_rounded,
                size: 28,
                color: Colors.white.withValues(alpha: 0.86),
              ),
            ),
            if (episode.watched)
              Positioned(
                right: context.spacing.xs,
                top: context.spacing.xs,
                child: const WatchedBadge(),
              ),
            // No bar at all on an unwatched episode — an empty track would
            // read as "started but at zero".
            if (episode.progress > 0)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: LinearProgressIndicator(
                  value: episode.progress,
                  minHeight: 3,
                  backgroundColor: Colors.white.withValues(alpha: 0.35),
                  valueColor: AlwaysStoppedAnimation<Color>(scheme.primary),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Everything about a series that is not one of its episodes, drawn at the
/// foot of each season's episode list. Status, first aired and episode
/// length are left out: the header's facts already carry the status and the
/// typical runtime, and the year range says when it began.
class _SeriesInfo extends StatelessWidget {
  const _SeriesInfo({required this.item});

  final ServerItem item;

  @override
  Widget build(BuildContext context) {
    final spacing = context.spacing;
    final scheme = context.colors;
    final l10n = AppLocalizations.of(context);
    final padding = spacing.screenPadding(context.windowSize);

    final facts = <(String, String)>[
      if (item.studios.isNotEmpty) (l10n.studios, item.studios.join(', ')),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SizedBox(height: spacing.xl),
        for (final (String label, String value) in facts)
          Padding(
            padding: padding.copyWith(top: 0, bottom: spacing.sm),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                SizedBox(
                  width: 96,
                  child: Text(
                    label,
                    style: context.texts.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                Expanded(child: Text(value, style: context.texts.bodySmall)),
              ],
            ),
          ),
        if (item.people.isNotEmpty) ...<Widget>[
          Padding(
            padding: padding.copyWith(top: spacing.lg, bottom: spacing.md),
            child: Text(l10n.cast, style: context.texts.titleMedium),
          ),
          PeopleStrip(people: item.people),
        ],
        MediaImagesStrip(
          itemId: item.id,
          padding: padding.copyWith(top: spacing.xl, bottom: 0),
        ),
        SizedBox(height: spacing.xl),
        SimilarStrip(itemId: item.id, title: l10n.moreLikeThis),
        ExternalLinks(
          links: item.links,
          padding: padding.copyWith(top: spacing.xl, bottom: 0),
        ),
        SizedBox(height: spacing.xl * 2),
      ],
    );
  }
}
