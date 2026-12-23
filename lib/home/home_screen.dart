import 'dart:async';
import 'dart:math' as math;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../screens/comic_reader_screen.dart';
import '../../services/comic_cache_service.dart';
import '../../services/comic_cover_service.dart';
import '../../services/comic_identity.dart';
import '../../services/comic_library_service.dart';
import '../../services/comic_parser_service.dart';
import '../../services/reading_progress_service.dart';
import '../../services/reading_stats_service.dart';
import '../settings/app_theme.dart';
import '../settings/home_shortcuts_controller.dart';
import '../settings/library_display_controller.dart';
import '../settings/page_layout_controller.dart';
import '../settings/reader_bar_controller.dart';
import '../settings/reader_gesture_controller.dart';
import '../settings/settings_screen.dart';
import '../settings/storage_controller.dart';
import 'bookshelf_backdrop.dart';
import 'comic_entry_card.dart';
import 'library_file_ops.dart';
import 'library_models.dart';
import 'shelf_decor_controller.dart';
import 'shelf_decor_models.dart';
import 'shelf_decor_picker_sheet.dart';
import 'shelf_decor_slot.dart';
import '../widgets/spine_cover_cropper_dialog.dart';

/// ==========================================
/// Library Dashboard (import + grid/list/stack)
/// ==========================================

enum _ImportChoice { file, folder, watch, stopWatch }

/// Finished comics waiting out their Undo window.
class _PendingAutoDelete {
  _PendingAutoDelete(this.ids, this.scope);

  final Set<String> ids;

  /// The scope that was announced to the user.
  final AutoDeleteScope scope;

  Timer? timer;
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? snackBar;
  bool snackBarVisible = false;
}

class ComicProcessorScreen extends StatefulWidget {
  const ComicProcessorScreen({
    super.key,
    required this.title,
    required this.themeController,
    required this.displayController,
    required this.homeShortcutsController,
    required this.shelfDecorController,
    required this.gestureController,
    required this.readerBarController,
    required this.pageLayoutController,
    required this.storageController,
  });

  final String title;

  /// These controllers are created in `main()` and owned by `PanelShiftApp`.
  /// The home screen listens to [displayController],
  /// [homeShortcutsController] and [shelfDecorController]; every edit happens
  /// in the Settings screen or decor sheet.
  final AppThemeController themeController;
  final LibraryDisplayController displayController;
  final HomeShortcutsController homeShortcutsController;
  final ShelfDecorController shelfDecorController;
  /// Reader tap zones and edge brightness swipe. Edited in Settings, read by
  /// the reader; the home screen only passes it along.
  final ReaderGestureController gestureController;

  /// Pinned reader-bar tools and reading defaults. Edited in Settings and in
  /// the reader; the home screen only passes it along.
  final ReaderBarController readerBarController;

  /// Page fit mode, panel splitting and zoom carry-over. Edited in Settings,
  /// read by the reader; the home screen only passes it along.
  final PageLayoutController pageLayoutController;

  /// Auto-delete and CBR retention. Read at the moment each action happens.
  final StorageController storageController;

  @override
  State<ComicProcessorScreen> createState() => ComicProcessorScreenState();
}

