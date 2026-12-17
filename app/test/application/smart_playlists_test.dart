import "../support/temp.dart";
import "dart:io";

import "package:flutter_test/flutter_test.dart";
import "package:melody/application/models.dart";
import "package:melody/application/smart_playlists.dart";
import "package:melody/application/store.dart";
import "package:melody/core/library/manager.dart";
import "package:path/path.dart" as p;
import "package:sqlite3/sqlite3.dart";

final _now = DateTime(2026, 12, 17, 12);
final _nowSeconds = _now.millisecondsSinceEpoch / 1000;

double _daysAgo(num days) => _nowSeconds - days * Duration.secondsPerDay;

SmartPlaylistCandidate _candidate(
  String trackId, {
  num addedDaysAgo = 100,
  String artist = "",
  bool favorite = false,
  int allTimePlayCount = 0,
  num? lastPlayedDaysAgo,
}) => SmartPlaylistCandidate(
  trackId: trackId,
  addedAtSeconds: _daysAgo(addedDaysAgo),
  artist: artist,
  favorite: favorite,
  allTimePlayCount: allTimePlayCount,
  lastPlayedSeconds: lastPlayedDaysAgo == null
      ? 0
      : _daysAgo(lastPlayedDaysAgo),
);

List<String> _choose(
  SmartPlaylistRules rules,
  List<SmartPlaylistCandidate> candidates, {
  Map<String, int> recentPlayCounts = const {},
}) => chooseSmartPlaylistTracks(
  rules,
  candidates,
  now: _now,
  recentPlayCounts: recentPlayCounts,
);

