/// Smart playlists: playlists that fill themselves from rules.
///
/// A smart playlist stores only its name and [SmartPlaylistRules], in the
/// application store's `smart_playlists` row. Its tracks are worked out every
/// time it is read, from the library, the tracks' details (favorites, play
/// counts, last played), and recent listens, so it is always current and never
/// needs saving or updating. Like Favorites, it is listed beside the user's
/// playlists but is not stored as one, so the library schema does not change.
///
/// Rules that count recent plays read the `listens` table. That is a query, so
/// [SmartPlaylists] runs it in a background isolate on a read-only connection
/// (as statistics do) and keeps the counts in memory; reading a smart playlist
/// never touches the database on the UI isolate.
library;

import "dart:async";
import "dart:isolate";
import "dart:math" show max, min;

import "package:flutter/foundation.dart";
import "package:sqlite3/sqlite3.dart";
import "package:uuid/uuid.dart";

import "../core/library/manager.dart";
import "../core/library/models.dart";
import "models.dart";
import "store.dart";

/// The prefix of every smart playlist's ID, which keeps them apart from the
/// library's playlist UUIDs and from Favorites.
const smartPlaylistIdPrefix = "smart:";

/// Whether [playlistId] names a smart playlist.
bool isSmartPlaylistId(String playlistId) =>
    playlistId.startsWith(smartPlaylistIdPrefix);

/// Which tracks a smart playlist chooses from.
enum SmartPlaylistTrackPool {
  library("library", "Whole library"),
  favorites("favorites", "Favorites");

  const SmartPlaylistTrackPool(this.storedName, this.label);

  final String storedName;
  final String label;

  static SmartPlaylistTrackPool fromStoredName(Object? value) => values
      .firstWhere((pool) => pool.storedName == value, orElse: () => library);
}

/// The order of a smart playlist's tracks.
enum SmartPlaylistOrder {
  mostPlayed("most_played", "Most played"),
  recentlyPlayed("recently_played", "Recently played"),
  leastRecentlyPlayed("least_recently_played", "Longest since played"),
  recentlyAdded("recently_added", "Recently added");

  const SmartPlaylistOrder(this.storedName, this.label);

  final String storedName;
  final String label;

  static SmartPlaylistOrder fromStoredName(Object? value) => values.firstWhere(
    (order) => order.storedName == value,
    orElse: () => mostPlayed,
  );
}

/// What decides a smart playlist's tracks and their order.
@immutable
class SmartPlaylistRules {
  const SmartPlaylistRules({
    this.trackPool = SmartPlaylistTrackPool.library,
    this.playedWithinDays = 0,
    this.notPlayedForDays = 0,
    this.minimumPlays = 0,
    this.artistContains = "",
    this.order = SmartPlaylistOrder.mostPlayed,
    this.trackLimit = defaultTrackLimit,
  });

  /// How many tracks a new smart playlist holds at most.
  static const defaultTrackLimit = 50;

  /// The longest look back a rule may take, about ten years.
  static const maxDays = 3650;

  /// The most tracks a limit may name; 0 means no limit.
  static const maxTrackLimit = 10000;

  final SmartPlaylistTrackPool trackPool;

  /// With a value above 0, only tracks that counted as a listen in this many
  /// calendar days (today included), and plays are counted over those days.
  /// With 0, plays are the track's play count over all time.
  final int playedWithinDays;

  /// With a value above 0, only tracks not played for this many days,
  /// including tracks never played.
  final int notPlayedForDays;

  /// Only tracks with at least this many plays (counted as
  /// [playedWithinDays] says).
  final int minimumPlays;

  /// Only tracks whose artist contains this text, ignoring case; empty for
  /// every artist.
  final String artistContains;

  final SmartPlaylistOrder order;

  /// The most tracks the playlist holds; 0 for no limit.
  final int trackLimit;

  /// Whether the rules read recent listens, which are loaded in the
  /// background.
  bool get countsRecentPlays => playedWithinDays > 0;

  /// A rule that keeps only recently played tracks and one that keeps only
  /// tracks not played lately leave nothing between them.
  bool get contradictory =>
      playedWithinDays > 0 &&
      notPlayedForDays > 0 &&
      notPlayedForDays >= playedWithinDays;

