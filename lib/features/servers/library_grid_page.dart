// This file is part of Kumo.
// Copyright (C) 2026 Nam <namicedtea@gmail.com>
// SPDX-License-Identifier: GPL-3.0-or-later
// See the LICENSE file at the app root for the full notice.

import '../admin/admin_item_actions.dart' show AdminItemMenu;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show HapticFeedback;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../app/tokens.dart';
import '../../l10n/app_localizations.dart';
import '../../servers/media_library_source.dart';
import '../libraries/last_library.dart';
import '../music/music_actions.dart';
import '../music/music_listing.dart';
import '../settings/settings_widgets.dart' show ServerMarkLegend, SettingsTitle;
import '../../widgets/gradient_art.dart';
import '../../widgets/poster_tile.dart';
import '../../widgets/remote_art.dart';
import '../../widgets/section_header.dart';
import 'item_actions.dart' show setWatchedAll, showPlaylistSheet;
import 'library_filter_sheet.dart';
import 'library_item_menu.dart';
import 'library_view_settings.dart';
import 'server_library.dart';
import 'shelves.dart';

/// What a [LibraryGridPage] was opened to show.
///
/// Only a **library** gets tabs. A box set and a playlist are drill-downs
/// reached from inside one — they hold a fixed set of items and have no
/// suggestions, favourites or collections of their own, so a tab bar over
/// them would be four rows that can never fill.
///
/// [musicAlbums] is a music genre's tile: a library's albums, narrowed. Not a
/// [collection], whose grid asks for films and would come back empty.
enum LibraryBrowse {
  library,
  collection,
  playlist,
  musicAlbums;

  static LibraryBrowse fromQuery(String? value) => switch (value) {
    'collection' => LibraryBrowse.collection,
    'playlist' => LibraryBrowse.playlist,
    'musicAlbums' => LibraryBrowse.musicAlbums,
    _ => LibraryBrowse.library,
  };
}

/// Bumped by the shell when the Libraries destination is tapped while already
/// on it: the second tap opens the library switcher, the way Search's second
/// tap puts the cursor in the field. A counter, so every re-tap is a change.
final ValueNotifier<int> librarySwitchRequests = ValueNotifier<int>(0);

/// Screen 1e — one library, as a poster grid with filters.
///
/// Three columns on a phone; wider windows add columns rather than stretching
/// the posters, so a poster is always about the same physical size.
class LibraryGridPage extends ConsumerStatefulWidget {
  const LibraryGridPage({
    super.key,
    this.title = 'Movies',
    this.viewId,
    this.browse = LibraryBrowse.library,
    this.onSwitchLibrary,
    this.genre,
    this.genreId,
  });

  final String title;

  /// Opens the grid already narrowed to this genre — what a tile on the
  /// Genres tab opens. Still an ordinary filter: removable like any other.
  final String? genre;

  /// The genre's own id, for the one thing that wants it over the name: a
  /// music genre's instant mix.
  final String? genreId;

  /// Set by the Libraries tab, which owns which library is showing and swaps
  /// this page for another when the title's switcher picks one. Null for a
  /// library pushed over the shell, which replaces its own route instead.
  final ValueChanged<String>? onSwitchLibrary;

  /// Which library to show. Null renders the empty state — the screen is
  /// always reached from a library tile, so a null id means the route was
  /// opened directly.
  ///
  /// A collection's id works here too: the server answers `/Items?parentId=`
  /// with the collection's films exactly as it answers with a library's, so
  /// one screen covers both and a box set is browsed rather than played.
  final String? viewId;

  final LibraryBrowse browse;

  @override
  ConsumerState<LibraryGridPage> createState() => _LibraryGridPageState();
}

