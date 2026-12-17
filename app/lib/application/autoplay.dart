import "dart:async";
import "dart:collection";

import "package:flutter/foundation.dart";

import "../core/errors.dart" show failureMessage;
import "../core/library/manager.dart";
import "../core/library/models.dart";
import "../core/media.dart";
import "downloads.dart" show DownloadRequest;
import "models.dart";
import "playback.dart";
import "store.dart";

/// Radio suggestions for a seed track, as `MusicCatalog.recommendations`.
typedef SuggestionFetcher =
    Future<List<SearchResult>> Function(String seedUrl, {int limit});

/// Keeps the music going when the queue runs out, with songs suggested from
/// what just played, the way a streaming service's autoplay does.
///
/// Melody plays only library files, so a suggestion is downloaded before it
/// joins the queue. Two limits keep that in check:
///
/// - **Storage.** A song autoplay downloaded stays in the library only as a
///   cache: at most [cachedSuggestionLimit] of them are kept, and the oldest
///   go once a newer one arrives (never the playing or an upcoming one).
///   Favoriting a song or adding it to a playlist keeps it for good. Songs
///   that were already in the library are never removed.
/// - **Repeats.** A song autoplay picked is not picked again for its next
///   [rememberedSuggestionLimit] picks, and nothing in the queue or among the
///   last [recentPlaysAvoided] plays is picked either.
///
/// Preparation starts as soon as the last row of the queue starts playing
/// (repeat off), so the next song is usually downloaded and queued long
/// before it is needed and follows without a gap. One that is not ready in
/// time starts as soon as it is, unless the listener has moved on.
class AutoplayController {
  AutoplayController({
    required this.playback,
    required this.manager,
    required this.store,
    required this.fetchSuggestions,
    required this.requestDownload,
    required this.findAvailableTrack,
    required this.deleteTrack,
    required this.isKept,
    required this.isEnabled,
    this.onMessage,
    this.onLibraryChanged,
  }) {
    _restore();
    _lastQueueLength = playback.queue.items.length;
    _subscription = playback.changes.listen(_playbackChanged);
  }

  /// Autoplay downloads kept in the library at once, playing and upcoming
  /// ones included. About 40 to 100 MB, depending on format and quality.
  static const cachedSuggestionLimit = 10;

  /// How many of autoplay's own latest picks it will not pick again.
  static const rememberedSuggestionLimit = 200;

  /// How many of the latest plays (the listening history) are not picked.
  static const recentPlaysAvoided = 100;

  /// Suggestions asked for per seed track.
  static const suggestionsPerSeed = 25;

  /// Earlier queue rows, besides the playing one, that seed suggestions.
  static const seedTracksConsidered = 3;

  /// Songs tried (failed downloads included) before giving up on one end
  /// of the queue.
  static const attemptsPerQueueEnd = 4;

  /// Seeds whose suggestions are kept for later picks.
  static const cachedSeedLimit = 6;

  static const _stateKey = "autoplay";

  final PlaybackController playback;
  final MusicManager manager;
  final ApplicationStore store;
  final SuggestionFetcher fetchSuggestions;
  final Future<DownloadRequest> Function(SearchResult result) requestDownload;

  /// The library track for a URL whose file is there, if one exists.
  final Future<Track?> Function(String url) findAvailableTrack;

  /// Removes a track and the file Melody downloaded for it.
  final Future<void> Function(String trackId) deleteTrack;

  /// Whether the listener saved a track (a favorite, or in a playlist).
  final bool Function(String trackId) isKept;
  final bool Function() isEnabled;
  final void Function(String message)? onMessage;

  /// Called after cached suggestions left the library.
  final void Function()? onLibraryChanged;

  late final StreamSubscription<PlaybackChange> _subscription;
  bool _closed = false;

  /// Tracks autoplay downloaded and may remove, oldest first.
  List<String> _cachedTrackIds = [];

  /// Song keys ([sourceKey]) autoplay picked, oldest first.
  List<String> _rememberedSongKeys = [];

  /// Tracks autoplay queued in this session, for the queue's labels.
  final Set<String> _queuedSuggestionIds = {};

  /// Suggestions that became ready after the listener moved on, kept for the
  /// next end of the queue.
  final List<String> _readyTrackIds = [];

  /// Songs being fetched or downloaded right now.
  final Set<String> _songKeysInFlight = {};

  /// Downloads autoplay waits for, by task.
  final Map<String, Completer<DownloadRecord>> _downloadsByTask = {};

  /// Suggestions per seed URL, in the order given, used up as they're picked.
  final LinkedHashMap<String, List<SearchResult>> _suggestionsBySeed =
      LinkedHashMap();