  SmartPlaylistRules copyWith({
    SmartPlaylistTrackPool? trackPool,
    int? playedWithinDays,
    int? notPlayedForDays,
    int? minimumPlays,
    String? artistContains,
    SmartPlaylistOrder? order,
    int? trackLimit,
  }) => SmartPlaylistRules(
    trackPool: trackPool ?? this.trackPool,
    playedWithinDays: playedWithinDays ?? this.playedWithinDays,
    notPlayedForDays: notPlayedForDays ?? this.notPlayedForDays,
    minimumPlays: minimumPlays ?? this.minimumPlays,
    artistContains: artistContains ?? this.artistContains,
    order: order ?? this.order,
    trackLimit: trackLimit ?? this.trackLimit,
  );

  /// Reads rules written by any release, falling back to defaults for
  /// anything missing or out of range.
  factory SmartPlaylistRules.fromJson(Map<String, Object?> json) =>
      SmartPlaylistRules(
        trackPool: SmartPlaylistTrackPool.fromStoredName(json["pool"]),
        playedWithinDays: _boundedCount(json["played_within_days"], maxDays),
        notPlayedForDays: _boundedCount(json["not_played_for_days"], maxDays),
        minimumPlays: _boundedCount(json["minimum_plays"], 1000000),
        artistContains: json["artist_contains"] is String
            ? (json["artist_contains"] as String).trim()
            : "",
        order: SmartPlaylistOrder.fromStoredName(json["order"]),
        trackLimit: json.containsKey("track_limit")
            ? _boundedCount(json["track_limit"], maxTrackLimit)
            : defaultTrackLimit,
      );

  Map<String, Object?> toJson() => {
    "pool": trackPool.storedName,
    "played_within_days": playedWithinDays,
    "not_played_for_days": notPlayedForDays,
    "minimum_plays": minimumPlays,
    "artist_contains": artistContains,
    "order": order.storedName,
    "track_limit": trackLimit,
  };

  /// The rules in a short sentence, for the playlist's header.
  String describe() {
    final conditions = <String>[
      if (trackPool == SmartPlaylistTrackPool.favorites) "favorites",
      if (playedWithinDays > 0) "played in the last ${_days(playedWithinDays)}",
      if (notPlayedForDays > 0) "not played for ${_days(notPlayedForDays)}",
      if (minimumPlays > 0)
        "at least $minimumPlays ${minimumPlays == 1 ? "play" : "plays"}",
      if (artistContains.isNotEmpty) "artist contains “$artistContains”",
    ];
    final limit = trackLimit > 0 ? "Up to $trackLimit tracks" : "All tracks";
    final filter = conditions.isEmpty ? "" : ": ${conditions.join(", ")}";
    return "$limit$filter, ${order.label.toLowerCase()} first";
  }

  static String _days(int days) => days == 1 ? "1 day" : "$days days";

  @override
  bool operator ==(Object other) =>
      other is SmartPlaylistRules &&
      other.trackPool == trackPool &&
      other.playedWithinDays == playedWithinDays &&
      other.notPlayedForDays == notPlayedForDays &&
      other.minimumPlays == minimumPlays &&
      other.artistContains == artistContains &&
      other.order == order &&
      other.trackLimit == trackLimit;

  @override
  int get hashCode => Object.hash(
    trackPool,
    playedWithinDays,
    notPlayedForDays,
    minimumPlays,
    artistContains,
    order,
    trackLimit,
  );
}

int _boundedCount(Object? value, int upperBound) =>
    value is num && value >= 0 ? min(value.toInt(), upperBound) : 0;

/// A saved smart playlist: its name and rules.
@immutable
class SmartPlaylist {
  const SmartPlaylist({
    required this.id,
    required this.name,
    required this.rules,
  });

  final String id;
  final String name;
  final SmartPlaylistRules rules;

  /// Null for an entry that names no smart playlist.
  static SmartPlaylist? fromJson(Map<String, Object?> json) {
    final id = json["id"];
    final name = json["name"];
    if (id is! String || !isSmartPlaylistId(id) || name is! String) {
      return null;
    }
    final rules = json["rules"];
    return SmartPlaylist(
      id: id,
      name: name,
      rules: SmartPlaylistRules.fromJson(
        rules is Map ? rules.cast<String, Object?>() : const {},
      ),
    );
  }

