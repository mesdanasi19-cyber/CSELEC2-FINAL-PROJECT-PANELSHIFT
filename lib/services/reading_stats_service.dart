import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// ==========================================
/// Reading stats service
/// ==========================================
///
/// Lightweight, local-only reading statistics for PanelShift.
///
///  * One small JSON blob in SharedPreferences (daily pages/time, per-comic
///    totals, streaks, habit counters). Writes are debounced, so turning pages
///    never touches the disk more than once every [kReadingStatsPersistDebounce].
///  * It never opens or parses a comic archive. Page counts arrive from the
///    reader (`startSession` / `recordCompletion`) or from the library snapshot
///    supplied through [ReadingStatsLibraryLoader], which is expected to be
///    backed by the cached counts (ComicCoverService / index cache),
///    ComicLibraryService and ReadingProgressService.
///  * All derived numbers (week / month totals, goal progress, breakdowns) are
///    computed on demand from at most [kReadingStatsMaxDailyEntries] day
///    records plus one record per comic that was ever read, which is trivial
///    even on low-end 32-bit phones.
///
/// Typical hook-up (later step):
///  * `main.dart`: `await ReadingStatsService.load(libraryLoader: ...)`.
///  * Reader `initState`: `startSession(...)`; page change:
///    `recordPagesRead(...)`; last page reached: `recordCompletion(...)`;
///    app paused/resumed: `pauseSession()` / `resumeSession()`;
///    `dispose`: `endSession()`.
///  * Settings: `ReadingStatsSettingsPane(controller: service)`.

// -----------------------------------------------------------------------------
// Tunables
// -----------------------------------------------------------------------------

/// SINGLE PLACE to edit how a comic is classified by its total page count.
///
///  * Single Issue:       pages <  [tpbMinPages]
///  * Trade Paperback:    [tpbMinPages] <= pages < [omnibusMinPages]
///  * Omnibus:            pages >= [omnibusMinPages]
class ComicFormatRules {
  const ComicFormatRules._();

  /// First page count that counts as a Trade Paperback (inclusive).
  static const int tpbMinPages = 100;

  /// First page count that counts as an Omnibus (inclusive).
  static const int omnibusMinPages = 800;

  static ComicFormat classify(int pageCount) {
    if (pageCount >= omnibusMinPages) return ComicFormat.omnibus;
    if (pageCount >= tpbMinPages) return ComicFormat.tpb;
    return ComicFormat.single;
  }

  static String label(ComicFormat format) {
    switch (format) {
      case ComicFormat.single:
        return 'Single Issues';
      case ComicFormat.tpb:
        return 'TPBs';
      case ComicFormat.omnibus:
        return 'Omnibuses';
    }
  }

  /// Human readable page range, always in sync with the constants above.
  static String rangeLabel(ComicFormat format) {
    switch (format) {
      case ComicFormat.single:
        return '< $tpbMinPages pages';
      case ComicFormat.tpb:
        return '$tpbMinPages\u2013${omnibusMinPages - 1} pages';
      case ComicFormat.omnibus:
        return '\u2265 $omnibusMinPages pages';
    }
  }
}

/// Longest gap between two activity ticks that still counts as reading time.
/// Leaving the reader open on a table for an hour adds at most this much.
const Duration kReadingStatsIdleCap = Duration(minutes: 10);

/// Disk writes are coalesced into one per this interval.
const Duration kReadingStatsPersistDebounce = Duration(seconds: 2);

/// Day records kept. Lifetime totals live in separate counters, so pruning old
/// days never changes All Time numbers or streaks.
const int kReadingStatsMaxDailyEntries = 800;

const String _kStatsKey = 'panelshift.readingStats.v1';
const String _kGoalKey = 'panelshift.readingStats.goal.v1';
const String _kEnabledKey = 'panelshift.readingStats.enabled.v1';

// -----------------------------------------------------------------------------
// Enums
// -----------------------------------------------------------------------------

enum ComicFormat { single, tpb, omnibus }

enum GoalTimeframe { monthly, yearly, allTime }

enum GoalScope { all, singles, tpbs, omnibuses }

enum ReadingTimeBucket { morning, afternoon, evening, lateNight }

extension GoalTimeframeLabel on GoalTimeframe {
  String get label {
    switch (this) {
      case GoalTimeframe.monthly:
        return 'Monthly';
      case GoalTimeframe.yearly:
        return 'Yearly';
      case GoalTimeframe.allTime:
        return 'All Time';
    }
  }
}

extension GoalScopeLabel on GoalScope {
  String get label {
    switch (this) {
      case GoalScope.all:
        return 'All Formats';
      case GoalScope.singles:
        return 'Singles Only';
      case GoalScope.tpbs:
        return 'TPBs Only';
      case GoalScope.omnibuses:
        return 'Omnibuses Only';
    }
  }
}