class _LibraryGridPageState extends ConsumerState<LibraryGridPage>
    with TickerProviderStateMixin {
  /// Empty by default: a library opens showing everything in it. Hiding most
  /// of a collection until the user notices a chip is the wrong first
  /// impression.
  late LibraryFilter _filter = widget.genre == null
      ? LibraryFilter.none
      : LibraryFilter(genres: <String>{widget.genre!});

  /// What the user picked on this visit, which wins over what was saved.
  LibraryOrdering? _chosenOrdering;

  /// How many pages of the grid are wanted so far, and the query they were
  /// wanted for: a new sort or filter starts again from the first page.
  int _pages = 1;
  LibraryQuery? _pagedQuery;

  static const _defaultOrdering = LibraryOrdering(ServerSort.name);

  /// Only a library's own grid keeps its sort: a box set or a playlist
  /// drilled into is a different list, and a genre opens on its default.
  bool get _savesSort =>
      widget.browse == LibraryBrowse.library &&
      widget.viewId != null &&
      widget.genre == null;

  /// The sort in force: this visit's pick, else the one the server holds for
  /// this library, else by name. Read, not watched — whatever builds with it
  /// watches [librarySortProvider] itself.
  LibraryOrdering get _ordering {
    final chosen = _chosenOrdering;
    if (chosen != null) return chosen;
    if (_savesSort) {
      final saved = ref.read(librarySortProvider(widget.viewId!)).value;
      if (saved != null) return LibraryOrdering(saved.sort, saved.order);
    }
    return _defaultOrdering;
  }

  /// Whether the one filter the chip row draws directly is on.
  ///
  /// The chip and the sheet's Unwatched checkbox are the same filter rather
  /// than two that happen to agree — ticking either shows the same grid, and
  /// the chip lights up for a choice made in the sheet.
  bool get _unwatchedOnly => _filter.flags.contains(ItemFilter.unplayed);

  TabController? _tabs;

  /// The tabs on show, which depend on what the library holds — and that is
  /// only known once `/UserViews` lands, so they can change once after the
  /// first frame.
  List<_LibraryTab> _shown = _LibraryTab.forKind('');

  bool get _hasTabs =>
      widget.browse == LibraryBrowse.library && widget.viewId != null;

  /// The controller for [tabs], rebuilt when their number changes. The tab
  /// the user was on is kept where it still exists.
  TabController _controllerFor(List<_LibraryTab> tabs) {
    final existing = _tabs;
    if (existing != null && existing.length == tabs.length) return existing;

    final was = existing == null ? _LibraryTab.browse : _shown[existing.index];
    final index = tabs.indexOf(was);
    existing?.dispose();
    return _tabs =
        TabController(
            length: tabs.length,
            initialIndex: index < 0 ? 0 : index,
            vsync: this,
          )
          // The filter button belongs to Browse alone, so a tab change has to
          // rebuild the scaffold that shows or hides it.
          ..addListener(() {
            if (mounted) setState(() {});
          });
  }

  @override
  void initState() {
    super.initState();

    // Any library opened is the one the Libraries tab should come back to,
    // however it was reached. After the frame: a provider must not change
    // while the widget tree is being built.
    final viewId = widget.viewId;
    if (_hasTabs && viewId != null) {
      Future<void>.microtask(() {
        final profileId = ref.read(activeServerProvider)?.profile.id;
        if (!mounted || profileId == null) return;
        ref.read(lastLibraryProvider.notifier).remember(profileId, viewId);
      });
    }

    // Only the Libraries tab's own page answers the shell; a library pushed
    // over it has no destination of its own to be re-tapped.
    if (widget.onSwitchLibrary != null) {
      librarySwitchRequests.addListener(_onSwitchRequested);
    }
  }

  void _onSwitchRequested() {
    final viewId = widget.viewId;
    if (!_hasTabs || viewId == null) return;
    // After the frame: the same tap pops the branch back to this page, and
    // the sheet belongs on top of that, not under a route on its way out.
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      _closeViewSheet();
      final chosen = await showLibraryPicker(context, currentId: viewId);
      if (chosen != null && mounted) _switchTo(chosen);
    });
  }

  /// Opens [viewId] in place of the library on screen.
  void _switchTo(String viewId) {
    if (viewId == widget.viewId) return;
    _closeViewSheet();

    final inTab = widget.onSwitchLibrary;
    if (inTab != null) {
      inTab(viewId);
    } else {
      // Replaced rather than pushed: switching is a sideways move, and back
      // should leave the library screen, not walk through every one tried.
      GoRouter.of(context).pushReplacement('/library', extra: viewId);
    }
  }

  @override
  void dispose() {
    librarySwitchRequests.removeListener(_onSwitchRequested);
    _tabs?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;
    final l10n = AppLocalizations.of(context);
    final viewId = widget.viewId;

    final tabs = _LibraryTab.forKind(_collectionKind());
    if (_hasTabs) {
      _controllerFor(tabs);
      _shown = tabs;
    }

    return Scaffold(
      // Inside the Libraries tab the navigation bar already carries Search;
      // a library pushed over the shell has no bar, so it keeps the button.
      floatingActionButton: _floatingButtons(context),
      appBar: AppBar(
        backgroundColor: scheme.surfaceContainerHigh,
        // The Libraries tab's root has nothing under it to go back to.
        automaticallyImplyLeading: false,
        leading: context.canPop()
            ? IconButton(
                icon: const Icon(Icons.arrow_back_rounded),
                tooltip: l10n.actionBack,
                onPressed: () => context.pop(),
              )
            : null,
        title: _TitleWithCount(
          count: _countLabel(viewId),
          title: _hasTabs
              ? _LibrarySwitcher(
                  currentId: viewId!,
                  title: _titleFor(ref) ?? widget.title,
                  onSelected: _switchTo,
                )
              : Text(_titleFor(ref) ?? widget.title),
        ),
        actions: <Widget>[
          if (widget.browse == LibraryBrowse.musicAlbums &&
              widget.genreId != null)
            IconButton(
              icon: const Icon(Icons.auto_awesome_rounded),
              tooltip: l10n.instantMix,
              onPressed: () => playInstantMix(context, ref, widget.genreId!),
            ),
          IconButton(
            icon: const Icon(Icons.refresh_rounded),
            tooltip: l10n.refresh,
            onPressed: () => refreshLibraries(ref),
          ),
          IconButton(
            icon: const Icon(Icons.tune_rounded),
            tooltip: l10n.viewOptions,
            onPressed: _pickView,
          ),
          // Scan, refresh and edit, for an administrator; nothing otherwise.
          if (viewId != null)
            AdminItemMenu(
              itemId: viewId,
              title: _titleFor(ref) ?? widget.title,
              isLibrary: _hasTabs,
            ),
          // Search moved to the FAB: it is the frequent action here, and the
          // top-right corner is the one place a thumb cannot reach. Grid size
          // stays up here — it is set once and then left alone.
        ],
        bottom: _hasTabs
            ? TabBar(
                controller: _tabs,
                // More tabs than fit a phone — four labels like "Suggestions"
                // and "Collections" do not share 360dp readably. Scrolling is the
                // Material answer and the design's series screen already uses
                // a TabBar, so this is the same component doing the same job.
                isScrollable: true,
                tabAlignment: TabAlignment.start,
                tabs: <Widget>[
                  for (final _LibraryTab tab in _shown)
                    Tab(text: tab.label(l10n)),
                ],
              )
            : null,
      ),
      // A null id is the route opened directly rather than from a tile. It
      // still draws as a library — chips, count strip, empty grid — because a
      // screen that looks nothing like the one it is supposed to be reads as
      // a failure rather than as an empty library.
      body: viewId == null
          ? _mainTab(null)
          : switch (widget.browse) {
              LibraryBrowse.playlist => _PlaylistItems(playlistId: viewId),
              LibraryBrowse.collection => _mainTab(viewId),
              LibraryBrowse.musicAlbums => _musicTab(
                viewId,
                MusicListing.albums,
              ),
              LibraryBrowse.library => TabBarView(
                controller: _tabs,
                children: <Widget>[
                  for (final _LibraryTab tab in _shown)
                    switch (tab) {
                      _LibraryTab.browse => _mainTab(viewId),
                      _LibraryTab.albums => _musicTab(
                        viewId,
                        MusicListing.albums,
                      ),
                      _LibraryTab.artists => _musicTab(
                        viewId,
                        MusicListing.artists,
                      ),
                      _LibraryTab.songs => _musicTab(
                        viewId,
                        MusicListing.tracks,
                      ),
                      _LibraryTab.suggestions =>
                        _collectionKind() == 'books'
                            ? _BookSuggestionsTab(viewId: viewId)
                            : _SuggestionsTab(
                                viewId: viewId,
                                kind: _collectionKind(),
                              ),
                      _LibraryTab.upcoming => _UpcomingTab(viewId: viewId),
                      _LibraryTab.genres => _GenresTab(
                        viewId: viewId,
                        music: _collectionKind() == 'music',
                      ),
                      _LibraryTab.collections => _CollectionsTab(
                        viewId: viewId,
                      ),
                      _LibraryTab.playlists => const _PlaylistsTab(),
                    },
                ],
              ),
            },
    );
  }

  /// The grid's request, shared by the grid and the count in the title so
  /// both read one answer.
  ///
  /// The narrowing is the server's, not this screen's: a page holds a hundred
  /// of however many the library has, and filtering those would hide nothing
  /// past the hundredth while claiming to have filtered a library. Further
  /// pages are asked for as the grid is scrolled ([_loadMore]).
  _GridPages _gridRequest(String? viewId) {
    if (viewId == null) {
      return const _GridPages(
        AsyncValue<List<ServerItem>>.data(<ServerItem>[]),
      );
    }

    // Only a library groups: a box set's own grid is what the grouping opens.
    if (_savesSort) {
      // Waited for like the grouping, or the grid would load once by name and
      // again by the saved sort.
      final saved = ref.watch(librarySortProvider(widget.viewId!));
      if (!saved.hasValue && _chosenOrdering == null) {
        return const _GridPages(AsyncValue<List<ServerItem>>.loading());
      }
    }

    var group = false;
    if (widget.browse == LibraryBrowse.library) {
      final grouping = ref.watch(collectionGroupingProvider(viewId));
      // Waited for, or a library that groups would draw every film first.
      if (!grouping.hasValue) {
        return const _GridPages(AsyncValue<List<ServerItem>>.loading());
      }
      group = grouping.requireValue;
    }

    final query = LibraryQuery(
      viewId,
      _ordering.sort,
      order: _ordering.order,
      filter: _filter,
      groupCollections: group,
    );
    if (query != _pagedQuery) {
      _pagedQuery = query;
      _pages = 1;
    }

    // A page at a time, as the grid is scrolled: one request for the whole of
    // a library of thousands would hold the grid empty until all of it came.
    final items = <ServerItem>[];
    for (var page = 0; page < _pages; page++) {
      final request = ref.watch(
        libraryItemsProvider((query: query, page: page)),
      );
      final value = request.value;
      if (value == null) {
        // The first page decides what the grid shows; a later one only
        // whether more is on its way.
        if (page == 0) {
          return _GridPages(request);
        }
        return _GridPages(
          AsyncValue<List<ServerItem>>.data(items),
          more: true,
          loadingMore: request.isLoading,
          failed: request.hasError,
          wanted: _pages,
        );
      }
      items.addAll(value);
      // Random is one page only: the server deals a new order per request,
      // so a second page would repeat some of the first and skip others.
      if (value.length < libraryPageSize || query.sort == ServerSort.random) {
        return _GridPages(AsyncValue<List<ServerItem>>.data(items));
      }
    }
    return _GridPages(
      AsyncValue<List<ServerItem>>.data(items),
      more: true,
      wanted: _pages,
    );
  }

  /// Asks for the next page, unless one is already on its way or failed.
  void _loadMore(_GridPages grid) {
    // Several scroll ticks can land before the rebuild; only the first of
    // them asks for a page.
    if (!grid.canLoadMore || grid.wanted != _pages) return;
    setState(() => _pages++);
  }

  /// What the title says under the library's name, or null to say nothing.
  ///
  /// Unfiltered, the library's real total — the grid holds one page of it,
  /// and "100 items" over a library of 2,000 is a number that is simply
  /// wrong. Filtered, the server's narrowed answer is only known a page at a
  /// time, so a full page reads "100+" rather than claiming to be all of it.
  String? _countLabel(String? viewId) {
    if (widget.browse == LibraryBrowse.playlist ||
        widget.browse == LibraryBrowse.musicAlbums) {
      return null;
    }

    final l10n = AppLocalizations.of(context);

    // Music counts what the tab on screen lists. Filtered it says nothing: its
    // pages load as they are scrolled to, so no number here would be the total.
    if (viewId != null && _collectionKind() == 'music') {
      final listing = _tabs == null ? null : _shown[_tabs!.index].listing;
      if (listing == null || !_filter.isEmpty) return null;
      final total = ref
          .watch(musicItemCountProvider((viewId: viewId, listing: listing)))
          .value;
      return total == null ? null : l10n.itemCount(total);
    }

    if (viewId != null &&
        _filter.isEmpty &&
        widget.browse == LibraryBrowse.library) {
      final grouped =
          ref.watch(collectionGroupingProvider(viewId)).value ?? false;
      final total = ref
          .watch(
            grouped
                ? libraryGroupedCountProvider(viewId)
                : libraryItemCountProvider(viewId),
          )
          .value;
      // Nothing until the tally lands: "0 items" while it is in flight reads
      // as an empty library.
      return total == null ? null : l10n.itemCount(total);
    }

    final grid = _gridRequest(viewId);
    final items = grid.request.value;
    if (items == null) return null;
    if (grid.more) {
      return l10n.itemCountAtLeast(items.length);
    }
    // "12 unwatched" only while that is the whole of the narrowing. With a
    // genre or a year on it too, the sentence would be naming one of several
    // constraints and reading as the only one.
    return _filter.count == 1 && _unwatchedOnly
        ? l10n.unwatchedCount(items.length)
        : l10n.itemCount(items.length);
  }

  /// The grid of everything in the library, with the chips above it.
  ///
  /// [viewId] is null only for the route opened with no library behind it,
  /// which still draws the chips and a count of zero.
  Widget _mainTab(String? viewId) {
    final grid = _gridRequest(viewId);
    final request = grid.request;
    final items = request.value ?? const <ServerItem>[];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        _ActiveFilters(
          filter: _filter,
          onChanged: (next) => setState(() => _filter = next),
        ),
        // The count lives in the title now; a little air keeps the first row
        // of posters off the tab bar when no filter chips sit between them.
        if (_filter.isEmpty) SizedBox(height: context.spacing.sm),
        Expanded(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Expanded(
                child: PosterGrid(
                  items: items,
                  loading: request.isLoading && items.isEmpty,
                  loadingMore: grid.loadingMore,
                  onNearEnd: grid.canLoadMore ? () => _loadMore(grid) : null,
                  onTap: (item) => openServerItem(context, item),
                ),
              ),
              if (viewId != null)
                LetterIndexBar(
                  bottomClearance: _fabClearance(context),
                  selected: _filter.letter,
                  onSelected: (letter) => setState(
                    () => _filter = _filter.copyWith(letter: letter),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  /// Albums, artists or songs, with the same chips over them as the main grid.
  Widget _musicTab(String viewId, MusicListing listing) {
    if (_savesSort) ref.watch(librarySortProvider(widget.viewId!));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        _ActiveFilters(
          filter: _filter,
          onChanged: (next) => setState(() => _filter = next),
        ),
        if (_filter.isEmpty) SizedBox(height: context.spacing.sm),
        Expanded(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Expanded(
                child: MusicListingView(
                  listing: listing,
                  query: LibraryQuery(
                    viewId,
                    _ordering.sort,
                    order: _ordering.order,
                    filter: _filter,
                  ),
                ),
              ),
              LetterIndexBar(
                bottomClearance: _fabClearance(context),
                selected: _filter.letter,
                onSelected: (letter) =>
                    setState(() => _filter = _filter.copyWith(letter: letter)),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// The `CollectionType` of the library being shown, which is what names the
  /// first tab. Empty until `/UserViews` lands, and for a drill-down.
  String _collectionKind() {
    final viewId = widget.viewId;
    if (viewId == null) return '';

    final views = ref.watch(serverViewsProvider).value ?? const <LibraryView>[];
    for (final LibraryView v in views) {
      if (v.id == viewId) return v.kind;
    }
    return '';
  }

  /// How the grid is drawn: posters per row, and what each card says.
  ///
  /// Everything applies as it is changed, with the grid behind the sheet
  /// redrawing under it — a choice about how cards look is judged by looking.
  Future<void> _pickView() async {
    final kind = _collectionKind();
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      // As tall as its rows: the default stops at 9/16 of the window, which
      // on a phone hides the last switch below the fold.
      isScrollControlled: true,
      builder: (sheetContext) {
        _viewSheet = ModalRoute.of(sheetContext);
        return _ViewSheet(
          // Only where a film or a series can belong to a box set. A plain
          // folder calls itself `unknown` and may hold either.
          groupingViewId:
              _hasTabs &&
                  (kind == 'movies' || kind == 'tvshows' || kind == 'unknown')
              ? widget.viewId
              : null,
        );
      },
    );
    _viewSheet = null;
  }

  /// The View options sheet while it is open. It sits on the branch's
  /// navigator, so the navigation bar stays live beside it — re-tapping
  /// Libraries can switch the library with the sheet still up.
  ModalRoute<dynamic>? _viewSheet;

  /// Closes the View options sheet, which describes the library being left.
  void _closeViewSheet() {
    final route = _viewSheet;
    _viewSheet = null;
    if (route != null && route.isActive) route.navigator?.removeRoute(route);
  }

  /// The library's own name, once the views have loaded.
  String? _titleFor(WidgetRef ref) {
    final viewId = widget.viewId;
    // A collection and a playlist carry their name in the query — neither is
    // in `/UserViews`, so there is nothing to look it up in.
    if (viewId == null || widget.browse != LibraryBrowse.library) return null;

    final views = ref.watch(serverViewsProvider).value ?? const <LibraryView>[];
    for (final LibraryView v in views) {
      if (v.id == viewId) return v.name;
    }
    return null;
  }

  /// Whether the grid with its sort and filters is the one on screen — the
  /// Browse tab, or a box set, which is nothing but that grid.
  bool get _onGrid {
    if (widget.browse == LibraryBrowse.playlist) return false;
    final tabs = _tabs;
    if (tabs == null) return true;
    final tab = _shown[tabs.index];
    return tab == _LibraryTab.browse || tab.listing != null;
  }

  /// The filter button, and Search above it for a library pushed over the
  /// shell — inside the Libraries tab the navigation bar carries Search.
  Widget? _floatingButtons(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final inTab = widget.onSwitchLibrary != null;

    final filter = _onGrid
        ? Badge(
            // The count rides on the button, so a narrowed grid explains
            // itself even with the chips above it scrolled away.
            isLabelVisible: !_filter.isEmpty,
            label: Text('${_filter.count}'),
            child: FloatingActionButton(
              heroTag: 'library-options',
              tooltip: l10n.sortAndFilter,
              onPressed: _pickOptions,
              child: const Icon(Icons.tune_rounded),
            ),
          )
        : null;
    final search = inTab
        ? null
        : FloatingActionButton(
            heroTag: 'library-search',
            tooltip: l10n.navSearch,
            mini: filter != null,
            onPressed: () => context.go('/search'),
            child: const Icon(Icons.search_rounded),
          );

    if (filter == null) return search;
    if (search == null) return filter;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: <Widget>[
        search,
        SizedBox(height: context.spacing.md),
        filter,
      ],
    );
  }

  /// How far the floating buttons reach up from the foot of the body, so the
  /// letter bar beside the grid stops above them instead of under them.
  double _fabClearance(BuildContext context) {
    // M3's standard and small FAB sizes; Flutter exports no constant for them.
    const fab = 56.0;
    const smallFab = 40.0;
    final inTab = widget.onSwitchLibrary != null;
    return kFloatingActionButtonMargin +
        fab +
        (inTab ? 0 : smallFab + context.spacing.md);
  }

  Future<void> _pickOptions() async {
    final chosen = await showLibraryOptionsDialog(
      context,
      viewId: widget.viewId,
      ordering: _ordering,
      filter: _filter,
      collectionKind: _collectionKind(),
    );

    if (chosen == null || !mounted) return;
    final sortChanged = chosen.ordering != _ordering;
    setState(() {
      _chosenOrdering = chosen.ordering;
      _filter = chosen.filter;
    });

    if (sortChanged && _savesSort) {
      final messenger = ScaffoldMessenger.of(context);
      try {
        await ref
            .read(librarySortProvider(widget.viewId!).notifier)
            .set(chosen.ordering.sort, chosen.ordering.order);
      } on ServerException catch (e) {
        messenger.showSnackBar(SnackBar(content: Text(e.message)));
      }
    }
  }
}

/// The tabs a library screen carries, in the order Jellyfin's own web
/// client puts them.
///
/// No Favourites tab: starred items are one of the Browse grid's filters
/// already, and a tab that repeats a filter is a label crammed into a phone's
/// width for nothing.
enum _LibraryTab {
  /// Everything in the library, with the sort and filter button.
  browse,

  /// A music library's three listings, in place of [browse].
  albums,
  artists,
  songs,
  suggestions,

  /// What is announced and not yet out. TV only — films have no schedule.
  upcoming,

  /// One tile per genre, each opening the grid narrowed to it.
  genres,
  collections,
  playlists;

  /// The tabs a library of [kind] has. Upcoming only for TV; Genres for the
  /// two kinds whose items the server files by genre. An unknown kind — the
  /// views not loaded yet — gets the tabs every library has.
  ///
  /// Music is its own set. The server has no suggestions or box sets for it,
  /// and its first tab cannot be one grid: an album, an artist and a song are
  /// three different things to go looking for.
  ///
  /// Books keep the grid, with Suggestions as what is being read and what is
  /// new. Playlists are gone: a playlist plays, and a novel does not.
  static List<_LibraryTab> forKind(String kind) => kind == 'music'
      ? const <_LibraryTab>[albums, artists, songs, playlists, genres]
      : kind == 'books'
      ? const <_LibraryTab>[browse, suggestions, genres, collections]
      : <_LibraryTab>[
          browse,
          suggestions,
          if (kind == 'tvshows') upcoming,
          if (kind == 'movies' || kind == 'tvshows') genres,
          collections,
          playlists,
        ];

  String label(AppLocalizations l10n) {
    return switch (this) {
      _LibraryTab.browse => l10n.tabBrowse,
      _LibraryTab.albums => l10n.tabAlbums,
      _LibraryTab.artists => l10n.tabArtists,
      _LibraryTab.songs => l10n.tabSongs,
      _LibraryTab.suggestions => l10n.tabSuggestions,
      _LibraryTab.upcoming => l10n.tabUpcoming,
      _LibraryTab.genres => l10n.tabGenres,
      _LibraryTab.collections => l10n.tabCollections,
      _LibraryTab.playlists => l10n.tabPlaylists,
    };
  }

  /// What this tab lists, for the tabs that are a music listing.
  MusicListing? get listing => switch (this) {
    _LibraryTab.albums => MusicListing.albums,
    _LibraryTab.artists => MusicListing.artists,
    _LibraryTab.songs => MusicListing.tracks,
    _ => null,
  };
}

/// Episodes announced and not yet out, under a heading per air date.
class _UpcomingTab extends ConsumerWidget {
  const _UpcomingTab({required this.viewId});

  final String viewId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final spacing = context.spacing;
    final scheme = context.colors;
    final request = ref.watch(libraryUpcomingProvider(viewId));
    final items = request.value ?? const <ServerItem>[];

    if (items.isEmpty) {
      return request.isLoading
          ? const Center(child: CircularProgressIndicator())
          : _EmptyNote(text: l10n.noUpcoming);
    }

    final locale = Localizations.localeOf(context).toLanguageTag();
    final dayFormat = DateFormat.MMMMEEEEd(locale);

    // In the order the server sent them, which is soonest first; an episode
    // with no date yet goes under its own heading at the end.
    final byDay = <String, List<ServerItem>>{};
    final undated = <ServerItem>[];
    for (final ServerItem item in items) {
      final date = item.premiereDate;
      if (date == null) {
        undated.add(item);
      } else {
        byDay
            .putIfAbsent(dayFormat.format(date), () => <ServerItem>[])
            .add(item);
      }
    }
    if (undated.isNotEmpty) byDay[l10n.upcomingUndated] = undated;

    return ListView(
      padding: EdgeInsets.only(bottom: spacing.xl + context.systemBottomInset),
      children: <Widget>[
        for (final MapEntry<String, List<ServerItem>> day
            in byDay.entries) ...<Widget>[
          SectionHeader(title: day.key),
          for (final ServerItem episode in day.value)
            ListTile(
              contentPadding: spacing.screenPadding(context.windowSize),
              leading: ClipRRect(
                borderRadius: BorderRadius.circular(context.radii.thumb),
                child: SizedBox(
                  width: 96,
                  height: 54,
                  child: Stack(
                    fit: StackFit.expand,
                    children: <Widget>[
                      GradientArt(seed: episode.seriesTitle ?? episode.title),
                      RemoteArt(url: artUrlFor(ref, episode, maxWidth: 240)),
                    ],
                  ),
                ),
              ),
              title: Text(
                episode.seriesTitle ?? episode.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                <String>[
                  episodeCode(episode),
                  episode.title,
                ].where((p) => p.isNotEmpty).join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: scheme.onSurfaceVariant),
              ),
              onTap: () => openServerItem(context, episode),
            ),
        ],
      ],
    );
  }
}

/// A tile per genre, each opening the library's grid narrowed to it.
class _GenresTab extends ConsumerWidget {
  const _GenresTab({required this.viewId, this.music = false});

  final String viewId;

  /// A genre in a music library opens albums rather than the film grid.
  final bool music;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final spacing = context.spacing;
    final request = ref.watch(libraryGenresProvider(viewId));
    final genres = request.value ?? const <LibraryGenre>[];
    final source = ref.watch(activeServerProvider);

    if (genres.isEmpty) {
      return request.isLoading
          ? const Center(child: CircularProgressIndicator())
          : _EmptyNote(text: l10n.noGenres);
    }

    final gutter = spacing.screenHorizontal(context.windowSize);

    return GridView.builder(
      padding: EdgeInsets.fromLTRB(
        gutter,
        spacing.md,
        gutter,
        spacing.xl + context.systemBottomInset,
      ),
      gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 220,
        childAspectRatio: 16 / 9,
        mainAxisSpacing: spacing.md,
        crossAxisSpacing: spacing.md,
      ),
      itemCount: genres.length,
      itemBuilder: (context, i) {
        final genre = genres[i];
        return ClipRRect(
          borderRadius: context.radii.cardAll,
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              GradientArt(seed: genre.name),
              RemoteArt(url: source?.genreImageUrl(genre, maxWidth: 440)),
              // The name has to read over whatever picture is behind it.
              const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: <Color>[Color(0x00000000), Color(0xB3000000)],
                  ),
                ),
              ),
              Align(
                alignment: Alignment.bottomLeft,
                child: Padding(
                  padding: EdgeInsets.all(spacing.md),
                  child: Text(
                    genre.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: context.texts.titleMedium?.copyWith(
                      color: Colors.white,
                    ),
                  ),
                ),
              ),
              Material(
                type: MaterialType.transparency,
                child: InkWell(
                  // The library's own grid, narrowed by a removable filter
                  // rather than a separate genre screen: sort, filter and
                  // the poster size all work as they do everywhere else.
                  onTap: () => context.push(
                    Uri(
                      path: '/library',
                      queryParameters: <String, String>{
                        'title': genre.name,
                        'browse': music ? 'musicAlbums' : 'collection',
                        'genre': genre.name,
                        if (music) 'genreId': genre.id,
                      },
                    ).toString(),
                    extra: viewId,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// What the server suggests from this library.
///
/// Three shelves everywhere — what was being watched, what is next, what is
/// new — and, for a movie library, the server's own recommendation rows under
/// them. There is no `/Shows/Recommendations`, so a shows library gets the
/// first three and nothing is missing that could have been there.
class _SuggestionsTab extends ConsumerWidget {
  const _SuggestionsTab({required this.viewId, required this.kind});

  final String viewId;
  final String kind;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final spacing = context.spacing;
    final l10n = AppLocalizations.of(context);

    final resume = ref.watch(resumeInViewProvider(viewId));
    final nextUp = ref.watch(nextUpInViewProvider(viewId));
    final latest = ref.watch(latestInViewProvider(viewId));
    final shelves = ref.watch(librarySuggestionsProvider(viewId));

    final hasAnything =
        (resume.value?.isNotEmpty ?? false) ||
        (nextUp.value?.isNotEmpty ?? false) ||
        (latest.value?.isNotEmpty ?? false) ||
        (shelves.value?.isNotEmpty ?? false);

    // Only once every request has answered. A tab that says "nothing to
    // suggest" while four shelves are still in flight is wrong more often
    // than it is right.
    final settled =
        !resume.isLoading &&
        !nextUp.isLoading &&
        !latest.isLoading &&
        !shelves.isLoading;

    if (!hasAnything) {
      return settled
          ? _EmptyNote(text: l10n.noSuggestions)
          : const Center(child: CircularProgressIndicator());
    }

    return ListView(
      padding: EdgeInsets.only(
        top: spacing.md,
        bottom: spacing.xl + context.systemBottomInset,
      ),
      children: <Widget>[
        // Each header is drawn only with something under it: a title over
        // blank space reads as a shelf that failed to load.
        if (resume.value?.isNotEmpty ?? false) ...<Widget>[
          SectionHeader(title: l10n.continueWatching),
          ServerCardShelf(items: resume),
          SizedBox(height: spacing.sectionGap),
        ],
        if (nextUp.value?.isNotEmpty ?? false) ...<Widget>[
          SectionHeader(title: l10n.nextUp),
          ServerCardShelf(items: nextUp),
          SizedBox(height: spacing.sectionGap),
        ],
        if (latest.value?.isNotEmpty ?? false) ...<Widget>[
          SectionHeader(title: l10n.recentlyAdded),
          ServerPosterShelf(items: latest),
          SizedBox(height: spacing.sectionGap),
        ],
        for (final ServerShelf shelf
            in shelves.value ?? const <ServerShelf>[]) ...<Widget>[
          SectionHeader(title: _shelfTitle(l10n, shelf)),
          ServerPosterShelf(
            items: AsyncValue<List<ServerItem>>.data(shelf.items),
          ),
          SizedBox(height: spacing.sectionGap),
        ],
      ],
    );
  }
}

/// A books library's suggestions: what is being read, then what is new.
/// The server recommends films only, so there is nothing to add under them.
class _BookSuggestionsTab extends ConsumerWidget {
  const _BookSuggestionsTab({required this.viewId});

  final String viewId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final spacing = context.spacing;
    final l10n = AppLocalizations.of(context);
    final reading = ref.watch(resumeBooksInViewProvider(viewId));
    final latest = ref.watch(latestInViewProvider(viewId));

    final hasAnything =
        (reading.value?.isNotEmpty ?? false) ||
        (latest.value?.isNotEmpty ?? false);
    if (!hasAnything) {
      return !reading.isLoading && !latest.isLoading
          ? _EmptyNote(text: l10n.noBookSuggestions)
          : const Center(child: CircularProgressIndicator());
    }

    return ListView(
      padding: EdgeInsets.only(
        top: spacing.md,
        bottom: spacing.xl + context.systemBottomInset,
      ),
      children: <Widget>[
        if (reading.value?.isNotEmpty ?? false) ...<Widget>[
          SectionHeader(title: l10n.continueReading),
          ServerPosterShelf(items: reading),
          SizedBox(height: spacing.sectionGap),
        ],
        if (latest.value?.isNotEmpty ?? false) ...<Widget>[
          SectionHeader(title: l10n.recentlyAdded),
          ServerPosterShelf(items: latest),
        ],
      ],
    );
  }
}

/// The server's reason, said in the user's language.
///
/// The reason and its subject arrive separately — "SimilarToRecentlyPlayed"
/// and "Dune" — precisely so this sentence can be built here rather than
/// behind the HTTP client. A subject the server did not name, or a reason this
/// app has no wording for, falls back to a plain heading instead of a sentence
/// with a hole in it.
String _shelfTitle(AppLocalizations l10n, ServerShelf shelf) {
  if (shelf.subject.isEmpty) return l10n.suggestedForYou;

  return switch (shelf.kind) {
    SuggestionKind.similarToRecentlyPlayed => l10n.becauseYouWatched(
      shelf.subject,
    ),
    SuggestionKind.similarToLiked => l10n.becauseYouLike(shelf.subject),
    SuggestionKind.directorFromRecentlyPlayed ||
    SuggestionKind.likedDirector => l10n.directedBy(shelf.subject),
    SuggestionKind.actorFromRecentlyPlayed ||
    SuggestionKind.likedActor => l10n.starring(shelf.subject),
    SuggestionKind.unknown => l10n.suggestedForYou,
  };
}

class _CollectionsTab extends ConsumerWidget {
  const _CollectionsTab({required this.viewId});

  final String viewId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final request = ref.watch(libraryCollectionsProvider(viewId));

    return PosterGrid(
      items: request.value ?? const <ServerItem>[],
      loading: request.isLoading,
      emptyText: AppLocalizations.of(context).noCollections,
      onTap: (item) => openServerItem(context, item),
    );
  }
}

/// Every playlist on the server, under whichever library the user is in.
///
/// Not filtered by library, because a playlist is not owned by one: it holds
/// whatever was put in it, from wherever. Showing them all is the truth; a
/// filter would hide most of them under a heading claiming otherwise.
class _PlaylistsTab extends ConsumerWidget {
  const _PlaylistsTab();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final request = ref.watch(serverPlaylistsProvider);

    return PosterGrid(
      items: request.value ?? const <ServerItem>[],
      loading: request.isLoading,
      emptyText: AppLocalizations.of(context).noPlaylists,
      onTap: (item) => openServerPlaylist(context, item),
      // A playlist is played from its own page and cannot be collected or
      // put in another playlist, so the menu would hold nothing.
      itemMenu: false,
    );
  }
}

/// What is inside one playlist, in the order it was put there.
class _PlaylistItems extends ConsumerWidget {
  const _PlaylistItems({required this.playlistId});

  final String playlistId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final request = ref.watch(playlistItemsProvider(playlistId));

    return PosterGrid(
      items: request.value ?? const <ServerItem>[],
      loading: request.isLoading,
      emptyText: AppLocalizations.of(context).emptyPlaylist,
      onTap: (item) => openServerItem(context, item),
    );
  }
}