  Map<String, Object?> toJson() => {
    "id": id,
    "name": name,
    "rules": rules.toJson(),
  };
}

/// A starting point offered when making a smart playlist.
typedef SmartPlaylistTemplate = ({String name, SmartPlaylistRules rules});

/// Ready-made rules for the common cases; each can be changed afterwards.
const smartPlaylistTemplates = <SmartPlaylistTemplate>[
  (
    name: "Most played this month",
    rules: SmartPlaylistRules(playedWithinDays: 30),
  ),
  (
    name: "On repeat this week",
    rules: SmartPlaylistRules(
      playedWithinDays: 7,
      minimumPlays: 3,
      trackLimit: 25,
    ),
  ),
  (
    name: "Favorites not heard lately",
    rules: SmartPlaylistRules(
      trackPool: SmartPlaylistTrackPool.favorites,
      notPlayedForDays: 30,
      order: SmartPlaylistOrder.leastRecentlyPlayed,
    ),
  ),
  (
    name: "Recently added",
    rules: SmartPlaylistRules(order: SmartPlaylistOrder.recentlyAdded),
  ),
  (
    name: "All-time most played",
    rules: SmartPlaylistRules(minimumPlays: 1, trackLimit: 100),
  ),
];

/// What a rule reads about one library track.
@immutable
class SmartPlaylistCandidate {
  const SmartPlaylistCandidate({
    required this.trackId,
    required this.addedAtSeconds,
    this.artist = "",
    this.favorite = false,
    this.allTimePlayCount = 0,
    this.lastPlayedSeconds = 0,
  });

  final String trackId;
  final double addedAtSeconds;
  final String artist;
  final bool favorite;
  final int allTimePlayCount;

  /// Seconds since the Unix epoch; 0 for a track never played.
  final double lastPlayedSeconds;
}

/// The IDs of the tracks [rules] choose from [candidates], in order.
///
/// [recentPlayCounts] holds each track's listens over the rules'
/// [SmartPlaylistRules.playedWithinDays]; it is read only when that is set.
/// Ties keep a stable order: later in play time, then newer in the library.
List<String> chooseSmartPlaylistTracks(
  SmartPlaylistRules rules,
  Iterable<SmartPlaylistCandidate> candidates, {
  required DateTime now,
  Map<String, int> recentPlayCounts = const {},
}) {
  if (rules.contradictory) return const [];
  final nowSeconds = now.millisecondsSinceEpoch / 1000;
  final notPlayedSinceSeconds =
      nowSeconds - rules.notPlayedForDays * Duration.secondsPerDay;
  final artistNeedle = rules.artistContains.trim().toLowerCase();
  int playsOf(SmartPlaylistCandidate candidate) => rules.countsRecentPlays
      ? recentPlayCounts[candidate.trackId] ?? 0
      : candidate.allTimePlayCount;

  final chosen = [
    for (final candidate in candidates)
      if ((rules.trackPool != SmartPlaylistTrackPool.favorites ||
              candidate.favorite) &&
          (!rules.countsRecentPlays || playsOf(candidate) > 0) &&
          playsOf(candidate) >= rules.minimumPlays &&
          (rules.notPlayedForDays <= 0 ||
              candidate.lastPlayedSeconds <= 0 ||
              candidate.lastPlayedSeconds < notPlayedSinceSeconds) &&
          (artistNeedle.isEmpty ||
              candidate.artist.toLowerCase().contains(artistNeedle)))
        candidate,
  ];

  int newerFirst(SmartPlaylistCandidate a, SmartPlaylistCandidate b) =>
      b.addedAtSeconds.compareTo(a.addedAtSeconds);
  int laterPlayedFirst(SmartPlaylistCandidate a, SmartPlaylistCandidate b) {
    final played = b.lastPlayedSeconds.compareTo(a.lastPlayedSeconds);
    return played != 0 ? played : newerFirst(a, b);
  }

  final int Function(SmartPlaylistCandidate, SmartPlaylistCandidate) compare =
      switch (rules.order) {
        SmartPlaylistOrder.mostPlayed => (a, b) {
          final plays = playsOf(b).compareTo(playsOf(a));
          return plays != 0 ? plays : laterPlayedFirst(a, b);
        },
        SmartPlaylistOrder.recentlyPlayed => laterPlayedFirst,
        // Never played counts as longest ago.
        SmartPlaylistOrder.leastRecentlyPlayed => (a, b) {
          final played = a.lastPlayedSeconds.compareTo(b.lastPlayedSeconds);
          return played != 0 ? played : newerFirst(a, b);
        },
        SmartPlaylistOrder.recentlyAdded => newerFirst,
      };
  mergeSort(chosen, compare: compare);
  final limited = rules.trackLimit > 0 && chosen.length > rules.trackLimit
      ? chosen.sublist(0, rules.trackLimit)
      : chosen;
  return [for (final candidate in limited) candidate.trackId];
}

