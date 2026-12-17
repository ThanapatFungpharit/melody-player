import "../support/temp.dart";
import "dart:io";

import "package:flutter_test/flutter_test.dart";
import "package:melody/application/autoplay.dart";
import "package:melody/application/downloads.dart";
import "package:melody/application/library_service.dart";
import "package:melody/application/models.dart";
import "package:melody/application/playback.dart";
import "package:melody/application/store.dart";
import "package:melody/core/library/manager.dart";
import "package:path/path.dart" as p;

import "playback_test.dart" show FakeBackend;

/// A YouTube Music link for a made-up eleven-character video id.
String songUrl(String name) =>
    "https://music.youtube.com/watch?v=${name.padRight(11, "x")}";

SearchResult suggestion(String name) => SearchResult(
  id: name.padRight(11, "x"),
  title: name,
  uploader: "Artist",
  duration: 180,
  thumbnail: "",
  url: songUrl(name),
  source: "YouTube Music",
);

void main() {
  late Directory root;
  late String music;
  late MusicManager manager;
  late ApplicationStore store;
  late FakeBackend backend;
  late PlaybackPersistence persistence;
  late PlaybackController playback;
  late AutoplayController autoplay;
  late bool enabled;
  late Set<String> keptTrackIds;
  late Map<String, List<SearchResult>> suggestionsBySeed;
  late List<String> fetchedSeeds;
  late List<String> requestedDownloads;
  late List<String> deletedTrackIds;
  late List<String> messages;
  Object? fetchFailure;

  Future<String> addSong(String name, {bool youtube = true}) async {
    final path = p.join(music, "$name.mp3");
    await File(path).writeAsString(name);
    return manager.addTrack(
      path,
      title: name,
      source: youtube ? songUrl(name) : "",
    );
  }

  setUp(() async {
    root = await createTestDirectory("melody-autoplay");
    music = p.join(root.path, "music");
    manager = MusicManager.open(p.join(root.path, "library.db"), music);
    store = ApplicationStore.open(
      p.join(root.path, "state.db"),
      defaultDownloadDirectory: music,
    );
    backend = FakeBackend();
    persistence = PlaybackPersistence(store, (_) {});
    playback = PlaybackController(
      manager,
      LibraryService(manager, store),
      store,
      backend,
      persistence: persistence,
    );
    enabled = true;
    keptTrackIds = {};
    suggestionsBySeed = {};
    fetchedSeeds = [];
    requestedDownloads = [];
    deletedTrackIds = [];
    messages = [];
    fetchFailure = null;
  });

  tearDown(() async {
    autoplay.close();
    playback.close();
    persistence.close();
    manager.close();
    store.close();
    await root.delete(recursive: true);
  });

  AutoplayController start() => autoplay = AutoplayController(
    playback: playback,
    manager: manager,
    store: store,
    fetchSuggestions: (seed, {int limit = 12}) async {
      fetchedSeeds.add(seed);
      if (fetchFailure case final failure?) throw failure;
      return suggestionsBySeed[seed] ?? const [];
    },
    requestDownload: (result) async {
      requestedDownloads.add(result.title);
      return DownloadRequest.task("task-${result.title}", started: true);
    },
    findAvailableTrack: (url) async {
      final track = manager.findTrackBySource(url);
      return track;
    },
    deleteTrack: (trackId) async {
      deletedTrackIds.add(trackId);
      manager.deleteTrack(trackId);
    },
    isKept: keptTrackIds.contains,
    isEnabled: () => enabled,
    onMessage: messages.add,
  );

  /// Finishes autoplay's download of [name], as the coordinator would.
  Future<String> finishDownload(String name) async {
    final trackId = await addSong(name);
    autoplay.downloadChanged(
      DownloadRecord(
        id: "task-$name",
        url: songUrl(name),
        title: name,
        status: DownloadStatus.completed,
        trackIds: [trackId],
      ),
    );
    await pumpEventQueue();
    return trackId;
  }

  List<String> titles() => [
    for (final id in playback.queue.items) manager.getTrack(id).title,
  ];

  test(
    "the last song's suggestion is downloaded and queued before it ends",
    () async {
      final seed = await addSong("seed");
      suggestionsBySeed[songUrl("seed")] = [suggestion("next")];
      start();
      playback.playTracks([seed]);
      await pumpEventQueue();
      expect(fetchedSeeds, [songUrl("seed")]);
      expect(requestedDownloads, ["next"]);
      final next = await finishDownload("next");
      expect(titles(), ["seed", "next"]);
      // Still on the seed: the engine moves on by itself, without a gap.
      expect(playback.currentTrackId, seed);
      expect(autoplay.isSuggestion(next), isTrue);
      expect(autoplay.cachedTrackIds, [next]);
      expect(backend.queueUpdates.last.$1.map((row) => row.trackId), [
        seed,
        next,
      ]);
    },
  );

  test("a suggestion ready after the queue ended starts at once", () async {
    final seed = await addSong("seed");
    suggestionsBySeed[songUrl("seed")] = [suggestion("late")];
    start();
    playback.playTracks([seed]);
    await pumpEventQueue();
    playback.onLoaded();
    playback.onCompleted();
    expect(playback.endOfQueueReached, isTrue);
    final late = await finishDownload("late");
    expect(playback.currentTrackId, late);
    expect(playback.playing, isTrue);
    expect(backend.queues.last.$2, 1);
  });

  test("Next on the last song continues with the suggestion", () async {
    final seed = await addSong("seed");
    suggestionsBySeed[songUrl("seed")] = [suggestion("skip")];
    start();
    playback.playTracks([seed]);
    await pumpEventQueue();
    playback.next();
    final skip = await finishDownload("skip");
    expect(playback.currentTrackId, skip);
  });

  test("a song library already has plays without a download", () async {
    final seed = await addSong("seed");
    final known = await addSong("known");
    suggestionsBySeed[songUrl("seed")] = [suggestion("known")];
    start();
    playback.playTracks([seed]);
    await pumpEventQueue();
    expect(requestedDownloads, isEmpty);
    expect(titles(), ["seed", "known"]);
    // The listener's own song is never autoplay's to remove.
    expect(autoplay.cachedTrackIds, isEmpty);
    expect(autoplay.isSuggestion(known), isTrue);
  });

  test(
    "repeats of queued, recently played, and suggested songs are skipped",
    () async {
      final seed = await addSong("seed");
      final queued = await addSong("queued");
      final played = await addSong("played");
      // "played" counts as heard lately.
      playback.playTracks([played]);
      persistence.recordPlay(played);
      persistence.flush();
      suggestionsBySeed[songUrl("seed")] = [
        suggestion("seed"),
        suggestion("queued"),
        suggestion("played"),
        suggestion("fresh"),
      ];
      start();
      playback.playTracks([queued, seed]);
      playback.playQueueIndex(1);
      await pumpEventQueue();
      expect(requestedDownloads, ["fresh"]);
      await finishDownload("fresh");
      expect(titles(), ["queued", "seed", "fresh"]);
    },
  );

  test("a song autoplay played is not picked again soon", () async {
    final seed = await addSong("seed");
    final other = await addSong("other");
    suggestionsBySeed[songUrl("seed")] = [suggestion("once")];
    suggestionsBySeed[songUrl("other")] = [suggestion("once")];
    start();
    playback.playTracks([seed]);
    await pumpEventQueue();
    await finishDownload("once");
    // A new queue whose radio offers the same song again.
    playback.playTracks([other]);
    await pumpEventQueue();
    expect(requestedDownloads, ["once"]);
    expect(titles(), ["other"]);
    expect(messages, ["Autoplay found no new songs to play next."]);
    // The history outlives the session.
    final saved = store.get("autoplay") as Map;
    expect(saved["remembered_songs"], hasLength(1));
  });

  test(
    "nothing is suggested with repeat on, autoplay off, or local files",
    () async {
      final seed = await addSong("seed");
      final local = await addSong("local", youtube: false);
      suggestionsBySeed[songUrl("seed")] = [suggestion("next")];
      enabled = false;
      start();
      playback.playTracks([seed]);
      await pumpEventQueue();
      expect(fetchedSeeds, isEmpty);
      playback.cycleRepeat();
      enabled = true;
      autoplay.settingsChanged();
      await pumpEventQueue();
      expect(fetchedSeeds, isEmpty);
      enabled = false;
      playback.cycleRepeat();
      playback.cycleRepeat();
      expect(playback.queue.repeat, RepeatMode.off);
      enabled = true;
      playback.playTracks([local]);
      await pumpEventQueue();
      expect(fetchedSeeds, isEmpty);
      expect(messages, isEmpty);
    },
  );

  test("a lost connection is reported once and the queue just ends", () async {
    final first = await addSong("first");
    final second = await addSong("second");
    fetchFailure = const SocketException("offline");
    start();
    playback.playTracks([first]);
    await pumpEventQueue();
    playback.playTracks([second]);
    await pumpEventQueue();
    expect(messages, hasLength(1));
    expect(messages.single, startsWith("Autoplay couldn't load suggestions"));
    expect(titles(), ["second"]);
  });

  test("songs the listener adds play before a waiting suggestion", () async {
    final seed = await addSong("seed");
    final mine = await addSong("mine");
    suggestionsBySeed[songUrl("seed")] = [suggestion("next")];
    start();
    playback.playTracks([seed]);
    await pumpEventQueue();
    await finishDownload("next");
    playback.addLast(mine);
    await pumpEventQueue();
    expect(titles(), ["seed", "mine", "next"]);
  });

  test("a suggestion that arrives after the listener moved on waits", () async {
    final seed = await addSong("seed");
    final other = await addSong("other");
    suggestionsBySeed[songUrl("seed")] = [suggestion("kept")];
    start();
    playback.playTracks([seed]);
    await pumpEventQueue();
    playback.addLast(other);
    await finishDownload("kept");
    expect(titles(), ["seed", "other"]);
    // The next end of the queue uses it.
    playback.playQueueIndex(1);
    await pumpEventQueue();
    expect(titles(), ["seed", "other", "kept"]);
    expect(requestedDownloads, ["kept"]);
  });

  group("storage", () {
    Future<List<String>> cacheSongs(int count) async {
      final ids = <String>[];
      for (var index = 0; index < count; index++) {
        ids.add(await addSong("cached$index"));
      }
      store.set("autoplay", {"cached_track_ids": ids});
      return ids;
    }

    test("only the newest cached suggestions are kept", () async {
      final cached = await cacheSongs(
        AutoplayController.cachedSuggestionLimit + 3,
      );
      start();
      expect(await autoplay.evictOverflow(), 3);
      expect(deletedTrackIds, cached.take(3));
      expect(autoplay.cachedTrackIds, cached.skip(3));
      expect(
        (store.get("autoplay") as Map)["cached_track_ids"],
        cached.skip(3),
      );
    });

    test("saved, playing, and upcoming songs are never removed", () async {
      final cached = await cacheSongs(
        AutoplayController.cachedSuggestionLimit + 3,
      );
      // A favorite becomes the listener's own and leaves the cache.
      keptTrackIds.add(cached[0]);
      enabled = false;
      start();
      // Played, playing, and upcoming rows.
      playback.playTracks([cached[1], cached[2], cached[3]], startIndex: 1);
      autoplay.settingsChanged();
      await pumpEventQueue();
      expect(deletedTrackIds, [cached[1], ...cached.skip(4)]);
      expect(manager.hasTrack(cached[0]), isTrue);
      expect(autoplay.cachedTrackIds, [cached[2], cached[3]]);
      // The removed song's played row left the queue with it.
      expect(playback.queue.items, [cached[2], cached[3]]);
      expect(playback.currentTrackId, cached[2]);
    });

    test("tracks that left the library leave the cache", () async {
      final cached = await cacheSongs(2);
      manager.deleteTrack(cached[0]);
      start();
      expect(await autoplay.evictOverflow(), 0);
      expect(autoplay.cachedTrackIds, [cached[1]]);
    });
  });
}