  /// The end of the queue last prepared for, so each gets one attempt.
  _QueueEnd? _preparedEnd;
  int _lastQueueLength = 0;
  bool _reordering = false;
  bool _evicting = false;
  bool _reportedTrouble = false;

  /// Whether autoplay put [trackId] in the queue, or keeps it as a cache.
  bool isSuggestion(String trackId) =>
      _queuedSuggestionIds.contains(trackId) ||
      _cachedTrackIds.contains(trackId);

  /// Whether autoplay is waiting for the download [recordId].
  bool ownsDownload(String recordId) => _downloadsByTask.containsKey(recordId);

  /// Tracks kept only as autoplay's cache, oldest first.
  List<String> get cachedTrackIds => List.unmodifiable(_cachedTrackIds);

  /// Follows a download autoplay started to its end.
  void downloadChanged(DownloadRecord record) {
    if (!record.status.isFinished) return;
    _downloadsByTask.remove(record.id)?.complete(record);
  }

  /// The setting changed: turning autoplay off empties its cache, turning
  /// it on prepares for the end of the queue at once.
  void settingsChanged() {
    if (_closed) return;
    if (!isEnabled()) _readyTrackIds.clear();
    _preparedEnd = null;
    _evaluate();
    unawaited(evictOverflow());
  }

  void close() {
    _closed = true;
    unawaited(_subscription.cancel());
    for (final waiting in _downloadsByTask.values) {
      if (!waiting.isCompleted) waiting.completeError(StateError("Closed"));
    }
    _downloadsByTask.clear();
  }

  // -- deciding when -------------------------------------------------------

  void _playbackChanged(PlaybackChange change) {
    if (_closed || change == PlaybackChange.progress) return;
    if (change == PlaybackChange.volume) return;
    final length = playback.queue.items.length;
    final grew = length > _lastQueueLength;
    _lastQueueLength = length;
    // Playback is still announcing this change; edit the queue after it.
    if (change == PlaybackChange.queue && grew) {
      scheduleMicrotask(_keepSuggestionsLast);
    }
    _evaluate();
  }

  /// Starts preparing when the playing row is the last one.
  void _evaluate() {
    if (_closed || !isEnabled()) return;
    final end = _currentEnd();
    if (end == null) return;
    if (!playback.playing && !playback.endOfQueueReached) return;
    if (end == _preparedEnd) return;
    _preparedEnd = end;
    unawaited(_prepare(end));
  }

  /// The playing row while it is the last and the queue does not repeat.
  _QueueEnd? _currentEnd() {
    final queue = playback.queue;
    if (queue.repeat != RepeatMode.off) return null;
    final row = queue.currentIndex;
    if (row < 0 || row != queue.items.length - 1) return null;
    return _QueueEnd(queue.items[row], row);
  }

  bool _stillAt(_QueueEnd end) =>
      !_closed && isEnabled() && _currentEnd() == end;

  /// Songs added to the queue go before a suggestion that has not played:
  /// the listener's own choices come first, as with a streaming service.
  void _keepSuggestionsLast() {
    if (_closed || _reordering) return;
    _reordering = true;
    try {
      final queue = playback.queue;
      var row = queue.items.length - 2;
      // From the end, so a moved row never moves past one still to check.
      while (row > queue.currentIndex) {
        final trackId = queue.items[row];
        final followedByOwnChoice = queue.items
            .skip(row + 1)
            .any((later) => !_queuedSuggestionIds.contains(later));
        if (_queuedSuggestionIds.contains(trackId) && followedByOwnChoice) {
          playback.reorderQueue(row, queue.items.length);
        }
        row--;
      }
    } finally {
      _reordering = false;
    }
  }

  // -- preparing the next song ---------------------------------------------

  Future<void> _prepare(_QueueEnd end) async {
    for (var attempt = 0; attempt < attemptsPerQueueEnd; attempt++) {
      if (!_stillAt(end)) return;
      final _Pick? pick;
      try {
        pick = await _nextPick(end);
      } on Object catch (error) {
        _reportTrouble(
          "Autoplay couldn't load suggestions: ${failureMessage(error)}",
        );
        return;
      }
      if (pick == null) {
        // A queue of local files has nothing to suggest from: just stop.
        if (_stillAt(end) && _seedSources(end).isNotEmpty) {
          _reportTrouble("Autoplay found no new songs to play next.");
        }
        return;
      }
      _songKeysInFlight.add(pick.songKey);
      try {
        final trackId = await _trackFor(pick);
        if (trackId == null) continue;
        _reportedTrouble = false;
        _deliver(end, trackId, pick.songKey);
        return;
      } finally {
        _songKeysInFlight.remove(pick.songKey);
      }
    }
    if (_stillAt(end)) {
      _reportTrouble("Autoplay couldn't download a suggested song.");
    }
  }