/// The poster grid every tab draws.
///
/// Column count is the user's setting; the poster is whatever a cell leaves
/// after the ink ring, so the artwork follows the columns rather than the
/// other way round.
class PosterGrid extends ConsumerStatefulWidget {
  const PosterGrid({
    super.key,
    required this.items,
    required this.onTap,
    this.loading = false,
    this.loadingMore = false,
    this.onNearEnd,
    this.emptyText,
    this.itemMenu = true,
  });

  final List<ServerItem> items;
  final ValueChanged<ServerItem> onTap;
  final bool loading;

  /// A further page is on its way; drawn as a bar along the grid's foot.
  final bool loadingMore;

  /// Called as the grid is scrolled near its end, for a grid that pages.
  /// Null when there is nothing more to ask for.
  final VoidCallback? onNearEnd;

  /// Shown when the list is empty and the request has settled. Null draws
  /// nothing, which is what the main grid wants — its count strip above
  /// already says "0 items".
  final String? emptyText;

  /// Whether a long press (or a right click) opens the item menu — Play,
  /// Shuffle, Select, Add to collection, Add to playlist — and whether the
  /// grid can be put into multi-select.
  final bool itemMenu;

  @override
  ConsumerState<PosterGrid> createState() => _PosterGridState();
}

class _PosterGridState extends ConsumerState<PosterGrid> {
  /// The ids picked in multi-select. Empty is not selecting: deselecting the
  /// last one leaves the mode, the way a phone's gallery does.
  final _selected = <String>{};