class ComicProcessorScreenState extends State<ComicProcessorScreen>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  static const String _sortKey = 'panelshift.librarySort.v1';
  static const String _sectionSortKey = 'panelshift.sectionSort.v1';

  /// Order in which [ComicLibraryService.loadLibrary] returns comics: `true`
  /// when the oldest import comes first (new imports are appended), `false`
  /// when the newest import comes first. If "Newest to oldest import" shows
  /// up reversed, flip this one flag.
  static const bool _registryIsOldestFirst = true;

  static final RegExp _numberChunks = RegExp(r'\d+|\D+');
  static final RegExp _whitespace = RegExp(r'\s+');

  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();

  // Shown in the banner while a comic is being opened/indexed.
  String? _busyMessage;
  bool _isProcessing = false;

  List<ComicIdentity> _library = const <ComicIdentity>[];
  bool _libraryLoaded = false;
  int _libraryLoadSeq = 0;
  bool _didAttemptLaunchAutoOpen = false;

  // Display settings. The source of truth is [LibraryDisplayController]
  // (edited in the Settings screen). These fields are the values the library
  // is currently laid out with: [_onDisplayChanged] re-maps the scroll offset
  // against them *before* copying the controller's new values in, which is
  // what keeps the same comics on screen across a layout change.
  LibraryDisplayController get _display => widget.displayController;

  late LibraryViewMode _viewMode = _display.viewMode;

  // Bookshelf mode: comics stand on wooden shelves instead of plain cards.
  late bool _isBookshelfMode = _display.bookshelfMode;

  // Title visibility the user chose per view mode. A mode that is missing here
  // has never been toggled and follows its default (see [_showTitleFor]).
  late Map<LibraryViewMode, bool> _showTitleOverrides =
  Map<LibraryViewMode, bool>.of(_display.showTitleOverrides);

  // Comics per row in the grid: 0 = Auto (responsive), otherwise 2..6.
  late int _gridColumns = _display.gridColumns;

  // One controller per layout: each scroll view keeps its own position and the
  // painted shelves can follow it. [_libraryWidth] is cached from the latest
  // layout pass so toggling bookshelf mode can re-map the scroll offset.
  final ScrollController _gridScroll = ScrollController();
  final ScrollController _listScroll = ScrollController();
  final ScrollController _stackScroll = ScrollController();
  final ScrollController _verticalStackScroll = ScrollController();
  double _libraryWidth = 0;

  // Sorting + searching. [_library] is the raw registry, [_sorted] is the
  // whole library in the chosen order and [_visible] is [_sorted] narrowed by
  // the search query. The grid, list and stack always render [_sections],
  // which are built from [_visible].
  LibrarySort _sort = LibrarySort.newestFirst;
  bool _sortLoaded = false;
  // How the folder / user-built sections are ordered (the ungrouped section
  // always stays on top).
  SectionSort _sectionSort = SectionSort.oldestFirst;
  bool _isSearching = false;
  String _searchQuery = '';
  List<ComicIdentity> _sorted = const <ComicIdentity>[];
  List<ComicIdentity> _visible = const <ComicIdentity>[];

  // [_visible] split into shelf sections: the ungrouped comics first, then one
  // section per imported folder in import order.
  List<LibrarySection> _sections = const <LibrarySection>[];
  final TextEditingController _searchController = TextEditingController();

  // Last-read timestamp per comic id (only comics that have progress).
  final Map<String, int> _lastReadAt = <String, int>{};
  int _readTimesSeq = 0;

  // Lower-cased titles, so each keystroke only does cheap `contains` checks.
  final Map<String, String> _lowerTitles = <String, String>{};

  // Comics being deleted in bulk: hidden immediately, even if a registry
  // reload lands before their removal has finished.
  final Set<String> _removing = <String>{};

  // Watch folder (automatic imports). Syncing never touches [_isProcessing],
  // so opening, reading and browsing are never locked by a background import.
  static const Duration _watchDebounce = Duration(seconds: 2);
  static const Duration _watchResumeDelay = Duration(milliseconds: 500);
  static const Duration _watchRetryDelay = Duration(seconds: 5);
  static const int _watchMaxRetries = 6;

  Timer? _watchDebounceTimer;
  bool _isWatchSyncing = false;
  bool _watchSyncPending = false; // a trigger arrived while a sync ran
  bool _watchForcePending = false; // ... and asked for a full re-check
  bool _watchAccessLostNotified = false;
  int _watchRetries = 0;

  // Multi-select: ids of the comics ticked on the dashboard. Selection mode is
  // simply "at least one id selected"; unticking the last one leaves it.
  final Set<String> _selectedIds = <String>{};
  bool get _isSelecting => _selectedIds.isNotEmpty;

  // Subset of _selectedIds that currently have a custom spine image saved.
  final Set<String> _selectedWithCustomSpine = <String>{};
  int _customSpineCheckSeq = 0;

  Future<void> _refreshSelectedCustomSpines() async {
    final int seq = ++_customSpineCheckSeq;
    final List<String> ids = List<String>.of(_selectedIds);
    final Set<String> withSpine = <String>{};
    for (final String id in ids) {
      final File? file = await ComicCoverService.getCustomSpineFile(id);
      if (file != null) withSpine.add(id);
    }
    if (!mounted || seq != _customSpineCheckSeq) return;
    if (withSpine.length == _selectedWithCustomSpine.length &&
        _selectedWithCustomSpine.containsAll(withSpine)) {
      return;
    }
    setState(() {
      _selectedWithCustomSpine
        ..clear()
        ..addAll(withSpine);
    });
  }

  // Gallery-style drag-to-select state.
  List<ComicIdentity> _flatSectionComics = const <ComicIdentity>[];
  LibraryLayout? _activeLayout;
  SectionedShelfLayout? _activeSectioned;
  Map<String?, List<List<({int flatIndex, double left, double right})>>>
  _activePackedComicRows = const <String?,
      List<List<({int flatIndex, double left, double right})>>>{};
  Map<String?, List<List<PackedShelfItem>>> _activePackedRows =
  const <String?, List<List<PackedShelfItem>>>{};
  double _libraryViewportHeight = 0;

  int? _activePointerId;
  bool _dragSelectActive = false;
  bool _dragSelectAdding = true;
  int _dragSelectAnchorIndex = -1;
  int _dragSelectLastIndex = -1;
  Set<String> _dragSelectBaseline = const <String>{};
  Offset _dragLastLocalPos = Offset.zero;
  Timer? _dragAutoScrollTimer;
  double _dragAutoScrollSpeed = 0;

  // On-shelf 4-corner resize & Arrange shelf drag-and-drop state.
  String? _resizingDecorId;
  bool _isArranging = false;
  String? _draggingKey;
  String? _draggingSectionKey;
  // A notifier, so hovering repaints only the drop bars, never the screen.
  final ValueNotifier<String?> _dropTarget = ValueNotifier<String?>(null);
  Ticker? _arrangeTicker;
  Duration _arrangeLastTick = Duration.zero;
  double _arrangeAutoScrollSpeed = 0; // dp per second
  double _arrangeScrollAtLastMove = 0;

  // What the Cancel (X) button of the two edit modes goes back to.
  double? _resizeStartSize;
  Map<String, List<String>>? _arrangeOrderSnapshot;
  LibrarySort? _arrangeSortSnapshot;

  static const double _feedbackScale = 1.05;

  // Auto-delete of finished comics. [_autoDeleteHeld] are comics whose Undo
  // window was interrupted: they are offered again after a later session.
  static const Duration _autoDeleteUndoWindow = Duration(seconds: 8);
  _PendingAutoDelete? _pendingAutoDelete;
  final Set<String> _autoDeleteHeld = <String>{};
  // Set when a reader closes; handled once the busy state has cleared.
  ReaderSessionLog? _closedSession;

  @override
  void initState() {
    super.initState();
    // Reload whenever a comic is added to / removed from the registry.
    ComicLibraryService.libraryChanges.addListener(_loadLibrary);
    // "Recently read" depends on the saved reading progress.
    ReadingProgressService.changes.addListener(_refreshReadTimes);
    ReadingStatsService.maybeInstance?.libraryLoader =
        _loadReadingStatsLibrary;
    _display.addListener(_onDisplayChanged);
    widget.homeShortcutsController.addListener(_onShortcutsChanged);
    widget.shelfDecorController.addListener(_onDecorChanged);
    unawaited(_loadSort());
    unawaited(_loadSectionSort());
    WidgetsBinding.instance.addObserver(this);
    LibraryFileOps.setWatchFolderChangedListener(
      LibraryFileOps.watchFolderSupported ? _onWatchFolderChanged : null,
    );
    // Startup: once the library is loaded, look at the watched folder.
    unawaited(_loadLibrary().whenComplete(_onLibraryReadyAtStartup));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _scheduleWatchSync(_watchResumeDelay);
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      // Nothing is deleted while the user cannot see the Undo button.
      _holdPendingAutoDelete(_pendingAutoDelete);
    }
  }

  @override
  void didUpdateWidget(ComicProcessorScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.displayController != widget.displayController) {
      oldWidget.displayController.removeListener(_onDisplayChanged);
      widget.displayController.addListener(_onDisplayChanged);
      _onDisplayChanged();
    }
    if (oldWidget.homeShortcutsController != widget.homeShortcutsController) {
      oldWidget.homeShortcutsController.removeListener(_onShortcutsChanged);
      widget.homeShortcutsController.addListener(_onShortcutsChanged);
      _onShortcutsChanged();
    }
    if (oldWidget.shelfDecorController != widget.shelfDecorController) {
      oldWidget.shelfDecorController.removeListener(_onDecorChanged);
      widget.shelfDecorController.addListener(_onDecorChanged);
      _onDecorChanged();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _watchDebounceTimer?.cancel();
    _stopDragAutoScroll();
    _stopArrangeAutoScroll();
    _arrangeTicker?.dispose();
    _dropTarget.dispose();
    _pendingAutoDelete?.timer?.cancel();
    _pendingAutoDelete = null;
    // Never leave the shared indexer paused if this screen goes away.
    ComicParserService.setBackgroundIndexingPaused(false);
    LibraryFileOps.setWatchFolderChangedListener(null);
    _display.removeListener(_onDisplayChanged);
    widget.homeShortcutsController.removeListener(_onShortcutsChanged);
    widget.shelfDecorController.removeListener(_onDecorChanged);
    ComicLibraryService.libraryChanges.removeListener(_loadLibrary);
    ReadingProgressService.changes.removeListener(_refreshReadTimes);
    // A scroll that is cut short by navigation never reports its end.
    ComicCoverService.instance.setScrolling(false);
    _searchController.dispose();
    _gridScroll.dispose();
    _listScroll.dispose();
    _stackScroll.dispose();
    _verticalStackScroll.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // Background pre-indexer
  // ---------------------------------------------------------------------------

  // Comics that appear in the library after it was first loaded this session get
  // their archive index and page dimensions stored in ComicCacheService, so a
  // later tap opens without any parsing or header probing. Comics that were
  // already in the library at launch are indexed the first time they are opened.
  // Strictly sequential and low priority: it starts only once the library is
  // idle (no comic being opened or read), after the comic's cover is ready, and
  // it works in small throttled batches (see ComicParserService.preIndex).
  bool _preIndexBaselineTaken = false;
  final Set<String> _preIndexSeen = <String>{};
  final List<ComicIdentity> _preIndexQueue = <ComicIdentity>[];
  bool _preIndexRunning = false;

  // Reader session. While a comic is being opened or read, background
  // pre-indexing and watch-folder syncing are held back (see
  // [_beginReaderSession] / [_endReaderSession]). [_readerComicIds] are the
  // comics opened in the reader during this session (the one that was tapped
  // plus any reached with Previous / Next comic): the reader probes and stores
  // their page dimensions itself, so the background indexer leaves them alone.
  bool _readerActive = false;
  final Set<String> _readerComicIds = <String>{};

  /// Called as soon as a comic starts opening, before anything is loaded.
  void _beginReaderSession() {
    _readerActive = true;
    // Ids from the previous session are only dropped now, not when it ends: an
    // indexing job parked on one of them must still see it and stop.
    _readerComicIds.clear();
    ComicParserService.setBackgroundIndexingPaused(true);
  }

  /// Called for every comic the reader shows. Drops it from the pre-index
  /// queue (it stays in [_preIndexSeen], so it is not queued again).
  void _markOpenInReader(String comicId) {
    _readerComicIds.add(comicId);
    _preIndexQueue.removeWhere((ComicIdentity c) => c.id == comicId);
  }

  /// Called once the reader is closed (or the open failed). Everything that
  /// was held back carries on: the queued comics are indexed and any watch
  /// folder change that arrived meanwhile is synced.
  void _endReaderSession() {
    _readerActive = false;
    ComicParserService.setBackgroundIndexingPaused(false);
    if (!mounted) return;
    if (_preIndexQueue.isNotEmpty) unawaited(_runPreIndexer());
    if (_watchSyncPending) _scheduleWatchSync(_watchResumeDelay);
  }

  void _enqueueNewComicsForPreIndex(List<ComicIdentity> library) {
    final Set<String> ids = <String>{
      for (final ComicIdentity comic in library) comic.id,
    };
    // A comic that left the library may be imported again later: forget it.
    _preIndexSeen.retainWhere(ids.contains);
    _readerComicIds.retainWhere(ids.contains);

    if (!_preIndexBaselineTaken) {
      _preIndexBaselineTaken = true;
      _preIndexSeen.addAll(ids);
      return;
    }
    for (final ComicIdentity comic in library) {
      if (!_preIndexSeen.add(comic.id)) continue;
      // Imported and opened right away: the reader indexes it itself.
      if (_readerComicIds.contains(comic.id)) continue;
      _preIndexQueue.add(comic);
    }
    // While a comic is open the queue only fills up; it is started again by
    // [_endReaderSession].
    if (_preIndexQueue.isNotEmpty && !_readerActive) unawaited(_runPreIndexer());
  }

  bool _isStillInLibrary(String id) =>
      !_removing.contains(id) &&
          _library.any((ComicIdentity comic) => comic.id == id);

  /// Holds background work back while a comic is being opened or read
  /// ([_isProcessing] stays true for the whole reader session).
  Future<void> _waitUntilLibraryIdle() async {
    while (mounted && (_isProcessing || _readerActive)) {
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }

  Future<void> _runPreIndexer() async {
    if (_preIndexRunning) return;
    _preIndexRunning = true;
    try {
      // Let the new cards' cover requests get going first.
      await Future<void>.delayed(const Duration(seconds: 2));
      while (mounted && _preIndexQueue.isNotEmpty) {
        await _waitUntilLibraryIdle();
        if (!mounted || _preIndexQueue.isEmpty) break;

        final ComicIdentity comic = _preIndexQueue.removeAt(0);
        if (!_isStillInLibrary(comic.id)) continue;
        if (_readerComicIds.contains(comic.id)) continue;
        await _preIndexOne(comic);
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
    } finally {
      _preIndexRunning = false;
    }
  }

  Future<void> _preIndexOne(ComicIdentity comic) async {
    // The comic open in the reader gets its cover and dimensions from there.
    if (_readerComicIds.contains(comic.id)) return;

    // 1. Cover thumbnail first (a no-op when it already exists).
    final ComicCoverService covers = ComicCoverService.instance;
    try {
      await covers.request(comic);
    } catch (e) {
      debugPrint('PanelShift: pre-index cover failed for ${comic.title}: $e');
    } finally {
      covers.release(comic.id);
    }
    if (!mounted) return;

    // 2. Then the archive index and page dimensions.
    await _waitUntilLibraryIdle();
    if (!mounted || !_isStillInLibrary(comic.id)) return;
    if (_readerComicIds.contains(comic.id)) return;
    try {
      if (await LibraryFileOps.sourceExists(comic.sourcePath)) {
        await ComicParserService.preIndex(
          comic.sourcePath,
          extractCbr: false,
          gate: _waitUntilLibraryIdle,
          // Opened in the reader while it was being indexed: stop here.
          shouldCancel: () => _readerComicIds.contains(comic.id),
        );
      }
    } catch (e) {
      debugPrint('PanelShift: pre-index failed for ${comic.title}: $e');
    }

    // Deleted while it was being indexed: do not leave its index behind.
    if (mounted && !_isStillInLibrary(comic.id)) {
      await ComicCacheService.instance.deleteIndexCache(comic.id);
    }
  }

  // ---------------------------------------------------------------------------
  // State loading
  // ---------------------------------------------------------------------------

  /// Supplies the library snapshot for [ReadingStatsService] (Format Breakdown
  /// and Library & Section Completion) without opening any comic archive.
  static Future<List<ReadingStatsLibraryEntry>>
  _loadReadingStatsLibrary() async {
    final List<ComicIdentity> library = await ComicLibraryService.loadLibrary();
    final ComicCoverService covers = ComicCoverService.instance;
    final ComicCacheService cache = ComicCacheService.instance;
    final List<ReadingStatsLibraryEntry> entries =
    <ReadingStatsLibraryEntry>[];

    for (final ComicIdentity comic in library) {
      int pageCount = covers.cached(comic.id)?.pageCount ?? 0;
      if (pageCount <= 0) {
        pageCount = (await covers.readCached(comic.id))?.pageCount ?? 0;
      }
      if (pageCount <= 0) {
        debugPrint(
          'PanelShift stats: ${comic.id} (${comic.title}) still 0 — '
              'memo=${covers.cached(comic.id)?.pageCount}, '
              'disk=${(await covers.readCached(comic.id))?.pageCount}',
        );
        try {
          final Map<String, dynamic>? index = await cache.readIndexCache(
            comic.id,
          );
          pageCount = _cachedPageCountFromIndex(index);
        } catch (e) {
          debugPrint(
            'PanelShift: stats index cache read failed for ${comic.id}: $e',
          );
        }
      }

      bool hasProgress = false;
      try {
        final ReadingProgress? progress = await ReadingProgressService.load(
          comic.id,
        );
        hasProgress = progress != null;
      } catch (e) {
        debugPrint(
          'PanelShift: stats progress check failed for ${comic.id}: $e',
        );
      }

      entries.add(
        ReadingStatsLibraryEntry(
          id: comic.id,
          title: comic.title,
          pageCount: pageCount,
          sectionId: comic.isGrouped ? comic.groupId : null,
          sectionName: comic.isGrouped ? comic.groupName : null,
          hasProgress: hasProgress,
        ),
      );
    }
    return entries;
  }

  static int _cachedPageCountFromIndex(Map<String, dynamic>? index) {
    if (index == null) return 0;
    final Object? rawCount = index['pageCount'];
    if (rawCount is num && rawCount > 0) return rawCount.toInt();
    for (final String key in const <String>[
      'entries',
      'pages',
      'dimensions',
    ]) {
      final Object? list = index[key];
      if (list is List && list.isNotEmpty) return list.length;
    }
    return 0;
  }

  Future<void> _loadLibrary() async {
    final int seq = ++_libraryLoadSeq;
    final List<ComicIdentity> library = await ComicLibraryService.loadLibrary();
    // Ignore stale results if a newer load was started meanwhile.
    if (!mounted || seq != _libraryLoadSeq) return;
    setState(() {
      _library = library;
      _libraryLoaded = true;
      // Comics that left the registry can no longer be selected.
      _selectedIds.retainAll(<String>{for (final ComicIdentity c in library) c.id});
      _lowerTitles
        ..clear()
        ..addEntries(
          library.map(
                (ComicIdentity c) => MapEntry<String, String>(
              c.id,
              c.title.toLowerCase(),
            ),
          ),
        );
      _resort();
    });
    unawaited(_refreshReadTimes());
    _enqueueNewComicsForPreIndex(library);
    if (!_didAttemptLaunchAutoOpen) {
      unawaited(_maybeAutoOpenLastRead());
    }
  }

  /// Opens the most recently read unfinished comic once per app launch when
  /// [ReaderBarController.autoOpenLastRead] is enabled.
  Future<void> _maybeAutoOpenLastRead() async {
    if (_didAttemptLaunchAutoOpen) return;
    _didAttemptLaunchAutoOpen = true;

    if (!widget.readerBarController.autoOpenLastRead) return;
    if (_library.isEmpty || _isProcessing || _isSelecting) return;

    // Wait briefly if persisted sort preferences have not finished loading yet,
    // so [_openLibraryComic] builds the shelf section in the user's sort order.
    while (mounted && !_sortLoaded) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    if (!mounted || _library.isEmpty || _isProcessing || _isSelecting) return;

    try {
      ComicIdentity? latestComic;
      int latestTimestamp = -1;

      for (final ComicIdentity comic in List<ComicIdentity>.of(_library)) {
        if (!_isStillInLibrary(comic.id)) continue;
        try {
          final ReadingProgress? progress =
          await ReadingProgressService.load(comic.id);
          if (progress != null) {
            final int ts = timestampOf(progress);
            if (ts > latestTimestamp) {
              latestTimestamp = ts;
              latestComic = comic;
            }
          }
        } catch (e) {
          debugPrint('PanelShift: could not read progress of ${comic.id}: $e');
        }
        if (!mounted) return;
      }

      if (latestComic == null || !_isStillInLibrary(latestComic.id)) return;

      // Skip if the comic is already marked finished.
      final List<ComicIdentity> finished =
      await LibraryFileOps.findFinishedComics(<ComicIdentity>[latestComic]);
      if (!mounted || !_isStillInLibrary(latestComic.id)) return;
      if (finished.isNotEmpty) return;

      // Verify the source file / SAF URI is still accessible before opening.
      if (!await LibraryFileOps.sourceExists(latestComic.sourcePath)) {
        if (!mounted) return;
        _notify('"${latestComic.title}" is no longer at its original location.');
        return;
      }
      if (!mounted || _isProcessing || _isSelecting) return;

      await _openLibraryComic(latestComic);
    } catch (e, st) {
      debugPrint('PanelShift: auto-open last read failed: $e\n$st');
    }
  }

  // ---------------------------------------------------------------------------
  // Display settings (owned by LibraryDisplayController)
  // ---------------------------------------------------------------------------

  bool _showTitleFor(LibraryViewMode mode) =>
      _showTitleOverrides[mode] ?? mode.defaultShowTitle;

  /// Called whenever the Settings screen changes the view mode, bookshelf
  /// mode, grid columns or title visibility. When only the row geometry
  /// changes (bookshelf, columns, titles) the scroll offset is re-mapped
  /// *before* the rebuild so the same comics stay on screen even though rows
  /// get a different height or hold a different number of comics. A view-mode
  /// switch needs no remap: every mode has its own scroll controller.
  void _onDisplayChanged() {
    if (!mounted) return;
    final LibraryDisplayController display = _display;

    if (display.viewMode == _viewMode) {
      final bool shelfChanged = display.bookshelfMode != _isBookshelfMode;
      final bool columnsChanged = display.gridColumns != _gridColumns;
      final bool nextTitle = display.showTitleFor(_viewMode);
      final bool titleChanged = nextTitle != _showTitleFor(_viewMode);
      if (shelfChanged || columnsChanged || titleChanged) {
        _remapScrollOffset(
          toBookshelf: display.bookshelfMode,
          toColumns: columnsChanged ? display.gridColumns : null,
          toShowTitle: titleChanged ? nextTitle : null,
        );
      }
    }

    setState(() {
      _viewMode = display.viewMode;
      _isBookshelfMode = display.bookshelfMode;
      _gridColumns = display.gridColumns;
      _showTitleOverrides = Map<LibraryViewMode, bool>.of(
        display.showTitleOverrides,
      );
    });
  }

  void _onShortcutsChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _onDecorChanged() {
    if (!mounted) return;
    setState(() {});
  }

  bool get _canShowShelfDecor =>
      _isBookshelfMode && _viewMode == LibraryViewMode.verticalStack;

  void _openShelfDecorPicker() {
    unawaited(
      showShelfDecorPicker(
        context,
        controller: widget.shelfDecorController,
        sections: _sections,
      ),
    );
  }

  /// Opens the most recently read comic on demand (for the Continue reading shortcut).
  Future<void> _openLastReadManual() async {
    if (_isProcessing || _isSelecting) return;
    if (_library.isEmpty) {
      _notify('Your library is empty.');
      return;
    }

    ComicIdentity? latestComic;
    int latestTimestamp = -1;

    for (final ComicIdentity comic in List<ComicIdentity>.of(_library)) {
      if (!_isStillInLibrary(comic.id)) continue;
      try {
        final ReadingProgress? progress =
        await ReadingProgressService.load(comic.id);
        if (progress != null) {
          final int ts = timestampOf(progress);
          if (ts > latestTimestamp) {
            latestTimestamp = ts;
            latestComic = comic;
          }
        }
      } catch (e) {
        debugPrint('PanelShift: could not read progress of ${comic.id}: $e');
      }
      if (!mounted) return;
    }

    if (latestComic == null || !_isStillInLibrary(latestComic.id)) {
      _notify('No recently read comic found yet.');
      return;
    }

    if (!await LibraryFileOps.sourceExists(latestComic.sourcePath)) {
      if (!mounted) return;
      _notify('"${latestComic.title}" is no longer at its original location.');
      return;
    }
    if (!mounted || _isProcessing || _isSelecting) return;

    await _openLibraryComic(latestComic);
  }

  void _openSettings({String? initialCategoryId}) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => SettingsScreen(
          themeController: widget.themeController,
          displayController: widget.displayController,
          homeShortcutsController: widget.homeShortcutsController,
          gestureController: widget.gestureController,
          readerBarController: widget.readerBarController,
          pageLayoutController: widget.pageLayoutController,
          storageController: widget.storageController,
          initialCategoryId: initialCategoryId,
          onDeleteAllRead: () {
            Navigator.of(context).popUntil((Route<dynamic> r) => r.isFirst);
            unawaited(_confirmDeleteAllRead());
          },
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Sorting
  // ---------------------------------------------------------------------------

  Future<void> _loadSort() async {
    LibrarySort sort = LibrarySort.newestFirst;
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final String? stored = prefs.getString(_sortKey);
      for (final LibrarySort candidate in LibrarySort.values) {
        if (candidate.name == stored) {
          sort = candidate;
          break;
        }
      }
    } catch (e) {
      debugPrint('PanelShift: could not load sort order: $e');
    }
    if (!mounted) return;
    setState(() {
      _sort = sort;
      _sortLoaded = true;
      _resort();
    });
  }

  Future<void> _saveSort(LibrarySort sort) async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setString(_sortKey, sort.name);
    } catch (e) {
      debugPrint('PanelShift: could not save sort order: $e');
    }
  }

  void _setSort(LibrarySort sort, {bool scrollToTop = true}) {
    if (sort == _sort) return;
    setState(() {
      _sort = sort;
      _resort();
    });
    if (scrollToTop) _jumpToTop();
    unawaited(_saveSort(sort));
  }

  Future<void> _loadSectionSort() async {
    SectionSort sort = SectionSort.oldestFirst;
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final String? stored = prefs.getString(_sectionSortKey);
      for (final SectionSort candidate in SectionSort.values) {
        if (candidate.name == stored) {
          sort = candidate;
          break;
        }
      }
    } catch (e) {
      debugPrint('PanelShift: could not load section sort order: $e');
    }
    if (!mounted) return;
    setState(() {
      _sectionSort = sort;
      _resort();
    });
  }

  Future<void> _saveSectionSort(SectionSort sort) async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setString(_sectionSortKey, sort.name);
    } catch (e) {
      debugPrint('PanelShift: could not save section sort order: $e');
    }
  }

  void _setSectionSort(SectionSort sort) {
    if (sort == _sectionSort) return;
    setState(() {
      _sectionSort = sort;
      _resort();
    });
    _jumpToTop();
    unawaited(_saveSectionSort(sort));
  }

  /// Two-way sort picker: a Comics | Sections switch on top and the four
  /// options of the chosen tab below. Switching tabs swaps the options without
  /// closing the dialog; choosing an option applies it and closes.
  Future<void> _showSortDialog() async {
    bool sectionsTab = false;
    await showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setDialogState) {
          return AlertDialog(
            title: const Text('Sort library'),
            contentPadding: const EdgeInsets.fromLTRB(0, 16, 0, 8),
            content: SizedBox(
              width: double.maxFinite,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: SegmentedButton<bool>(
                      showSelectedIcon: false,
                      segments: const <ButtonSegment<bool>>[
                        ButtonSegment<bool>(value: false, label: Text('Comics')),
                        ButtonSegment<bool>(
                          value: true,
                          label: Text('Sections'),
                        ),
                      ],
                      selected: <bool>{sectionsTab},
                      onSelectionChanged: (Set<bool> value) =>
                          setDialogState(() => sectionsTab = value.first),
                    ),
                  ),
                  const SizedBox(height: 8),
                  if (sectionsTab)
                    for (final SectionSort sort in SectionSort.values)
                      ListTile(
                        title: Text(sort.label),
                        trailing: sort == _sectionSort
                            ? const Icon(Icons.check)
                            : null,
                        onTap: () {
                          Navigator.of(dialogContext).pop();
                          _setSectionSort(sort);
                        },
                      )
                  else
                    for (final LibrarySort sort in LibrarySort.values)
                      ListTile(
                        title: Text(sort.label),
                        trailing: sort == _sort ? const Icon(Icons.check) : null,
                        onTap: () {
                          Navigator.of(dialogContext).pop();
                          _setSort(sort);
                        },
                      ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('Close'),
              ),
            ],
          );
        },
      ),
    );
  }

  /// Rebuilds [_sorted] (the whole library in the chosen order, minus comics
  /// that are being deleted) and re-applies the search filter. Call inside
  /// `setState`.
  void _resort() {
    final List<ComicIdentity> items = <ComicIdentity>[
      for (final ComicIdentity comic in _library)
        if (!_removing.contains(comic.id)) comic,
    ];

    // Import recency: a higher rank means imported more recently.
    final int last = _library.length - 1;
    final Map<String, int> rank = <String, int>{
      for (int i = 0; i < _library.length; i++)
        _library[i].id: _registryIsOldestFirst ? i : last - i,
    };
    int byNewest(ComicIdentity a, ComicIdentity b) =>
        (rank[b.id] ?? 0).compareTo(rank[a.id] ?? 0);

    switch (_sort) {
      case LibrarySort.newestFirst:
        items.sort(byNewest);
      case LibrarySort.oldestFirst:
        items.sort((ComicIdentity a, ComicIdentity b) => byNewest(b, a));
      case LibrarySort.recentlyRead:
      // Read comics first (latest first), then the never-opened ones by
      // import recency.
        items.sort((ComicIdentity a, ComicIdentity b) {
          final int? ta = _lastReadAt[a.id];
          final int? tb = _lastReadAt[b.id];
          if (ta != null && tb != null) {
            final int c = tb.compareTo(ta);
            return c != 0 ? c : byNewest(a, b);
          }
          if (ta != null) return -1;
          if (tb != null) return 1;
          return byNewest(a, b);
        });
      case LibrarySort.titleAZ:
        {
          // "Issue 2" sorts before "Issue 10"; keys are built once per sort.
          final Map<String, List<String>> keys = <String, List<String>>{
            for (final ComicIdentity c in items)
              c.id: _numberChunks
                  .allMatches(c.title.trim().toLowerCase())
                  .map((RegExpMatch m) => m[0]!)
                  .toList(growable: false),
          };
          items.sort((ComicIdentity a, ComicIdentity b) {
            final int c = compareNaturalChunks(keys[a.id]!, keys[b.id]!);
            return c != 0 ? c : byNewest(a, b);
          });
        }
      case LibrarySort.custom:
        {
          final Map<String, int> customRank = <String, int>{};
          for (final ComicIdentity comic in items) {
            final String? gid = comic.isGrouped ? comic.groupId : null;
            final List<String> order =
            widget.shelfDecorController.orderForSection(gid);
            final int idx =
            order.indexOf(ShelfDecorController.comicKey(comic.id));
            if (idx >= 0) customRank[comic.id] = idx;
          }
          items.sort((ComicIdentity a, ComicIdentity b) {
            final int? ra = customRank[a.id];
            final int? rb = customRank[b.id];
            if (ra != null && rb != null) return ra.compareTo(rb);
            if (ra != null) return -1;
            if (rb != null) return 1;
            return byNewest(a, b);
          });
        }
    }

    _sorted = items;
    _refilter();
  }

  /// Reloads the last-read time of every comic. Only re-sorts when the sort
  /// order actually depends on it and something changed.
  Future<void> _refreshReadTimes() async {
    final int seq = ++_readTimesSeq;
    final List<ComicIdentity> snapshot = _library;
    final Map<String, int> times = <String, int>{};

    for (final ComicIdentity comic in snapshot) {
      try {
        final ReadingProgress? progress = await ReadingProgressService.load(
          comic.id,
        );
        if (progress != null) times[comic.id] = timestampOf(progress);
      } catch (e) {
        debugPrint('PanelShift: could not read progress of ${comic.id}: $e');
      }
      if (!mounted || seq != _readTimesSeq) return;
    }

    if (sameReadTimes(_lastReadAt, times)) return;
    setState(() {
      _lastReadAt
        ..clear()
        ..addAll(times);
      if (_sort == LibrarySort.recentlyRead) _resort();
    });
  }

  void _jumpToTop() {
    for (final ScrollController controller in <ScrollController>[
      _gridScroll,
      _listScroll,
      _stackScroll,
      _verticalStackScroll,
    ]) {
      if (controller.hasClients) controller.jumpTo(0);
    }
  }

  // ---------------------------------------------------------------------------
  // Search
  // ---------------------------------------------------------------------------

  /// Narrows [_sorted] to the comics whose title contains every word of the
  /// query (any order, case-insensitive). Call inside `setState`.
  void _refilter() {
    final String query = _searchQuery.trim().toLowerCase();
    if (query.isEmpty) {
      _visible = _sorted;
    } else {
      final List<String> terms = query.split(_whitespace);
      _visible = <ComicIdentity>[
        for (final ComicIdentity comic in _sorted)
          if (_matchesAll(
            _lowerTitles[comic.id] ?? comic.title.toLowerCase(),
            terms,
          ))
            comic,
      ];
    }
    // Sections are built from the comics that matched, so a folder without a
    // match disappears and matching comics stay under their folder header.
    _sections = _buildSections(_visible);
    _flatSectionComics = <ComicIdentity>[
      for (final LibrarySection section in _sections) ...section.comics,
    ];
  }
  /// Splits [visible] (already sorted and filtered) into shelf sections.
  ///
  /// The ungrouped comics form the first section (omitted when empty) and stay
  /// pinned there whatever [_sectionSort] is. The grouped sections follow in
  /// the order of [_sectionSort]. [visible] keeps the active comic sort, and a
  /// partition keeps relative order, so every section is sorted on its own and
  /// folders never merge.
  List<LibrarySection> _buildSections(List<ComicIdentity> visible) {
    final List<ComicIdentity> ungrouped = <ComicIdentity>[];
    final Map<String, List<ComicIdentity>> byGroup =
    <String, List<ComicIdentity>>{};
    final Map<String, String> names = <String, String>{};

    for (final ComicIdentity comic in visible) {
      final String? groupId = comic.groupId;
      if (!comic.isGrouped || groupId == null) {
        ungrouped.add(comic);
        continue;
      }
      (byGroup[groupId] ??= <ComicIdentity>[]).add(comic);
      final String? name = comic.groupName;
      if (name != null && name.trim().isNotEmpty) {
        names.putIfAbsent(groupId, () => name.trim());
      }
    }

    // Group ids are import timestamps, so numeric order is import order; ties
    // (and any non-numeric id) keep the order they first appear in.
    final List<String> groupIds = byGroup.keys.toList();
    final Map<String, int> appearance = <String, int>{
      for (int i = 0; i < groupIds.length; i++) groupIds[i]: i,
    };
    int stampOf(String id) => int.tryParse(id) ?? 0;
    String titleOf(String id) => names[id] ?? 'Imported Folder';

    int byOldest(String a, String b) {
      final int c = stampOf(a).compareTo(stampOf(b));
      return c != 0 ? c : appearance[a]!.compareTo(appearance[b]!);
    }

    switch (_sectionSort) {
      case SectionSort.oldestFirst:
        groupIds.sort(byOldest);
      case SectionSort.newestFirst:
        groupIds.sort((String a, String b) {
          final int c = stampOf(b).compareTo(stampOf(a));
          return c != 0 ? c : appearance[a]!.compareTo(appearance[b]!);
        });
      case SectionSort.alphabetical:
        {
          final Map<String, List<String>> keys = <String, List<String>>{
            for (final String id in groupIds)
              id: _numberChunks
                  .allMatches(titleOf(id).trim().toLowerCase())
                  .map((RegExpMatch m) => m[0]!)
                  .toList(growable: false),
          };
          groupIds.sort((String a, String b) {
            final int c = compareNaturalChunks(keys[a]!, keys[b]!);
            return c != 0 ? c : byOldest(a, b);
          });
        }
      case SectionSort.mostComics:
        groupIds.sort((String a, String b) {
          final int c = byGroup[b]!.length.compareTo(byGroup[a]!.length);
          return c != 0 ? c : byOldest(a, b);
        });
    }

    return <LibrarySection>[
      if (ungrouped.isNotEmpty)
        LibrarySection(
          groupId: null,
          title: 'Ungrouped Comics',
          comics: ungrouped,
        ),
      for (final String id in groupIds)
        LibrarySection(
          groupId: id,
          title: titleOf(id),
          comics: byGroup[id]!,
        ),
    ];
  }

  static bool _matchesAll(String title, List<String> terms) {
    for (final String term in terms) {
      if (!title.contains(term)) return false;
    }
    return true;
  }

  void _toggleSearch() {
    if (_isSearching) {
      _closeSearch();
    } else {
      setState(() => _isSearching = true);
    }
  }

  void _closeSearch() {
    _searchController.clear();
    setState(() {
      _isSearching = false;
      _searchQuery = '';
      _refilter();
    });
    _jumpToTop();
  }

  void _onSearchChanged(String query) {
    setState(() {
      _searchQuery = query;
      _refilter();
    });
    _jumpToTop();
  }

  void _clearSearchText() {
    _searchController.clear();
    _onSearchChanged('');
  }

  LibraryLayout _layoutFor(
      LibraryViewMode mode,
      bool bookshelf, {
        int? columns,
        bool? showTitle,
      }) {
    final bool titles = showTitle ?? _showTitleFor(mode);
    return switch (mode) {
      LibraryViewMode.grid => LibraryLayout.grid(
        _libraryWidth,
        bookshelf: bookshelf,
        columns: columns ?? _gridColumns,
        showTitle: titles,
      ),
      LibraryViewMode.list => LibraryLayout.list(
        bookshelf: bookshelf,
        showTitle: titles,
      ),
      LibraryViewMode.stack => LibraryLayout.stack(
        bookshelf: bookshelf,
        showTitle: titles,
      ),
      LibraryViewMode.verticalStack => LibraryLayout.verticalStack(
        _libraryWidth,
        bookshelf: bookshelf,
        showTitle: titles,
      ),
    };
  }

  /// The packed shelf rows of one section. Used both to size the painted
  /// shelves and to build the widgets.
  List<List<PackedShelfItem>> _packedRowsFor(
      LibraryLayout layout,
      LibrarySection section,
      List<ShelfDecorPlacement> decor,
      ) {
    return packVerticalShelfRows(
      comics: section.comics,
      decor: decor,
      bookWidth: layout.cellWidth,
      usableWidth: math.max(0.0, _libraryWidth - layout.padding.horizontal),
      spacing: layout.crossAxisSpacing,
      decorWidth: widget.shelfDecorController.widthFor,
      orderedKeys: widget.shelfDecorController.orderForSection(section.groupId),
      useCustomOrder: _sort == LibrarySort.custom,
    );
  }

  /// Row counts for Bookshelf + Vertical Stack sections, which always use
  /// packed rows so entering Arrange mode never swaps sliver types.
  Map<String?, int> _decorRowCountsFor(
      LibraryLayout layout,
      LibraryViewMode mode,
      bool bookshelf,
      ) {
    final Map<String?, int> counts = <String?, int>{};
    if (!bookshelf || mode != LibraryViewMode.verticalStack) return counts;
    if (layout.cellWidth <= 0) return counts;

    for (final LibrarySection section in _sections) {
      final List<ShelfDecorPlacement> items =
      widget.shelfDecorController.placementsForSection(section.groupId);
      counts[section.groupId] = _packedRowsFor(layout, section, items).length;
    }
    return counts;
  }

  /// Exact sectioned geometry of the current sections in [mode].

  SectionedShelfLayout _sectionedLayoutFor(
      LibraryViewMode mode,
      bool bookshelf, {
        int? columns,
        bool? showTitle,
      }) {
    final LibraryLayout layout = _layoutFor(
      mode,
      bookshelf,
      columns: columns,
      showTitle: showTitle,
    );
    return SectionedShelfLayout.compute(
      layout: layout,
      mode: mode,
      bookshelf: bookshelf,
      sections: _sections,
      rowCountBySection: _decorRowCountsFor(layout, mode, bookshelf),
    );
  }

  /// Keeps the same place in the library when the layout changes between
  /// normal and bookshelf rows, when the grid's column count changes, or when
  /// titles are shown / hidden (plain grid cards change height). The
  /// position is tracked as "which comic (or which part of a folder header) is
  /// at the top", so it survives different row heights, a different number of
  /// comics per row and the folder headers between sections.
  void _remapScrollOffset({
    required bool toBookshelf,
    int? toColumns,
    bool? toShowTitle,
  }) {
    final ScrollController controller = _scrollFor(_viewMode);
    if (_libraryWidth <= 0 || controller.positions.isEmpty) return;

    final ScrollPosition position = controller.positions.last;
    if (!position.hasPixels || !position.hasViewportDimension) return;
    if (_sections.isEmpty) return;

    final SectionedShelfLayout before = _sectionedLayoutFor(
      _viewMode,
      _isBookshelfMode,
    );
    final SectionedShelfLayout after = _sectionedLayoutFor(
      _viewMode,
      toBookshelf,
      columns: toColumns,
      showTitle: toShowTitle,
    );
    if (before.rowStride <= 0 || after.rowStride <= 0) return;

    final double target = after.offsetOf(before.anchorAt(position.pixels));
    final double maxExtent = math.max(
      0.0,
      after.contentExtent - position.viewportDimension,
    );
    position.jumpTo(target.clamp(0.0, maxExtent).toDouble());

    // Safety net: once the new layout is measured, never stay past its end.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!position.hasPixels || !position.hasContentDimensions) return;
      if (position.pixels > position.maxScrollExtent) {
        position.jumpTo(position.maxScrollExtent);
      }
    });
  }

  ScrollController _scrollFor(LibraryViewMode mode) => switch (mode) {
    LibraryViewMode.grid => _gridScroll,
    LibraryViewMode.list => _listScroll,
    LibraryViewMode.stack => _stackScroll,
    LibraryViewMode.verticalStack => _verticalStackScroll,
  };

  // ---------------------------------------------------------------------------
  // Watch folder (automatic background imports)
  // ---------------------------------------------------------------------------

  void _onLibraryReadyAtStartup() {
    if (!mounted || !LibraryFileOps.watchFolderSupported) return;
    // Re-arm the live observer, then catch up on whatever arrived while the
    // app was closed.
    unawaited(LibraryFileOps.resumeWatchFolder());
    _scheduleWatchSync(_watchResumeDelay);
  }

  /// Android reported a change inside the watched folder. A browser download
  /// triggers a burst of them, so wait until they stop before scanning.
  void _onWatchFolderChanged() => _scheduleWatchSync(_watchDebounce);

  void _scheduleWatchSync(Duration delay) {
    if (!mounted || !LibraryFileOps.watchFolderSupported) return;
    _watchDebounceTimer?.cancel();
    // A comic is open: only remember that a sync is due. [_endReaderSession]
    // schedules it once the reader is closed.
    if (_readerActive) {
      _watchSyncPending = true;
      return;
    }
    _watchDebounceTimer = Timer(delay, () => unawaited(_runWatchSync()));
  }

  /// One background sync. Overlapping triggers are coalesced into a single
  /// follow-up pass. [announce] (used right after a folder was picked) also
  /// reports "nothing found yet".
  Future<void> _runWatchSync({
    bool forceFull = false,
    bool announce = false,
  }) async {
    if (!mounted || !LibraryFileOps.watchFolderSupported) return;
    // Defer while a comic is open (also covers a sync already running: it
    // parks itself between passes below).
    if (_readerActive || _isWatchSyncing) {
      _watchSyncPending = true;
      if (forceFull) _watchForcePending = true;
      return;
    }

    _isWatchSyncing = true;
    try {
      bool full = forceFull;
      bool report = announce;
      do {
        // A comic was opened since the last pass: stop here and leave the
        // rest pending. [_endReaderSession] picks it up on return.
        if (_readerActive) {
          _watchSyncPending = true;
          if (full) _watchForcePending = true;
          return;
        }
        _watchSyncPending = false;
        if (_watchForcePending) full = true;
        _watchForcePending = false;

        // Heavy work (cover checks, .zip extraction) waits while a comic is
        // being opened or read; this only delays, it never locks anything.
        await _waitUntilLibraryIdle();
        if (!mounted) return;

        final WatchSyncResult result = await LibraryFileOps.syncWatchFolder(
          forceFull: full,
          cleanTitle: cleanFolderTitle,
        );
        if (!mounted) return;
        full = false;

        if (result.accessLost) {
          if (!_watchAccessLostNotified) {
            _watchAccessLostNotified = true;
            _notify(
              'PanelShift lost access to the folder for automatic imports. '
                  'Select it again from the import menu.',
            );
          }
        } else if (result.imported > 0) {
          _watchRetries = 0;
          _notify(
            result.imported == 1
                ? 'Imported 1 new comic.'
                : 'Imported ${result.imported} new comics.',
          );
        } else if (report) {
          _notify(
            'No new comics found yet. Comics added to the folder will be '
                'imported automatically.',
          );
        }
        report = false;

        // A .zip that was still being copied: look again in a moment.
        if (result.deferred && _watchRetries < _watchMaxRetries) {
          _watchRetries++;
          _scheduleWatchSync(_watchRetryDelay);
        } else if (!result.deferred) {
          _watchRetries = 0;
        }
      } while (_watchSyncPending && mounted);
    } catch (e) {
      debugPrint('PanelShift: watch folder sync failed: $e');
    } finally {
      _isWatchSyncing = false;
    }
  }

  Future<void> _selectWatchFolder() async {
    final WatchFolderConfig? config = await LibraryFileOps.selectWatchFolder(
      notify: _notify,
    );
    if (!mounted || config == null) return;

    _watchAccessLostNotified = false;
    _watchRetries = 0;
    _notify('Importing comics from "${config.folderName ?? 'the folder'}"...');
    // Initial pass in the background: the library stays usable meanwhile.
    unawaited(_runWatchSync(forceFull: true, announce: true));
  }

  Future<void> _stopWatchFolder() async {
    _watchDebounceTimer?.cancel();
    await LibraryFileOps.clearWatchFolder();
    if (!mounted) return;
    _notify(
      'Automatic imports turned off. Comics already in your library were kept.',
    );
  }

  // ---------------------------------------------------------------------------
  // Opening comics
  // ---------------------------------------------------------------------------

  void _notify(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
      );
  }

  /// Shared "busy" wrapper for every way of opening a comic.
  Future<void> _runProcessing(
      String startMessage,
      Future<void> Function() body,
      ) async {
    if (_isProcessing) return;
    _holdPendingAutoDelete(_pendingAutoDelete);

    setState(() {
      _isProcessing = true;
      _busyMessage = startMessage;
    });

    try {
      await body();
    } catch (e) {
      _notify('Error unpacking archive: $e');
    } finally {
      if (mounted) {
        setState(() {
          _isProcessing = false;
          _busyMessage = null;
        });
      }
      final ReaderSessionLog? session = _closedSession;
      _closedSession = null;
      if (session != null && mounted) {
        unawaited(_afterReaderClosed(session));
      }
    }
  }

  Future<void> _pickAndProcessComic() {
    return _runProcessing('Opening file manager...', () async {
      final ComicIdentity? picked = await LibraryFileOps.pickSingleComic(
        notify: _notify,
      );
      if (picked == null) return;
      // Importing by hand brings back a comic that was removed from the library.
      unawaited(LibraryFileOps.unignoreWatchComicIds(<String>[picked.id]));

      if (LibraryFileOps.isZipArchive(picked.sourcePath)) {
        if (mounted) {
          setState(() => _busyMessage = 'Extracting .zip archive...');
        }
        final ({List<FolderComicEntry> entries, String folderName})? scan =
        await LibraryFileOps.extractAndScanZipComic(
          picked.sourcePath,
          notify: _notify,
        );
        if (scan == null) return;
        await _importFolderEntries(scan.entries, scan.folderName);
        return;
      }

      if (mounted) {
        setState(() => _busyMessage = 'Importing comic into library...');
      }
      // Read in place (content:// URI or original path): no copy is made.
      await _extractAndOpen(picked.sourcePath);
    });
  }

  // ---------------------------------------------------------------------------
  // Import choice (single file / whole folder)
  // ---------------------------------------------------------------------------

  Future<void> _showImportChoiceSheet() async {
    if (_isProcessing) return;

    final WatchFolderConfig watch = LibraryFileOps.watchFolderSupported
        ? await LibraryFileOps.loadWatchFolderConfig()
        : const WatchFolderConfig();
    if (!mounted) return;

    final _ImportChoice? choice = await showModalBottomSheet<_ImportChoice>(
      context: context,
      showDragHandle: true,
      builder: (BuildContext sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ListTile(
              leading: const Icon(Icons.insert_drive_file_outlined),
              title: const Text('Import a comic'),
              subtitle: const Text('Pick one .cbz, .zip, .cbr or .rar file'),
              onTap: () => Navigator.pop(sheetContext, _ImportChoice.file),
            ),
            ListTile(
              leading: const Icon(Icons.folder_copy_outlined),
              title: const Text('Import a folder'),
              subtitle: const Text(
                'Add every comic in a folder to the library',
              ),
              onTap: () => Navigator.pop(sheetContext, _ImportChoice.folder),
            ),
            if (LibraryFileOps.watchFolderSupported)
              ListTile(
                leading: const Icon(Icons.folder_special_outlined),
                title: const Text('Select folder for automatic imports'),
                isThreeLine: true,
                subtitle: Text(
                  watch.isActive
                      ? 'Watching "${watch.folderName ?? 'folder'}". New '
                      'comics, sub-folders and .zip files are imported '
                      'in the background. Tap to change the folder.'
                      : 'Pick a sub-folder inside Download (for example '
                      'Download/Comics) and new comics are imported '
                      'automatically in the background.',
                ),
                trailing: watch.isActive
                    ? IconButton(
                  icon: const Icon(Icons.link_off),
                  tooltip: 'Stop automatic imports',
                  onPressed: () => Navigator.pop(
                    sheetContext,
                    _ImportChoice.stopWatch,
                  ),
                )
                    : null,
                onTap: () => Navigator.pop(sheetContext, _ImportChoice.watch),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (!mounted || choice == null) return;

    switch (choice) {
      case _ImportChoice.file:
        unawaited(_pickAndProcessComic());
      case _ImportChoice.folder:
        unawaited(_pickAndImportFolder());
      case _ImportChoice.watch:
        unawaited(_selectWatchFolder());
      case _ImportChoice.stopWatch:
        unawaited(_stopWatchFolder());
    }
  }

  // ---------------------------------------------------------------------------
  // Folder import
  // ---------------------------------------------------------------------------

  /// Lets the user pick a folder and imports every comic archive in it into the
  /// library, in natural filename order, WITHOUT opening any of them.
  ///
  /// Memory / storage safety (low-RAM 32-bit phones):
  ///  * Android lists the child documents first (metadata only, no copying).
  ///  * Comics are then handled strictly one at a time: fingerprint the
  ///    document in place (first 64 KB), build its cover from the content://
  ///    URI, register it and release it before the next one starts. No archive
  ///    is ever copied into app storage.
  ///  * CBR archives are not kept extracted (retainCbrCache: false), so a
  ///    folder of RAR files cannot fill the cache; they extract on first open.
  Future<void> _pickAndImportFolder() {
    return _runProcessing('Opening folder picker...', () async {
      final ({List<FolderComicEntry> entries, String folderName})? scan =
      await LibraryFileOps.scanComicFolder(notify: _notify);
      if (scan == null) return;
      await _importFolderEntries(scan.entries, scan.folderName);
    });
  }

  Future<void> _importFolderEntries(
      List<FolderComicEntry> entries,
      String folderName,
      ) async {
    final int total = entries.length;
    // One shared group per folder import. The id is a timestamp, so a later
    // import always sorts underneath every earlier one; the name is shown on
    // the shelf, cleaned of "(...)", version and volume noise.
    final String groupId = DateTime.now().microsecondsSinceEpoch.toString();
    final String groupName = cleanFolderTitle(folderName);
    int imported = 0;
    int failed = 0;

    for (int i = 0; i < total; i++) {
      if (!mounted) return;
      setState(() => _busyMessage = 'Importing ${i + 1} of $total...');
      // Let the banner repaint before the heavy work starts.
      await Future<void>.delayed(Duration.zero);

      if (await LibraryFileOps.importSingleFolderEntry(
        entries[i],
        groupId: groupId,
        groupName: groupName,
      )) {
        imported++;
      } else {
        failed++;
      }

      // Short breather between comics: lets the GC and the cover/grid
      // rendering catch up on slow 32-bit devices.
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }

    if (!mounted) return;
    final String comics = imported == 1 ? '1 comic' : '$imported comics';
    _notify(
      failed == 0
          ? 'Imported $comics.'
          : 'Imported $comics. $failed could not be imported.',
    );
  }

  Future<void> _openLibraryComic(ComicIdentity comic) {
    return _runProcessing('Opening ${comic.title}...', () async {
      if (!await LibraryFileOps.sourceExists(comic.sourcePath)) {
        _notify('"${comic.title}" is no longer at its original location.');
        return;
      }
      final ({List<ComicIdentity> comics, int index}) section = _sectionOf(
        comic,
      );
      await _extractAndOpen(
        comic.sourcePath,
        sectionComics: section.comics,
        sectionIndex: section.index,
      );
    });
  }

  /// The shelf section [comic] lives on, in the active sort order, and its
  /// position in it: the ungrouped section for a comic without a group,
  /// otherwise exactly the section of its `groupId`. Sections are built from
  /// the whole sorted library (not the search results), so the reader's
  /// Previous / Next comic walk the full shelf even when it was opened from a
  /// filtered view. Falls back to a one-comic section.
  ({List<ComicIdentity> comics, int index}) _sectionOf(ComicIdentity comic) {
    final String? groupId = comic.isGrouped ? comic.groupId : null;
    for (final LibrarySection section in _buildSections(_sorted)) {
      if (section.groupId != groupId) continue;
      final int index = section.comics.indexWhere(
            (ComicIdentity c) => c.id == comic.id,
      );
      if (index >= 0) {
        return (
        comics: List<ComicIdentity>.unmodifiable(section.comics),
        index: index,
        );
      }
    }
    return (comics: <ComicIdentity>[comic], index: 0);
  }

  /// Opens a neighbouring comic for the reader's Previous / Next comic
  /// control. Same checks and bookkeeping as [_extractAndOpen] (missing file,
  /// empty archive, cover, registry refresh), but the reader owns and closes
  /// the result. CBR extractions follow the retention setting; retained ones
  /// stay within the cache's size limit.
  Future<LoadedComic> _loadSectionComic(ComicIdentity comic) async {
    if (!await LibraryFileOps.sourceExists(comic.sourcePath)) {
      throw StateError(
        '"${comic.title}" is no longer at its original location.',
      );
    }
    final LoadedComic loaded = await ComicParserService.loadComic(
      comic.sourcePath,
      retainCbrCache: widget.storageController.retainCbrCache,
    );
    try {
      if (loaded.source.pageCount <= 0) {
        throw StateError('No valid image pages found in "${comic.title}".');
      }
      // The reader now shows this comic: keep the background indexer off it.
      _markOpenInReader(loaded.identity.id);
      await ComicCoverService.instance.adopt(loaded);
      // Refreshes path/title; an existing shelf group is always kept.
      await ComicLibraryService.addComic(loaded.identity);
      return loaded;
    } catch (_) {
      await loaded.close();
      rethrow;
    }
  }

  /// Indexes [filePath], registers it in the library, opens the reader (which
  /// restores the saved position by itself) and releases the extraction once
  /// the reader is closed.
  ///
  /// [sectionComics] / [sectionIndex] give the reader the shelf section the
  /// comic was opened from, so it can step to the previous / next comic.
  ///
  /// Background pre-indexing and watch-folder syncing are held back from the
  /// moment the comic starts opening until the reader has closed again; every
  /// way of opening a comic ([_openLibraryComic], the file picker and
  /// [_maybeAutoOpenLastRead]) comes through here.
  Future<void> _extractAndOpen(
      String filePath, {
        List<ComicIdentity> sectionComics = const <ComicIdentity>[],
        int sectionIndex = 0,
      }) async {
    _beginReaderSession();
    try {
      await _openInReader(
        filePath,
        sectionComics: sectionComics,
        sectionIndex: sectionIndex,
      );
    } finally {
      // Also runs when opening failed or was cancelled: never leave the
      // background work paused.
      _endReaderSession();
    }
  }

  Future<void> _openInReader(
      String filePath, {
        required List<ComicIdentity> sectionComics,
        required int sectionIndex,
      }) async {
    if (mounted) {
      setState(() => _busyMessage = 'Indexing comic archive...');
    }

    final bool retain = widget.storageController.retainCbrCache;
    final LoadedComic loaded = await ComicParserService.loadComic(
      filePath,
      retainCbrCache: retain,
    );

    try {
      if (loaded.source.pageCount <= 0) {
        _notify('No valid image pages found in archive.');
        return;
      }

      // The reader indexes this comic itself: keep the background indexer off
      // it (drops it from the queue if it is still waiting there).
      _markOpenInReader(loaded.identity.id);

      // 1. Build the cover while the source is guaranteed to be open. It is a
      //    no-op (disk/memory hit) for comics that already have one.
      await ComicCoverService.instance.adopt(loaded);

      // 2. Register in the library (idempotent: dedupes by comic id, refreshes
      //    the stored path if the same comic was re-picked from elsewhere).
      await ComicLibraryService.addComic(loaded.identity);

      if (!mounted) return;
      final ReaderSessionLog session = ReaderSessionLog();
      final MaterialPageRoute<void> route = MaterialPageRoute<void>(
        builder: (context) => ComicReaderScreen(
          source: loaded.source,
          comic: loaded.identity,
          title: loaded.identity.title,
          sectionComics: sectionComics,
          initialSectionIndex: sectionIndex,
          comicLoader: _loadSectionComic,
          gestureController: widget.gestureController,
          readerBarController: widget.readerBarController,
          pageLayoutController: widget.pageLayoutController,
          shelfDecorController: widget.shelfDecorController,
          retainCbrCache: retain,
          sessionLog: session,
        ),
      );
      await Navigator.push(context, route);
      if (mounted) setState(() => _busyMessage = 'Closing comic...');
      await route.completed;
      _closedSession = session;
    } finally {
      await loaded.close();
    }
  }

  // ---------------------------------------------------------------------------
  // After the reader: CBR retention and auto-delete
  // ---------------------------------------------------------------------------

  Future<void> _afterReaderClosed(ReaderSessionLog session) async {
    try {
      await session.settle();
      if (!widget.storageController.retainCbrCache) {
        await ComicCacheService.instance.clearCbrCache();
      }
      if (mounted) await _offerAutoDelete(session.comicIds);
    } catch (e) {
      debugPrint('PanelShift: after-reading cleanup failed: $e');
    }
  }

  /// Announces the finished comics among [visited] (plus any held back
  /// earlier) and starts the Undo window.
  Future<void> _offerAutoDelete(Set<String> visited) async {
    if (!widget.storageController.autoDeleteFinished) {
      _autoDeleteHeld.clear();
      return;
    }
    final Set<String> ids = <String>{..._autoDeleteHeld, ...visited};
    if (ids.isEmpty) return;

    final List<ComicIdentity> library = await ComicLibraryService.loadLibrary();
    final List<ComicIdentity> finished = await LibraryFileOps.findFinishedComics(
      library.where((ComicIdentity c) => ids.contains(c.id)),
    );
    if (!mounted) return;
    final Set<String> finishedIds = <String>{
      for (final ComicIdentity c in finished) c.id,
    };
    _autoDeleteHeld.removeAll(ids);
    if (finishedIds.isEmpty) return;

    // Another comic is already being opened, or the app left the foreground.
    final AppLifecycleState? lifecycle =
        WidgetsBinding.instance.lifecycleState;
    if (_isProcessing ||
        _pendingAutoDelete != null ||
        (lifecycle != null && lifecycle != AppLifecycleState.resumed)) {
      _autoDeleteHeld.addAll(finishedIds);
      return;
    }

    final AutoDeleteScope scope = widget.storageController.autoDeleteScope;
    final _PendingAutoDelete pending = _PendingAutoDelete(finishedIds, scope);
    _pendingAutoDelete = pending;

    final String subject = finished.length == 1
        ? '"${finished.first.title}"'
        : '${finished.length} finished comics';
    final String effect = scope == AutoDeleteScope.libraryAndFile
        ? 'from your library and device'
        : 'from your library';

    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    final ScaffoldFeatureController<SnackBar, SnackBarClosedReason> bar =
    messenger.showSnackBar(
      SnackBar(
        content: Text('Deleting $subject $effect...'),
        behavior: SnackBarBehavior.floating,
        // The timer below decides; the bar only has to outlast it.
        duration: _autoDeleteUndoWindow + const Duration(seconds: 2),
        action: SnackBarAction(
          label: 'Undo',
          onPressed: () => _undoAutoDelete(pending),
        ),
      ),
    );
    pending.snackBar = bar;
    pending.snackBarVisible = true;
    pending.timer = Timer(
      _autoDeleteUndoWindow,
          () => unawaited(_commitAutoDelete(pending)),
    );
    unawaited(
      bar.closed.then((SnackBarClosedReason reason) {
        pending.snackBarVisible = false;
        if (reason == SnackBarClosedReason.hide ||
            reason == SnackBarClosedReason.remove ||
            reason == SnackBarClosedReason.swipe) {
          _holdPendingAutoDelete(pending);
        }
      }),
    );
  }

  /// Ends [pending]'s countdown. False if it was already settled.
  bool _takePendingAutoDelete(_PendingAutoDelete? pending) {
    if (pending == null || !identical(pending, _pendingAutoDelete)) {
      return false;
    }
    _pendingAutoDelete = null;
    pending.timer?.cancel();
    return true;
  }

  void _closeAutoDeleteBar(_PendingAutoDelete pending) {
    // close() hides whatever bar is current, so only call it while ours is.
    if (!pending.snackBarVisible) return;
    pending.snackBarVisible = false;
    pending.snackBar?.close();
  }

  void _undoAutoDelete(_PendingAutoDelete pending) {
    // The action button dismisses the bar by itself.
    _takePendingAutoDelete(pending);
  }

  /// Interrupts the countdown without deleting; offered again later.
  void _holdPendingAutoDelete(_PendingAutoDelete? pending) {
    if (!_takePendingAutoDelete(pending)) return;
    _autoDeleteHeld.addAll(pending!.ids);
    if (mounted) _closeAutoDeleteBar(pending);
  }

  Future<void> _commitAutoDelete(_PendingAutoDelete pending) async {
    if (!mounted || !identical(pending, _pendingAutoDelete)) return;
    // Busy, or another screen or dialog is in front: do not delete now.
    if (_isProcessing || !(ModalRoute.of(context)?.isCurrent ?? true)) {
      _holdPendingAutoDelete(pending);
      return;
    }
    _takePendingAutoDelete(pending);
    _closeAutoDeleteBar(pending);

    final StorageController storage = widget.storageController;
    if (!storage.autoDeleteFinished) return;
    // Files go only if that was announced and is still what the user wants.
    final bool deleteFile =
        pending.scope == AutoDeleteScope.libraryAndFile &&
            storage.autoDeleteScope == AutoDeleteScope.libraryAndFile;

    final List<ComicIdentity> comics = <ComicIdentity>[
      for (final ComicIdentity comic in _library)
        if (pending.ids.contains(comic.id)) comic,
    ];
    if (comics.isEmpty) return;

    setState(() {
      _isProcessing = true;
      _busyMessage = 'Removing finished comics...';
      _removing.addAll(pending.ids);
      _selectedIds.removeAll(pending.ids);
      _resort();
    });

    int failed = 0;
    int protectedFiles = 0;
    try {
      for (final ComicIdentity comic in comics) {
        _preIndexQueue.removeWhere((ComicIdentity c) => c.id == comic.id);
        try {
          final ({bool ok, bool externalProtected}) result =
          await LibraryFileOps.autoDeleteFinishedComic(
            comic,
            deleteDeviceFile: deleteFile,
          );
          if (!result.ok) failed++;
          if (result.externalProtected) protectedFiles++;
        } catch (e) {
          failed++;
          debugPrint('PanelShift: auto-delete failed for ${comic.title}: $e');
        }
      }
    } finally {
      try {
        await _loadLibrary();
      } catch (e) {
        debugPrint('PanelShift: library reload failed: $e');
      }
      if (mounted) {
        setState(() {
          _removing.clear();
          _resort();
          _isProcessing = false;
          _busyMessage = null;
        });
      }
    }

    final int done = comics.length - failed;
    final String noun = done == 1 ? 'finished comic' : 'finished comics';
    if (failed > 0) {
      _notify('Removed $done $noun; $failed could not be fully removed.');
    } else if (protectedFiles > 0) {
      _notify(
        'Removed $done $noun from the library. $protectedFiles file(s) could '
            'not be deleted from the device.',
      );
    } else {
      _notify(
        deleteFile
            ? 'Deleted $done $noun from library and device.'
            : 'Removed $done $noun from the library.',
      );
    }
  }

  // ---------------------------------------------------------------------------
  // Multi-select
  // ---------------------------------------------------------------------------

  String _sectionKeyOf(String? groupId) => groupId ?? '__ungrouped__';

  void _startResizeDecor(String decorId) {
    if (!mounted) return;
    _clearSelection();
    _resizeStartSize = null;
    for (final ShelfDecorPlacement p in widget.shelfDecorController.placements) {
      if (p.id == decorId) _resizeStartSize = p.storedSize;
    }
    setState(() {
      _isArranging = false;
      _resizingDecorId = decorId;
    });
  }

  /// Done: keeps the new size.
  void _exitResizeMode() {
    if (_resizingDecorId == null) return;
    _resizeStartSize = null;
    setState(() => _resizingDecorId = null);
  }

  void _cancelResizeDecor() {
    final String? id = _resizingDecorId;
    final double? before = _resizeStartSize;
    if (id != null && before != null) {
      widget.shelfDecorController.restoreStoredSize(id, before);
    }
    _exitResizeMode();
  }

  void _enterArrangeMode() {
    if (!mounted) return;
    if (!_canShowShelfDecor) {
      _notify('Switch to Bookshelf + Vertical Stack to arrange the shelf.');
      return;
    }
    _clearSelection();
    _arrangeOrderSnapshot = widget.shelfDecorController.snapshotOrders();
    _arrangeSortSnapshot = _sort;
    setState(() {
      _resizingDecorId = null;
      _isArranging = true;
    });
  }

  /// Done: keeps the new order.
  void _exitArrangeMode() {
    _endArrangeDrag();
    _arrangeOrderSnapshot = null;
    _arrangeSortSnapshot = null;
    if (!_isArranging) return;
    setState(() => _isArranging = false);
  }

  void _cancelArrangeMode() {
    final Map<String, List<String>>? orders = _arrangeOrderSnapshot;
    final LibrarySort? sort = _arrangeSortSnapshot;
    _exitArrangeMode();
    if (orders != null) widget.shelfDecorController.restoreOrders(orders);
    if (sort != null) {
      setState(() {
        _sort = sort;
        _resort();
      });
      unawaited(_saveSort(sort));
    }
  }

  /// Safe to call more than once. No setState: nothing is built from the drag.
  void _endArrangeDrag() {
    _stopArrangeAutoScroll();
    _draggingKey = null;
    _draggingSectionKey = null;
    if (mounted) _dropTarget.value = null;
  }

  void _finishArrangeDrag(String? groupId, List<String> newKeys) {
    _endArrangeDrag();
    widget.shelfDecorController.setSectionOrder(groupId, newKeys);
    if (_sort != LibrarySort.custom) {
      _setSort(LibrarySort.custom, scrollToTop: false);
    } else {
      setState(_resort);
    }
  }

  double get _arrangeScrollOffset =>
      _verticalStackScroll.hasClients ? _verticalStackScroll.offset : 0;

  /// Flutter only re-hit-tests a drag when the finger moves. After auto-scroll
  /// under a still finger the remembered target has slid away, so ignore it.
  bool get _dropTargetIsStale =>
      (_arrangeScrollOffset - _arrangeScrollAtLastMove).abs() > 24;

  /// Keeps the grabbed point under the finger, allowing for the pickup scale.
  Offset _scaledChildAnchor(
      Draggable<Object> draggable,
      BuildContext context,
      Offset position,
      ) {
    final RenderBox box = context.findRenderObject()! as RenderBox;
    final Offset center = box.size.center(Offset.zero);
    return center + (box.globalToLocal(position) - center) * _feedbackScale;
  }

  void _updateArrangeAutoScroll(double globalY) {
    _arrangeScrollAtLastMove = _arrangeScrollOffset;
    final double screenH = MediaQuery.sizeOf(context).height;
    const double topZone = 140.0;
    const double bottomZone = 96.0;
    const double maxSpeed = 750.0;
    double speed = 0;
    if (globalY < topZone) {
      speed = -maxSpeed * ((topZone - globalY) / topZone).clamp(0.0, 1.0);
    } else if (globalY > screenH - bottomZone) {
      speed = maxSpeed *
          ((globalY - (screenH - bottomZone)) / bottomZone).clamp(0.0, 1.0);
    }
    if (speed == 0) {
      _stopArrangeAutoScroll();
      return;
    }
    _arrangeAutoScrollSpeed = speed;
    final Ticker ticker =
    _arrangeTicker ??= createTicker(_tickArrangeAutoScroll);
    if (!ticker.isActive) {
      _arrangeLastTick = Duration.zero;
      ticker.start();
    }
  }

  void _tickArrangeAutoScroll(Duration elapsed) {
    final double dt = math.min(
      (elapsed - _arrangeLastTick).inMicroseconds / 1e6,
      0.05,
    );
    _arrangeLastTick = elapsed;
    if (_draggingKey == null || !_verticalStackScroll.hasClients) {
      _stopArrangeAutoScroll();
      return;
    }
    final ScrollPosition pos = _verticalStackScroll.position;
    final double target = (pos.pixels + _arrangeAutoScrollSpeed * dt)
        .clamp(0.0, pos.maxScrollExtent)
        .toDouble();
    if (target != pos.pixels) _verticalStackScroll.jumpTo(target);
  }

  void _stopArrangeAutoScroll() {
    _arrangeTicker?.stop();
    _arrangeAutoScrollSpeed = 0;
  }

  void _onEntryTap(ComicIdentity comic) {
    if (_resizingDecorId != null) {
      _exitResizeMode();
      return;
    }
    if (_isArranging) return;
    if (_isSelecting) {
      _toggleSelected(comic);
    } else {
      unawaited(_openLibraryComic(comic));
    }
  }

  /// Long-press starts selection mode (with this comic ticked) and arms
  /// gallery-style drag-to-select for the finger that is still down.
  void _onEntryLongPress(ComicIdentity comic) {
    if (_isArranging || _resizingDecorId != null) return;
    if (!_isSelecting && _isProcessing) return;
    unawaited(HapticFeedback.selectionClick());

    final bool adding = !_selectedIds.contains(comic.id);
    final int anchorIndex = _flatSectionComics.indexWhere(
          (ComicIdentity c) => c.id == comic.id,
    );

    setState(() {
      _dragSelectBaseline = Set<String>.of(_selectedIds);
      if (adding) {
        _selectedIds.add(comic.id);
      } else {
        _selectedIds.remove(comic.id);
      }
      if (anchorIndex >= 0 && _activePointerId != null) {
        _dragSelectActive = true;
        _dragSelectAdding = adding;
        _dragSelectAnchorIndex = anchorIndex;
        _dragSelectLastIndex = anchorIndex;
      }
    });
    unawaited(_refreshSelectedCustomSpines());
  }

  void _onPointerDown(PointerDownEvent event) {
    if (_isArranging || _resizingDecorId != null) return;
    _activePointerId = event.pointer;
    _dragLastLocalPos = event.localPosition;
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (event.pointer == _activePointerId) {
      _dragLastLocalPos = event.localPosition;
    }
    if (!_dragSelectActive || event.pointer != _activePointerId) return;
    _updateDragSelection(event.localPosition);
    _updateDragAutoScroll(event.localPosition.dy);
  }

  void _onPointerUpOrCancel(PointerEvent event) {
    if (event.pointer != _activePointerId) return;
    _activePointerId = null;
    if (!_dragSelectActive) return;
    _stopDragAutoScroll();
    setState(() {
      _dragSelectActive = false;
      _dragSelectAnchorIndex = -1;
      _dragSelectLastIndex = -1;
      _dragSelectBaseline = const <String>{};
    });
    unawaited(_refreshSelectedCustomSpines());
  }

  void _updateDragSelection(Offset localPos) {
    final int index = _hitTestComicIndex(localPos);
    if (index < 0 || index == _dragSelectLastIndex) return;
    _dragSelectLastIndex = index;

    final int start = math.min(_dragSelectAnchorIndex, index);
    final int end = math.max(_dragSelectAnchorIndex, index);
    final Set<String> next = Set<String>.of(_dragSelectBaseline);
    for (int i = start; i <= end; i++) {
      final String id = _flatSectionComics[i].id;
      if (_dragSelectAdding) {
        next.add(id);
      } else {
        next.remove(id);
      }
    }

    if (next.length == _selectedIds.length && _selectedIds.containsAll(next)) {
      return;
    }
    setState(() {
      _selectedIds
        ..clear()
        ..addAll(next);
    });
  }

  /// Finds the comic index closest to [localPos] using the exact same section
  /// geometry (and packed row bounds in Bookshelf + Vertical Stack) that lays
  /// out the shelves.
  int _hitTestComicIndex(Offset localPos) {
    final LibraryLayout? layout = _activeLayout;
    final SectionedShelfLayout? sectioned = _activeSectioned;
    final ScrollController controller = _scrollFor(_viewMode);
    if (layout == null ||
        sectioned == null ||
        _flatSectionComics.isEmpty ||
        !controller.hasClients) {
      return -1;
    }

    final double contentY = localPos.dy + controller.offset;
    final int cross = sectioned.crossAxisCount;
    final double stride = sectioned.rowStride;
    final double colStride = layout.cellWidth + layout.crossAxisSpacing;
    int offset = 0;

    for (int i = 0; i < sectioned.sections.length; i++) {
      final SectionGeometry g = sectioned.sections[i];
      if (g.itemCount <= 0) continue;

      final bool isLast = i == sectioned.sections.length - 1;
      if (contentY < g.bottom || isLast) {
        final double relY =
        (contentY - g.rowsTop).clamp(0.0, g.rowsExtent).toDouble();
        final int maxRow = math.max(0, g.rowCount - 1);
        final int row = stride > 0
            ? (relY / stride).floor().clamp(0, maxRow).toInt()
            : 0;

        final List<List<({int flatIndex, double left, double right})>>?
        packedRows = (i < _sections.length)
            ? _activePackedComicRows[_sections[i].groupId]
            : null;
        if (packedRows != null && packedRows.isNotEmpty) {
          final int r = row.clamp(0, packedRows.length - 1).toInt();
          final List<({int flatIndex, double left, double right})> comicsInRow =
          packedRows[r];
          if (comicsInRow.isEmpty) return -1;
          final double dx = localPos.dx;
          for (int j = 0; j < comicsInRow.length - 1; j++) {
            final double mid =
                (comicsInRow[j].right + comicsInRow[j + 1].left) * 0.5;
            if (dx < mid) return comicsInRow[j].flatIndex;
          }
          return comicsInRow.last.flatIndex;
        }

        final int col = (cross > 1 && colStride > 0)
            ? ((localPos.dx - layout.padding.left) / colStride)
            .floor()
            .clamp(0, cross - 1)
            .toInt()
            : 0;
        final int inSection =
        (row * cross + col).clamp(0, g.itemCount - 1).toInt();
        return offset + inSection;
      }
      offset += g.itemCount;
    }
    return _flatSectionComics.length - 1;
  }

  void _updateDragAutoScroll(double localY) {
    const double edgeZone = 64.0;
    const double maxSpeed = 14.0;
    double speed = 0;
    if (localY < edgeZone) {
      speed = -maxSpeed * ((edgeZone - localY) / edgeZone).clamp(0.0, 1.0);
    } else if (_libraryViewportHeight > 0 &&
        localY > _libraryViewportHeight - edgeZone) {
      final double dist = localY - (_libraryViewportHeight - edgeZone);
      speed = maxSpeed * (dist / edgeZone).clamp(0.0, 1.0);
    }

    _dragAutoScrollSpeed = speed;
    if (speed == 0) {
      _stopDragAutoScroll();
      return;
    }
    _dragAutoScrollTimer ??= Timer.periodic(
      const Duration(milliseconds: 16),
          (_) => _tickDragAutoScroll(),
    );
  }

  void _tickDragAutoScroll() {
    if (!_dragSelectActive || _dragAutoScrollSpeed == 0) {
      _stopDragAutoScroll();
      return;
    }
    final ScrollController controller = _scrollFor(_viewMode);
    if (!controller.hasClients) return;
    final ScrollPosition pos = controller.position;
    final double target =
    (pos.pixels + _dragAutoScrollSpeed).clamp(0.0, pos.maxScrollExtent);
    if (target == pos.pixels) return;
    controller.jumpTo(target);
    _updateDragSelection(_dragLastLocalPos);
  }

  void _stopDragAutoScroll() {
    _dragAutoScrollTimer?.cancel();
    _dragAutoScrollTimer = null;
    _dragAutoScrollSpeed = 0;
  }

  void _toggleSelected(ComicIdentity comic) {
    setState(() {
      if (!_selectedIds.remove(comic.id)) _selectedIds.add(comic.id);
    });
    unawaited(_refreshSelectedCustomSpines());
  }

  void _clearSelection() {
    if (_selectedIds.isEmpty) return;
    setState(() {
      _selectedIds.clear();
      _selectedWithCustomSpine.clear();
    });
  }

  /// Ticks every comic that is currently listed (i.e. after the search filter).
  void _selectAllVisible() {
    setState(() {
      _selectedIds.addAll(_visible.map((ComicIdentity c) => c.id));
    });
    unawaited(_refreshSelectedCustomSpines());
  }

  /// The selected comics in display order (comics being deleted are skipped).
  List<ComicIdentity> _selectedComics() => <ComicIdentity>[
    for (final ComicIdentity comic in _sorted)
      if (_selectedIds.contains(comic.id)) comic,
  ];

  // ---------------------------------------------------------------------------
  // Group selection into a section
  // ---------------------------------------------------------------------------

  /// Asks for a name and moves every selected comic onto one new shelf
  /// section. The section is a brand-new group (timestamp id, like a folder
  /// import), so it lands below every existing section.
  Future<void> _promptGroupSelected() async {
    if (_isProcessing) return;
    final List<ComicIdentity> comics = _selectedComics();
    if (comics.isEmpty) return;

    final String? name = await showDialog<String>(
      context: context,
      builder: (BuildContext dialogContext) =>
          _SectionNameDialog(comicCount: comics.length),
    );
    if (!mounted || name == null) return;
    final String groupName = name.trim();
    if (groupName.isEmpty) return;

    // Same id scheme as _importFolderEntries: one shared timestamp per group.
    final String groupId = DateTime.now().microsecondsSinceEpoch.toString();
    final Set<String> ids = <String>{
      for (final ComicIdentity comic in comics) comic.id,
    };

    _clearSelection();
    // Show the new section at once (_resort rebuilds _buildSections for both
    // the plain and the bookshelf views); the registry write below confirms
    // it, and its libraryChanges notification reloads the same data.
    setState(() {
      _library = <ComicIdentity>[
        for (final ComicIdentity comic in _library)
          ids.contains(comic.id)
              ? comic.inGroup(groupId: groupId, groupName: groupName)
              : comic,
      ];
      _resort();
    });

    final bool saved = await ComicLibraryService.groupComics(
      ids,
      groupId: groupId,
      groupName: groupName,
    );
    if (!mounted) return;
    if (!saved) {
      // Put the shelves back the way the registry still has them.
      await _loadLibrary();
      _notify('Could not create the section. Please try again.');
      return;
    }
    _notify(
      ids.length == 1
          ? 'Moved 1 comic to "$groupName".'
          : 'Moved ${ids.length} comics to "$groupName".',
    );
  }

  /// Takes the grouped comics among the selection off their sections and puts
  /// them back on the topmost ungrouped section (sections left empty vanish).
  Future<void> _ungroupSelected() async {
    if (_isProcessing) return;
    final Set<String> ids = <String>{
      for (final ComicIdentity comic in _selectedComics())
        if (comic.isGrouped) comic.id,
    };
    if (ids.isEmpty) return;

    _clearSelection();
    // Optimistic update; the registry write confirms it and its
    // libraryChanges notification reloads the same data.
    setState(() {
      _library = <ComicIdentity>[
        for (final ComicIdentity comic in _library)
          ids.contains(comic.id) ? comic.ungrouped() : comic,
      ];
      _resort();
    });

    final bool saved = await ComicLibraryService.ungroupComics(ids);
    if (!mounted) return;
    if (!saved) {
      await _loadLibrary();
      _notify('Could not ungroup the comics. Please try again.');
      return;
    }
    _notify(
      ids.length == 1
          ? 'Ungrouped 1 comic.'
          : 'Ungrouped ${ids.length} comics.',
    );
  }

  /// Asks for a new name for [section] and renames every comic in that group.
  Future<void> _promptRenameSection(LibrarySection section) async {
    if (_isProcessing || _isSelecting) return;
    final String? groupId = section.groupId;
    if (groupId == null) return;

    final String currentName = section.title ?? '';
    final String? name = await showDialog<String>(
      context: context,
      builder: (BuildContext dialogContext) => _SectionNameDialog(
        comicCount: section.comics.length,
        initialName: currentName,
      ),
    );
    if (!mounted || name == null) return;
    final String newName = name.trim();
    if (newName.isEmpty || newName == currentName) return;

    // Update the screen right away; the saved write confirms it below.
    setState(() {
      _library = <ComicIdentity>[
        for (final ComicIdentity comic in _library)
          comic.groupId == groupId
              ? comic.inGroup(groupId: groupId, groupName: newName)
              : comic,
      ];
      _resort();
    });

    final bool saved = await ComicLibraryService.renameGroup(
      groupId: groupId,
      newName: newName,
    );
    if (!mounted) return;
    if (!saved) {
      await _loadLibrary();
      _notify('Could not rename the section. Please try again.');
      return;
    }
    _notify('Renamed section to "$newName".');
  }

  /// Batch "Delete": wipes the selection through [_deleteComics]. When the
  /// selection mixes finished and unfinished comics the dialog also offers to
  /// delete only the finished ones.
  Future<void> _confirmDeleteSelected() async {
    if (_isProcessing) return;
    final List<ComicIdentity> selected = _selectedComics();
    if (selected.isEmpty) return;

    setState(() {
      _isProcessing = true;
      _busyMessage = 'Checking selected comics...';
    });

    List<ComicIdentity> finished = const <ComicIdentity>[];
    try {
      finished = await _findFinishedComics(among: selected);
    } catch (e) {
      // Without the scan the "only finished" option is simply not offered.
      debugPrint('PanelShift: finished-comic scan failed: $e');
    } finally {
      if (mounted) {
        setState(() {
          _isProcessing = false;
          _busyMessage = null;
        });
      }
    }
    if (!mounted) return;

    final bool canLimitToFinished =
        finished.isNotEmpty && finished.length < selected.length;
    bool deleteExternalFiles = false;
    bool onlyFinished = false;

    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) {
        final ColorScheme scheme = Theme.of(dialogContext).colorScheme;
        return StatefulBuilder(
          builder: (BuildContext context, StateSetter setDialogState) {
            final List<ComicIdentity> target = onlyFinished ? finished : selected;
            final int count = target.length;
            final List<String> preview = target
                .take(5)
                .map((ComicIdentity c) => c.title)
                .toList(growable: false);

            return AlertDialog(
              icon: Icon(Icons.delete_outline, color: scheme.error),
              title: Text(
                count == 1
                    ? (onlyFinished ? 'Delete 1 read comic?' : 'Delete 1 comic?')
                    : (onlyFinished
                    ? 'Delete $count read comics?'
                    : 'Delete $count comics?'),
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      deleteExternalFiles
                          ? 'The comics, PanelShift\'s internal data, AND '
                          'original external comic files (where permitted '
                          'by your OS) will be permanently deleted. This '
                          'cannot be undone.'
                          : 'The comics will be completely wiped from '
                          'PanelShift (library entry, reading progress, '
                          'covers, and cached data). PanelShift reads '
                          'your files directly and keeps no copies, so '
                          'the original files in folders like '
                          'Downloads will not be touched.',
                    ),
                    const SizedBox(height: 12),
                    for (final String title in preview)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 2),
                        child: Text(
                          '• $title',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    if (count > preview.length)
                      Text('...and ${count - preview.length} more'),
                    const SizedBox(height: 8),
                    if (canLimitToFinished)
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        controlAffinity: ListTileControlAffinity.leading,
                        dense: true,
                        value: onlyFinished,
                        title: Text(
                          finished.length == 1
                              ? 'Only delete the 1 finished comic in this selection'
                              : 'Only delete the ${finished.length} finished '
                              'comics in this selection',
                        ),
                        onChanged: (bool? checked) {
                          setDialogState(() {
                            onlyFinished = checked ?? false;
                          });
                        },
                      ),
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      dense: true,
                      value: deleteExternalFiles,
                      title: const Text(
                        'Also delete original external files (when permitted)',
                      ),
                      onChanged: (bool? checked) {
                        setDialogState(() {
                          deleteExternalFiles = checked ?? false;
                        });
                      },
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext, false),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: scheme.error,
                    foregroundColor: scheme.onError,
                  ),
                  onPressed: () => Navigator.pop(dialogContext, true),
                  child: const Text('Delete'),
                ),
              ],
            );
          },
        );
      },
    );
    if (confirmed != true || !mounted) return;

    final List<ComicIdentity> target = onlyFinished ? finished : selected;
    setState(() {
      _selectedIds.removeAll(target.map((ComicIdentity c) => c.id));
    });
    await _deleteComics(
      target,
      deleteExternalFiles: deleteExternalFiles,
      onlyRead: onlyFinished,
    );
  }

  // ---------------------------------------------------------------------------
  // Delete all read
  // ---------------------------------------------------------------------------

  /// Comics that show the "Finished" badge: their saved position is on the
  /// last page. Comics that were never opened (no saved progress) are skipped.
  ///
  /// Scans the whole library, or only [among] when given (the selection).
  Future<List<ComicIdentity>> _findFinishedComics({
    Iterable<ComicIdentity>? among,
  }) {
    return LibraryFileOps.findFinishedComics(among ?? _library);
  }

  Future<void> _confirmDeleteAllRead() async {
    if (_isProcessing || _library.isEmpty) return;

    setState(() {
      _isProcessing = true;
      _busyMessage = 'Checking for finished comics...';
    });

    List<ComicIdentity> finished = const <ComicIdentity>[];
    bool scanFailed = false;
    try {
      finished = await _findFinishedComics();
    } catch (e) {
      scanFailed = true;
      debugPrint('PanelShift: finished-comic scan failed: $e');
    } finally {
      if (mounted) {
        setState(() {
          _isProcessing = false;
          _busyMessage = null;
        });
      }
    }

    if (!mounted) return;
    if (scanFailed) {
      _notify('Could not check your reading progress. Please try again.');
      return;
    }
    if (finished.isEmpty) {
      _notify('No finished comics to delete.');
      return;
    }

    final int count = finished.length;
    final List<String> preview = finished
        .take(5)
        .map((ComicIdentity c) => c.title)
        .toList(growable: false);

    bool deleteExternalFiles = false;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) {
        final ColorScheme scheme = Theme.of(dialogContext).colorScheme;
        return StatefulBuilder(
          builder: (BuildContext context, StateSetter setDialogState) {
            return AlertDialog(
              icon: Icon(Icons.delete_sweep_outlined, color: scheme.error),
              title: Text(
                count == 1 ? 'Delete 1 read comic?' : 'Delete $count read comics?',
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      deleteExternalFiles
                          ? 'Finished comics, PanelShift\'s internal data, AND '
                          'original external comic files (where permitted by '
                          'your OS) will be permanently deleted. This cannot '
                          'be undone.'
                          : 'Finished comics will be completely wiped from '
                          'PanelShift (library entry, reading progress, '
                          'covers, and cached data). PanelShift reads your '
                          'files directly and keeps no copies, so the '
                          'original files in folders like Downloads will not '
                          'be touched.',
                    ),
                    const SizedBox(height: 12),
                    for (final String title in preview)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 2),
                        child: Text(
                          '• $title',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    if (count > preview.length)
                      Text('...and ${count - preview.length} more'),
                    const SizedBox(height: 8),
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      dense: true,
                      value: deleteExternalFiles,
                      title: const Text(
                        'Also delete original external files (when permitted)',
                      ),
                      onChanged: (bool? checked) {
                        setDialogState(() {
                          deleteExternalFiles = checked ?? false;
                        });
                      },
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext, false),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: scheme.error,
                    foregroundColor: scheme.onError,
                  ),
                  onPressed: () => Navigator.pop(dialogContext, true),
                  child: const Text('Delete'),
                ),
              ],
            );
          },
        );
      },
    );
    if (confirmed != true || !mounted) return;

    await _deleteComics(finished, deleteExternalFiles: deleteExternalFiles);
  }

  /// Removes every comic in [comics] from the registry, the cover store, the
  /// reading-progress store and the index cache (plus any legacy internal copy,
  /// and the original file when [deleteExternalFiles] is true), then sweeps the
  /// extraction cache.
  ///
  /// [onlyRead] only changes the wording of the messages ("read comics" vs.
  /// plain "comics" for an arbitrary selection).
  Future<void> _deleteComics(
      List<ComicIdentity> comics, {
        required bool deleteExternalFiles,
        bool onlyRead = true,
      }) async {
    final String noun = onlyRead ? 'read comic' : 'comic';
    final String nouns = onlyRead ? 'read comics' : 'comics';
    // A file that survives the delete (kept on purpose, or protected by the
    // OS) must not be re-imported by the watch folder.
    await LibraryFileOps.ignoreWatchComicIds(
      comics.map((ComicIdentity c) => c.id),
    );
    if (!mounted) return;
    setState(() {
      _isProcessing = true;
      _busyMessage = comics.length == 1
          ? 'Deleting 1 $noun...'
          : 'Deleting ${comics.length} $nouns...';
      _removing.addAll(comics.map((ComicIdentity c) => c.id));
      _resort();
    });

    int failed = 0;
    int protectedFiles = 0;
    try {
      // Sequential on purpose: registry removals are read-modify-write.
      for (final ComicIdentity comic in comics) {
        final ({bool ok, bool externalProtected}) result = await _purgeComic(
          comic,
          deleteExternalFiles: deleteExternalFiles,
        );
        if (!result.ok) failed++;
        if (result.externalProtected) protectedFiles++;
      }

      // The registry no longer lists these comics, so any retained CBR
      // extraction folders in cache are now orphaned and get swept.
      try {
        await ComicCacheService.instance.purgeOrphans();
      } catch (e) {
        debugPrint('PanelShift: cache cleanup failed: $e');
      }
    } finally {
      // Reload while the deleted ids are still hidden, then release them:
      // anything that failed to delete comes back, everything else is gone.
      try {
        await _loadLibrary();
      } catch (e) {
        debugPrint('PanelShift: library reload failed: $e');
      }
      if (mounted) {
        setState(() {
          _removing.clear();
          _resort();
          _isProcessing = false;
          _busyMessage = null;
        });
      }
    }

    final int deleted = comics.length - failed;
    if (failed > 0) {
      _notify('Deleted $deleted, but $failed could not be fully removed.');
    } else if (protectedFiles > 0) {
      _notify(
        'Deleted $deleted $noun(s) ($protectedFiles external file(s) '
            'protected by OS).',
      );
    } else {
      _notify(
        deleted == 1 ? 'Deleted 1 $noun.' : 'Deleted $deleted $nouns.',
      );
    }
  }

  /// Wipes registry entry, cover, reading progress, cached archive index,
  /// retained CBR extraction, and the comic file for one entry.
  Future<({bool ok, bool externalProtected})> _purgeComic(
      ComicIdentity comic, {
        required bool deleteExternalFiles,
      }) async {
    _preIndexQueue.removeWhere((ComicIdentity c) => c.id == comic.id);
    return LibraryFileOps.purgeComic(
      comic,
      deleteExternalFiles: deleteExternalFiles,
    );
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    // Back clears the selection first, then closes the search bar, and only
    // then leaves the app.
    return PopScope(
      canPop: !_isSelecting &&
          !_isSearching &&
          !_isArranging &&
          _resizingDecorId == null,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        if (didPop) return;
        if (_resizingDecorId != null) {
          _exitResizeMode();
        } else if (_isArranging) {
          _exitArrangeMode();
        } else if (_isSelecting) {
          _clearSelection();
        } else if (_isSearching) {
          _closeSearch();
        }
      },
      child: _buildScaffold(context),
    );
  }

  PreferredSizeWidget _buildModeAppBar(
      BuildContext context, {
        required String title,
        required VoidCallback onDone,
        required VoidCallback onCancel,
      }) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final ShelfPalette? shelf = _activeShelfPalette(context);

    Widget icon(IconData data) => shelf == null
        ? Icon(data)
        : ShelfHeaderBoard.engravedIcon(shelf, data);

    // Both are square icon buttons: a header plaque is only 36 x 38 dp.
    final Widget done = IconButton(
      tooltip: 'Done (keep changes)',
      icon: icon(Icons.check),
      onPressed: onDone,
    );
    final List<Widget> cancel = <Widget>[
      IconButton(
        tooltip: 'Cancel (undo changes)',
        icon: icon(Icons.close),
        onPressed: onCancel,
      ),
    ];

    return PreferredSize(
      preferredSize: Size.fromHeight(
        shelf == null ? kToolbarHeight : ShelfDims.crownHeight,
      ),
      child: Theme(
        data: theme.copyWith(
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        child: shelf == null
            ? AppBar(
          backgroundColor: scheme.secondaryContainer,
          foregroundColor: scheme.onSecondaryContainer,
          leading: done,
          title: Text(title),
          actions: cancel,
        )
            : ShelfHeaderBoard(
          palette: shelf,
          leading: done,
          title: title,
          actions: cancel,
        ),
      ),
    );
  }

  Widget _buildScaffold(BuildContext context) {
    final bool inSubMode = _isArranging || _resizingDecorId != null;
    return Scaffold(
      key: _scaffoldKey,
      endDrawer: (_isSelecting || inSubMode)
          ? null
          : _buildSectionsDrawer(context),
      appBar: _isArranging
          ? _buildModeAppBar(
        context,
        title: 'Arrange shelf',
        onDone: _exitArrangeMode,
        onCancel: _cancelArrangeMode,
      )
          : (_resizingDecorId != null
          ? _buildModeAppBar(
        context,
        title: 'Resize decor',
        onDone: _exitResizeMode,
        onCancel: _cancelResizeDecor,
      )
          : (_isSelecting
          ? _buildSelectionAppBar(context)
          : _buildLibraryAppBar(context))),
      floatingActionButton: (_isSelecting || inSubMode)
          ? null
          : FloatingActionButton.extended(
        onPressed: _isProcessing ? null : _showImportChoiceSheet,
        icon: const Icon(Icons.library_add_outlined),
        label: const Text('Import'),
      ),
      body: Column(
        children: [
          ShelfCaseSection(
            palette: _activeShelfPalette(context),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_isProcessing) _buildBusyBanner(),
                _buildSearchBar(),
              ],
            ),
          ),
          Expanded(child: _buildLibrary()),
        ],
      ),
    );
  }

  IconData _viewModeIcon(LibraryViewMode mode) => switch (mode) {
    LibraryViewMode.grid => Icons.grid_view,
    LibraryViewMode.list => Icons.view_list,
    LibraryViewMode.stack => Icons.view_agenda_outlined,
    LibraryViewMode.verticalStack => Icons.view_week_outlined,
  };

  String _viewModeLabel(LibraryViewMode mode) => switch (mode) {
    LibraryViewMode.grid => 'Grid',
    LibraryViewMode.list => 'List',
    LibraryViewMode.stack => 'Stack',
    LibraryViewMode.verticalStack => 'Vertical Stack',
  };

  /// The shelf colors in use, or null when bookshelf mode is off.
  ShelfPalette? _activeShelfPalette(BuildContext context) => _isBookshelfMode
      ? ShelfPalette.of(Theme.of(context).brightness)
      : null;

  /// Normal library bar: Search, View mode, Sorting, Settings and More. In
  /// bookshelf mode it is the wooden top board of the bookcase, otherwise the
  /// standard Material app bar.
  PreferredSizeWidget _buildLibraryAppBar(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final ShelfPalette? shelf = _activeShelfPalette(context);

    return PreferredSize(
      preferredSize: Size.fromHeight(
        shelf == null ? kToolbarHeight : ShelfDims.crownHeight,
      ),
      child: Theme(
        data: theme.copyWith(
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        child: shelf == null
            ? AppBar(
          backgroundColor: scheme.inversePrimary,
          titleSpacing: 12,
          title: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(widget.title),
          ),
          actions: _libraryActions(null),
        )
            : ShelfHeaderBoard(
          palette: shelf,
          title: widget.title,
          actions: _libraryActions(shelf),
        ),
      ),
    );
  }

  /// Dynamic header buttons driven by [HomeShortcutsController], shared by both
  /// the Material AppBar and the wooden [ShelfHeaderBoard]. With a [shelf]
  /// palette only their icons change (engraved into the wood).
  List<Widget> _libraryActions(ShelfPalette? shelf) {
    Widget icon(IconData data, {bool enabled = true}) => shelf == null
        ? Icon(data)
        : ShelfHeaderBoard.engravedIcon(shelf, data, enabled: enabled);

    final double width = MediaQuery.sizeOf(context).width;
    final List<HomeShortcutId> visible = widget.homeShortcutsController
        .visibleShortcutsForWidth(width);

    return <Widget>[
      for (final HomeShortcutId id in visible)
        if (id != HomeShortcutId.shelfDecor || _canShowShelfDecor)
          _buildShortcutAction(id, icon),
    ];
  }

  Widget _buildShortcutAction(
      HomeShortcutId id,
      Widget Function(IconData data, {bool enabled}) icon,
      ) {
    return switch (id) {
      HomeShortcutId.search => IconButton(
        tooltip: _isSearching ? 'Close search' : 'Search library',
        icon: icon(_isSearching ? Icons.search_off : Icons.search),
        onPressed: _toggleSearch,
      ),
      HomeShortcutId.view => PopupMenuButton<LibraryViewMode>(
        tooltip: 'View mode',
        icon: icon(_viewModeIcon(_viewMode)),
        onSelected: _display.setViewMode,
        itemBuilder: (BuildContext context) =>
        <PopupMenuEntry<LibraryViewMode>>[
          for (final LibraryViewMode mode in LibraryViewMode.values)
            CheckedPopupMenuItem<LibraryViewMode>(
              value: mode,
              checked: mode == _viewMode,
              child: Row(
                children: [
                  Icon(_viewModeIcon(mode), size: 20),
                  const SizedBox(width: 12),
                  Text(_viewModeLabel(mode)),
                ],
              ),
            ),
        ],
      ),
      HomeShortcutId.sort => IconButton(
        tooltip: 'Sort library',
        icon: icon(Icons.sort, enabled: _sortLoaded),
        onPressed: _sortLoaded ? () => unawaited(_showSortDialog()) : null,
      ),
      HomeShortcutId.settings => IconButton(
        tooltip: 'Settings',
        icon: icon(Icons.settings_outlined),
        onPressed: _openSettings,
      ),
      HomeShortcutId.sections => IconButton(
        tooltip: 'Jump to section',
        icon: icon(Icons.bookmarks_outlined, enabled: _sections.isNotEmpty),
        onPressed: _sections.isEmpty
            ? null
            : () => _scaffoldKey.currentState?.openEndDrawer(),
      ),
      HomeShortcutId.importComic => IconButton(
        tooltip: 'Import comics',
        icon: icon(Icons.library_add_outlined, enabled: !_isProcessing),
        onPressed: _isProcessing
            ? null
            : () => unawaited(_showImportChoiceSheet()),
      ),
      HomeShortcutId.bookshelfMode => IconButton(
        tooltip: _isBookshelfMode
            ? 'Turn off Bookshelf Mode'
            : 'Turn on Bookshelf Mode',
        icon: icon(Icons.shelves),
        onPressed: () => _display.setBookshelfMode(!_isBookshelfMode),
      ),
      HomeShortcutId.showTitles => IconButton(
        tooltip: _showTitleFor(_viewMode)
            ? 'Hide comic titles'
            : 'Show comic titles',
        icon: icon(
          _showTitleFor(_viewMode) ? Icons.title : Icons.text_fields_outlined,
        ),
        onPressed: () =>
            _display.setShowTitle(_viewMode, !_showTitleFor(_viewMode)),
      ),
      HomeShortcutId.readingStats => IconButton(
        tooltip: 'Reading Stats',
        icon: icon(Icons.insights_outlined),
        onPressed: () => _openSettings(initialCategoryId: 'reading_stats'),
      ),
      HomeShortcutId.openLastRead => IconButton(
        tooltip: 'Continue reading',
        icon: icon(
          Icons.auto_stories_outlined,
          enabled: !_isProcessing && _library.isNotEmpty,
        ),
        onPressed: (_isProcessing || _library.isEmpty)
            ? null
            : () => unawaited(_openLastReadManual()),
      ),
      HomeShortcutId.syncWatchFolder => IconButton(
        tooltip: 'Sync watch folder',
        icon: icon(
          Icons.sync,
          enabled: LibraryFileOps.watchFolderSupported && !_isWatchSyncing,
        ),
        onPressed: (!LibraryFileOps.watchFolderSupported || _isWatchSyncing)
            ? null
            : () => unawaited(_runWatchSync(forceFull: true, announce: true)),
      ),
      HomeShortcutId.deleteAllRead => IconButton(
        tooltip: 'Delete all read',
        icon: icon(
          Icons.delete_sweep_outlined,
          enabled: !_isProcessing && _library.isNotEmpty,
        ),
        onPressed: (_isProcessing || _library.isEmpty)
            ? null
            : () => unawaited(_confirmDeleteAllRead()),
      ),
      HomeShortcutId.shelfDecor => IconButton(
        tooltip: 'Shelf Decor',
        icon: icon(Icons.local_florist_outlined),
        onPressed: _openShelfDecorPicker,
      ),
      HomeShortcutId.arrangeShelf => IconButton(
        tooltip: 'Arrange shelf',
        icon: icon(Icons.open_with),
        onPressed: _enterArrangeMode,
      ),
    };
  }

  void _scrollToSection(int index) {
    Navigator.of(context).pop();
    final ScrollController controller = _scrollFor(_viewMode);
    if (!controller.hasClients || index < 0 || index >= _sections.length) {
      return;
    }
    final SectionedShelfLayout sectioned = _sectionedLayoutFor(
      _viewMode,
      _isBookshelfMode,
    );
    if (index >= sectioned.sections.length) return;
    final double maxExtent = controller.position.maxScrollExtent;
    final double target =
    sectioned.sections[index].top.clamp(0.0, maxExtent).toDouble();
    unawaited(
      controller.animateTo(
        target,
        duration: const Duration(milliseconds: 350),
        curve: Curves.easeOutCubic,
      ),
    );
  }

  Widget _buildSectionsDrawer(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    return Drawer(
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 12, 12),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Sections',
                      style: theme.textTheme.titleLarge,
                    ),
                  ),
                  IconButton(
                    tooltip: 'Close',
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: ListView.builder(
                padding: const EdgeInsets.symmetric(vertical: 8),
                itemCount: _sections.length,
                itemBuilder: (BuildContext context, int index) {
                  final LibrarySection section = _sections[index];
                  final int count = section.comics.length;
                  return ListTile(
                    leading: Icon(
                      section.isFolder
                          ? Icons.folder_outlined
                          : Icons.library_books_outlined,
                      color: scheme.primary,
                    ),
                    title: Text(
                      section.title ?? 'Ungrouped Comics',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: Text(
                      count == 1 ? '1' : '$count',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    onTap: () => _scrollToSection(index),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }


  Future<void> _onSetCustomSpinePressed(List<ComicIdentity> orderedSelection) async {
    final Uint8List? rawBytes = await ComicCoverService.pickImageBytes();
    if (rawBytes == null || !mounted) return;

    final bool isVertical = _viewMode == LibraryViewMode.verticalStack;
    final double singleSpineAspect = isVertical
        ? ShelfDims.uprightSpineAspect
        : ShelfDims.horizontalSpineAspect;

    final List<Uint8List>? slices = await SpineCoverCropperDialog.show(
      context,
      imageBytes: rawBytes,
      count: orderedSelection.length,
      isVerticalStack: isVertical,
      spineAspectRatio: singleSpineAspect,
      comicTitles: <String>[for (final ComicIdentity c in orderedSelection) c.title],
    );

    if (slices == null || slices.length != orderedSelection.length || !mounted) {
      return;
    }

    for (int i = 0; i < orderedSelection.length; i++) {
      await ComicCoverService.saveCustomSpineBytes(
        orderedSelection[i].id,
        slices[i],
      );
    }

    if (!mounted) return;
    _clearSelection();
    _notify(
      orderedSelection.length == 1
          ? 'Custom spine cover saved.'
          : '${orderedSelection.length}-book spine mural saved.',
    );
  }

  Future<void> _onRemoveCustomSpinePressed() async {
    final List<String> targets = List<String>.of(_selectedWithCustomSpine);
    if (targets.isEmpty) return;

    int failed = 0;
    for (final String id in targets) {
      try {
        await ComicCoverService.deleteCustomSpine(id);
      } catch (e) {
        failed++;
        debugPrint('PanelShift: could not remove custom spine for $id: $e');
      }
    }

    if (!mounted) return;
    _clearSelection();
    if (failed > 0) {
      _notify('Removed ${targets.length - failed} spine cover(s); $failed failed.');
    } else {
      _notify(
        targets.length == 1
            ? 'Custom spine cover removed.'
            : 'Removed ${targets.length} custom spine covers.',
      );
    }
  }

  /// Contextual bar shown while comics are selected. Uses the wooden top
  /// board in bookshelf mode so the header stays visually seamless.
  PreferredSizeWidget _buildSelectionAppBar(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final ShelfPalette? shelf = _activeShelfPalette(context);
    final bool allVisibleSelected = _visible.isNotEmpty &&
        _visible.every((ComicIdentity c) => _selectedIds.contains(c.id));
    final bool anyGrouped = _selectedComics().any(
          (ComicIdentity c) => c.isGrouped,
    );

    final bool isSpineMode = _viewMode == LibraryViewMode.stack ||
        _viewMode == LibraryViewMode.verticalStack;
    final bool hasCustomSpine =
        isSpineMode && _selectedWithCustomSpine.isNotEmpty;
    final List<ComicIdentity>? sameRowSelection = isSpineMode
        ? SpineSelectionHelper.resolveSameRowSelection(
      selectedIds: _selectedIds,
      sections: _sections,
      columnsPerRow: _activeLayout?.crossAxisCount ?? 1,
      packedRowsBySection: _canShowShelfDecor ? _activePackedRows : null,
    )
        : null;

    Widget icon(IconData data, {bool enabled = true}) => shelf == null
        ? Icon(data)
        : ShelfHeaderBoard.engravedIcon(shelf, data, enabled: enabled);

    final String selectionTitle = '${_selectedIds.length} selected';
    final List<Widget> selectionActions = <Widget>[
      if (hasCustomSpine)
        IconButton(
          tooltip: 'Remove spine cover',
          icon: icon(Icons.layers_clear_outlined, enabled: !_isProcessing),
          onPressed: _isProcessing
              ? null
              : () => unawaited(_onRemoveCustomSpinePressed()),
        )
      else if (sameRowSelection != null)
        IconButton(
          tooltip: sameRowSelection.length == 1
              ? 'Set spine cover'
              : 'Set spine mural (${sameRowSelection.length})',
          icon: icon(Icons.auto_stories_outlined, enabled: !_isProcessing),
          onPressed: _isProcessing
              ? null
              : () => unawaited(_onSetCustomSpinePressed(sameRowSelection)),
        ),
      IconButton(
        tooltip: 'Select all',
        icon: icon(Icons.select_all, enabled: !allVisibleSelected),
        onPressed: allVisibleSelected ? null : _selectAllVisible,
      ),
      IconButton(
        tooltip: 'Group into section',
        icon: icon(Icons.create_new_folder_outlined, enabled: !_isProcessing),
        onPressed: _isProcessing
            ? null
            : () => unawaited(_promptGroupSelected()),
      ),
      IconButton(
        tooltip: 'Ungroup from section',
        icon: icon(
          Icons.folder_off_outlined,
          enabled: !_isProcessing && anyGrouped,
        ),
        onPressed: (_isProcessing || !anyGrouped)
            ? null
            : () => unawaited(_ungroupSelected()),
      ),
      IconButton(
        tooltip: 'Delete',
        icon: icon(Icons.delete_outline, enabled: !_isProcessing),
        onPressed: _isProcessing
            ? null
            : () => unawaited(_confirmDeleteSelected()),
      ),
    ];

    return PreferredSize(
      preferredSize: Size.fromHeight(
        shelf == null ? kToolbarHeight : ShelfDims.crownHeight,
      ),
      // Shrink-wrapped tap targets keep all four actions (and the title) from
      // clipping on a 360 dp phone.
      child: Theme(
        data: theme.copyWith(
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        child: shelf == null
            ? AppBar(
          backgroundColor: scheme.secondaryContainer,
          foregroundColor: scheme.onSecondaryContainer,
          leading: Center(
            child: IconButton(
              tooltip: 'Clear selection',
              icon: const Icon(Icons.close),
              onPressed: _clearSelection,
            ),
          ),
          title: Text(selectionTitle),
          actions: selectionActions,
        )
            : ShelfHeaderBoard(
          palette: shelf,
          leading: IconButton(
            tooltip: 'Clear selection',
            icon: icon(Icons.close),
            onPressed: _clearSelection,
          ),
          title: selectionTitle,
          actions: selectionActions,
        ),
      ),
    );
  }

  Widget _buildSearchBar() {
    return AnimatedSize(
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: _isSearching
          ? Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
        child: TextField(
          controller: _searchController,
          autofocus: true,
          textInputAction: TextInputAction.search,
          onChanged: _onSearchChanged,
          onSubmitted: (_) => FocusScope.of(context).unfocus(),
          decoration: InputDecoration(
            hintText: 'Search comics by title',
            prefixIcon: const Icon(Icons.search),
            suffixIcon: _searchQuery.isEmpty
                ? null
                : IconButton(
              tooltip: 'Clear',
              icon: const Icon(Icons.clear),
              onPressed: _clearSearchText,
            ),
            filled: true,
            isDense: true,
            contentPadding: const EdgeInsets.symmetric(vertical: 12),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(28),
              borderSide: BorderSide.none,
            ),
          ),
        ),
      )
          : const SizedBox(width: double.infinity, height: 0),
    );
  }

  Widget _buildBusyBanner() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const LinearProgressIndicator(minHeight: 3),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: Text(
            _busyMessage ?? 'Working...',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
      ],
    );
  }

  /// True when nothing (busy banner, search field) separates the library from
  /// the header, so the header board's shadow falls directly on the library.
  bool get _libraryMeetsHeader => !_isProcessing && !_isSearching;

  Widget _buildLibrary() {
    final Widget? placeholder;
    if (!_libraryLoaded || !_sortLoaded) {
      placeholder = const Center(child: CircularProgressIndicator());
    } else if (_sorted.isEmpty) {
      placeholder = const _EmptyLibrary();
    } else if (_visible.isEmpty) {
      placeholder = _NoSearchResults(query: _searchQuery.trim());
    } else {
      placeholder = null;
    }
    if (placeholder != null) {
      return ShelfCaseSection(
        palette: _activeShelfPalette(context),
        topShadow: _libraryMeetsHeader,
        child: placeholder,
      );
    }

    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 200),
      child: _buildSectionedLibrary(_viewMode),
    );
  }

  /// Parks cover generation while the library scrolls (see
  /// [ComicCoverService.setScrolling]) so archive extraction never competes
  /// with the UI/raster threads during a fling.
  bool _onLibraryScroll(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    if (notification is ScrollStartNotification) {
      ComicCoverService.instance.setScrolling(true);
    } else if (notification is ScrollEndNotification) {
      ComicCoverService.instance.setScrolling(false);
    }
    return false;
  }

  /// Wraps a scroll view with the painted bookshelf (when enabled). The
  /// backdrop slot is always present in the tree so toggling the mode never
  /// rebuilds the scroll view's state or resets its position.
  ///
  /// Layer plan (each arrow is a separate compositor layer):
  ///   wall (static)  ->  planks (repaints per scroll tick)  ->  scroll view
  /// The scroll view gets its own RepaintBoundary: it repaints on every scroll
  /// tick, and without a boundary that repaint would dirty the route layer the
  /// app bar, search field and banners share.
  Widget _withShelves({
    required bool bookshelf,
    required ScrollController controller,
    required LibraryLayout layout,
    required SectionedShelfLayout sectioned,
    required bool isPile,
    required Widget scrollView,
  }) {
    final ThemeData theme = Theme.of(context);
    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned.fill(
          child: bookshelf
              ? ShelfBackdrop(
            scroll: controller,
            palette: ShelfPalette.of(theme.brightness),
            plankTops: sectioned.regularPlankTops,
            bottomPlankTop: sectioned.bottomPlankTop,
            folderPlanks: sectioned.folderPlanks,
            rowStride: layout.rowStride,
            // A stack is one pile per section resting on its own plank:
            // no empty shelves and no docking to the screen bottom.
            fillEmptyShelves: !isPile,
            topShadow: _libraryMeetsHeader,
          )
              : const SizedBox.shrink(),
        ),
        RepaintBoundary(
          child: NotificationListener<ScrollNotification>(
            onNotification: _onLibraryScroll,
            child: scrollView,
          ),
        ),
      ],
    );
  }

  EntryLayout _entryLayoutFor(LibraryViewMode mode) => switch (mode) {
    LibraryViewMode.grid => EntryLayout.grid,
    LibraryViewMode.list => EntryLayout.list,
    LibraryViewMode.stack => EntryLayout.stack,
    LibraryViewMode.verticalStack => EntryLayout.verticalStack,
  };

  /// Header of a folder section; its height is exactly the section's
  /// `leading` extent. With bookshelf mode on the wooden divider plank and
  /// nameplate are painted by [ShelfBackdrop] underneath, so this only
  /// reserves the space (and labels it for screen readers); with it off the
  /// cleaned title is a plain, leftmost-aligned text header.
  Widget _buildFolderHeader({
    required LibrarySection section,
    required SectionGeometry geometry,
    required EdgeInsets padding,
    required bool bookshelf,
  }) {
    final String title = section.title ?? '';
    final VoidCallback? onLongPress = section.isFolder
        ? () {
      if (_isProcessing || _isSelecting) return;
      unawaited(HapticFeedback.selectionClick());
      unawaited(_promptRenameSection(section));
    }
        : null;

    if (bookshelf) {
      return Semantics(
        header: true,
        label: title,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onLongPress: onLongPress,
          child: SizedBox(height: geometry.leading),
        ),
      );
    }
    final ThemeData theme = Theme.of(context);
    return Semantics(
      header: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onLongPress: onLongPress,
        child: SizedBox(
          height: geometry.leading,
          child: Align(
            alignment: Alignment.bottomLeft,
            child: Padding(
              padding: EdgeInsets.fromLTRB(padding.left, 0, padding.right, 8),
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.left,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: theme.colorScheme.onSurface,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// The library in any view mode: one [CustomScrollView] holding, per section,
  /// an optional folder header ([SliverToBoxAdapter]) followed by the section's
  /// comics ([SliverGrid] for grid / vertical stack, [SliverFixedExtentList]
  /// for list / stack). The slivers are sized from [SectionedShelfLayout], the
  /// same numbers the painted shelves use, so the books land on the planks.
  Widget _buildSectionedLibrary(LibraryViewMode mode) {
    final bool shelf = _isBookshelfMode;
    final ScrollController controller = _scrollFor(mode);

    return LayoutBuilder(
      key: ValueKey<String>('library-${mode.name}-layer'),
      builder: (BuildContext context, BoxConstraints constraints) {
        _libraryWidth = constraints.maxWidth;
        _libraryViewportHeight = constraints.maxHeight;
        final bool showTitle = _showTitleFor(mode);
        final LibraryLayout layout = _layoutFor(
          mode,
          shelf,
          showTitle: showTitle,
        );
        final SectionedShelfLayout sectioned = SectionedShelfLayout.compute(
          layout: layout,
          mode: mode,
          bookshelf: shelf,
          sections: _sections,
          rowCountBySection: _decorRowCountsFor(layout, mode, shelf),
        );
        _activeLayout = layout;
        _activeSectioned = sectioned;
        final Map<String, int> comicIndexById = <String, int>{
          for (int i = 0; i < _flatSectionComics.length; i++)
            _flatSectionComics[i].id: i,
        };
        final Map<String?, List<List<({int flatIndex, double left, double right})>>>
        packedComicRows = <String?,
            List<List<({int flatIndex, double left, double right})>>>{};
        final Map<String?, List<List<PackedShelfItem>>> packedRows =
        <String?, List<List<PackedShelfItem>>>{};
        final EdgeInsets pad = layout.padding;
        final EntryLayout entryLayout = _entryLayoutFor(mode);

        Widget entryFor(ComicIdentity comic) => ComicEntry(
          key: ValueKey<String>(comic.id),
          comic: comic,
          layout: entryLayout,
          bookshelf: shelf,
          showTitle: showTitle,
          isSelected: _selectedIds.contains(comic.id),
          isSelectionMode: _isSelecting,
          onTap: () => _onEntryTap(comic),
          onLongPress: () => _onEntryLongPress(comic),
        );

        Widget rowsSliver(LibrarySection section) {
          final List<ShelfDecorPlacement> decorItems =
          (shelf && mode == LibraryViewMode.verticalStack)
              ? widget.shelfDecorController.placementsForSection(
            section.groupId,
          )
              : const <ShelfDecorPlacement>[];
          final ShelfPalette palette = ShelfPalette.of(
            Theme.of(context).brightness,
          );

          // In Bookshelf + Vertical Stack, always use packed rows so entering
          // Arrange mode never swaps sliver types or remounts ComicEntry tiles.
          if (shelf &&
              mode == LibraryViewMode.verticalStack &&
              layout.cellWidth > 0) {
            final double usableW = math.max(
              0.0,
              _libraryWidth - layout.padding.horizontal,
            );
            final List<List<PackedShelfItem>> packed =
            _packedRowsFor(layout, section, decorItems);
            final List<List<({int flatIndex, double left, double right})>>
            sectionHits =
            <List<({int flatIndex, double left, double right})>>[];
            for (final List<PackedShelfItem> row in packed) {
              final List<({int flatIndex, double left, double right})> rowHits =
              <({int flatIndex, double left, double right})>[];
              double x = layout.padding.left;
              for (final PackedShelfItem item in row) {
                final ComicIdentity? comic = item.comic;
                if (comic != null) {
                  final int? flatIndex = comicIndexById[comic.id];
                  if (flatIndex != null) {
                    rowHits.add((
                    flatIndex: flatIndex,
                    left: x,
                    right: x + item.width,
                    ));
                  }
                }
                x += item.width + layout.crossAxisSpacing;
              }
              sectionHits.add(rowHits);
            }
            packedComicRows[section.groupId] = sectionHits;
            packedRows[section.groupId] = packed;
            final String secKey = _sectionKeyOf(section.groupId);
            final List<String> allKeys = <String>[
              for (final List<PackedShelfItem> row in packed)
                for (final PackedShelfItem item in row)
                  item.comic != null
                      ? ShelfDecorController.comicKey(item.comic!.id)
                      : ShelfDecorController.decorKey(item.decor!.id),
            ];
            final Color primary = Theme.of(context).colorScheme.primary;

            String keyOf(PackedShelfItem item) => item.comic != null
                ? ShelfDecorController.comicKey(item.comic!.id)
                : ShelfDecorController.decorKey(item.decor!.id);

            Widget cellFor(PackedShelfItem item, {bool feedback = false}) {
              final ComicIdentity? comic = item.comic;
              if (comic != null) {
                return RepaintBoundary(child: entryFor(comic));
              }
              final ShelfDecorPlacement placement = item.decor!;
              // Same baseline as a book: the plank lip is padded off below.
              return Padding(
                padding: const EdgeInsets.only(
                  bottom: ShelfDims.plankBelowBook,
                ),
                child: Transform.translate(
                  offset: const Offset(0, ShelfDims.decorDrop),
                  child: ShelfDecorSlot(
                    key: ValueKey<String>('decor-${placement.id}'),
                    placement: placement,
                    controller: widget.shelfDecorController,
                    palette: palette,
                    maxUsableWidth: usableW,
                    isResizing: _resizingDecorId == placement.id,
                    isArranging: _isArranging,
                    isDragFeedback: feedback,
                    onStartResize: () => _startResizeDecor(placement.id),
                    onStartArrange: _enterArrangeMode,
                  ),
                ),
              );
            }

            // The insertion bar. Only this rebuilds while the finger moves.
            Widget dropBar(String targetKey, {String? overKey}) {
              return ValueListenableBuilder<String?>(
                valueListenable: _dropTarget,
                builder: (BuildContext context, String? hovered, _) {
                  final bool shown = hovered == targetKey;
                  final int from = shown && _draggingKey != null
                      ? allKeys.indexOf(_draggingKey!)
                      : -1;
                  final bool onRight = overKey != null &&
                      from >= 0 &&
                      allKeys.indexOf(overKey) > from;
                  return Positioned(
                    top: 0,
                    bottom: ShelfDims.plankBelowBook,
                    left: onRight ? null : -2,
                    right: onRight ? -2 : null,
                    width: 4,
                    child: IgnorePointer(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: shown ? primary : Colors.transparent,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                  );
                },
              );
            }

            // [afterKey] true: the empty end of a row, "insert after [key]".
            Widget dropTarget(
                String key, {
                  required Widget child,
                  bool afterKey = false,
                }) {
              final String targetKey = afterKey ? 'after:$key' : key;
              return DragTarget<String>(
                onWillAcceptWithDetails: (DragTargetDetails<String> d) {
                  if (!_isArranging ||
                      _draggingSectionKey != secKey ||
                      d.data == key) {
                    return false;
                  }
                  _dropTarget.value = targetKey;
                  return true;
                },
                onLeave: (_) {
                  if (_dropTarget.value == targetKey) _dropTarget.value = null;
                },
                onAcceptWithDetails: (DragTargetDetails<String> d) {
                  if (_dropTargetIsStale) return;
                  final List<String> next = List<String>.of(allKeys);
                  final int from = next.indexOf(d.data);
                  int to = next.indexOf(key);
                  if (from < 0 || to < 0) return;
                  next.removeAt(from);
                  if (afterKey) to = next.indexOf(key) + 1;
                  next.insert(to, d.data);
                  _finishArrangeDrag(section.groupId, next);
                },
                // Same tree shape whether hovered or not.
                builder: (BuildContext context, _, __) => Stack(
                  fit: StackFit.expand,
                  clipBehavior: Clip.none,
                  children: <Widget>[
                    child,
                    dropBar(targetKey, overKey: afterKey ? null : key),
                  ],
                ),
              );
            }

            Widget wrapDraggable(PackedShelfItem item) {
              final String itemKey = keyOf(item);
              final Widget content = cellFor(item);

              return dropTarget(
                itemKey,
                // A short hold to lift, so a swipe still scrolls a full shelf.
                child: LongPressDraggable<String>(
                  data: itemKey,
                  maxSimultaneousDrags: _isArranging ? 1 : 0,
                  delay: const Duration(milliseconds: 150),
                  dragAnchorStrategy: _scaledChildAnchor,
                  onDragStarted: () {
                    _draggingKey = itemKey;
                    _draggingSectionKey = secKey;
                    _dropTarget.value = null;
                    _arrangeScrollAtLastMove = _arrangeScrollOffset;
                  },
                  onDragUpdate: (DragUpdateDetails d) =>
                      _updateArrangeAutoScroll(d.globalPosition.dy),
                  // Exactly one of these two fires per drag.
                  onDragCompleted: _endArrangeDrag,
                  onDraggableCanceled: (_, __) => _endArrangeDrag(),
                  feedback: Material(
                    type: MaterialType.transparency,
                    child: RepaintBoundary(
                      child: SizedBox(
                        width: item.width,
                        height: layout.cellHeight,
                        child: Transform.scale(
                          scale: _feedbackScale,
                          child: cellFor(item, feedback: true),
                        ),
                      ),
                    ),
                  ),
                  childWhenDragging: Opacity(opacity: 0.25, child: content),
                  child: Opacity(opacity: 1, child: content),
                ),
              );
            }

            Widget buildRow(List<PackedShelfItem> rowItems) {
              final bool hasResizing = _resizingDecorId != null &&
                  rowItems.any(
                        (PackedShelfItem e) => e.decor?.id == _resizingDecorId,
                  );
              if (hasResizing) {
                double x = 0;
                final List<Widget> others = <Widget>[];
                Widget? topResizer;
                for (final PackedShelfItem entry in rowItems) {
                  final Widget box = Positioned(
                    left: x,
                    top: 0,
                    width: entry.width,
                    height: layout.cellHeight,
                    child: cellFor(entry),
                  );
                  if (entry.decor?.id == _resizingDecorId) {
                    topResizer = box;
                  } else {
                    others.add(box);
                  }
                  x += entry.width + layout.crossAxisSpacing;
                }
                return SizedBox(
                  height: layout.cellHeight,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: <Widget>[
                      ...others,
                      if (topResizer != null) topResizer,
                    ],
                  ),
                );
              }
              double leftover = usableW;
              for (final PackedShelfItem entry in rowItems) {
                leftover -= entry.width + layout.crossAxisSpacing;
              }
              return SizedBox(
                height: layout.cellHeight,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    for (int c = 0; c < rowItems.length; c++) ...<Widget>[
                      if (c > 0) SizedBox(width: layout.crossAxisSpacing),
                      SizedBox(
                        key: ValueKey<String>(keyOf(rowItems[c])),
                        width: rowItems[c].width,
                        height: layout.cellHeight,
                        child: wrapDraggable(rowItems[c]),
                      ),
                    ],
                    if (_isArranging && leftover >= 8) ...<Widget>[
                      SizedBox(width: layout.crossAxisSpacing),
                      Expanded(
                        child: dropTarget(
                          keyOf(rowItems.last),
                          afterKey: true,
                          child: const SizedBox.expand(),
                        ),
                      ),
                    ],
                  ],
                ),
              );
            }

            return SliverList(
              delegate: SliverChildBuilderDelegate(
                    (BuildContext context, int index) {
                  if (index.isOdd) {
                    return SizedBox(height: layout.mainAxisSpacing);
                  }
                  return buildRow(packed[index ~/ 2]);
                },
                childCount: packed.isEmpty ? 0 : packed.length * 2 - 1,
                addAutomaticKeepAlives: false,
                addRepaintBoundaries: false,
              ),
            );
          }

          // Tiles never keep themselves alive, so skip the per-item
          // AutomaticKeepAlive wrapper; every tile is its own repaint layer.
          final SliverChildBuilderDelegate delegate = SliverChildBuilderDelegate(
                (BuildContext context, int index) =>
                entryFor(section.comics[index]),
            childCount: section.comics.length,
            addAutomaticKeepAlives: false,
            addRepaintBoundaries: true,
          );
          return switch (mode) {
            LibraryViewMode.grid || LibraryViewMode.verticalStack => SliverGrid(
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: layout.crossAxisCount,
                mainAxisSpacing: layout.mainAxisSpacing,
                crossAxisSpacing: layout.crossAxisSpacing,
                mainAxisExtent: layout.cellHeight,
              ),
              delegate: delegate,
            ),
            LibraryViewMode.list || LibraryViewMode.stack =>
                SliverFixedExtentList(
                  itemExtent: layout.cellHeight,
                  delegate: delegate,
                ),
          };
        }

        final List<Widget> slivers = <Widget>[];
        for (int i = 0; i < _sections.length; i++) {
          final LibrarySection section = _sections[i];
          final SectionGeometry geometry = sectioned.sections[i];
          if (section.hasHeader) {
            slivers.add(
              SliverToBoxAdapter(
                child: _buildFolderHeader(
                  section: section,
                  geometry: geometry,
                  padding: pad,
                  bookshelf: shelf,
                ),
              ),
            );
          }
          slivers.add(
            SliverPadding(
              padding: EdgeInsets.fromLTRB(
                pad.left,
                // Sections without a header use their leading extent as top
                // padding (crown clearance in bookshelf mode).
                section.hasHeader ? 0 : geometry.leading,
                pad.right,
                geometry.trailing,
              ),
              sliver: rowsSliver(section),
            ),
          );
        }

        _activePackedComicRows = packedComicRows;
        _activePackedRows = packedRows;

        return _withShelves(
          bookshelf: shelf,
          controller: controller,
          layout: layout,
          sectioned: sectioned,
          isPile: mode == LibraryViewMode.stack,
          scrollView: Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: _onPointerDown,
            onPointerMove: _onPointerMove,
            onPointerUp: _onPointerUpOrCancel,
            onPointerCancel: _onPointerUpOrCancel,
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: _resizingDecorId != null ? _exitResizeMode : null,
              child: CustomScrollView(
                key: PageStorageKey<String>('library-${mode.name}'),
                controller: controller,
                physics: (_dragSelectActive || _resizingDecorId != null)
                    ? const NeverScrollableScrollPhysics()
                    : null,
                slivers: slivers,
              ),
            ),
          ),
        );
      },
    );
  }
}