/// Each track's listens on the calendar days from [firstDay] on.
Map<String, int> readRecentPlayCounts(Database db, int firstDay) => {
  for (final row in db.select(
    "SELECT track_id, count(*) AS plays FROM listens WHERE day >= ? "
    "GROUP BY track_id",
    [firstDay],
  ))
    row["track_id"] as String: row["plays"] as int,
};

/// Reads [readRecentPlayCounts] for the last [days] calendar days (today
/// included) from the database at [path], in a background isolate on a
/// read-only connection of its own.
Future<Map<String, int>> loadRecentPlayCounts(
  String path,
  int days, {
  DateTime? now,
}) {
  final firstDay = localDay(now ?? DateTime.now()) - (max(days, 1) - 1);
  return Isolate.run(() {
    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      db.execute("PRAGMA busy_timeout=5000");
      return readRecentPlayCounts(db, firstDay);
    } finally {
      db.close();
    }
  });
}

/// The user's smart playlists: their rules, kept in [ApplicationStore], and
/// their tracks, chosen whenever they are read.
///
/// Recent play counts are loaded in the background for every look-back the
/// playlists use, and loaded again by [refreshRecentPlays] (after a listen
/// counts, or when the playlists are shown). Listeners hear when they change.
class SmartPlaylists extends ChangeNotifier {
  SmartPlaylists(
    this._store,
    this._manager, {
    Future<Map<String, int>> Function(int days)? loadRecentPlays,
    DateTime Function()? clock,
  }) : _loadRecentPlays =
           loadRecentPlays ??
           ((days) => loadRecentPlayCounts(_store.path, days)),
       _clock = clock ?? DateTime.now;

  /// The application store row that holds the smart playlists.
  static const storeKey = "smart_playlists";

  final ApplicationStore _store;
  final MusicManager _manager;
  final Future<Map<String, int>> Function(int days) _loadRecentPlays;
  final DateTime Function() _clock;

  /// Look-back in days → each track's listens over it.
  final Map<int, Map<String, int>> _recentPlaysByLookBack = {};
  Future<void>? _refreshing;
  bool _refreshAgain = false;
  bool _disposed = false;

  /// Every smart playlist, in the order they were made.
  List<SmartPlaylist> list() => [
    if (_store.get(storeKey) case final List<Object?> entries)
      for (final entry in entries)
        if (entry is Map)
          ?SmartPlaylist.fromJson(entry.cast<String, Object?>()),
  ];

  SmartPlaylist? find(String playlistId) {
    for (final playlist in list()) {
      if (playlist.id == playlistId) return playlist;
    }
    return null;
  }

  bool exists(String playlistId) => find(playlistId) != null;

  /// Saves a new smart playlist and returns its ID.
  String create(String name, SmartPlaylistRules rules) {
    final playlist = SmartPlaylist(
      id: "$smartPlaylistIdPrefix${const Uuid().v4()}",
      name: _requireName(name),
      rules: rules,
    );
    _save([...list(), playlist]);
    _afterRulesChanged();
    return playlist.id;
  }

  /// Replaces the name and rules of [playlistId].
  void update(
    String playlistId, {
    required String name,
    required SmartPlaylistRules rules,
  }) {
    final playlists = list();
    final index = playlists.indexWhere((item) => item.id == playlistId);
    if (index < 0) throw StateError("That smart playlist no longer exists.");
    playlists[index] = SmartPlaylist(
      id: playlistId,
      name: _requireName(name),
      rules: rules,
    );
    _save(playlists);
    _afterRulesChanged();
  }