extension ReadingTimeBucketLabel on ReadingTimeBucket {
  String get label {
    switch (this) {
      case ReadingTimeBucket.morning:
        return 'Morning';
      case ReadingTimeBucket.afternoon:
        return 'Afternoon';
      case ReadingTimeBucket.evening:
        return 'Evening';
      case ReadingTimeBucket.lateNight:
        return 'Late Night';
    }
  }

  /// 05-11 Morning, 12-16 Afternoon, 17-21 Evening, 22-04 Late Night.
  static ReadingTimeBucket forHour(int hour) {
    if (hour >= 5 && hour < 12) return ReadingTimeBucket.morning;
    if (hour >= 12 && hour < 17) return ReadingTimeBucket.afternoon;
    if (hour >= 17 && hour < 22) return ReadingTimeBucket.evening;
    return ReadingTimeBucket.lateNight;
  }
}

const List<String> kReadingStatsWeekdayNames = <String>[
  'Monday',
  'Tuesday',
  'Wednesday',
  'Thursday',
  'Friday',
  'Saturday',
  'Sunday',
];

// -----------------------------------------------------------------------------
// Public value types
// -----------------------------------------------------------------------------

/// The user's reading goal (persisted separately from the stats, so Reset
/// stats keeps it).
class ReadingGoal {
  const ReadingGoal({
    this.target = 50,
    this.timeframe = GoalTimeframe.yearly,
    this.scope = GoalScope.all,
  });

  static const int minTarget = 1;
  static const int maxTarget = 9999;

  final int target;
  final GoalTimeframe timeframe;
  final GoalScope scope;

  ReadingGoal copyWith({
    int? target,
    GoalTimeframe? timeframe,
    GoalScope? scope,
  }) => ReadingGoal(
    target: target ?? this.target,
    timeframe: timeframe ?? this.timeframe,
    scope: scope ?? this.scope,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    't': target,
    'f': timeframe.name,
    's': scope.name,
  };

  factory ReadingGoal.fromJson(Map<dynamic, dynamic> json) {
    final int target = _asInt(json['t'], 50).clamp(minTarget, maxTarget);
    return ReadingGoal(
      target: target,
      timeframe: _enumByName(GoalTimeframe.values, json['f'], GoalTimeframe.yearly),
      scope: _enumByName(GoalScope.values, json['s'], GoalScope.all),
    );
  }
}

/// Progress towards the current [ReadingGoal].
class GoalProgress {
  const GoalProgress({required this.done, required this.target});

  final int done;
  final int target;

  int get remaining => done >= target ? 0 : target - done;
  bool get reached => done >= target;

  /// 0..1, safe for a progress indicator.
  double get fraction =>
      target <= 0 ? 0.0 : (done / target).clamp(0.0, 1.0).toDouble();

  /// Whole percent, rounded down so "100%" only appears once the goal is met.
  int get percent => reached ? 100 : (fraction * 100).floor();
}

/// One comic of the library, as the stats need to see it. The host builds
/// these from ComicLibraryService (identity, section) + cached page counts
/// (ComicCoverService) + ReadingProgressService (has a saved position).
class ReadingStatsLibraryEntry {
  const ReadingStatsLibraryEntry({
    required this.id,
    required this.title,
    required this.pageCount,
    this.sectionId,
    this.sectionName,
    this.hasProgress = false,
  });

  final String id;
  final String title;

  /// Cached page count, or <= 0 when unknown (then it is classified from the
  /// count recorded while reading, if any, otherwise left out of the format
  /// breakdown).
  final int pageCount;

  /// ComicIdentity.groupId / groupName, null for ungrouped comics.
  final String? sectionId;
  final String? sectionName;

  /// True when a reading position is saved for this comic.
  final bool hasProgress;
}

/// Supplies the library snapshot. Called only from [ReadingStatsService.refreshLibrary]
/// (for example when the stats pane opens), never while reading.
typedef ReadingStatsLibraryLoader = Future<List<ReadingStatsLibraryEntry>>
    Function();

class FinishedRead {
  const FinishedRead({
    required this.comicId,
    required this.title,
    required this.pages,
    required this.seconds,
    required this.finishedAt,
    required this.format,
  });

  final String comicId;
  final String title;
  final int pages;
  final int seconds;
  final DateTime finishedAt;
  final ComicFormat format;
}

class FormatBreakdown {
  const FormatBreakdown({
    required this.finished,
    required this.inProgress,
    required this.unread,
  });

  static const FormatBreakdown empty = FormatBreakdown(
    finished: 0,
    inProgress: 0,
    unread: 0,
  );

  final int finished;
  final int inProgress;
  final int unread;

  int get total => finished + inProgress + unread;
}

class SectionCompletion {
  const SectionCompletion({
    required this.id,
    required this.name,
    required this.total,
    required this.finished,
    required this.pagesRead,
  });

  final String id;
  final String name;
  final int total;
  final int finished;

  /// Lifetime pages recorded for the comics that are in this section.
  final int pagesRead;