  bool get _selecting => _selected.isNotEmpty;

  void _toggle(ServerItem item) {
    setState(() {
      if (!_selected.remove(item.id)) _selected.add(item.id);
    });
  }

  void _clear() => setState(_selected.clear);

  /// The selected items, in grid order, among those still listed.
  List<ServerItem> get _selectedItems => <ServerItem>[
    for (final ServerItem i in widget.items)
      if (_selected.contains(i.id)) i,
  ];

  /// The selected ids that can go into a collection or a playlist.
  List<String> get _collectableIds => <String>[
    for (final ServerItem i in _selectedItems)
      if (canCollect(i)) i.id,
  ];

  /// The selected items that carry a watched mark: not songs, albums or
  /// artists, whose play count is the server's to keep.
  List<ServerItem> get _markable => <ServerItem>[
    for (final ServerItem i in _selectedItems)
      if (!i.kind.isMusic) i,
  ];

  /// Marks the selection watched or unwatched, then ends the selection.
  Future<void> _markWatched({required bool watched}) async {
    final l10n = AppLocalizations.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final ok = await setWatchedAll(ref, <String>[
      for (final ServerItem i in _markable) i.id,
    ], watched: watched);
    if (!ok) {
      messenger.showSnackBar(SnackBar(content: Text(l10n.actionFailed)));
    }
    if (mounted) _clear();
  }

