import "../support/temp.dart";
import "dart:async";
import "dart:io";

import "package:flutter_test/flutter_test.dart";
import "package:melody/application/downloads.dart";
import "package:melody/application/library_service.dart";
import "package:melody/application/lyrics.dart";
import "package:melody/application/models.dart";
import "package:melody/core/media.dart";
import "package:melody/application/store.dart";
import "package:melody/application/thumbnails.dart";
import "package:melody/core/artwork.dart";
import "package:melody/core/downloader/downloader.dart";
import "package:melody/core/library/manager.dart";
import "package:melody/core/storage.dart";
import "package:melody/worker/worker_client.dart";
import "package:path/path.dart" as p;

import "../support/fake_worker.dart";

const _url = "https://music.youtube.com/watch?v=abcdefghijk";

SearchResult _result({
  String url = _url,
  String thumbnail = "https://i.ytimg.com/vi/abcdefghijk/hq.jpg",
}) => SearchResult(
  id: "abcdefghijk",
  title: "Search title",
  uploader: "Uploader",
  duration: 200,
  thumbnail: thumbnail,
  url: url,
  source: "YouTube Music",
  album: "Search album",
);

/// Waits for what a running download does next, however slow the disk is.
Future<void> until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail("Timed out waiting");
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  late Directory root;
  late String music;
  late String staging;
  late MusicManager manager;
  late ApplicationStore store;
  late FakeWorkerTransport transport;
  late WorkerClient worker;
  late ThumbnailCache thumbnails;
  final published = <String>{};

  setUp(() async {
    final created = await Directory.systemTemp.createTemp("melody-downloads");
    // Windows temp paths can use 8.3 short names; compare the long form.
    root = Directory(await created.resolveSymbolicLinks());
    music = p.join(root.path, "music");
    staging = p.join(root.path, "downloads", "staging");
    manager = MusicManager.open(p.join(root.path, "library.db"), music);
    store = ApplicationStore.open(
      p.join(root.path, "state.db"),
      defaultDownloadDirectory: music,
    );
    transport = FakeWorkerTransport();
    worker = WorkerClient(transport);
    thumbnails = ThumbnailCache(p.join(root.path, "thumbnails"));
  });

  tearDown(() async {
    // A download a test left running ends before its files and databases go.
    if (transport.downloadGate case final gate? when !gate.isCompleted) {
      gate.complete();
    }
    await until(() => transport.idle);
    manager.close();
    store.close();
    await worker.close();
    await deleteTestDirectory(root);
  });

  Future<DownloadCoordinator> open() => DownloadCoordinator.open(
    manager,
    store,
    store.settings,
    worker,
    thumbnails: thumbnails,
    stagingDirectory: staging,
  );

  Downloader downloader() =>
      Downloader(worker, music, stagingDirectory: staging);

  /// Waits for the published terminal record, which follows every
  /// completion side effect (registration, cache).
  Future<DownloadRecord> terminal(
    DownloadCoordinator coordinator,
    String task,
  ) {
    final existing = coordinator.get(task);
    if (existing != null &&
        existing.status.isFinished &&
        published.contains(task)) {
      return Future.value(existing);
    }
    final completer = Completer<DownloadRecord>();
    coordinator.onRecord = (record) {
      published.add(record.id);
      if (record.id == task &&
          record.status.isFinished &&
          !completer.isCompleted) {
        completer.complete(record);
      }
    };
    return completer.future.timeout(const Duration(seconds: 10));
  }

  test(
    "a completed download is verified, registered, and acknowledged",
    () async {
      final coordinator = await open();
      final request = await coordinator.request(_result());
      expect(request.started, isTrue);

      final task = request.task!;
      final record = await terminal(coordinator, task);
      expect(record.status, DownloadStatus.completed);
      expect(record.trackIds, hasLength(1));
      final track = manager.getTrack(record.trackIds.single);
      expect(track.title, "Search title");
      expect(track.source, _url);
      expect(File(manager.trackPath(track.id)).existsSync(), isTrue);
      expect(
        p.dirname(manager.trackPath(track.id)),
        p.normalize(p.absolute(music)),
      );
      final details = store.trackDetails(track.id);
      expect(details.uploader, "Uploader");
      expect(details.duration, 200);
      expect(details.sourceName, "YouTube Music");
      expect(details.album, "Search album");
      // The record keeps the album for a retry after a restart.
      expect(record.toJson()["album"], "Search album");
      // The cache is derived from the verified embedded cover.
      expect(thumbnails.cachedPath(track.id), isNotNull);
      expect(coordinator.activeCount(), 0);
      // No staging directory survives, and only the audio reached the music
      // folder.
      expect(Directory(staging).listSync(), isEmpty);
      expect(Directory(music).listSync().map((item) => item.path), [
        manager.trackPath(track.id),
      ]);
      // The intact track is reused instead of downloading again.
      final reused = await coordinator.request(_result());
      expect(reused.task, isNull);
      expect(reused.track?.id, track.id);
    },
  );

  test("a second request joins the active download", () async {
    transport.downloadGate = Completer();
    final coordinator = await open();
    final first = await coordinator.request(_result());
    final second = await coordinator.request(
      _result(url: "https://www.youtube.com/watch?v=abcdefghijk"),
    );
    expect(second.task, first.task);
    expect(first.started, isTrue);
    expect(second.started, isFalse);
    transport.downloadGate!.complete();
    expect(
      (await terminal(coordinator, first.task!)).status,
      DownloadStatus.completed,
    );
    expect(
      transport.sent.where((frame) => frame["op"] == "download"),
      hasLength(1),
    );
  });

  test("a new folder applies to the next download and the library", () async {
    final coordinator = await open();
    final moved = p.join(root.path, "moved");
    await coordinator.changeDirectory(moved);
    expect(manager.musicFolder, moved);

    final record = await terminal(
      coordinator,
      (await coordinator.request(_result())).task!,
    );
    expect(record.status, DownloadStatus.completed);
    final path = manager.trackPath(record.trackIds.single);
    expect(p.dirname(path), p.normalize(p.absolute(moved)));
    expect(File(path).existsSync(), isTrue);
    expect(manager.getTrack(record.trackIds.single).filename, p.basename(path));
    // The library now has a track recorded relative to the folder.
    await expectLater(
      coordinator.changeDirectory(music),
      throwsA(isA<FormatException>()),
    );
    expect(manager.musicFolder, moved);
  });

  test("moving the library takes its files to the new folder", () async {
    final coordinator = await open();
    final record = await terminal(
      coordinator,
      (await coordinator.request(_result())).task!,
    );
    final trackId = record.trackIds.single;
    final before = manager.trackPath(trackId);
    final lyrics = File(p.setExtension(before, ".lrc"))
      ..writeAsStringSync("[00:00.00]la");
    final moved = p.join(root.path, "moved");

    expect(await coordinator.changeDirectory(moved, moveLibrary: true), 2);
    expect(manager.musicFolder, moved);
    final after = manager.trackPath(trackId);
    expect(p.dirname(after), p.normalize(p.absolute(moved)));
    expect(File(after).existsSync(), isTrue);
    expect(File(p.setExtension(after, ".lrc")).existsSync(), isTrue);
    expect(File(before).existsSync(), isFalse);
    expect(lyrics.existsSync(), isFalse);
    expect(manager.getTrack(trackId).contentHash, await sha256File(after));
    // The moved track is still found instead of downloading again.
    expect((await coordinator.request(_result())).track?.id, trackId);
  });

  test("a name taken in the new folder keeps the library in place", () async {
    final coordinator = await open();
    final record = await terminal(
      coordinator,
      (await coordinator.request(_result())).task!,
    );
    final path = manager.trackPath(record.trackIds.single);
    final moved = p.join(root.path, "moved");
    File(p.join(moved, p.basename(path)))
      ..createSync(recursive: true)
      ..writeAsStringSync("someone else's");

    await expectLater(
      coordinator.changeDirectory(moved, moveLibrary: true),
      throwsA(isA<FormatException>()),
    );
    expect(manager.musicFolder, music);
    expect(File(path).existsSync(), isTrue);
    await expectLater(
      coordinator.changeDirectory(p.join(music, "inside"), moveLibrary: true),
      throwsA(isA<FormatException>()),
    );
    expect(manager.musicFolder, music);
  });

  test("the folder cannot change while a download is active", () async {
    transport.downloadGate = Completer();
    final coordinator = await open();
    final task = (await coordinator.request(_result())).task!;
    await expectLater(
      coordinator.changeDirectory(p.join(root.path, "moved")),
      throwsA(isA<FormatException>()),
    );
    expect(manager.musicFolder, music);
    transport.downloadGate!.complete();
    final record = await terminal(coordinator, task);
    expect(
      p.dirname(manager.trackPath(record.trackIds.single)),
      p.normalize(p.absolute(music)),
    );
  });

  test("a song whose cover did not embed keeps its cover in Melody", () async {
    // yt-dlp retained a thumbnail sidecar, but the audio has no cover.
    transport.audioFixture = "test/fixtures/artwork/no_cover.mp3";
    final coordinator = await open();
    final record = await terminal(
      coordinator,
      (await coordinator.request(_result())).task!,
    );
    expect(record.status, DownloadStatus.completed);
    expect(manager.counts().$1, 1);
    final cached = thumbnails.cachedPath(record.trackIds.single);
    expect(await File(cached!).readAsBytes(), [0xff, 0xd8, 0xff, 0xe0, 1]);
  });

  test("a batch of any size waits its turn instead of failing", () async {
    final coordinator = await open();
    transport.downloadGate = Completer();
    final batch = await coordinator.startUrls([
      for (var i = 0; i < 10; i++)
        "https://music.youtube.com/watch?v=songnumber$i",
    ]);
    expect(batch.started, 10);
    expect(batch.failed, 0);
    await Future<void>.delayed(Duration.zero);
    transport.downloadGate!.complete();
    for (final task in batch.tasks) {
      expect(
        (await terminal(coordinator, task)).status,
        DownloadStatus.completed,
      );
    }
    expect(
      transport.sent.where((frame) => frame["op"] == "download"),
      hasLength(10),
    );
  });

  test("audio without any thumbnail needs no artwork", () async {
    transport.audioFixture = "test/fixtures/artwork/no_cover.mp3";
    transport.writeThumbnail = false;
    final coordinator = await open();
    final record = await terminal(
      coordinator,
      (await coordinator.request(_result(thumbnail: ""))).task!,
    );
    expect(record.status, DownloadStatus.completed);
  });

  group("settings changed while Melody runs", () {
    AppSettings settings() => store.settings.copy();

    String codec(Map options) =>
        ((options["postprocessors"] as List).first as Map)["preferredcodec"]
            as String;

    test("a new format applies to the next download only", () async {
      transport.downloadGate = Completer();
      final coordinator = await open();
      final running = (await coordinator.request(_result())).task!;
      await until(() => transport.downloadOptions.isNotEmpty);
      final before = codec(transport.downloadOptions.single);

      coordinator.applySettings(settings()..audioFormat = "flac");
      final finished = terminal(coordinator, running);
      transport.downloadGate!.complete();

      // The running song still finishes as the format it started with.
      expect((await finished).status, DownloadStatus.completed);
      expect(before, isNot("flac"));
      transport.downloadGate = null;
      await coordinator.request(
        _result(url: "https://music.youtube.com/watch?v=bbbbbbbbbbb"),
      );
      await until(() => transport.downloadOptions.length == 2);
      expect(codec(transport.downloadOptions.last), "flac");
    });

    test("a higher limit starts waiting downloads at once", () async {
      transport.downloadGate = Completer();
      final coordinator = await open();
      coordinator.applySettings(settings()..concurrentDownloads = 1);
      await coordinator.request(_result());
      await coordinator.request(
        _result(url: "https://music.youtube.com/watch?v=bbbbbbbbbbb"),
      );
      await until(() => transport.downloadOptions.isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(transport.downloadOptions, hasLength(1));

      coordinator.applySettings(settings()..concurrentDownloads = 2);
      await until(() => transport.downloadOptions.length == 2);
      expect(transport.downloadOptions, hasLength(2));
      transport.downloadGate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });

    test("new cookies apply to the next download", () async {
      var options = <String, Object?>{};
      final coordinator = await DownloadCoordinator.open(
        manager,
        store,
        store.settings,
        worker,
        sharedOptions: () => options,
        stagingDirectory: staging,
      );
      options = {"cookiefile": "cookies.txt"};
      coordinator.applySettings(store.settings);

      await coordinator.request(_result());
      await until(() => transport.downloadOptions.isNotEmpty);

      expect(transport.downloadOptions.single["cookiefile"], "cookies.txt");
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
  });

  test("cancelling a running download keeps nothing", () async {
    transport.downloadGate = Completer();
    final coordinator = await open();
    final task = (await coordinator.request(_result())).task!;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(coordinator.cancel(task), isTrue);
    transport.downloadGate!.complete();
    final record = await terminal(coordinator, task);
    expect(record.status, DownloadStatus.cancelled);
    expect(manager.counts().$1, 0);
  });

  test("worker failures are classified", () async {
    final coordinator = await open();
    transport.audioFixture = "missing-file.mp3";
    final record = await terminal(
      coordinator,
      (await coordinator.request(_result())).task!,
    );
    expect(record.status, DownloadStatus.failed);
    expect(record.error, isNotEmpty);
  });

  test("startup fails interrupted jobs until they are resumed", () async {
    const id = "22222222-2222-4222-8222-222222222222";
    store.saveDownloads([
      DownloadRecord(
        id: id,
        url: "https://youtu.be/zzzzzzzzzzz",
        title: "Stuck",
        status: DownloadStatus.downloading,
      ),
    ]);
    final coordinator = await open();
    final stuck = coordinator.get(id)!;
    expect(stuck.status, DownloadStatus.failed);
    expect(stuck.error, contains("closed before"));
  });

  test("a download registered just before a crash is not repeated", () async {
    await Directory(music).create(recursive: true);
    final file = p.join(music, "Recovered.mp3");
    await File("test/fixtures/artwork/cover.mp3").copy(file);
    final track = await manager.addTrack(file, source: _url);
    const id = "22222222-2222-4222-8222-222222222222";
    store.saveDownloads([
      DownloadRecord(
        id: id,
        url: _url,
        title: "Stuck",
        status: DownloadStatus.processing,
      ),
    ]);

    final coordinator = await open();
    await coordinator.resumeInterrupted();

    final record = coordinator.get(id)!;
    expect(record.status, DownloadStatus.completed);
    expect(record.trackIds, [track]);
    expect(record.error, isEmpty);
    expect(transport.downloadOptions, isEmpty);
  });

  test("a download that cannot be registered leaves no file behind", () async {
    transport.downloadGate = Completer();
    final coordinator = await open();
    final task = (await coordinator.request(_result())).task!;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await manager.close();

    final finished = terminal(coordinator, task);
    transport.downloadGate!.complete();
    final record = await finished;

    expect(record.status, DownloadStatus.failed);
    expect(record.error, contains("could not add"));
    expect(Directory(music).listSync(), isEmpty);
  });

  test("a file a crash left unregistered waits for Maintenance", () async {
    await Directory(music).create(recursive: true);
    final file = p.join(music, "Song.mp3");
    await File("test/fixtures/artwork/cover.mp3").copy(file);

    await open();

    expect(manager.counts().$1, 0);
    expect(File(file).existsSync(), isTrue);
  });

  test("the next launch starts over what the last run left running", () async {
    const stuck = "22222222-2222-4222-8222-222222222222";
    const failed = "44444444-4444-4444-8444-444444444444";
    store.saveDownloads([
      DownloadRecord(
        id: stuck,
        url: _url,
        title: "Stuck",
        status: DownloadStatus.downloading,
      ),
      DownloadRecord(
        id: failed,
        url: "https://youtu.be/zzzzzzzzzzz",
        title: "Failed",
        status: DownloadStatus.failed,
      ),
    ]);
    transport.downloadGate = Completer();
    final coordinator = await open();

    await coordinator.resumeInterrupted();
    await coordinator.resumeInterrupted();

    final restarted = coordinator.list().singleWhere((r) => r.url == _url);
    expect(restarted.id, isNot(stuck));
    expect(restarted.status.isActive, isTrue);
    expect(coordinator.get(failed)!.status, DownloadStatus.failed);
    final finished = terminal(coordinator, restarted.id);
    transport.downloadGate!.complete();
    expect((await finished).status, DownloadStatus.completed);
    expect(manager.counts().$1, 1);
  });

  test(
    "closing the app leaves a running download to the next launch",
    () async {
      transport.downloadGate = Completer();
      final coordinator = await open();
      final task = (await coordinator.request(_result())).task!;
      await until(() => coordinator.get(task)!.downloadedBytes == 5);

      coordinator.shutdown();
      transport.downloadGate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(
        store.downloads().singleWhere((r) => r.id == task).status.isActive,
        isTrue,
      );
    },
  );

  test("a download cancelled just before closing stays cancelled", () async {
    transport.downloadGate = Completer();
    final coordinator = await open();
    final task = (await coordinator.request(_result())).task!;
    await until(() => coordinator.get(task)!.downloadedBytes == 5);

    expect(coordinator.cancel(task), isTrue);
    coordinator.shutdown();
    transport.downloadGate!.complete();
    await until(
      () =>
          store.downloads().singleWhere((r) => r.id == task).status ==
          DownloadStatus.cancelled,
    );
  });

  group("disk cleanup", () {
    /// Staging folders, and anything but audio in the music folder.
    List<String> leftovers() => [
      if (Directory(staging).existsSync())
        for (final entity in Directory(staging).listSync()) entity.path,
      for (final entity in Directory(music).listSync())
        if (p.basename(entity.path).startsWith(".")) entity.path,
    ];

    List<String> audioFiles() => [
      for (final entity in Directory(music).listSync())
        if (entity is File && entity.path.endsWith(".mp3"))
          p.basename(entity.path),
    ];

    /// A staging directory as a download leaves it when its process dies.
    Future<Directory> abandonedStaging({bool locked = true}) async {
      await Directory(staging).create(recursive: true);
      final job = await Directory(staging).createTemp("job-");
      if (locked) {
        await File(p.join(job.path, ".melody-staging.lock")).create();
      }
      await File(
        p.join(job.path, "Song.webm.part"),
      ).writeAsBytes(List.filled(4096, 1));
      await File(p.join(job.path, "Song.webp")).writeAsBytes([1, 2]);
      return job;
    }

    test("a failed download leaves no staging or partial files", () async {
      final coordinator = await open();
      transport.audioFixture = "missing-file.mp3";
      final record = await terminal(
        coordinator,
        (await coordinator.request(_result())).task!,
      );
      expect(record.status, DownloadStatus.failed);
      expect(leftovers(), isEmpty);
      expect(audioFiles(), isEmpty);
    });

    test("a cancelled download leaves no staging or partial files", () async {
      transport.downloadGate = Completer();
      final coordinator = await open();
      final task = (await coordinator.request(_result())).task!;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      // The partial stream exists while the download runs.
      expect(leftovers(), hasLength(1));
      coordinator.cancel(task);
      transport.downloadGate!.complete();
      expect(
        (await terminal(coordinator, task)).status,
        DownloadStatus.cancelled,
      );
      expect(leftovers(), isEmpty);
      expect(audioFiles(), isEmpty);
    });

    test(
      "a cancellation after the worker finished removes its output",
      () async {
        // MP3 lyrics are awaited after the worker finishes, so the job is
        // cancelled with converted audio in staging, before the move.
        final lyrics = Completer<String?>();
        final jobs = downloader();
        final done = Completer<DownloadResult>();
        final task = jobs.start(
          _url,
          lyrics: () => lyrics.future,
          onComplete: done.complete,
        );
        while (!transport.sent.any((frame) => frame["op"] == "download")) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
        jobs.cancel(task);
        lyrics.complete(null);
        final result = await done.future.timeout(const Duration(seconds: 10));
        expect(result.status, DownloadStatus.cancelled);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(leftovers(), isEmpty);
        expect(audioFiles(), isEmpty);
      },
    );

    group("what a stopped download leaves", () {
      const stuck = "22222222-2222-4222-8222-222222222222";
      String songStaging() => p.join(staging, "job-youtube_abcdefghijk");

      void interrupted({double progress = 0}) => store.saveDownloads([
        DownloadRecord(
          id: stuck,
          url: _url,
          title: "Stuck",
          status: DownloadStatus.downloading,
          progress: progress,
          downloadedBytes: progress > 0 ? 400 : 0,
          totalBytes: progress > 0 ? 1000 : 0,
        ),
      ]);

      Future<File> partial() async {
        final part = File(p.join(songStaging(), "Song.webm.part"));
        await part.create(recursive: true);
        await part.writeAsBytes(List.filled(4096, 1));
        return part;
      }

      test("is carried on from at the next launch", () async {
        interrupted();
        final part = await partial();
        transport
          ..downloadedName = "Other.mp3"
          ..downloadGate = Completer();

        final coordinator = await open();
        await coordinator.resumeInterrupted();
        await until(() => transport.downloadDirectories.isNotEmpty);

        expect(transport.downloadDirectories.single, songStaging());
        expect(await part.length(), 4096);
        final restarted = coordinator.list().single;
        final finished = terminal(coordinator, restarted.id);
        transport.downloadGate!.complete();
        expect((await finished).status, DownloadStatus.completed);
        await until(() => leftovers().isEmpty);
        // Done with, it goes.
        expect(leftovers(), isEmpty);
      });

      test("keeps its row where it was until there is news", () async {
        interrupted(progress: 0.4);
        transport.downloadGate = Completer();
        transport.progressEvents = false;

        final coordinator = await open();
        await coordinator.resumeInterrupted();
        await until(() => transport.downloadDirectories.isNotEmpty);

        final row = coordinator.list().single;
        expect(row.status.isActive, isTrue);
        expect(row.progress, 0.4);
        expect(row.downloadedBytes, 400);
        transport.downloadGate!.complete();
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });

      test("stays when the app closes, and goes when cancelled", () async {
        transport.downloadGate = Completer();
        final coordinator = await open();
        await coordinator.request(_result());
        await until(() => transport.downloadDirectories.isNotEmpty);
        expect(transport.downloadDirectories.single, songStaging());

        coordinator.shutdown();
        transport.downloadGate!.complete();
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(Directory(songStaging()).existsSync(), isTrue);
        expect(leftovers(), hasLength(1));
      });

      test("stays through a failure another attempt may get past", () async {
        transport.downloadFailure = "HTTP Error 503: connection reset";
        final coordinator = await open();
        final record = await terminal(
          coordinator,
          (await coordinator.request(_result())).task!,
        );
        expect(record.status, DownloadStatus.failed);
        expect(Directory(songStaging()).existsSync(), isTrue);

        final finished = terminal(
          coordinator,
          await coordinator.retry(record.id),
        );
        expect((await finished).status, DownloadStatus.completed);
        expect(transport.downloadDirectories, [songStaging(), songStaging()]);
      });

      test("goes after a failure the bytes may have caused", () async {
        transport.downloadFailure = "Conversion failed!";
        final coordinator = await open();
        final record = await terminal(
          coordinator,
          (await coordinator.request(_result())).task!,
        );
        expect(record.status, DownloadStatus.failed);
        await until(() => leftovers().isEmpty);
        expect(leftovers(), isEmpty);
      });

      test("survives startup only while a download could use it", () async {
        interrupted();
        await partial();
        final other = await abandonedStaging();

        final jobs = downloader();
        expect(await jobs.removeAbandonedStaging(resumableUrls: [_url]), 1);
        expect(Directory(songStaging()).existsSync(), isTrue);
        expect(other.existsSync(), isFalse);

        final later = DateTime.now().add(const Duration(days: 8));
        expect(
          await jobs.removeAbandonedStaging(resumableUrls: [_url], now: later),
          1,
        );
        expect(Directory(songStaging()).existsSync(), isFalse);
      });

      test("is taken only by one job at a time", () async {
        transport.downloadGate = Completer();
        final jobs = downloader();
        final results = [
          Completer<DownloadResult>(),
          Completer<DownloadResult>(),
        ];
        jobs
          ..start(_url, onComplete: results[0].complete)
          ..start(_url, onComplete: results[1].complete);
        while (transport.downloadDirectories.length < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(transport.downloadDirectories.toSet(), hasLength(2));
        transport.downloadGate!.complete();
        await Future.wait([for (final result in results) result.future]);
      });
    });

    test("byte progress is saved as a download runs", () async {
      transport.downloadGate = Completer();
      final coordinator = await DownloadCoordinator.open(
        manager,
        store,
        store.settings,
        worker,
        stagingDirectory: staging,
        progressSaveInterval: Duration.zero,
      );
      final task = (await coordinator.request(_result())).task!;
      DownloadRecord saved() =>
          store.downloads().singleWhere((r) => r.id == task);
      await until(() => saved().downloadedBytes == 5);

      expect(saved().status.isActive, isTrue);
      expect(saved().totalBytes, 10);
      transport.downloadGate!.complete();
      await terminal(coordinator, task);
    });

    test("closing the app saves how far a download got", () async {
      transport.downloadGate = Completer();
      final coordinator = await open();
      final task = (await coordinator.request(_result())).task!;
      await until(() => coordinator.get(task)!.downloadedBytes == 5);

      coordinator.shutdown();
      transport.downloadGate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final saved = store.downloads().singleWhere((r) => r.id == task);
      expect(saved.status.isActive, isTrue);
      expect(saved.downloadedBytes, 5);
    });

    test("startup removes staging an earlier process abandoned", () async {
      await Directory(music).create(recursive: true);
      await abandonedStaging();
      await abandonedStaging();
      await File(p.join(music, "Mine.mp3")).writeAsString("user audio");
      await open();
      expect(leftovers(), isEmpty);
      // Files outside staging, including unregistered audio, stay.
      expect(audioFiles(), ["Mine.mp3"]);
    });

    test("unlocked staging is removed only once it goes quiet", () async {
      await Directory(music).create(recursive: true);
      final recent = await abandonedStaging(locked: false);
      final jobs = downloader();
      expect(await jobs.removeAbandonedStaging(), 0);
      expect(recent.existsSync(), isTrue);
      final later = DateTime.now().add(const Duration(hours: 2));
      expect(await jobs.removeAbandonedStaging(now: later), 1);
      expect(recent.existsSync(), isFalse);
    });

    test("a running download's staging is never swept", () async {
      transport.downloadGate = Completer();
      final jobs = downloader();
      final done = Completer<DownloadResult>();
      jobs.start(_url, onComplete: done.complete);
      while (leftovers().isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      final later = DateTime.now().add(const Duration(hours: 2));
      expect(await jobs.removeAbandonedStaging(now: later), 0);
      transport.downloadGate!.complete();
      expect((await done.future).status, DownloadStatus.completed);
      expect(leftovers(), isEmpty);
    });

    test(
      "staging another process holds is kept",
      () async {
        await Directory(music).create(recursive: true);
        final job = await abandonedStaging();
        // Windows locks exclude other handles, as another process would be.
        final held = await File(
          p.join(job.path, ".melody-staging.lock"),
        ).open(mode: FileMode.append);
        await held.lock(FileLock.exclusive);
        try {
          expect(await downloader().removeAbandonedStaging(), 0);
          expect(job.existsSync(), isTrue);
        } finally {
          await held.close();
        }
        expect(await downloader().removeAbandonedStaging(), 1);
      },
      skip: Platform.isWindows
          ? false
          : "POSIX record locks never exclude their own process",
    );

    test("repeated failed, cancelled, and interrupted downloads do not "
        "accumulate files", () async {
      Future<int> diskUsage() async {
        var total = 0;
        for (final folder in [music, p.dirname(staging)]) {
          await for (final entity in Directory(folder).list(recursive: true)) {
            if (entity is File) total += await entity.length();
          }
        }
        return total;
      }

      // A distinct song per attempt, so none is answered from the library.
      SearchResult song(String letter, int round) => _result(
        url: "https://music.youtube.com/watch?v=${letter * 10}$round",
      );

      await Directory(music).create(recursive: true);
      for (var round = 0; round < 4; round++) {
        // A launch that was closed mid-download...
        await abandonedStaging();
        final coordinator = await open();
        // ...then a failure, a cancellation, and a success in this one.
        transport.audioFixture = "missing-file.mp3";
        await terminal(
          coordinator,
          (await coordinator.request(song("f", round))).task!,
        );
        transport
          ..audioFixture = "test/fixtures/artwork/cover.mp3"
          ..downloadGate = Completer();
        final cancelled = (await coordinator.request(song("c", round))).task!;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        coordinator.cancel(cancelled);
        transport.downloadGate!.complete();
        transport.downloadGate = null;
        await terminal(coordinator, cancelled);
        final record = await terminal(
          coordinator,
          (await coordinator.request(song("s", round))).task!,
        );
        expect(record.status, DownloadStatus.completed);
        // Every success has the same bytes, so the library keeps one file;
        // nothing else survives.
        expect(leftovers(), isEmpty);
        expect(audioFiles(), hasLength(1));
      }
      final usage = await diskUsage();
      await abandonedStaging();
      await open();
      expect(await diskUsage(), usage);
    });
  });

  test("batches deduplicate by media identity", () async {
    final coordinator = await open();
    final batch = await coordinator.startUrls([
      _url,
      "https://youtu.be/abcdefghijk",
      "https://music.youtube.com/watch?v=lmnopqrstuv",
    ]);
    expect(batch.size, 2);
    expect(batch.tasks, hasLength(2));
    expect(batch.started, 2);
    expect((batch.existing, batch.joined, batch.failed), (0, 0, 0));
    final records = coordinator.list();
    expect(records.map((record) => record.batchPosition), [1, 2]);
    expect(records.map((record) => record.title), [
      "Song 1 of 2",
      "Song 2 of 2",
    ]);
    for (final task in batch.tasks) {
      final record = await terminal(coordinator, task);
      // Batch songs adopt the title yt-dlp resolved, in the library too.
      expect(record.title, "Resolved title");
      expect(manager.getTrack(record.trackIds.single).title, "Resolved title");
    }
    expect(
      () => coordinator.startUrls(["https://example.com/song"]),
      throwsArgumentError,
    );
  });

  Iterable<Map<String, Object?>> downloadFrames() =>
      transport.sent.where((frame) => frame["op"] == "download");

  group("a download is one song:", () {
    const playlistLink = "https://music.youtube.com/playlist?list=PLabc";

    test("a link inside a playlist fetches and stores only its song", () async {
      final coordinator = await open();
      final batch = await coordinator.startUrls([
        "https://www.youtube.com/watch?v=abcdefghijk&list=PLabc&si=tracking",
      ]);
      final record = await terminal(coordinator, batch.tasks.single);

      final frame = downloadFrames().single;
      expect(frame["url"], _url);
      expect((frame["options"] as Map)["noplaylist"], isTrue);
      expect(record.url, _url);
      expect(manager.getTrack(record.trackIds.single).source, _url);
    });

    test("a shared link loses its tracking parameters", () async {
      final coordinator = await open();
      final batch = await coordinator.startUrls([
        "https://youtu.be/abcdefghijk?si=tracking",
      ]);
      final record = await terminal(coordinator, batch.tasks.single);

      expect(manager.getTrack(record.trackIds.single).source, _url);
    });

    test("a playlist link cannot join a batch", () async {
      final coordinator = await open();
      await expectLater(
        coordinator.startUrls([_url, playlistLink]),
        throwsArgumentError,
      );
      expect(downloadFrames(), isEmpty);
      expect(coordinator.list(), isEmpty);
    });

    test("a playlist link saved in the history cannot be retried", () async {
      const id = "88888888-8888-4888-8888-888888888880";
      store.saveDownloads([
        DownloadRecord(
          id: id,
          url: playlistLink,
          title: "Mix",
          status: DownloadStatus.failed,
        ),
      ]);
      final coordinator = await open();
      await expectLater(coordinator.retry(id), throwsArgumentError);
      expect(downloadFrames(), isEmpty);
    });
  });

  group("the history of a finished download", () {
    const task = "88888888-8888-4888-8888-888888888881";

    /// A library track and the completed download that brought it.
    Future<String> finished() async {
      final path = p.join(music, "Song.mp3");
      await File("test/fixtures/artwork/cover.mp3").copy(path);
      final id = await manager.addTrack(path, source: _url, title: "Song");
      store.saveDownloads([
        DownloadRecord(
          id: task,
          url: _url,
          title: "Song",
          status: DownloadStatus.completed,
          trackIds: [id],
        ),
      ]);
      return id;
    }

    test("leaves a track the user removed gone", () async {
      final id = await finished();
      await LibraryService(manager, store).deleteTrack(id);

      final coordinator = await open();

      expect(coordinator.get(task)!.status, DownloadStatus.completed);
      expect(await coordinator.retryFailed(), 0);
      expect(downloadFrames(), isEmpty);
      expect(manager.counts().$1, 0);
    });

    test("offers to restore a track whose file was lost", () async {
      final id = await finished();
      await File(manager.trackPath(id)).delete();

      final coordinator = await open();

      final flagged = coordinator.get(task)!;
      expect(flagged.status, DownloadStatus.failed);
      expect(flagged.error, contains("Retry to restore"));
      final retry = await coordinator.retry(task);
      final repaired = await terminal(coordinator, retry);
      expect(repaired.status, DownloadStatus.completed);
      expect(repaired.trackIds, [id]);
      expect(File(manager.trackPath(id)).existsSync(), isTrue);
    });

    test("offers to restore a track whose file was emptied", () async {
      final id = await finished();
      await File(manager.trackPath(id)).writeAsBytes(const []);

      final coordinator = await open();

      expect(coordinator.get(task)!.status, DownloadStatus.failed);
    });

    test("undoes what an earlier release flagged after a removal", () async {
      store.saveDownloads([
        DownloadRecord(
          id: task,
          url: _url,
          title: "Song",
          status: DownloadStatus.failed,
          error: "The downloaded library file is missing. Retry to restore it.",
          errorKind: "disk",
          recovery: "retry",
          trackIds: ["99999999-9999-4999-8999-999999999999"],
        ),
      ]);

      final coordinator = await open();

      final record = coordinator.get(task)!;
      expect(record.status, DownloadStatus.completed);
      expect(record.error, isEmpty);
      expect(await coordinator.retryFailed(), 0);
      // The correction is saved, not worked out again at every launch.
      expect(store.downloads().single.status, DownloadStatus.completed);
    });
  });

  group("a track's file", () {
    Future<String> saved(String name) async {
      final path = p.join(music, name);
      await File("test/fixtures/artwork/cover.mp3").copy(path);
      return manager.addTrack(path, source: _url, title: name);
    }

    test("edited elsewhere is still the track's", () async {
      final id = await saved("Song.mp3");
      final path = manager.trackPath(id);
      await File(path).writeAsString("new tags", mode: FileMode.append);
      final edited = await File(path).readAsBytes();

      final coordinator = await open();

      expect((await coordinator.availableTrack(_url))?.id, id);
      final request = await coordinator.request(_result());
      expect(request.task, isNull);
      expect(request.track?.id, id);
      expect(downloadFrames(), isEmpty);
      expect(await File(path).readAsBytes(), edited);
    });

    test("edited elsewhere survives a download of the same song", () async {
      final coordinator = await open();
      transport.downloadGate = Completer();
      final task = (await coordinator.request(_result())).task!;
      await Future<void>.delayed(Duration.zero);
      final path = p.join(music, "Edited.mp3");
      await File(path).writeAsString("audio");
      final id = await manager.addTrack(path, source: _url, title: "Edited");
      await File(path).writeAsString(" with new tags", mode: FileMode.append);

      transport.downloadGate!.complete();
      final record = await terminal(coordinator, task);

      expect(record.trackIds, [id]);
      expect(manager.trackPath(id), path);
      expect(await File(path).readAsString(), "audio with new tags");
      expect(Directory(music).listSync().map((entry) => entry.path), [path]);
    });

    test("left empty is replaced, keeping the track", () async {
      final id = await saved("Song.mp3");
      final path = manager.trackPath(id);
      await File(path).writeAsBytes(const []);

      final coordinator = await open();

      expect(await coordinator.availableTrack(_url), isNull);
      final request = await coordinator.request(_result());
      final record = await terminal(coordinator, request.task!);
      expect(record.trackIds, [id]);
      expect(await File(manager.trackPath(id)).length(), greaterThan(0));
      expect(Directory(music).listSync(), hasLength(1));
    });
  });

  test("retrying a batch song still resolves its placeholder title", () async {
    // Scheduling failed, so yt-dlp never reported the song's title.
    store.saveDownloads([
      DownloadRecord(
        id: "44444444-4444-4444-8444-444444444444",
        url: _url,
        title: "Song 1 of 3",
        status: DownloadStatus.failed,
        batchId: "55555555-5555-4555-8555-555555555555",
        batchPosition: 1,
        batchSize: 3,
      ),
    ]);
    final coordinator = await open();
    final task = await coordinator.retry(
      "44444444-4444-4444-8444-444444444444",
    );
    final record = await terminal(coordinator, task);
    expect(record.status, DownloadStatus.completed);
    expect(record.title, "Resolved title");
    expect(manager.getTrack(record.trackIds.single).title, "Resolved title");
    // The song keeps its place in its batch.
    expect(record.batchId, "55555555-5555-4555-8555-555555555555");
    expect((record.batchPosition, record.batchSize), (1, 3));
  });

  test("a successful retry replaces the failed entry", () async {
    store.saveDownloads([
      DownloadRecord(
        id: "66666666-6666-4666-8666-666666666666",
        url: _url,
        title: "Song",
        uploader: "Uploader",
        source: "Imported source",
        status: DownloadStatus.failed,
      ),
    ]);
    final coordinator = await open();
    final task = await coordinator.retry(
      "66666666-6666-4666-8666-666666666666",
    );
    expect(coordinator.list().map((record) => record.id), [task]);
    final record = await terminal(coordinator, task);
    expect(record.status, DownloadStatus.completed);
    // Outside a batch the entry's own details are kept.
    expect((record.title, record.uploader), ("Song", "Uploader"));
    expect(record.batchId, isEmpty);
    final details = store.trackDetails(record.trackIds.single);
    expect(details.uploader, "Uploader");
    expect(details.sourceName, "Imported source");
    expect(coordinator.list().map((record) => record.id), [task]);
    expect(store.downloads().map((record) => record.id), [task]);
  });

  test("downloading a song again keeps one history entry", () async {
    final coordinator = await open();
    transport.audioFixture = "missing-file.mp3";
    for (var attempt = 0; attempt < 2; attempt++) {
      await terminal(coordinator, (await coordinator.request(_result())).task!);
    }
    transport.audioFixture = "test/fixtures/artwork/cover.mp3";
    final task = (await coordinator.request(_result())).task!;
    expect(coordinator.list().map((record) => record.id), [task]);
    expect(
      (await terminal(coordinator, task)).status,
      DownloadStatus.completed,
    );
    expect(coordinator.list().map((record) => record.id), [task]);
    expect(store.downloads().map((record) => record.id), [task]);
  });

  test("finished downloads leave the history after its retention", () async {
    final day = 86400.0;
    final now = unixSeconds();
    store.saveDownloads([
      for (final (id, age, video) in [
        ("88888888-8888-4888-8888-888888888881", 2, "abcdefghijk"),
        ("88888888-8888-4888-8888-888888888882", 40, "lmnopqrstuv"),
      ])
        DownloadRecord(
          id: id,
          url: "https://music.youtube.com/watch?v=$video",
          title: "Song",
          status: DownloadStatus.failed,
          createdAt: now - age * day,
        ),
    ]);
    // The default keeps 30 days.
    final coordinator = await open();
    expect(coordinator.list().map((record) => record.id), [
      "88888888-8888-4888-8888-888888888881",
    ]);
    expect(store.downloads(), hasLength(1));
    coordinator.historyDays = 1;
    expect(coordinator.list(), isEmpty);
    expect(store.downloads(), isEmpty);
  });

  test("retrying all failed downloads retries each song once", () async {
    store.saveDownloads([
      for (final (index, id) in [
        "77777777-7777-4777-8777-777777777771",
        "77777777-7777-4777-8777-777777777772",
      ].indexed)
        DownloadRecord(
          id: id,
          url: _url,
          title: "Song",
          status: DownloadStatus.failed,
          createdAt: unixSeconds() - 60 + index,
        ),
      DownloadRecord(
        id: "77777777-7777-4777-8777-777777777773",
        url: "https://music.youtube.com/watch?v=lmnopqrstuv",
        title: "Other",
        status: DownloadStatus.cancelled,
      ),
    ]);
    final coordinator = await open();
    // History saved with duplicates keeps only each song's newest entry.
    expect(coordinator.list(), hasLength(2));
    expect(await coordinator.retryFailed(), 1);
    final task = coordinator.list().firstWhere(
      (record) => record.status.isActive,
    );
    await terminal(coordinator, task.id);
    // The cancellation is left for the user to retry.
    expect(
      coordinator.list().map((record) => record.status),
      unorderedEquals([DownloadStatus.completed, DownloadStatus.cancelled]),
    );
  });

  test("URL extraction keeps order and strips punctuation", () {
    expect(
      extractDownloadUrls(
        "- https://youtu.be/a1, and https://youtu.be/b2.\nhttps://youtu.be/a1",
      ),
      ["https://youtu.be/a1", "https://youtu.be/b2"],
    );
  });

  test("URL extraction drops brackets the URL did not open", () {
    expect(
      extractDownloadUrls(
        "see (https://youtu.be/a1), [https://youtu.be/b2] and "
        "https://example.test/wiki/Song_(band)",
      ),
      [
        "https://youtu.be/a1",
        "https://youtu.be/b2",
        "https://example.test/wiki/Song_(band)",
      ],
    );
  });

  group("lyrics", () {
    const lyrics = Lyrics([
      LyricLine("Hello", startMs: 0),
      LyricLine("World", startMs: 1500),
    ]);

    Future<DownloadCoordinator> openWithLyrics(
      Future<Lyrics?> Function(String videoId) fetch,
    ) => DownloadCoordinator.open(
      manager,
      store,
      store.settings,
      worker,
      thumbnails: thumbnails,
      lyrics: LyricsLibrary(p.join(root.path, "lyrics"), fetch),
      stagingDirectory: staging,
    );

    test("are embedded in MP3s before verification and hashing", () async {
      final coordinator = await openWithLyrics((_) async => lyrics);
      final task = (await coordinator.request(_result())).task!;
      final record = await terminal(coordinator, task);

      expect(record.status, DownloadStatus.completed);
      final id = record.trackIds.single;
      final path = manager.trackPath(id);
      expect(readEmbeddedLyricsSync(path), "[00:00.00]Hello\n[00:01.50]World");
      expect(readEmbeddedArtworkSync(path), isNotEmpty);
      expect(manager.getTrack(id).contentHash, await sha256File(path));
      final download = transport.sent.singleWhere(
        (frame) => frame["op"] == "download",
      );
      expect(download.containsKey("metadata"), isFalse);
    });

    test("are handed to FFmpeg for other formats", () async {
      store.saveSettings(store.settings..audioFormat = "m4a");
      transport
        ..audioFixture = "test/fixtures/artwork/cover.m4a"
        ..downloadedName = "Song.m4a";
      final coordinator = await openWithLyrics((_) async => lyrics);
      final task = (await coordinator.request(_result())).task!;
      expect(
        (await terminal(coordinator, task)).status,
        DownloadStatus.completed,
      );
      final download = transport.sent.singleWhere(
        (frame) => frame["op"] == "download",
      );
      expect(download["metadata"], {
        "lyrics": "[00:00.00]Hello\n[00:01.50]World",
      });
    });

    test("never fail a download", () async {
      final coordinator = await openWithLyrics(
        (_) async => throw StateError("lyrics service down"),
      );
      final task = (await coordinator.request(_result())).task!;
      final record = await terminal(coordinator, task);
      expect(record.status, DownloadStatus.completed);
      expect(
        readEmbeddedLyricsSync(manager.trackPath(record.trackIds.single)),
        "",
      );
    });
  });

  group("download formats", () {
    Map<String, Object?> extractAudio(AppSettings settings) =>
        (downloadOptions(settings, const {})["postprocessors"]! as List).first
            as Map<String, Object?>;

    test("lossless codecs ignore the bitrate", () {
      final settings = AppSettings(downloadDirectory: music)
        ..audioFormat = "flac"
        ..audioQuality = "192";
      expect(extractAudio(settings), containsPair("preferredcodec", "flac"));
      expect(extractAudio(settings), containsPair("preferredquality", "0"));
      settings.audioFormat = "vorbis";
      expect(extractAudio(settings), containsPair("preferredquality", "192"));
    });

    test("codecs map to the extension yt-dlp writes", () {
      expect(DownloadFormat.parse("vorbis").extension, ".ogg");
      expect(DownloadFormat.parse("alac").extension, ".m4a");
    });

    test("an unknown saved format falls back to MP3", () {
      final settings = AppSettings.fromJson({
        "audio_format": "wma",
      }, defaultDownloadDirectory: music);
      expect(settings.audioFormat, "mp3");
    });
  });

  group("with regular YouTube as the source", () {
    const video = "https://www.youtube.com/watch?v=abcdefghijk";

    SearchResult regular() => const SearchResult(
      id: "abcdefghijk",
      title: "A video",
      uploader: "Channel",
      duration: 200,
      thumbnail: "",
      url: video,
      source: youtubeName,
    );

    test("a result downloads and is stored under its own source", () async {
      final coordinator = await open();
      final request = await coordinator.request(regular());
      final record = await terminal(coordinator, request.task!);

      expect(record.status, DownloadStatus.completed);
      expect(record.source, youtubeName);
      expect(
        transport.sent.lastWhere((frame) => frame["op"] == "download")["url"],
        video,
      );
      final track = manager.getTrack(record.trackIds.single);
      expect(track.source, video);
      expect(store.trackDetails(track.id).sourceName, youtubeName);
    });

    test("a YouTube Music result still uses its own host", () async {
      final coordinator = await open();
      coordinator.applySettings(
        store.settings..musicSource = MusicSource.youtube,
      );
      final request = await coordinator.request(_result());
      final record = await terminal(coordinator, request.task!);
      expect(manager.getTrack(record.trackIds.single).source, _url);
    });

    test("the same video from the other source is not a second copy", () async {
      final coordinator = await open();
      final first = await coordinator.request(regular());
      await terminal(coordinator, first.task!);

      final again = await coordinator.request(_result());
      expect(again.track?.source, video);
      expect(manager.listTracks(), hasLength(1));
    });

    test(
      "a download running from one source is joined from the other",
      () async {
        transport.downloadGate = Completer<void>();
        final coordinator = await open();
        final first = await coordinator.request(regular());
        final joined = await coordinator.request(_result());
        expect(joined.task, first.task);
        expect(joined.started, isFalse);
        transport.downloadGate!.complete();
        await terminal(coordinator, first.task!);
      },
    );

    test("pasted links follow the selected source", () async {
      final coordinator = await open();
      coordinator.applySettings(
        store.settings..musicSource = MusicSource.youtube,
      );
      final batch = await coordinator.startUrls([
        "https://music.youtube.com/watch?v=abcdefghijk&si=x",
      ]);
      final record = await terminal(coordinator, batch.tasks.single);
      expect(record.source, youtubeName);
      expect(manager.getTrack(record.trackIds.single).source, video);
    });

    test("a failed video can be retried from the same source", () async {
      transport.downloadFailure = "ERROR: [youtube] x: Video unavailable";
      final coordinator = await open();
      final request = await coordinator.request(regular());
      final failed = await terminal(coordinator, request.task!);
      expect(failed.status, DownloadStatus.failed);
      expect(failed.error, isNotEmpty);

      final retried = await coordinator.retry(failed.id);
      final record = await terminal(coordinator, retried);
      expect(record.status, DownloadStatus.completed);
      expect(record.source, youtubeName);
      expect(manager.getTrack(record.trackIds.single).source, video);
    });
  });

  group("a link whose video ID is not one", () {
    // The ID names the song's staging folder; `..` would climb out of it,
    // and a failed or cancelled download deletes that folder.
    for (final url in [
      "https://music.youtube.com/watch?v=../..",
      "https://www.youtube.com/watch?v=..%2F..",
      "https://youtu.be/..%2F..",
    ]) {
      test("never stages outside the staging folder: $url", () async {
        final sentinel = File(p.join(root.path, "downloads", "keep.txt"))
          ..createSync(recursive: true)
          ..writeAsStringSync("user data");
        transport.downloadFailure = "Conversion failed!";
        final coordinator = await open();
        try {
          final batch = await coordinator.startUrls([url]);
          for (final task in batch.tasks) {
            await terminal(coordinator, task);
          }
        } on ArgumentError {
          // Refused as naming no song: nothing staged at all.
        }
        expect(sentinel.existsSync(), isTrue);
        for (final directory in transport.downloadDirectories) {
          expect(p.isWithin(staging, p.normalize(directory)), isTrue);
        }
      });
    }
  });
}