  /// A library track for [pick], downloading it when the library lacks it;
  /// null when that failed.
  Future<String?> _trackFor(_Pick pick) async {
    if (pick.readyTrackId case final ready?) return ready;
    final result = pick.result!;
    final existing = await findAvailableTrack(result.url);
    if (existing != null) return existing.id;
    final DownloadRequest request;
    try {
      request = await requestDownload(result);
    } on Object catch (error) {
      debugPrint("Autoplay could not start a download: $error");
      return null;
    }
    if (request.track case final track?) return track.id;
    final task = request.task!;
    final waiting = Completer<DownloadRecord>();
    _downloadsByTask[task] = waiting;
    final DownloadRecord record;
    try {
      record = await waiting.future;
    } on Object {
      return null;
    }
    if (record.status != DownloadStatus.completed) return null;
    final trackId = record.trackIds.where(manager.hasTrack).firstOrNull;
    // Only a download autoplay started is its own to remove later; one the
    // listener had started already is theirs.
    if (trackId != null && request.started) _cache(trackId);
    return trackId;
  }

  /// Queues [trackId] after the last row, or keeps it for the next end of
  /// the queue when the listener has moved on.
  void _deliver(_QueueEnd end, String trackId, String songKey) {
    if (!_stillAt(end)) {
      if (isEnabled() && !_readyTrackIds.contains(trackId)) {
        _readyTrackIds.add(trackId);
      }
      unawaited(evictOverflow());
      return;
    }
    // Rows added to a finished queue wait for Next (see PlaybackController).
    final finished = playback.endOfQueueReached;
    _queuedSuggestionIds.add(trackId);
    if (playback.addLastMany([trackId]) == 0) {
      _queuedSuggestionIds.remove(trackId);
      return;
    }
    _remember(songKey);
    if (finished) playback.next();
    unawaited(evictOverflow());
  }

  /// The next song to queue: one made ready earlier, else the first new
  /// suggestion for the playing track, then for the rows before it.
  Future<_Pick?> _nextPick(_QueueEnd end) async {
    final avoided = _avoidedSongKeys();
    while (_readyTrackIds.isNotEmpty) {
      final trackId = _readyTrackIds.removeAt(0);
      if (!manager.hasTrack(trackId)) continue;
      final key = _songKeyOf(trackId);
      if (key.isEmpty || avoided.contains(key)) continue;
      return _Pick(songKey: key, readyTrackId: trackId);
    }
    Object? failure;
    for (final seed in _seedSources(end)) {
      final List<SearchResult> suggestions;
      try {
        suggestions = await _suggestionsFor(seed);
      } on Object catch (error) {
        failure ??= error;
        continue;
      }
      if (!_stillAt(end)) return null;
      // The history may have grown while the suggestions loaded.
      final latest = _avoidedSongKeys();
      while (suggestions.isNotEmpty) {
        final result = suggestions.removeAt(0);
        final key = sourceKey(result.url);
        if (key.isEmpty || latest.contains(key)) continue;
        return _Pick(songKey: key, result: result);
      }
    }
    if (failure != null) throw failure;
    return null;
  }

  Future<List<SearchResult>> _suggestionsFor(String seed) async {
    final known = _suggestionsBySeed.remove(seed);
    if (known != null && known.isNotEmpty) {
      _suggestionsBySeed[seed] = known;
      return known;
    }
    final fetched = List.of(
      await fetchSuggestions(seed, limit: suggestionsPerSeed),
    );
    _suggestionsBySeed[seed] = fetched;
    while (_suggestionsBySeed.length > cachedSeedLimit) {
      _suggestionsBySeed.remove(_suggestionsBySeed.keys.first);
    }
    return fetched;
  }

  /// The sources of the playing track and the rows just before it, newest
  /// first, then of recent plays when the queue has none (local files have
  /// no source to suggest from).
  List<String> _seedSources(_QueueEnd end) {
    final queue = playback.queue;
    final candidates = [
      for (var row = end.row; row >= 0; row--)
        if (row < queue.items.length) queue.items[row],
    ].take(seedTracksConsidered + 1);
    final seeds = <String>[];
    for (final trackId in [...candidates, ...store.recentTrackIds()]) {
      if (!manager.hasTrack(trackId)) continue;
      final source = manager.getTrack(trackId).source;
      if (isYoutubeUrl(source) && !seeds.contains(source)) seeds.add(source);
      if (seeds.length > seedTracksConsidered) break;
    }
    return seeds;
  }