  void _openMenu(ServerItem item, Offset position) {
    if (_selecting) {
      _toggle(item);
      return;
    }
    showLibraryItemMenu(
      context,
      ref,
      item,
      position: position,
      onSelect: () => _toggle(item),
    );
  }

  /// The grid, asking for its next page as it nears the end.
  Widget _paged(Widget grid) {
    final onNearEnd = widget.onNearEnd;
    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (onNearEnd != null &&
            notification.depth == 0 &&
            notification.metrics.extentAfter < 800) {
          onNearEnd();
        }
        return false;
      },
      child: Stack(
        children: <Widget>[
          Positioned.fill(child: grid),
          if (widget.loadingMore)
            const Align(
              alignment: Alignment.bottomCenter,
              child: LinearProgressIndicator(),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final spacing = context.spacing;
    final items = widget.items;

    if (items.isEmpty) {
      if (widget.loading) {
        return const Center(child: CircularProgressIndicator());
      }
      final text = widget.emptyText;
      return text == null ? const SizedBox.shrink() : _EmptyNote(text: text);
    }

    final columns = columnsForWidth(
      ref.watch(libraryColumnsProvider),
      MediaQuery.sizeOf(context).width,
    );
    final info = ref.watch(libraryCardInfoProvider);
    final l10n = AppLocalizations.of(context);

    final grid = LayoutBuilder(
      builder: (context, constraints) {
        final gutter =
            (spacing.screenHorizontal(context.windowSize) - spacing.hitInset)
                .clamp(0.0, double.infinity);
        final cell = (constraints.maxWidth - gutter * 2) / columns;
        final posterWidth = (cell - spacing.hitInset * 2).clamp(48.0, 400.0);
        // 2:3, the shape of the posters the server hands out. The design's
        // 108x142 is wider than that, and a cover-fitted poster lost its
        // sides to it. Keeping one ratio means five columns look like three,
        // only smaller.
        final posterHeight = posterWidth * 3 / 2;

        return GridView.builder(
          padding: EdgeInsets.fromLTRB(
            gutter,
            0,
            gutter,
            // The selection bar takes the inset while it is up.
            spacing.md + (_selecting ? 0 : context.systemBottomInset),
          ),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            mainAxisSpacing: spacing.sm,
            crossAxisSpacing: 0,
            // Fixed height, not an aspect ratio: the caption is two lines of
            // text, whose height does not scale with the column width.
            mainAxisExtent: PosterTile.outerHeight(
              context,
              posterHeight,
              withCaption: info.caption,
            ),
          ),
          itemCount: items.length,
          itemBuilder: (context, i) {
            final item = items[i];
            final tile = PosterTile(
              item: libraryItemFrom(item),
              caption: info.caption ? cardCaption(item, l10n, info) : null,
              badge: info.count ? cardCount(item, l10n) : null,
              artUrl: artUrlFor(ref, item, maxWidth: 300),
              width: posterWidth,
              posterHeight: posterHeight,
              onTap: () => _selecting ? _toggle(item) : widget.onTap(item),
            );
            if (!widget.itemMenu) return tile;

            // Long press on a touch screen, right click with a mouse. The
            // tile's own InkWell has no long-press handler, so this one wins
            // that gesture while taps still reach the tile.
            return GestureDetector(
              onLongPressStart: (d) => _openMenu(item, d.globalPosition),
              onSecondaryTapUp: (d) => _openMenu(item, d.globalPosition),
              child: _selecting
                  ? _SelectableTile(
                      selected: _selected.contains(item.id),
                      inset: spacing.hitInset,
                      child: tile,
                    )
                  : tile,
            );
          },
        );
      },
    );

    final paged = _paged(grid);
    if (!_selecting) return paged;

    final markable = _markable;
    final allWatched =
        markable.isNotEmpty && markable.every((ServerItem i) => i.played);
    final books =
        markable.isNotEmpty &&
        markable.every((ServerItem i) => i.kind == ServerItemKind.book);

    // Back leaves the selection before it leaves the screen.
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _clear();
      },
      child: Column(
        children: <Widget>[
          Expanded(child: paged),
          SelectionBar(
            count: _selectedItems.length,
            onClear: _clear,
            onSelectAll: () =>
                setState(() => _selected.addAll(items.map((i) => i.id))),
            onPlay: () => playLibraryItems(context, ref, _selectedItems),
            onShuffle: () =>
                playLibraryItems(context, ref, _selectedItems, shuffle: true),
            onAddToCollection: () =>
                showCollectionSheet(context, ref, itemIds: _collectableIds),
            onAddToPlaylist: () =>
                showPlaylistSheet(context, ref, itemIds: _collectableIds),
            allWatched: allWatched,
            books: books,
            onMarkWatched: markable.isEmpty
                ? null
                : () => _markWatched(watched: !allWatched),
          ),
        ],
      ),
    );
  }
}