void main() {
  group("chooseSmartPlaylistTracks", () {
    test("most played over recent days counts only those listens", () {
      final candidates = [
        _candidate("old-favorite", allTimePlayCount: 500),
        _candidate("this-month", allTimePlayCount: 4, lastPlayedDaysAgo: 1),
        _candidate("also-this-month", allTimePlayCount: 9),
      ];
      final chosen = _choose(
        const SmartPlaylistRules(playedWithinDays: 30),
        candidates,
        recentPlayCounts: {"this-month": 4, "also-this-month": 2},
      );
      // A track with no recent listens is left out, however often it played.
      expect(chosen, ["this-month", "also-this-month"]);
    });

    test("most played over all time uses the play count", () {
      final chosen = _choose(const SmartPlaylistRules(minimumPlays: 1), [
        _candidate("never"),
        _candidate("some", allTimePlayCount: 3),
        _candidate("most", allTimePlayCount: 12),
      ]);
      expect(chosen, ["most", "some"]);
    });

    test("favorites not heard lately, never played first", () {
      final rules = smartPlaylistTemplates
          .firstWhere((t) => t.name == "Favorites not heard lately")
          .rules;
      final chosen = _choose(rules, [
        _candidate("recent", favorite: true, lastPlayedDaysAgo: 2),
        _candidate("a-while", favorite: true, lastPlayedDaysAgo: 45),
        _candidate("ages", favorite: true, lastPlayedDaysAgo: 400),
        _candidate("never", favorite: true),
        _candidate("not-favorite", lastPlayedDaysAgo: 400),
      ]);
      expect(chosen, ["never", "ages", "a-while"]);
    });

    test("recently added, newest first, up to the limit", () {
      final chosen = _choose(
        const SmartPlaylistRules(
          order: SmartPlaylistOrder.recentlyAdded,
          trackLimit: 2,
        ),
        [
          _candidate("oldest", addedDaysAgo: 30),
          _candidate("newest", addedDaysAgo: 1),
          _candidate("middle", addedDaysAgo: 10),
        ],
      );
      expect(chosen, ["newest", "middle"]);
    });

    test("no limit keeps every matching track", () {
      final candidates = [
        for (var index = 0; index < 120; index++)
          _candidate("track-$index", addedDaysAgo: index),
      ];
      final chosen = _choose(
        const SmartPlaylistRules(
          order: SmartPlaylistOrder.recentlyAdded,
          trackLimit: 0,
        ),
        candidates,
      );
      expect(chosen, hasLength(120));
    });

    test("recently played puts the latest play first", () {
      final chosen = _choose(
        const SmartPlaylistRules(order: SmartPlaylistOrder.recentlyPlayed),
        [
          _candidate("yesterday", lastPlayedDaysAgo: 1),
          _candidate("never"),
          _candidate("an-hour-ago", lastPlayedDaysAgo: 0.04),
        ],
      );
      expect(chosen, ["an-hour-ago", "yesterday", "never"]);
    });

    test("the artist filter ignores case", () {
      final chosen = _choose(
        const SmartPlaylistRules(
          artistContains: "beat",
          order: SmartPlaylistOrder.recentlyAdded,
        ),
        [
          _candidate("match", artist: "The Beatles"),
          _candidate("other", artist: "Queen"),
        ],
      );
      expect(chosen, ["match"]);
    });

    test("ties keep a stable order: latest played, then newest", () {
      final chosen = _choose(const SmartPlaylistRules(), [
        _candidate("older", allTimePlayCount: 2, addedDaysAgo: 50),
        _candidate("played-later", allTimePlayCount: 2, lastPlayedDaysAgo: 1),
        _candidate("newer", allTimePlayCount: 2, addedDaysAgo: 5),
      ]);
      expect(chosen, ["played-later", "newer", "older"]);
    });

    test("contradictory rules choose nothing", () {
      const rules = SmartPlaylistRules(
        playedWithinDays: 7,
        notPlayedForDays: 30,
      );
      expect(rules.contradictory, isTrue);
      expect(
        _choose(
          rules,
          [_candidate("a", lastPlayedDaysAgo: 40)],
          recentPlayCounts: {"a": 1},
        ),
        isEmpty,
      );
      // Played this month but not this week is a real window.
      const window = SmartPlaylistRules(
        playedWithinDays: 30,
        notPlayedForDays: 7,
      );
      expect(window.contradictory, isFalse);
      expect(
        _choose(
          window,
          [
            _candidate("two-weeks", lastPlayedDaysAgo: 14),
            _candidate("yesterday", lastPlayedDaysAgo: 1),
          ],
          recentPlayCounts: {"two-weeks": 1, "yesterday": 3},
        ),
        ["two-weeks"],
      );
    });
  });

  group("SmartPlaylistRules", () {
    test("round-trip through JSON", () {
      const rules = SmartPlaylistRules(
        trackPool: SmartPlaylistTrackPool.favorites,
        playedWithinDays: 30,
        notPlayedForDays: 7,
        minimumPlays: 2,
        artistContains: "Björk",
        order: SmartPlaylistOrder.leastRecentlyPlayed,
        trackLimit: 0,
      );
      expect(SmartPlaylistRules.fromJson(rules.toJson()), rules);
    });

    test("damaged or missing values fall back to defaults", () {
      final rules = SmartPlaylistRules.fromJson({
        "pool": "somewhere",
        "played_within_days": -4,
        "not_played_for_days": "ten",
        "minimum_plays": 2.7,
        "order": "shuffled",
        "artist_contains": 12,
      });
      expect(rules, const SmartPlaylistRules(minimumPlays: 2));
      expect(
        SmartPlaylistRules.fromJson({"played_within_days": 1e9}),
        const SmartPlaylistRules(playedWithinDays: SmartPlaylistRules.maxDays),
      );
    });

    test("describes itself in a sentence", () {
      expect(
        const SmartPlaylistRules(playedWithinDays: 30).describe(),
        "Up to 50 tracks: played in the last 30 days, most played first",
      );
      expect(
        const SmartPlaylistRules(
          trackPool: SmartPlaylistTrackPool.favorites,
          notPlayedForDays: 7,
          order: SmartPlaylistOrder.leastRecentlyPlayed,
          trackLimit: 0,
        ).describe(),
        "All tracks: favorites, not played for 7 days, "
        "longest since played first",
      );
    });
  });

  group("SmartPlaylists", () {
    late Directory root;
    late String music;
    late MusicManager manager;
    late ApplicationStore store;
    late SmartPlaylists smartPlaylists;

    SmartPlaylists open() => SmartPlaylists(store, manager, clock: () => _now);

    setUp(() async {
      root = await createTestDirectory("melody-smart");
      music = p.join(root.path, "music");
      await Directory(music).create(recursive: true);
      final database = p.join(root.path, "library.db");
      manager = MusicManager.open(database, music);
      store = ApplicationStore.open(database, defaultDownloadDirectory: music);
      smartPlaylists = open();
    });

    tearDown(() async {
      smartPlaylists.dispose();
      await manager.close();
      await store.close();
      await deleteTestDirectory(root);
    });

    Future<String> track(String name, {String artist = ""}) async {
      final path = p.join(music, "$name.mp3");
      await File(path).writeAsString(name);
      final id = await manager.addTrack(path, title: name);
      store.saveTrackDetails(id, TrackDetails(uploader: artist));
      return id;
    }

    void listen(String trackId, DateTime at) => store.recordListen(
      Listen(
        trackId: trackId,
        startedAt: at,
        listenedMs: 120000,
        durationMs: 200000,
        title: trackId,
      ),
    );

    test("are kept in the store and read back after reopening", () async {
      final id = smartPlaylists.create(
        "  Mostly Queen ",
        const SmartPlaylistRules(artistContains: "Queen"),
      );
      expect(isSmartPlaylistId(id), isTrue);
      await store.close();
      store = ApplicationStore.open(
        p.join(root.path, "library.db"),
        defaultDownloadDirectory: music,
      );
      smartPlaylists.dispose();
      smartPlaylists = open();
      final saved = smartPlaylists.find(id)!;
      expect(saved.name, "Mostly Queen");
      expect(saved.rules.artistContains, "Queen");
    });

    test("update and delete change only the playlist named", () {
      final first = smartPlaylists.create("First", const SmartPlaylistRules());
      final second = smartPlaylists.create(
        "Second",
        const SmartPlaylistRules(),
      );
      smartPlaylists.update(
        first,
        name: "Renamed",
        rules: const SmartPlaylistRules(minimumPlays: 3),
      );
      expect(smartPlaylists.find(first)!.name, "Renamed");
      expect(smartPlaylists.find(first)!.rules.minimumPlays, 3);
      smartPlaylists.delete(second);
      expect([for (final item in smartPlaylists.list()) item.id], [first]);
      expect(
        () => smartPlaylists.update(
          second,
          name: "Gone",
          rules: const SmartPlaylistRules(),
        ),
        throwsStateError,
      );
    });

    test("a name is required", () {
      expect(
        () => smartPlaylists.create("  ", const SmartPlaylistRules()),
        throwsFormatException,
      );
      expect(smartPlaylists.list(), isEmpty);
    });

    test("follow favorites and play counts as they change", () async {
      final first = await track("first");
      final second = await track("second");
      final id = smartPlaylists.create(
        "Favorites",
        const SmartPlaylistRules(
          trackPool: SmartPlaylistTrackPool.favorites,
          order: SmartPlaylistOrder.mostPlayed,
        ),
      );
      expect(smartPlaylists.tracks(id), isEmpty);
      store.favoriteTracks([first, second]);
      store.saveTrackDetails(second, store.trackDetails(second)..playCount = 5);
      expect(
        [for (final item in smartPlaylists.tracks(id)) item.id],
        [second, first],
      );
      expect(smartPlaylists.playlist(id).trackIds, [second, first]);
    });

    test("count recent listens once loaded in the background", () async {
      final recent = await track("recent");
      final older = await track("older");
      listen(recent, _now.subtract(const Duration(days: 2)));
      listen(recent, _now.subtract(const Duration(days: 3)));
      listen(older, _now.subtract(const Duration(days: 45)));
      // Loads from the file on a read-only connection, as the app does.
      smartPlaylists.dispose();
      smartPlaylists = SmartPlaylists(
        store,
        manager,
        clock: () => _now,
        loadRecentPlays: (days) =>
            loadRecentPlayCounts(store.path, days, now: _now),
      );
      var notified = 0;
      smartPlaylists.addListener(() => notified++);
      final id = smartPlaylists.create(
        "This month",
        const SmartPlaylistRules(playedWithinDays: 30),
      );
      await smartPlaylists.refreshRecentPlays();
      expect(smartPlaylists.playlist(id).trackIds, [recent]);
      expect(notified, greaterThan(0));
      expect(smartPlaylists.loadingRecentPlays, isFalse);
    });

    test("a failed load keeps the counts it had", () async {
      final recent = await track("recent");
      var fail = false;
      smartPlaylists.dispose();
      smartPlaylists = SmartPlaylists(
        store,
        manager,
        clock: () => _now,
        loadRecentPlays: (days) async {
          if (fail) throw StateError("database busy");
          return {recent: 1};
        },
      );
      final id = smartPlaylists.create(
        "Week",
        const SmartPlaylistRules(playedWithinDays: 7),
      );
      await smartPlaylists.refreshRecentPlays();
      expect(smartPlaylists.playlist(id).trackIds, [recent]);
      fail = true;
      await smartPlaylists.refreshRecentPlays();
      expect(smartPlaylists.playlist(id).trackIds, [recent]);
    });

    test("a removed track leaves every smart playlist", () async {
      final kept = await track("kept");
      final removed = await track("removed");
      final id = smartPlaylists.create(
        "Added",
        const SmartPlaylistRules(order: SmartPlaylistOrder.recentlyAdded),
      );
      expect(smartPlaylists.playlist(id).trackIds, hasLength(2));
      manager.deleteTrack(removed);
      store.removeTrackDetails(removed);
      expect(smartPlaylists.playlist(id).trackIds, [kept]);
    });

    test("ignore entries that name no smart playlist", () {
      store.set(SmartPlaylists.storeKey, [
        {"id": "not-smart", "name": "Odd", "rules": <String, Object?>{}},
        "garbage",
        {
          "id": "smart:kept",
          "name": "Kept",
          "rules": {"minimum_plays": 2},
        },
      ]);
      expect([for (final item in smartPlaylists.list()) item.name], ["Kept"]);
    });
  });

  test("readRecentPlayCounts counts listens from the first day on", () {
    final db = sqlite3.openInMemory();
    addTearDown(db.close);
    db.execute(listensSchema);
    for (final (trackId, day) in [("a", 10), ("a", 12), ("b", 9), ("a", 9)]) {
      db.execute(
        "INSERT INTO listens (track_id, started_at, day, listened_ms, title, "
        "artist, album) VALUES (?, 0, ?, 1000, '', '', '')",
        [trackId, day],
      );
    }
    expect(readRecentPlayCounts(db, 10), {"a": 2});
  });
}