  /// Songs not to pick now: autoplay's own recent picks, what is queued,
  /// what was played lately, and what is being fetched.
  Set<String> _avoidedSongKeys() {
    final history = store.get("playback_history");
    final recentPlays = [
      if (history is List)
        for (final item in history.take(recentPlaysAvoided))
          if (item is String) item,
    ];
    return {
      ..._rememberedSongKeys,
      ..._songKeysInFlight,
      for (final trackId in {...playback.queue.items, ...recentPlays})
        _songKeyOf(trackId),
    }..remove("");
  }

  String _songKeyOf(String trackId) => manager.hasTrack(trackId)
      ? sourceKey(manager.getTrack(trackId).source)
      : "";

  void _reportTrouble(String message) {
    // Once until autoplay works again, so a lost connection says so once.
    if (_reportedTrouble) return;
    _reportedTrouble = true;
    onMessage?.call(message);
  }

  // -- storage -------------------------------------------------------------

  /// Removes the oldest cached suggestions beyond [cachedSuggestionLimit]
  /// (all of them with autoplay off), keeping the playing and upcoming ones.
  /// Saved ones leave the cache and stay. Returns how many were removed.
  Future<int> evictOverflow() async {
    if (_closed || _evicting) return 0;
    _evicting = true;
    var removed = 0;
    try {
      final before = List.of(_cachedTrackIds);
      _cachedTrackIds = [
        for (final trackId in _cachedTrackIds)
          if (manager.hasTrack(trackId) && !isKept(trackId)) trackId,
      ];
      final limit = isEnabled() ? cachedSuggestionLimit : 0;
      final queue = playback.queue;
      final protected = {
        if (queue.currentIndex >= 0) ...queue.items.skip(queue.currentIndex),
      };
      var overflow = _cachedTrackIds.length - limit;
      for (final trackId in List.of(_cachedTrackIds)) {
        if (overflow <= 0 || _closed) break;
        if (protected.contains(trackId)) continue;
        // Its rows are all behind the playing one; they go first, so the
        // queue never names a track that is gone.
        playback.removeTrack(trackId);
        try {
          await deleteTrack(trackId);
        } on Object catch (error) {
          debugPrint("Autoplay could not remove a cached song: $error");
          continue;
        }
        _cachedTrackIds.remove(trackId);
        _readyTrackIds.remove(trackId);
        _queuedSuggestionIds.remove(trackId);
        overflow--;
        removed++;
      }
      if (!listEquals(before, _cachedTrackIds)) _save();
    } finally {
      _evicting = false;
    }
    if (removed > 0) onLibraryChanged?.call();
    return removed;
  }

  void _cache(String trackId) {
    if (_cachedTrackIds.contains(trackId)) return;
    _cachedTrackIds = [..._cachedTrackIds, trackId];
    _save();
  }

  void _remember(String songKey) {
    final remembered = [
      ..._rememberedSongKeys.where((key) => key != songKey),
      songKey,
    ];
    final excess = remembered.length - rememberedSuggestionLimit;
    _rememberedSongKeys = excess > 0 ? remembered.sublist(excess) : remembered;
    _save();
  }

  void _restore() {
    final saved = store.get(_stateKey);
    if (saved is! Map) return;
    List<String> strings(Object? value) => [
      if (value is List)
        for (final item in value)
          if (item is String && item.isNotEmpty) item,
    ];
    _cachedTrackIds = strings(saved["cached_track_ids"]);
    _rememberedSongKeys = strings(saved["remembered_songs"]);
  }

  /// Saves the cache and history. If the write fails they still apply for
  /// this session; a cached song not saved stays in the library afterwards
  /// like any other download, which loses nothing.
  void _save() {
    try {
      store.set(_stateKey, {
        "cached_track_ids": _cachedTrackIds,
        "remembered_songs": _rememberedSongKeys,
      });
    } on Object catch (error) {
      debugPrint("Autoplay state was not saved: $error");
    }
  }
}

/// The last row of the queue while it plays.
@immutable
class _QueueEnd {
  const _QueueEnd(this.trackId, this.row);

  final String trackId;
  final int row;

  @override
  bool operator ==(Object other) =>
      other is _QueueEnd && other.trackId == trackId && other.row == row;

  @override
  int get hashCode => Object.hash(trackId, row);
}

/// A song chosen to follow: a library track made ready earlier, or a
/// suggestion still to find in the library or download.
class _Pick {
  const _Pick({required this.songKey, this.readyTrackId, this.result});

  final String songKey;
  final String? readyTrackId;
  final SearchResult? result;
}