/// A tile in multi-select: a check in the corner, and the artwork dimmed
/// once it is picked so the picked ones read at a glance.
class _SelectableTile extends StatelessWidget {
  const _SelectableTile({
    required this.selected,
    required this.inset,
    required this.child,
  });

  final bool selected;
  final double inset;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;
    final spacing = context.spacing;

    return Stack(
      children: <Widget>[
        AnimatedOpacity(
          duration: const Duration(milliseconds: 120),
          opacity: selected ? 0.6 : 1,
          child: child,
        ),
        Positioned(
          top: inset + spacing.xs,
          left: inset + spacing.xs,
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: selected
                    ? scheme.primary
                    : scheme.scrim.withValues(alpha: 0.45),
                border: Border.all(color: scheme.onPrimary, width: 2),
              ),
              child: Padding(
                padding: const EdgeInsets.all(2),
                child: Icon(
                  Icons.check_rounded,
                  size: 16,
                  color: selected ? scheme.onPrimary : Colors.transparent,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// A centred sentence where a grid would be — an empty tab explains itself
/// rather than showing blank space the user reads as a failure.
class _EmptyNote extends StatelessWidget {
  const _EmptyNote({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: context.spacing.screenHorizontal(context.windowSize),
        ),
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: context.texts.bodyMedium?.copyWith(
            color: context.colors.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

/// Posters per row, whether collections are grouped, then which facts the
/// cards carry.
class _ViewSheet extends ConsumerWidget {
  const _ViewSheet({this.groupingViewId});

  /// The library the grouping switch applies to. Null leaves the switch out.
  final String? groupingViewId;

  Future<void> _setGrouping(
    BuildContext context,
    WidgetRef ref,
    String viewId,
    bool group,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      await ref.read(collectionGroupingProvider(viewId).notifier).set(group);
    } on ServerException catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final spacing = context.spacing;
    final columns = ref.watch(libraryColumnsProvider);
    final info = ref.watch(libraryCardInfoProvider);
    final setInfo = ref.read(libraryCardInfoProvider.notifier).set;
    final groupingId = groupingViewId;

    Widget heading(String text) => Padding(
      padding: EdgeInsets.fromLTRB(
        spacing.lg,
        spacing.md,
        spacing.lg,
        spacing.sm,
      ),
      child: Text(
        text,
        style: context.texts.titleSmall?.copyWith(
          color: context.colors.primary,
        ),
      ),
    );

    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.only(bottom: spacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            heading(l10n.gridSize),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: spacing.lg),
              child: Wrap(
                spacing: spacing.sm,
                runSpacing: spacing.sm,
                children: <Widget>[
                  for (
                    var n = LibraryColumnsController.minColumns;
                    n <= LibraryColumnsController.maxColumns;
                    n++
                  )
                    ChoiceChip(
                      label: Text(l10n.gridColumns(n)),
                      selected: n == columns,
                      onSelected: (_) =>
                          ref.read(libraryColumnsProvider.notifier).set(n),
                    ),
                ],
              ),
            ),
            if (groupingId != null)
              SwitchListTile(
                title: SettingsTitle(l10n.groupByCollection, onServer: true),
                subtitle: Text(l10n.groupByCollectionSub),
                value:
                    ref.watch(collectionGroupingProvider(groupingId)).value ??
                    false,
                onChanged: (on) => _setGrouping(context, ref, groupingId, on),
              ),
            heading(l10n.showOnCards),
            SwitchListTile(
              title: SettingsTitle(l10n.cardYear, onServer: true),
              value: info.year,
              onChanged: (on) => setInfo(info.copyWith(year: on)),
            ),
            SwitchListTile(
              title: SettingsTitle(l10n.cardCount, onServer: true),
              subtitle: Text(l10n.cardCountSub),
              value: info.count,
              onChanged: (on) => setInfo(info.copyWith(count: on)),
            ),
            SwitchListTile(
              title: SettingsTitle(l10n.cardStatus, onServer: true),
              subtitle: Text(l10n.cardStatusSub),
              value: info.status,
              onChanged: (on) => setInfo(info.copyWith(status: on)),
            ),
            const ServerMarkLegend(),
          ],
        ),
      ),
    );
  }
}

/// The app bar's title with the item count under it, in the smaller type
/// the server home uses for its host line.
class _TitleWithCount extends StatelessWidget {
  const _TitleWithCount({required this.title, required this.count});

  final Widget title;
  final String? count;

  @override
  Widget build(BuildContext context) {
    final label = count;
    if (label == null) return title;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        title,
        Padding(
          // Under the switcher's text, not under its ink.
          padding: EdgeInsets.symmetric(horizontal: context.spacing.sm),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: context.texts.labelMedium?.copyWith(
              color: context.colors.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }
}

/// The library's name in the app bar, which is also how to move to another
/// library: tapping it lists them all.
class _LibrarySwitcher extends ConsumerWidget {
  const _LibrarySwitcher({
    required this.currentId,
    required this.title,
    required this.onSelected,
  });

  final String currentId;
  final String title;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);

    return Semantics(
      button: true,
      hint: l10n.switchLibrary,
      child: InkWell(
        borderRadius: BorderRadius.circular(context.radii.card),
        onTap: () => _open(context),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: context.spacing.sm,
            vertical: context.spacing.xs,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Flexible(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 2),
              const Icon(Icons.arrow_drop_down_rounded),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _open(BuildContext context) async {
    final chosen = await showLibraryPicker(context, currentId: currentId);
    if (chosen != null) onSelected(chosen);
  }
}

/// The library picker on screen, if any. One at a time: the sheet's barrier
/// covers the branch but not the navigation bar, so another tap on Libraries
/// would otherwise stack a second sheet on the first. Held by the sheet's own
/// state rather than a flag around the call, so a sheet torn down without
/// ever answering (its navigator gone) cannot leave it set.
_PickerSheetFrameState? _openPicker;

/// Lists the server's libraries in a sheet; resolves to the one picked, or
/// null when dismissed — and at once to null when one is already open, which
/// stays the one on screen.
Future<String?> showLibraryPicker(
  BuildContext context, {
  required String currentId,
}) async {
  if (_openPicker != null) return null;
  return showModalBottomSheet<String>(
    context: context,
    useSafeArea: true,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (_) =>
        _PickerSheetFrame(child: _LibraryPickerSheet(currentId: currentId)),
  );
}

/// Marks the picker as open while mounted, and closes the route it sits in
/// once its branch stops being shown.
///
/// The sheet lives in the Libraries branch's own navigator, which the shell
/// keeps mounted offstage when another tab is chosen — so without this the
/// sheet would be waiting there on the way back. The shell turns tickers off
/// for a hidden branch, and that is the signal. Removed rather than popped:
/// a pop animates, and an animation with its ticker off does not run.
class _PickerSheetFrame extends StatefulWidget {
  const _PickerSheetFrame({required this.child});

  final Widget child;

  @override
  State<_PickerSheetFrame> createState() => _PickerSheetFrameState();
}

class _PickerSheetFrameState extends State<_PickerSheetFrame> {
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    _openPicker = this;
  }

  @override
  void dispose() {
    if (identical(_openPicker, this)) _openPicker = null;
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (TickerMode.valuesOf(context).enabled || _closing) return;

    final route = ModalRoute.of(context);
    if (route == null) return;
    _closing = true;
    // Not during a build: the navigator is mid-update.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (route.isActive) route.navigator?.removeRoute(route);
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _LibraryPickerSheet extends ConsumerWidget {
  const _LibraryPickerSheet({required this.currentId});

  final String currentId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final spacing = context.spacing;
    final scheme = context.colors;
    final l10n = AppLocalizations.of(context);
    final viewsAsync = ref.watch(serverViewsProvider);
    final views = viewsAsync.value ?? const <LibraryView>[];

    return ListView(
      shrinkWrap: true,
      padding: EdgeInsets.only(bottom: spacing.lg),
      children: <Widget>[
        Padding(
          padding: EdgeInsets.fromLTRB(spacing.xl, 0, spacing.md, spacing.sm),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  l10n.switchLibrary,
                  style: context.texts.titleLarge,
                ),
              ),
              // Asks the server again for every library and its count: a
              // library added, renamed or filled elsewhere shows up here
              // without reopening the server.
              IconButton(
                tooltip: l10n.refresh,
                onPressed: viewsAsync.isLoading
                    ? null
                    : () {
                        ref.invalidate(serverViewsProvider);
                        ref.invalidate(libraryItemCountProvider);
                      },
                icon: viewsAsync.isLoading
                    ? const SizedBox.square(
                        dimension: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh_rounded),
              ),
            ],
          ),
        ),
        for (final LibraryView view in views)
          Builder(
            builder: (context) {
              final count = ref.watch(libraryItemCountProvider(view.id)).value;
              final section = librarySectionFrom(view, itemCount: count);
              final selected = view.id == currentId;

              return ListTile(
                contentPadding: EdgeInsets.symmetric(horizontal: spacing.xl),
                selected: selected,
                selectedTileColor: scheme.secondaryContainer,
                leading: Icon(section.icon),
                title: Text(view.name),
                subtitle: count == null
                    ? null
                    : Text(l10n.itemCount(section.itemCount)),
                trailing: selected ? const Icon(Icons.check_rounded) : null,
                onTap: () => Navigator.of(context).pop(view.id),
              );
            },
          ),
      ],
    );
  }
}

/// What the grid is narrowed by, one removable chip per constraint, with a
/// way to clear them all. Nothing at all while nothing is on.
///
/// The dialog behind the filter button is where filters are chosen; this is
/// where they are seen — a count says *that* a library is narrowed, never by
/// what, and the way out of one stale genre should not be the whole dialog.
class _ActiveFilters extends StatelessWidget {
  const _ActiveFilters({required this.filter, required this.onChanged});