  double get fraction =>
      total <= 0 ? 0.0 : (finished / total).clamp(0.0, 1.0).toDouble();
}

// -----------------------------------------------------------------------------
// Internal mutable records
// -----------------------------------------------------------------------------

class _DayStat {
  _DayStat([this.pages = 0, this.seconds = 0]);

  int pages;
  int seconds;
}

class _ComicStat {
  _ComicStat({
    required this.title,
    this.pageCount = 0,
    this.seconds = 0,
    this.pagesRead = 0,
    this.finishedAtMs,
  });

  String title;
  int pageCount;
  int seconds;
  int pagesRead;
  int? finishedAtMs;
}

class _SectionAcc {
  _SectionAcc(this.name);

  final String name;
  int total = 0;
  int finished = 0;
  int pagesRead = 0;
}

int _asInt(Object? value, [int fallback = 0]) =>
    value is num ? value.toInt() : fallback;

T _enumByName<T extends Enum>(List<T> values, Object? name, T fallback) {
  for (final T value in values) {
    if (value.name == name) return value;
  }
  return fallback;
}

int _dayKeyOf(DateTime date) => date.year * 10000 + date.month * 100 + date.day;

// -----------------------------------------------------------------------------
// Service
// -----------------------------------------------------------------------------

class ReadingStatsService extends ChangeNotifier {
  ReadingStatsService._(this._prefs, this._libraryLoader);

  static ReadingStatsService? _instance;

  /// The instance created by [load]. Throws if [load] has not completed.
  static ReadingStatsService get instance {
    final ReadingStatsService? value = _instance;
    if (value == null) {
      throw StateError('ReadingStatsService.load() has not completed yet.');
    }
    return value;
  }

  static ReadingStatsService? get maybeInstance => _instance;