class _EmptyLibrary extends StatelessWidget {
  const _EmptyLibrary();

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.collections_bookmark_outlined,
              size: 80,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(height: 24),
            Text('Your library is empty', style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              'Tap "Import comic" to add a .cbz or .cbr file.\n'
                  'Imported comics show up here with your reading progress.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _NoSearchResults extends StatelessWidget {
  const _NoSearchResults({required this.query});

  final String query;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.search_off,
              size: 64,
              color: theme.colorScheme.onSurfaceVariant,
            ),
            const SizedBox(height: 16),
            Text('No matching comics', style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              query.isEmpty
                  ? 'Nothing to show.'
                  : 'No comic title contains "$query".',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Asks for the name of a new shelf section, or a new name when [initialName]
/// is provided. Pops the trimmed name, or null when cancelled. The field is
/// focused on open and an empty (or whitespace-only) name cannot be confirmed.
class _SectionNameDialog extends StatefulWidget {
  const _SectionNameDialog({
    required this.comicCount,
    this.initialName,
  });

  final int comicCount;
  final String? initialName;

  bool get isRename => initialName != null;

  @override
  State<_SectionNameDialog> createState() => _SectionNameDialogState();
}

class _SectionNameDialogState extends State<_SectionNameDialog> {
  late final TextEditingController _controller;
  bool _triedEmpty = false;

  String get _name => _controller.text.trim();
  bool get _unchanged =>
      widget.isRename && _name == widget.initialName!.trim();

  @override
  void initState() {
    super.initState();
    final String initial = widget.initialName ?? '';
    _controller = TextEditingController(text: initial);
    if (initial.isNotEmpty) {
      _controller.selection = TextSelection(
        baseOffset: 0,
        extentOffset: initial.length,
      );
    }
    // Rebuild so the confirm button follows whether there is a valid name.
    _controller.addListener(_onChanged);
  }

  @override
  void dispose() {
    _controller.removeListener(_onChanged);
    _controller.dispose();
    super.dispose();
  }

  void _onChanged() => setState(() {});

  void _submit() {
    if (_name.isEmpty) {
      setState(() => _triedEmpty = true);
      return;
    }
    if (_unchanged) {
      Navigator.pop(context);
      return;
    }
    Navigator.pop(context, _name);
  }

  @override
  Widget build(BuildContext context) {
    final int count = widget.comicCount;
    final bool isRename = widget.isRename;
    return AlertDialog(
      title: Text(isRename ? 'Rename section' : 'Group into section'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            isRename
                ? 'Enter a new name for this shelf section.'
                : (count == 1
                ? 'The selected comic moves to a new shelf section.'
                : 'The $count selected comics move to a new shelf section.'),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _controller,
            autofocus: true,
            maxLength: 60,
            textCapitalization: TextCapitalization.sentences,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(
              labelText: 'Section name',
              border: const OutlineInputBorder(),
              errorText: _triedEmpty && _name.isEmpty
                  ? 'Enter a section name'
                  : null,
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: (_name.isEmpty || _unchanged) ? null : _submit,
          child: Text(isRename ? 'Rename' : 'Create'),
        ),
      ],
    );
  }
}