  final LibraryFilter filter;
  final ValueChanged<LibraryFilter> onChanged;

  @override
  Widget build(BuildContext context) {
    if (filter.isEmpty) return const SizedBox.shrink();

    final spacing = context.spacing;
    final l10n = AppLocalizations.of(context);
    final padding = spacing.screenPadding(context.windowSize);

    Widget chip(String label, LibraryFilter without) => InputChip(
      label: Text(label),
      onDeleted: () => onChanged(without),
      visualDensity: VisualDensity.compact,
    );

    final chips = <Widget>[
      if (filter.letter case final String letter)
        chip(l10n.filterStartsWith(letter), filter.copyWith(letter: null)),
      if (filter.text.isNotEmpty)
        InputChip(
          avatar: const Icon(Icons.search_rounded),
          label: Text(filter.text),
          onDeleted: () => onChanged(filter.copyWith(text: '')),
          deleteButtonTooltipMessage: l10n.filterSearchClear,
          visualDensity: VisualDensity.compact,
        ),
      for (final ItemFilter flag in filter.flags)
        chip(
          flagLabel(flag, l10n),
          filter.copyWith(
            flags: LibraryFilter.toggled(filter.flags, flag, false),
          ),
        ),
      for (final SeriesStatus status in filter.status)
        chip(
          statusLabel(status, l10n),
          filter.copyWith(
            status: LibraryFilter.toggled(filter.status, status, false),
          ),
        ),
      for (final ItemFeature feature in filter.features)
        chip(
          featureLabel(feature, l10n),
          filter.copyWith(
            features: LibraryFilter.toggled(filter.features, feature, false),
          ),
        ),
      for (final String genre in filter.genres)
        chip(
          genre,
          filter.copyWith(
            genres: LibraryFilter.toggled(filter.genres, genre, false),
          ),
        ),
      for (final int year in filter.years)
        chip(
          '$year',
          filter.copyWith(
            years: LibraryFilter.toggled(filter.years, year, false),
          ),
        ),
      for (final String rating in filter.parentalRatings)
        chip(
          rating,
          filter.copyWith(
            parentalRatings: LibraryFilter.toggled(
              filter.parentalRatings,
              rating,
              false,
            ),
          ),
        ),
      for (final String tag in filter.tags)
        chip(
          tag,
          filter.copyWith(tags: LibraryFilter.toggled(filter.tags, tag, false)),
        ),
    ];

    return SizedBox(
      height: 48,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.fromLTRB(padding.left, 6, padding.right, 2),
        children: <Widget>[
          for (final Widget c in chips) ...<Widget>[
            c,
            SizedBox(width: spacing.sm),
          ],
          TextButton(
            onPressed: () => onChanged(LibraryFilter.none),
            child: Text(l10n.clearAll),
          ),
        ],
      ),
    );
  }
}