  void delete(String playlistId) {
    final playlists = list();
    final remaining = [
      for (final playlist in playlists)
        if (playlist.id != playlistId) playlist,
    ];
    if (remaining.length == playlists.length) return;
    _save(remaining);
    notifyListeners();
  }

  /// The library tracks [playlistId] holds now, in order; empty for a smart
  /// playlist that no longer exists.
  List<Track> tracks(String playlistId) {
    final playlist = find(playlistId);
    if (playlist == null) return const [];
    // In the playlist's own order, which tracksByIds would not keep.
    return [
      for (final trackId in _choose(playlist.rules))
        if (_manager.hasTrack(trackId)) _manager.getTrack(trackId),
    ];
  }

  /// [playlistId] as a playlist of the tracks it holds now.
  Playlist playlist(String playlistId) {
    final smartPlaylist = find(playlistId);
    if (smartPlaylist == null) {
      throw StateError("That smart playlist no longer exists.");
    }
    return Playlist(
      id: smartPlaylist.id,
      name: smartPlaylist.name,
      trackIds: _choose(smartPlaylist.rules),
    );
  }

  /// Every smart playlist as a playlist of the tracks it holds now.
  List<Playlist> playlists() => [
    for (final smartPlaylist in list())
      Playlist(
        id: smartPlaylist.id,
        name: smartPlaylist.name,
        trackIds: _choose(smartPlaylist.rules),
      ),
  ];

  /// Whether the recent play counts some playlist needs are still loading.
  bool get loadingRecentPlays => _refreshing != null;

  /// Loads recent play counts again for every look-back in use. Calls made
  /// while a load runs share it, followed by one more load.
  Future<void> refreshRecentPlays() {
    final running = _refreshing;
    if (running != null) {
      _refreshAgain = true;
      return running;
    }
    final refresh = _refresh();
    _refreshing = refresh;
    return refresh;
  }

  Future<void> _refresh() async {
    try {
      do {
        _refreshAgain = false;
        final lookBacks = {
          for (final playlist in list())
            if (playlist.rules.countsRecentPlays)
              playlist.rules.playedWithinDays,
        };
        final loaded = <int, Map<String, int>>{};
        for (final days in lookBacks) {
          try {
            loaded[days] = await _loadRecentPlays(days);
          } on Object catch (error) {
            // The playlist shows what it had; the next refresh tries again.
            debugPrint("Could not read recent plays: $error");
            final previous = _recentPlaysByLookBack[days];
            if (previous != null) loaded[days] = previous;
          }
        }
        _recentPlaysByLookBack
          ..clear()
          ..addAll(loaded);
      } while (_refreshAgain && !_disposed);
    } finally {
      _refreshing = null;
    }
    if (!_disposed) notifyListeners();
  }

  void _afterRulesChanged() {
    notifyListeners();
    unawaited(refreshRecentPlays());
  }

  List<String> _choose(SmartPlaylistRules rules) {
    final favorites = _store.favoriteTrackIds();
    final candidates = [
      for (final track in _manager.listTracks())
        _candidate(track, favorites.contains(track.id)),
    ];
    return chooseSmartPlaylistTracks(
      rules,
      candidates,
      now: _clock(),
      recentPlayCounts:
          _recentPlaysByLookBack[rules.playedWithinDays] ?? const {},
    );
  }

  SmartPlaylistCandidate _candidate(Track track, bool favorite) {
    if (!_store.hasTrackDetails(track.id)) {
      return SmartPlaylistCandidate(
        trackId: track.id,
        addedAtSeconds: track.addedAt,
      );
    }
    final details = _store.trackDetails(track.id);
    return SmartPlaylistCandidate(
      trackId: track.id,
      addedAtSeconds: track.addedAt,
      artist: details.uploader,
      favorite: favorite,
      allTimePlayCount: details.playCount,
      lastPlayedSeconds: details.lastPlayed,
    );
  }

  void _save(List<SmartPlaylist> playlists) => _store.set(storeKey, [
    for (final playlist in playlists) playlist.toJson(),
  ]);

  static String _requireName(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw const FormatException("Name the playlist.");
    return trimmed;
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