  /// Reads the saved stats, goal and tracking toggle. Call once at startup
  /// (SharedPreferences is already cached by then, so this is just a decode of
  /// one small JSON string).
  static Future<ReadingStatsService> load({
    ReadingStatsLibraryLoader? libraryLoader,
  }) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final ReadingStatsService service = ReadingStatsService._(
      prefs,
      libraryLoader,
    );
    service._restore();
    _instance = service;
    return service;
  }

  final SharedPreferences _prefs;
  ReadingStatsLibraryLoader? _libraryLoader;

  /// Clock, replaceable in tests.
  DateTime Function() clock = DateTime.now;

  // -- persisted state --------------------------------------------------------
  bool _trackingEnabled = true;
  ReadingGoal _goal = const ReadingGoal();

  final Map<int, _DayStat> _days = <int, _DayStat>{};
  final Map<String, _ComicStat> _comics = <String, _ComicStat>{};
  final List<int> _weekdayPages = List<int>.filled(7, 0); // 0 = Monday
  final List<int> _bucketPages = List<int>.filled(4, 0); // ReadingTimeBucket
  int _totalSeconds = 0;
  int _totalPages = 0;
  int _sessionCount = 0;
  int _sessionPages = 0;
  int _currentStreak = 0;
  int _longestStreak = 0;
  int _lastActiveDay = 0; // yyyymmdd, 0 = never

  // -- live session (not persisted) -------------------------------------------
  String? _sessionComicId;
  String? _sessionTitle;
  int _sessionPageCount = 0;
  bool _running = false;
  DateTime? _lastTick;
  int _carryMs = 0;
  int _pendingMs = 0;
  bool _sessionActivated = false;
  bool _sessionCounted = false;
  final Set<int> _sessionSeenPages = <int>{};

  // -- library snapshot (not persisted) ---------------------------------------
  List<ReadingStatsLibraryEntry> _library = const <ReadingStatsLibraryEntry>[];
  Future<void>? _libraryRefresh;

  Timer? _persistTimer;
  bool _disposed = false;

  // ---------------------------------------------------------------------------
  // Settings
  // ---------------------------------------------------------------------------

  /// When false, new session time, pages read and streak updates are ignored.
  /// (Finishing a comic is still recorded so goals stay accurate.)
  bool get statsTrackingEnabled => _trackingEnabled;

  ReadingGoal get goal => _goal;

  set libraryLoader(ReadingStatsLibraryLoader? loader) {
    _libraryLoader = loader;
  }

  Future<void> setTrackingEnabled(bool enabled) async {
    if (enabled == _trackingEnabled) return;
    if (!enabled) {
      _commitElapsed();
      if (!_sessionActivated) _pendingMs = 0;
      _running = false;
      _lastTick = null;
    } else if (_sessionComicId != null) {
      _running = true;
      _lastTick = clock();
    }
    _trackingEnabled = enabled;
    _notify();
    try {
      await _prefs.setBool(_kEnabledKey, enabled);
    } catch (e) {
      debugPrint('PanelShift reading stats toggle save failed: $e');
    }
    if (_sessionActivated) _schedulePersist();
  }

  Future<void> setGoal(ReadingGoal goal) async {
    _goal = goal.copyWith(
      target: goal.target.clamp(ReadingGoal.minTarget, ReadingGoal.maxTarget),
    );
    _notify();
    try {
      await _prefs.setString(_kGoalKey, jsonEncode(_goal.toJson()));
    } catch (e) {
      debugPrint('PanelShift reading goal save failed: $e');
    }
  }

  // ---------------------------------------------------------------------------
  // Session API (hooked into the reader later)
  // ---------------------------------------------------------------------------

  /// Opens a session for [comicId]. Any session still open is ended first.
  /// Nothing is stored until a page is read, so just opening a comic leaves no
  /// trace in the stats.
  void startSession({
    required String comicId,
    required String title,
    required int pageCount,
  }) {
    if (_sessionComicId != null) {
      _commitElapsed();
      _clearSession();
    }
    _sessionComicId = comicId;
    _sessionTitle = title;
    _sessionPageCount = pageCount;
    _running = _trackingEnabled;
    _lastTick = _running ? clock() : null;
  }

  /// Stops the reading clock (app backgrounded, reader hidden, screen locked).
  void pauseSession() {
    if (!_running) return;
    _commitElapsed();
    _running = false;
    _lastTick = null;
    if (_sessionActivated) {
      _notify();
      _schedulePersist();
    }
  }

  /// Restarts the reading clock after [pauseSession].
  void resumeSession() {
    if (_sessionComicId == null || !_trackingEnabled || _running) return;
    _running = true;
    _lastTick = clock();
  }

  /// Records pages the user actually read.
  ///
  /// Pass [pageIndexes] (zero-based page numbers shown) to count each page only
  /// once per session, so flipping back and forth never inflates the numbers.
  /// Without it, [count] pages are added as given (use 2 for a double spread).
  void recordPagesRead(int count, {List<int>? pageIndexes}) {
    if (!_trackingEnabled || _sessionComicId == null) return;

    int added = count;
    if (pageIndexes != null) {
      added = 0;
      for (final int index in pageIndexes) {
        if (_sessionSeenPages.add(index)) added++;
      }
    }
    if (added <= 0) {
      _commitElapsed();
      return;
    }

    final DateTime now = clock();
    _sessionActivated = true;
    _commitElapsed(flushPendingWhenPaused: true);

    final int key = _dayKeyOf(now);
    final _DayStat day = _dayFor(key);
    if (day.pages == 0) _advanceStreak(now, key);
    day.pages += added;
    _totalPages += added;
    _weekdayPages[now.weekday - 1] += added;
    _bucketPages[ReadingTimeBucketLabel.forHour(now.hour).index] += added;
    if (!_sessionCounted) {
      _sessionCounted = true;
      _sessionCount++;
    }
    _sessionPages += added;
    _sessionStat().pagesRead += added;

    _notify();
    _schedulePersist();
  }

  /// Marks a comic as finished (counted once per comic). [title] and
  /// [pageCount] default to the open session's values.
  void recordCompletion({
    required String comicId,
    String? title,
    int? pageCount,
  }) {
    final bool isSession = comicId == _sessionComicId;
    if (isSession && _trackingEnabled) {
      _sessionActivated = true;
      _commitElapsed(flushPendingWhenPaused: true);
    } else if (_sessionActivated) {
      _commitElapsed();
    }
    final _ComicStat stat = _comicStat(
      comicId,
      title: title ?? (isSession ? _sessionTitle : null),
      pageCount: pageCount ?? (isSession ? _sessionPageCount : null),
    );
    stat.finishedAtMs ??= clock().millisecondsSinceEpoch;
    _notify();
    _schedulePersist();
  }

  /// Commits the running clock and writes everything to disk now. Safe to call
  /// from `didChangeAppLifecycleState(paused)`.
  Future<void> flushSession() async {
    _commitElapsed();
    if (!_sessionActivated && _persistTimer == null) return;
    _notify();
    await _persist();
  }

  /// Ends the session (reader closed): commits time, saves if anything was
  /// recorded or queued, and forgets the comic.
  Future<void> endSession() async {
    if (_sessionComicId == null) return;
    _commitElapsed();
    final bool shouldPersist = _sessionActivated || _persistTimer != null;
    _clearSession();
    if (shouldPersist) {
      _notify();
      await _persist();
    }
  }

  /// Clears recorded stats, streaks and daily history. Comics, covers, saved
  /// reading positions, the reading goal and the tracking toggle are kept.
  Future<void> resetStats() async {
    _persistTimer?.cancel();
    _persistTimer = null;
    _days.clear();
    _comics.clear();
    for (int i = 0; i < _weekdayPages.length; i++) {
      _weekdayPages[i] = 0;
    }
    for (int i = 0; i < _bucketPages.length; i++) {
      _bucketPages[i] = 0;
    }
    _totalSeconds = 0;
    _totalPages = 0;
    _sessionCount = 0;
    _sessionPages = 0;
    _currentStreak = 0;
    _longestStreak = 0;
    _lastActiveDay = 0;
    // An open session keeps running as pending, starting again from zero.
    _carryMs = 0;
    _pendingMs = 0;
    _sessionActivated = false;
    _sessionCounted = false;
    _sessionSeenPages.clear();
    _lastTick = _running ? clock() : null;
    _notify();
    try {
      await _prefs.remove(_kStatsKey);
    } catch (e) {
      debugPrint('PanelShift reading stats reset failed: $e');
    }
  }

  // ---------------------------------------------------------------------------
  // Library snapshot
  // ---------------------------------------------------------------------------

  List<ReadingStatsLibraryEntry> get library => _library;

  /// Reloads the library snapshot through the loader. Concurrent calls share
  /// one load. Failures keep the previous snapshot.
  Future<void> refreshLibrary() {
    final Future<void>? running = _libraryRefresh;
    if (running != null) return running;
    final ReadingStatsLibraryLoader? loader = _libraryLoader;
    if (loader == null) return Future<void>.value();
    final Future<void> job = () async {
      try {
        _library = await loader();
        _notify();
      } catch (e, st) {
        debugPrint('PanelShift reading stats library refresh failed: $e\n$st');
      }
    }();
    _libraryRefresh = job.whenComplete(() => _libraryRefresh = null);
    return _libraryRefresh!;
  }

  // ---------------------------------------------------------------------------
  // Derived numbers: pages and time
  // ---------------------------------------------------------------------------

  int get pagesToday => _pagesFrom(_dayKeyOf(clock()));

  /// Pages since Monday of the current week.
  int get pagesThisWeek {
    final DateTime now = clock();
    final DateTime monday = DateTime(
      now.year,
      now.month,
      now.day - (now.weekday - 1),
    );
    return _pagesFrom(_dayKeyOf(monday));
  }

  int get pagesThisMonth {
    final DateTime now = clock();
    return _pagesFrom(now.year * 10000 + now.month * 100 + 1);
  }

  int get pagesAllTime => _totalPages;

  int get secondsToday => _days[_dayKeyOf(clock())]?.seconds ?? 0;

  /// Total time spent in the reader.
  int get totalReadingSeconds => _totalSeconds;

  int secondsForComic(String comicId) => _comics[comicId]?.seconds ?? 0;

  int secondsOnDay(DateTime day) => _days[_dayKeyOf(day)]?.seconds ?? 0;

  int pagesOnDay(DateTime day) => _days[_dayKeyOf(day)]?.pages ?? 0;

  int _pagesFrom(int firstDayKey) {
    int sum = 0;
    for (final MapEntry<int, _DayStat> e in _days.entries) {
      if (e.key >= firstDayKey) sum += e.value.pages;
    }
    return sum;
  }

  // ---------------------------------------------------------------------------
  // Derived numbers: finished comics, goal
  // ---------------------------------------------------------------------------

  int get finishedComicCount {
    int count = 0;
    for (final _ComicStat stat in _comics.values) {
      if (stat.finishedAtMs != null) count++;
    }
    return count;
  }

  GoalProgress get goalProgress {
    final DateTime now = clock();
    int done = 0;
    for (final _ComicStat stat in _comics.values) {
      final int? finishedMs = stat.finishedAtMs;
      if (finishedMs == null) continue;
      if (!_scopeMatches(_goal.scope, ComicFormatRules.classify(stat.pageCount))) {
        continue;
      }
      final DateTime when = DateTime.fromMillisecondsSinceEpoch(finishedMs);
      switch (_goal.timeframe) {
        case GoalTimeframe.monthly:
          if (when.year != now.year || when.month != now.month) continue;
          break;
        case GoalTimeframe.yearly:
          if (when.year != now.year) continue;
          break;
        case GoalTimeframe.allTime:
          break;
      }
      done++;
    }
    return GoalProgress(done: done, target: _goal.target);
  }

  static bool _scopeMatches(GoalScope scope, ComicFormat format) {
    switch (scope) {
      case GoalScope.all:
        return true;
      case GoalScope.singles:
        return format == ComicFormat.single;
      case GoalScope.tpbs:
        return format == ComicFormat.tpb;
      case GoalScope.omnibuses:
        return format == ComicFormat.omnibus;
    }
  }

  // ---------------------------------------------------------------------------
  // Derived numbers: streaks and habits
  // ---------------------------------------------------------------------------

  /// Consecutive days with at least one page read. Still alive if the user
  /// read yesterday but not yet today.
  int get currentStreak {
    if (_lastActiveDay == 0) return 0;
    final DateTime now = clock();
    final int today = _dayKeyOf(now);
    final int yesterday = _dayKeyOf(DateTime(now.year, now.month, now.day - 1));
    if (_lastActiveDay == today || _lastActiveDay == yesterday) {
      return _currentStreak;
    }
    return 0;
  }

  int get longestStreak =>
      _longestStreak < currentStreak ? currentStreak : _longestStreak;

  /// Average pages per reading session (sessions with at least one page).
  double get averagePagesPerSession =>
      _sessionCount == 0 ? 0.0 : _sessionPages / _sessionCount;

  /// Average reading time per finished comic, in minutes (0 when unknown).
  double get averageMinutesPerFinishedComic {
    int seconds = 0;
    int count = 0;
    for (final _ComicStat stat in _comics.values) {
      if (stat.finishedAtMs == null || stat.seconds <= 0) continue;
      seconds += stat.seconds;
      count++;
    }
    return count == 0 ? 0.0 : seconds / count / 60.0;
  }

  /// Weekday with the most pages (0 = Monday ... 6 = Sunday), null if none.
  int? get busiestWeekdayIndex {
    int best = -1;
    int bestPages = 0;
    for (int i = 0; i < _weekdayPages.length; i++) {
      if (_weekdayPages[i] > bestPages) {
        bestPages = _weekdayPages[i];
        best = i;
      }
    }
    return best < 0 ? null : best;
  }

  String? get busiestWeekdayName {
    final int? index = busiestWeekdayIndex;
    return index == null ? null : kReadingStatsWeekdayNames[index];
  }

  ReadingTimeBucket? get busiestTimeBucket {
    int best = -1;
    int bestPages = 0;
    for (int i = 0; i < _bucketPages.length; i++) {
      if (_bucketPages[i] > bestPages) {
        bestPages = _bucketPages[i];
        best = i;
      }
    }
    return best < 0 ? null : ReadingTimeBucket.values[best];
  }

  FinishedRead? get longestFinishedByPages =>
      _finishedExtreme((FinishedRead r) => r.pages, largest: true);

  FinishedRead? get shortestFinishedByPages =>
      _finishedExtreme((FinishedRead r) => r.pages, largest: false);

  FinishedRead? get longestFinishedByTime =>
      _finishedExtreme((FinishedRead r) => r.seconds, largest: true);

  FinishedRead? get shortestFinishedByTime =>
      _finishedExtreme((FinishedRead r) => r.seconds, largest: false);

  /// Entries whose metric is unknown (0) are skipped, so a comic finished
  /// without a recorded page count or time never wins "shortest".
  FinishedRead? _finishedExtreme(
    int Function(FinishedRead read) metric, {
    required bool largest,
  }) {
    FinishedRead? best;
    int bestValue = 0;
    for (final MapEntry<String, _ComicStat> e in _comics.entries) {
      final _ComicStat stat = e.value;
      final int? finishedMs = stat.finishedAtMs;
      if (finishedMs == null) continue;
      final FinishedRead read = FinishedRead(
        comicId: e.key,
        title: stat.title,
        pages: stat.pageCount,
        seconds: stat.seconds,
        finishedAt: DateTime.fromMillisecondsSinceEpoch(finishedMs),
        format: ComicFormatRules.classify(stat.pageCount),
      );
      final int value = metric(read);
      if (value <= 0) continue;
      if (best == null || (largest ? value > bestValue : value < bestValue)) {
        best = read;
        bestValue = value;
      }
    }
    return best;
  }

  // ---------------------------------------------------------------------------
  // Derived numbers: library based
  // ---------------------------------------------------------------------------

  /// Finished / in-progress / unread per format, for the loaded library.
  Map<ComicFormat, FormatBreakdown> get formatBreakdown {
    final List<int> finished = List<int>.filled(3, 0);
    final List<int> inProgress = List<int>.filled(3, 0);
    final List<int> unread = List<int>.filled(3, 0);

    for (final ReadingStatsLibraryEntry entry in _library) {
      final _ComicStat? stat = _comics[entry.id];
      int pages = entry.pageCount;
      if (pages <= 0 && stat != null) pages = stat.pageCount;
      if (pages <= 0) continue; // size unknown: cannot be classified
      final int i = ComicFormatRules.classify(pages).index;
      if (stat != null && stat.finishedAtMs != null) {
        finished[i]++;
      } else if (entry.hasProgress) {
        inProgress[i]++;
      } else {
        unread[i]++;
      }
    }

    return <ComicFormat, FormatBreakdown>{
      for (final ComicFormat f in ComicFormat.values)
        f: FormatBreakdown(
          finished: finished[f.index],
          inProgress: inProgress[f.index],
          unread: unread[f.index],
        ),
    };
  }

  /// Comics in the loaded library whose page count is still unknown (neither
  /// in the library snapshot nor recorded while reading), so they are excluded
  /// from [formatBreakdown].
  int get uncategorizedComicCount {
    int count = 0;
    for (final ReadingStatsLibraryEntry entry in _library) {
      int pages = entry.pageCount;
      if (pages <= 0) pages = _comics[entry.id]?.pageCount ?? 0;
      if (pages <= 0) count++;
    }
    return count;
  }

  int get libraryTotal => _library.length;

  int get libraryFinished {
    int count = 0;
    for (final ReadingStatsLibraryEntry entry in _library) {
      if (_comics[entry.id]?.finishedAtMs != null) count++;
    }
    return count;
  }

  double get libraryCompletion =>
      _library.isEmpty ? 0.0 : (libraryFinished / _library.length).toDouble();

  /// Sections of the library, most-read first (pages read, then finished
  /// count, then name).
  List<SectionCompletion> get sectionCompletion {
    final Map<String, _SectionAcc> acc = <String, _SectionAcc>{};
    for (final ReadingStatsLibraryEntry entry in _library) {
      final String? rawId = entry.sectionId;
      final bool grouped = rawId != null && rawId.isNotEmpty;
      final String key = grouped ? rawId! : '';
      final String? rawName = entry.sectionName;
      final _SectionAcc section = acc.putIfAbsent(
        key,
        () => _SectionAcc(
          !grouped
              ? 'Ungrouped'
              : (rawName == null || rawName.isEmpty ? 'Section' : rawName),
        ),
      );
      section.total++;
      final _ComicStat? stat = _comics[entry.id];
      if (stat != null) {
        section.pagesRead += stat.pagesRead;
        if (stat.finishedAtMs != null) section.finished++;
      }
    }

    final List<SectionCompletion> result = <SectionCompletion>[
      for (final MapEntry<String, _SectionAcc> e in acc.entries)
        SectionCompletion(
          id: e.key,
          name: e.value.name,
          total: e.value.total,
          finished: e.value.finished,
          pagesRead: e.value.pagesRead,
        ),
    ];
    result.sort((SectionCompletion a, SectionCompletion b) {
      int c = b.pagesRead.compareTo(a.pagesRead);
      if (c != 0) return c;
      c = b.finished.compareTo(a.finished);
      if (c != 0) return c;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return result;
  }

  // ---------------------------------------------------------------------------
  // Internals: time, streaks, records
  // ---------------------------------------------------------------------------

  /// Adds the time since the last tick to the totals, capped by
  /// [kReadingStatsIdleCap]. While the session is pending (not yet activated
  /// by reading a page or finishing), time is buffered in [_pendingMs] so an
  /// accidental open leaves no trace in the stats. Does not notify; callers do.
  void _commitElapsed({bool flushPendingWhenPaused = false}) {
    if (_sessionComicId == null) return;
    final int cap = kReadingStatsIdleCap.inMilliseconds;
    final DateTime now = clock();
    int ms = 0;
    if (_running) {
      final DateTime? last = _lastTick;
      _lastTick = now;
      if (last != null) {
        ms = now.difference(last).inMilliseconds;
        if (ms < 0) ms = 0;
        if (ms > cap) ms = cap;
      }
    } else if (!(flushPendingWhenPaused &&
        _sessionActivated &&
        _pendingMs > 0)) {
      return;
    }

    if (!_sessionActivated) {
      _pendingMs += ms;
      if (_pendingMs > cap) _pendingMs = cap;
      return;
    }

    if (_pendingMs > 0) {
      ms += _pendingMs;
      if (ms > cap) ms = cap;
      _pendingMs = 0;
    }

    final int total = _carryMs + ms;
    final int seconds = total ~/ 1000;
    _carryMs = total % 1000;
    if (seconds <= 0) return;
    _totalSeconds += seconds;
    _sessionStat().seconds += seconds;
    _dayFor(_dayKeyOf(now)).seconds += seconds;
    _schedulePersist();
  }

  void _advanceStreak(DateTime now, int todayKey) {
    if (todayKey < _lastActiveDay) return; // clock moved backwards
    if (todayKey == _lastActiveDay) return;
    final int yesterday = _dayKeyOf(DateTime(now.year, now.month, now.day - 1));
    if (_lastActiveDay == yesterday) {
      _currentStreak++;
    } else {
      _currentStreak = 1;
    }
    _lastActiveDay = todayKey;
    if (_currentStreak > _longestStreak) _longestStreak = _currentStreak;
  }

  _DayStat _dayFor(int key) {
    final _DayStat? existing = _days[key];
    if (existing != null) return existing;
    final _DayStat created = _DayStat();
    _days[key] = created;
    if (_days.length > kReadingStatsMaxDailyEntries) _pruneDays();
    return created;
  }

  void _pruneDays() {
    final List<int> keys = _days.keys.toList()..sort();
    final int excess = _days.length - kReadingStatsMaxDailyEntries;
    for (int i = 0; i < excess && i < keys.length; i++) {
      _days.remove(keys[i]);
    }
  }

  _ComicStat _sessionStat() => _comicStat(
    _sessionComicId!,
    title: _sessionTitle,
    pageCount: _sessionPageCount,
  );

  _ComicStat _comicStat(String id, {String? title, int? pageCount}) {
    final _ComicStat stat = _comics.putIfAbsent(
      id,
      () => _ComicStat(title: title ?? ''),
    );
    if (title != null && title.isNotEmpty) stat.title = title;
    if (pageCount != null && pageCount > 0) stat.pageCount = pageCount;
    return stat;
  }

  void _clearSession() {
    _sessionComicId = null;
    _sessionTitle = null;
    _sessionPageCount = 0;
    _running = false;
    _lastTick = null;
    _carryMs = 0;
    _pendingMs = 0;
    _sessionActivated = false;
    _sessionCounted = false;
    _sessionSeenPages.clear();
  }
  void _notify() {
    if (!_disposed) notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Persistence
  // ---------------------------------------------------------------------------

  void _schedulePersist() {
    if (_disposed) return;
    _persistTimer?.cancel();
    _persistTimer = Timer(kReadingStatsPersistDebounce, () {
      _persistTimer = null;
      unawaited(_persist());
    });
  }

  Future<void> _persist() async {
    _persistTimer?.cancel();
    _persistTimer = null;
    try {
      await _prefs.setString(_kStatsKey, jsonEncode(_toJson()));
    } catch (e) {
      debugPrint('PanelShift reading stats save failed: $e');
    }
  }

  Map<String, dynamic> _toJson() => <String, dynamic>{
    'v': 1,
    'ts': _totalSeconds,
    'tp': _totalPages,
    'sc': _sessionCount,
    'sp': _sessionPages,
    'cs': _currentStreak,
    'ls': _longestStreak,
    'la': _lastActiveDay,
    'wd': _weekdayPages,
    'tb': _bucketPages,
    'days': <String, dynamic>{
      for (final MapEntry<int, _DayStat> e in _days.entries)
        '${e.key}': <int>[e.value.pages, e.value.seconds],
    },
    'comics': <String, dynamic>{
      for (final MapEntry<String, _ComicStat> e in _comics.entries)
        e.key: <String, dynamic>{
          't': e.value.title,
          'p': e.value.pageCount,
          's': e.value.seconds,
          'r': e.value.pagesRead,
          if (e.value.finishedAtMs != null) 'f': e.value.finishedAtMs,
        },
    },
  };

  void _restore() {
    _trackingEnabled = _prefs.getBool(_kEnabledKey) ?? true;

    final String? goalRaw = _prefs.getString(_kGoalKey);
    if (goalRaw != null) {
      try {
        final Object? decoded = jsonDecode(goalRaw);
        if (decoded is Map) _goal = ReadingGoal.fromJson(decoded);
      } catch (e) {
        debugPrint('PanelShift reading goal restore failed: $e');
      }
    }

    final String? raw = _prefs.getString(_kStatsKey);
    if (raw == null) return;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      _totalSeconds = _asInt(decoded['ts']);
      _totalPages = _asInt(decoded['tp']);
      _sessionCount = _asInt(decoded['sc']);
      _sessionPages = _asInt(decoded['sp']);
      _currentStreak = _asInt(decoded['cs']);
      _longestStreak = _asInt(decoded['ls']);
      _lastActiveDay = _asInt(decoded['la']);

      final Object? weekdays = decoded['wd'];
      if (weekdays is List) {
        for (int i = 0; i < _weekdayPages.length && i < weekdays.length; i++) {
          _weekdayPages[i] = _asInt(weekdays[i]);
        }
      }
      final Object? buckets = decoded['tb'];
      if (buckets is List) {
        for (int i = 0; i < _bucketPages.length && i < buckets.length; i++) {
          _bucketPages[i] = _asInt(buckets[i]);
        }
      }

      final Object? days = decoded['days'];
      if (days is Map) {
        days.forEach((Object? key, Object? value) {
          final int? dayKey = int.tryParse('$key');
          if (dayKey == null || value is! List || value.length < 2) return;
          _days[dayKey] = _DayStat(_asInt(value[0]), _asInt(value[1]));
        });
      }

      final Object? comics = decoded['comics'];
      if (comics is Map) {
        comics.forEach((Object? key, Object? value) {
          if (key is! String || value is! Map) return;
          final Object? finished = value['f'];
          _comics[key] = _ComicStat(
            title: value['t'] is String ? value['t'] as String : '',
            pageCount: _asInt(value['p']),
            seconds: _asInt(value['s']),
            pagesRead: _asInt(value['r']),
            finishedAtMs: finished is num ? finished.toInt() : null,
          );
        });
      }
    } catch (e) {
      // A corrupt blob must never keep the app from starting: start clean.
      debugPrint('PanelShift reading stats restore failed: $e');
      _days.clear();
      _comics.clear();
      for (int i = 0; i < _weekdayPages.length; i++) {
        _weekdayPages[i] = 0;
      }
      for (int i = 0; i < _bucketPages.length; i++) {
        _bucketPages[i] = 0;
      }
      _totalSeconds = 0;
      _totalPages = 0;
      _sessionCount = 0;
      _sessionPages = 0;
      _currentStreak = 0;
      _longestStreak = 0;
      _lastActiveDay = 0;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _persistTimer?.cancel();
    _persistTimer = null;
    super.dispose();
  }
}