/// The grid's pages so far: what to draw, and whether more is to come.
@immutable
class _GridPages {
  const _GridPages(
    this.request, {
    this.more = false,
    this.loadingMore = false,
    this.failed = false,
    this.wanted = 1,
  });

  /// How many pages were wanted when this was read.
  final int wanted;

  /// The first page's state while it is the only one, then every page joined.
  final AsyncValue<List<ServerItem>> request;

  /// The last page fetched was full, so the library may hold more.
  final bool more;

  /// A page past the first is in flight.
  final bool loadingMore;

  /// A page past the first failed; it is not asked for again on every scroll
  /// tick, and Refresh is the way back.
  final bool failed;

  bool get canLoadMore => more && !loadingMore && !failed && request.hasValue;
}

/// The `#`, A–Z strip down the right of the grid. A tap narrows the grid to
/// titles starting with that letter and a second tap on it lets go; a drag
/// runs down the strip and settles on the letter it is lifted from, so one
/// request goes out rather than one per letter passed over.
///
/// The server does the narrowing (`nameStartsWith`), like every other filter:
/// jumping within the pages already loaded would find nothing past them.
class LetterIndexBar extends StatefulWidget {
  const LetterIndexBar({
    super.key,
    required this.selected,
    required this.onSelected,
    this.bottomClearance = 0,
  });

  /// Room left free at the foot for the floating buttons over the same
  /// corner, which would otherwise cover the last letters.
  final double bottomClearance;

  /// The letter in force, or null for every title.
  final String? selected;

  /// Called with the letter chosen, or null to clear it.
  final ValueChanged<String?> onSelected;

  static const List<String> letters = <String>[
    LibraryFilter.nonLetter,
    'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'K', 'L', 'M', //
    'N', 'O', 'P', 'Q', 'R', 'S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z',
  ];

  @override
  State<LetterIndexBar> createState() => _LetterIndexBarState();
}

class _LetterIndexBarState extends State<LetterIndexBar> {
  /// The letter under a finger mid-drag, drawn as chosen before it is.
  String? _dragging;

  String _letterAt(double dy, double height) {
    final i = (dy / height * LetterIndexBar.letters.length).floor().clamp(
      0,
      LetterIndexBar.letters.length - 1,
    );
    return LetterIndexBar.letters[i];
  }

  void _tap(String letter) =>
      widget.onSelected(letter == widget.selected ? null : letter);

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;
    final spacing = context.spacing;
    final l10n = AppLocalizations.of(context);
    final shown = _dragging ?? widget.selected;

    return Padding(
      padding: EdgeInsets.fromLTRB(
        0,
        spacing.xs,
        spacing.xs,
        spacing.sm + widget.bottomClearance + context.systemBottomInset,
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
            width: 28,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final height = constraints.maxHeight;
                return GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapUp: (d) => _tap(_letterAt(d.localPosition.dy, height)),
                  onVerticalDragStart: (d) => setState(
                    () => _dragging = _letterAt(d.localPosition.dy, height),
                  ),
                  onVerticalDragUpdate: (d) {
                    final letter = _letterAt(d.localPosition.dy, height);
                    if (letter != _dragging) {
                      HapticFeedback.selectionClick();
                      setState(() => _dragging = letter);
                    }
                  },
                  onVerticalDragEnd: (_) {
                    final letter = _dragging;
                    setState(() => _dragging = null);
                    if (letter != null && letter != widget.selected) {
                      widget.onSelected(letter);
                    }
                  },
                  onVerticalDragCancel: () => setState(() => _dragging = null),
                  child: Padding(
                    padding: EdgeInsets.symmetric(vertical: spacing.xs),
                    child: Column(
                      children: <Widget>[
                        for (final String letter in LetterIndexBar.letters)
                          Expanded(
                            child: _LetterCell(
                              letter: letter,
                              selected: letter == shown,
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
  const _LetterCell({required this.letter, required this.selected});

  final String letter;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;
    final style = Theme.of(context).textTheme.labelMedium;

    return Semantics(
      button: true,
      selected: selected,
      child: Center(
        child: FittedBox(
          child: DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: selected ? scheme.primary : Colors.transparent,
            ),
            child: SizedBox.square(
              dimension: 22,
              child: Center(
                child: Text(
                  letter,
                  style: style?.copyWith(
                    color: selected
                        ? scheme.onPrimary
                        : scheme.onSurfaceVariant,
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
