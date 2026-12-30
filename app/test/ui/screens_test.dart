import "../support/temp.dart";
import "dart:async";
import "dart:convert";
import "dart:io";

import "package:flutter/foundation.dart"
    show debugDefaultTargetPlatformOverride;
import "package:flutter/material.dart";
import "package:flutter/rendering.dart";
import "package:flutter/services.dart";
import "package:flutter_media_session/flutter_media_session.dart";
import "package:flutter_test/flutter_test.dart";
import "package:melody_audio/melody_audio.dart" show AudioEngineSnapshot;
import "package:melody/ui/app_state.dart";
import "package:melody/application/smart_playlists.dart";
import "package:melody/ui/controllers/playlists_controller.dart";
import "package:melody/services.dart";
import "package:melody/application/downloads.dart";
import "package:melody/application/library_service.dart";
import "package:melody/application/loudness.dart";
import "package:melody/core/loudness.dart";
import "package:melody/application/models.dart";
import "package:melody/application/catalog.dart";
import "package:melody/application/store.dart";
import "package:melody/application/thumbnails.dart";
import "package:melody/application/lyrics.dart";
import "package:melody/application/package_runtime.dart";
import "package:melody/core/library/manager.dart";
import "package:melody/core/media.dart";
import "package:melody/core/library/models.dart";
import "package:melody/platform/paths.dart";
import "package:melody/ui/desktop/controls.dart";
import "package:melody/ui/desktop/pages/home_page.dart";
import "package:melody/ui/desktop/pages/library_page.dart";
import "package:melody/ui/desktop/pages/lyrics_page.dart";
import "package:melody/ui/desktop/pages/queue_page.dart";
import "package:melody/ui/desktop/player_bar.dart";
import "package:melody/ui/desktop/shell.dart";
import "package:melody/ui/mobile/controls.dart" show TrackRow;
import "package:melody/ui/mobile/player.dart";
import "package:melody/ui/mobile/shell.dart";
import "package:melody/ui/shared/dialogs.dart";
import "package:melody/ui/shared/actions.dart"
    show MenuAction, currentTrackActions, playlistActions, queueDropSlot;
import "package:melody/platform/power.dart";
import "package:melody/ui/shared/listening_settings.dart"
    show showVolumeAdjustment;
import "package:melody/ui/shared/theme.dart";
import "package:melody/ui/startup.dart";
import "package:melody/worker/worker_client.dart";
import "package:path/path.dart" as p;

import "../support/fake_worker.dart";

/// Renders every screen of both presentations. Any overflow or framework
/// error fails the test. Set MELODY_SCREENSHOTS=1 with --update-goldens to
/// write PNGs under test/ui/screenshots for visual review.
final _screenshots = Platform.environment["MELODY_SCREENSHOTS"] == "1";

class _QuietMediaSession extends FlutterMediaSessionPlatform {
  @override
  Future<void> activate() async {}
  @override
  Future<void> deactivate() async {}
  @override
  Future<void> updateMetadata(MediaMetadata metadata) async {}
  @override
  Future<void> updatePlaybackState(PlaybackState state) async {}
  @override
  Future<void> updateAvailableActions(Set<MediaAction>? actions) async {}
  @override
  Future<bool> requestNotificationPermission() async => true;
  @override
  Future<void> setSkipIntervals({
    int forwardSeconds = 10,
    int backwardSeconds = 10,
  }) async {}
  @override
  Future<void> setAutoHandleInterruptions(bool enabled) async {}
  @override
  Future<void> setBackgroundKeepAlive(bool enabled) async {}
  @override
  Future<void> setWindowsAppUserModelId(
    String id, {
    String? displayName,
    String? iconPath,
  }) async {}
  @override
  Stream<MediaAction> get onMediaAction => const Stream.empty();
}

Future<void> _loadFonts() async {
  Future<void> family(String name, List<String> files) async {
    final loader = FontLoader(name);
    for (final file in files) {
      if (File(file).existsSync()) {
        loader.addFont(
          Future.value(ByteData.sublistView(File(file).readAsBytesSync())),
        );
      }
    }
    await loader.load();
  }

  // flutter_tester lives under bin/cache/artifacts/engine/<platform>/.
  var directory = p.dirname(Platform.resolvedExecutable);
  while (!Directory(p.join(directory, "material_fonts")).existsSync() &&
      p.dirname(directory) != directory) {
    directory = p.dirname(directory);
  }
  final material = p.join(directory, "material_fonts");
  await family("MaterialIcons", [
    p.join(material, "MaterialIcons-Regular.otf"),
  ]);
  await family("Roboto", [
    for (final weight in ["Regular", "Medium", "Bold"])
      p.join(material, "Roboto-$weight.ttf"),
  ]);
  await family("Segoe UI", [
    for (final name in ["segoeui", "seguisb", "segoeuib", "segoeuii"])
      "C:/Windows/Fonts/$name.ttf",
  ]);
}

/// [defaultMusic] is the platform default folder, when the library was
/// set up in a different one.
const _cookieFile =
    "# Netscape HTTP Cookie File\n"
    ".youtube.com\tTRUE\t/\tTRUE\t2000000000\tSID\tvalue\n";

/// Rows never load here. Long enough for each row's load watchdog to lapse, and
/// for playback to skip along the queue until it stops.
const _loadsGiveUp = Duration(seconds: 52);

Future<MelodyApp> _app(
  Directory root, {
  required bool mobile,
  bool systemSaving = false,
  String? defaultMusic,
  FakeWorkerTransport? transport,
  List<DownloadRecord> extraDownloads = const [],
}) async {
  final music = p.join(root.path, "Music");
  final paths = AppPaths(
    dataDirectory: root.path,
    defaultMusicDirectory: defaultMusic ?? music,
  );
  final store = ApplicationStore.open(
    paths.database,
    defaultDownloadDirectory: music,
  );
  final manager = MusicManager.open(paths.database, music);
  final library = LibraryService(manager, store);
  final ids = <String>[];
  for (final (index, title) in [
    "Midnight City",
    "Weightless",
    "Clair de Lune",
  ].indexed) {
    final path = p.join(music, "$title.mp3");
    await File("test/fixtures/artwork/cover.mp3").copy(path);
    await File(path).writeAsBytes([index], mode: FileMode.append);
    final id = await manager.addTrack(
      path,
      title: title,
      source: "https://youtu.be/abcdefghij$index",
    );
    store.saveTrackDetails(
      id,
      TrackDetails(
        uploader: "Artist $index",
        duration: 200.0 + index,
        favorite: index != 1,
        sourceName: "YouTube Music",
      ),
    );
    ids.add(id);
  }
  final playlist = manager.createPlaylist("Late night");
  manager.addTracksToPlaylist(playlist, ids);
  store.set("recent_tracks", ids.reversed.toList());
  store.set("playback", {
    "queue": ids,
    "current_index": 1,
    "position_ms": 64000,
    "repeat": "playlist",
  });
  store.saveDownloads([
    DownloadRecord(
      id: "d1",
      url: "https://youtu.be/abcdefghij0",
      title: "Midnight City",
      status: DownloadStatus.completed,
      progress: 1,
      trackIds: [ids[0]],
    ),
    DownloadRecord(
      id: "d2",
      url: "https://youtu.be/zzzzzzzzzzz",
      title: "A failed song",
      status: DownloadStatus.failed,
      error: "The network request failed. Check your connection and retry.",
    ),
    ...extraDownloads,
  ]);
  final worker = WorkerClient(transport ?? FakeWorkerTransport());
  final thumbnails = ThumbnailCache(paths.artworkCache);
  final downloads = await DownloadCoordinator.open(
    manager,
    store,
    store.settings,
    worker,
    thumbnails: thumbnails,
    stagingDirectory: paths.downloadStaging,
  );
  final catalog = MusicCatalog(
    worker,
    source: () => store.settings.musicSource,
  );
  final services = AppServices(
    paths: paths,
    store: store,
    manager: manager,
    library: library,
    thumbnails: thumbnails,
    worker: worker,
    catalog: catalog,
    downloads: downloads,
    ytDlp: PackageRuntime(ytDlpRuntimeInfo, store, worker),
    ytMusic: PackageRuntime(ytMusicRuntimeInfo, store, worker),
    lyrics: LyricsLibrary(paths.lyrics, catalog.lyrics),
    lyricsEmbedder: null,
    loudness: LoudnessNormalizer(
      manager,
      paths.loudnessCache,
      (path, {cancel}) async =>
          throw const LoudnessUnmeasurable("Not measured in screen tests"),
      enabled: true,
      targetLufs: -14,
    ),
    availableTrackIds: ids.toSet(),
  );
  return MelodyApp(
    services,
    mobile: mobile,
    // Never the machine's own power mode: screens look the same everywhere.
    powerSaver: SystemPowerSaver(read: () async => systemSaving),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;

  setUpAll(_loadFonts);

  setUp(() async {
    root = await createTestDirectory("melody-screens");
    FlutterMediaSessionPlatform.instance = _QuietMediaSession();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel("com.ryanheise.audio_session"),
          (_) async => null,
        );
  });

  tearDown(() async {
    try {
      await root.delete(recursive: true);
    } on FileSystemException {
      // SQLite may still hold the files on Windows; the OS cleans temp.
    }
  });

  Future<void> shoot(WidgetTester tester, String name) async {
    // The first frame starts page transitions; the second finishes them.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    if (_screenshots) {
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile("screenshots/$name.png"),
      );
    }
  }

  Future<MelodyApp> pumpShell(
    WidgetTester tester, {
    required bool mobile,
    required Size size,
    String theme = "light",
    FakeWorkerTransport? transport,
    List<DownloadRecord> extraDownloads = const [],
    bool systemSaving = false,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final app = (await tester.runAsync(
      () => _app(
        root,
        mobile: mobile,
        transport: transport,
        extraDownloads: extraDownloads,
        systemSaving: systemSaving,
      ),
    ))!;
    addTearDown(app.close);
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildTheme("violet", Brightness.light),
        darkTheme: buildTheme("violet", Brightness.dark),
        themeMode: themeModeFor(theme),
        home: mobile ? MobileShell(app) : DesktopShell(app),
      ),
    );
    return app;
  }

  test("resetting settings keeps the music folder of a library", () async {
    final defaultMusic = p.join(root.path, "Default Music");
    final app = await _app(root, mobile: false, defaultMusic: defaultMusic);
    addTearDown(app.close);
    final folder = app.settings.downloadDirectory;
    expect(folder, isNot(defaultMusic));

    await app.settingsControls.runDataAction("settings");
    // The library's files live in its folder; moving it would lose them.
    expect(app.settings.downloadDirectory, folder);
    expect(app.services.store.settings.downloadDirectory, folder);
    final tracks = app.services.manager.listTracks();
    expect(tracks, isNotEmpty);
    expect(
      p.isWithin(folder, app.services.manager.trackPath(tracks.first.id)),
      isTrue,
    );

    // Once the library is empty, the default folder applies again.
    await app.settingsControls.runDataAction("everything");
    expect(app.settings.downloadDirectory, defaultMusic);
    expect(app.services.store.settings.downloadDirectory, defaultMusic);
    // Applied without a restart, so new downloads land where it records.
    expect(app.services.manager.musicFolder, defaultMusic);
  });

  test("Reset everything deletes library audio, not originals", () async {
    final app = await _app(root, mobile: false);
    addTearDown(app.close);
    final manager = app.services.manager;
    final downloaded = manager.trackPath(manager.listTracks().first.id);
    final original = p.join(root.path, "Original.mp3");
    await File("test/fixtures/artwork/cover.mp3").copy(original);
    await File(original).writeAsBytes([9], mode: FileMode.append);
    final imported = manager.trackPath(
      await app.services.library.importLocalFile(original),
    );
    expect(File(downloaded).existsSync(), isTrue);
    expect(File(imported).existsSync(), isTrue);

    await app.settingsControls.runDataAction("everything");

    expect(File(downloaded).existsSync(), isFalse);
    expect(File(imported).existsSync(), isFalse);
    expect(File(original).existsSync(), isTrue);
  });

  group("a playlist imported from a link", () {
    const link = "https://music.youtube.com/watch?v=x&list=PLroad&si=tracking";
    const stored = "https://music.youtube.com/playlist?list=PLroad";

    Map<String, Object?> song(String id, String title) => {
      "videoId": id,
      "title": title,
      "artists": [
        {"name": "Band"},
      ],
    };

    late FakeWorkerTransport transport;
    late MelodyApp app;

    /// Runs one import, or update, through to its end.
    Future<void> imported() async {
      await app.playlists.importFromUrl(link);
      expect(app.playlists.importing, isFalse);
    }

    setUp(() async {
      transport = FakeWorkerTransport()
        ..ytMusicResults["get_playlist"] = {
          "title": "Road trip",
          "tracks": [song("roadsong001", "One")],
        };
      app = await _app(root, mobile: false, transport: transport);
      addTearDown(app.close);
    });

    Playlist road() => app.services.manager.findPlaylistBySource(stored)!;

    test("keeps its link, and importing it again updates it", () async {
      await imported();
      final playlist = road();
      expect(playlist.name, "Road trip");
      expect(playlist.trackIds, hasLength(1));
      final before = app.services.manager.counts().$2;

      // The link gained a song; the fake's identical bytes need a new name.
      transport
        ..audioFixture = "test/fixtures/artwork/cover_v24.mp3"
        ..downloadedName = "Two.mp3"
        ..ytMusicResults["get_playlist"] = {
          "title": "Road trip",
          "tracks": [song("roadsong001", "One"), song("roadsong002", "Two")],
        };
      await imported();

      expect(app.services.manager.counts().$2, before);
      expect(road().id, playlist.id);
      expect(road().trackIds, hasLength(2));
      expect(road().trackIds.first, playlist.trackIds.first);
    });

    test("an update keeps a name and tracks given here", () async {
      await imported();
      final playlist = road();
      app.services.manager.renamePlaylist(playlist.id, "My road trip");
      final mine = app.services.manager.listTracks().last.id;
      app.services.manager.addToPlaylist(playlist.id, mine);

      await app.playlists.updateFromSource(road());

      expect(road().name, "My road trip");
      expect(road().trackIds, hasLength(2));
      expect(road().trackIds.last, mine);
    });

    test("an update tries again what failed", () async {
      transport.audioFixture = "missing-file.mp3";
      await imported();
      expect(road().trackIds, isEmpty);

      transport.audioFixture = "test/fixtures/artwork/cover_v24.mp3";
      await app.playlists.updateFromSource(road());
      expect(road().trackIds, hasLength(1));
    });

    test("reports its progress and can be stopped", () async {
      transport.downloadGate = Completer();
      final import = app.playlists.importFromUrl(link);
      while (app.playlists.importProgress(
            app.services.manager.findPlaylistBySource(stored)?.id ?? "",
          ) ==
          null) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      final progress = app.playlists.importProgress(road().id)!;
      expect(progress.done, 0);
      expect(progress.total, 1);

      app.playlists.cancelImport(road().id);
      transport.downloadGate!.complete();
      await import;
      expect(app.playlists.importing, isFalse);
      expect(app.playlists.importProgress(road().id), isNull);
    });

    test("a plain playlist has no link to update from", () async {
      final id = app.services.manager.createPlaylist("Mine");
      expect(app.services.manager.getPlaylist(id).source, isEmpty);
    });
  });

  test(
    "a playlist import finishes when a download leaves the history unseen",
    () async {
      final transport = FakeWorkerTransport()
        ..downloadedName = "Road song.mp3"
        ..ytMusicResults["get_playlist"] = {
          "title": "Road trip",
          "tracks": [
            {
              "videoId": "roadsong001",
              "title": "Road song",
              "artists": [
                {"name": "Band"},
              ],
            },
          ],
        };
      final app = await _app(root, mobile: false, transport: transport);
      addTearDown(app.close);
      final downloads = app.services.downloads;
      final publish = downloads.onRecord!;
      downloads.onRecord = (record) {
        // Clear finished, pressed before the importer looked at the record.
        if (record.status.isFinished) downloads.clearFinished();
        publish(record);
      };

      await app.playlists
          .importFromUrl("https://music.youtube.com/playlist?list=PLroad")
          .timeout(const Duration(seconds: 20));

      expect(app.playlists.importing, isFalse);
      final playlist = app.services.manager.listPlaylists().singleWhere(
        (item) => item.name == "Road trip",
      );
      final track = app.services.manager.findTrackBySource(
        "https://music.youtube.com/watch?v=roadsong001",
      );
      expect(track, isNotNull);
      expect(playlist.trackIds, [track!.id]);
    },
  );

  test("a playlist file's files import, and the rest can be located", () async {
    final app = await _app(root, mobile: false);
    addTearDown(app.close);
    final folder = p.join(root.path, "Elsewhere");
    await Directory(folder).create();
    Future<String> audio(String name, int mark) async {
      final path = p.join(folder, name);
      await File("test/fixtures/artwork/cover.mp3").copy(path);
      await File(path).writeAsBytes([mark], mode: FileMode.append);
      return path;
    }

    await audio("listed.mp3", 90);
    final found = await audio("found elsewhere.mp3", 91);
    final messages = <AppMessage>[];
    final listening = app.messages.listen(messages.add);
    addTearDown(listening.cancel);
    MissingPlaylistTracks? missing;

    await app.playlists.importFromFile(
      utf8.encode(
        "#EXTM3U\n#PLAYLIST:Mixed\n#EXTINF:-1,Gone\ngone.mp3\nlisted.mp3\n",
      ),
      "Mixed.m3u8",
      directory: folder,
      onLocate: (located) => missing = located,
    );
    await Future<void>.delayed(Duration.zero);

    final summary = messages.last;
    expect(summary.text, contains("1 track was not found"));
    summary.action!.$2();
    final pending = missing!.pending.single;
    expect(missing!.entries[pending].title, "Gone");
    final playlist = app.playlists.selectedPlaylistId!;
    final listed = app.services.manager.getPlaylist(playlist).trackIds.single;

    await app.playlists.locateMissing(missing!, pending, found);

    expect(missing!.pending, isEmpty);
    final trackIds = app.services.manager.getPlaylist(playlist).trackIds;
    // The located file takes the place the entry had in the file.
    expect(trackIds, hasLength(2));
    expect(trackIds.last, listed);
  });

  test("a setting applies and is saved the moment it changes", () async {
    final app = await _app(root, mobile: false);
    addTearDown(app.close);
    expect(app.settings.accentColor, isNot("rose"));

    app.settingsControls.update(
      (next) => next
        ..theme = "dark"
        ..accentColor = "rose",
    );

    expect(app.appearance.value, ("dark", "rose"));
    expect(app.services.store.settings.theme, "dark");
    expect(app.services.store.settings.accentColor, "rose");
  });

  test("a changed setting keeps the volume playback owns", () async {
    final app = await _app(root, mobile: false);
    addTearDown(app.close);
    app.playback.setVolume(25);

    app.settingsControls.update((next) => next.theme = "dark");

    expect(app.services.store.settings.volume, 25);
  });

  test("a cookie file is used and removed at once", () async {
    final app = await _app(root, mobile: false);
    addTearDown(app.close);
    final cookies = File(app.services.paths.cookieFile);
    final settings = app.settingsControls;

    await settings.uploadCookie("mine.txt", utf8.encode(_cookieFile));
    expect(await cookies.exists(), isTrue);
    expect(settings.savedCookieAvailable, isTrue);

    await settings.removeCookie();
    expect(await cookies.exists(), isFalse);
    expect(settings.savedCookieAvailable, isFalse);
  });

  test("a new music folder applies once confirmed, stored absolute", () async {
    final app = await _app(root, mobile: false);
    addTearDown(app.close);
    final original = app.settings.downloadDirectory;
    final requested = p.join(root.path, "Elsewhere", "..", "New Music");
    final expected = p.join(root.path, "New Music");
    final settings = app.settingsControls;

    settings.typeMusicFolder(requested);
    expect(settings.musicFolderChanged, isTrue);
    expect(app.settings.downloadDirectory, original);
    await expectLater(
      settings.applyMusicFolder(),
      throwsA(isA<FormatException>()),
    );
    // A library's files stay where they are recorded.
    expect(app.services.manager.musicFolder, original);
    expect(app.services.store.settings.downloadDirectory, original);

    await settings.runDataAction("library");
    settings.typeMusicFolder(requested);
    await settings.applyMusicFolder();
    expect(settings.musicFolderChanged, isFalse);
    expect(app.settings.downloadDirectory, expected);
    expect(app.services.store.settings.downloadDirectory, expected);
    expect(app.services.manager.musicFolder, expected);
    expect(Directory(expected).existsSync(), isTrue);
  });

  test("an empty folder field asks for no change", () async {
    final app = await _app(root, mobile: false);
    addTearDown(app.close);
    app.settingsControls.typeMusicFolder("   ");
    expect(app.settingsControls.musicFolderChanged, isFalse);
    expect(app.settingsControls.tracksToMove, 0);
  });

  testWidgets("Settings has no Save, and a new folder asks before moving", (
    tester,
  ) async {
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1540, 960),
    );
    app.openPanel(AppPanel.settings);
    await tester.pumpAndSettle();
    expect(find.text("Save settings"), findsNothing);
    expect(find.text("Move library here"), findsNothing);

    final field = find.widgetWithText(TextFormField, "Music & download folder");
    await tester.enterText(field, p.join(root.path, "Elsewhere"));
    await tester.pump();
    // Typing keeps the field, and its text, in place.
    expect(field, findsOneWidget);
    expect(tester.testTextInput.isVisible, isTrue);
    await tester.tap(find.text("Move library here"));
    await tester.pumpAndSettle();
    expect(find.text("Move your library?"), findsOneWidget);
    expect(
      app.services.manager.musicFolder,
      isNot(p.join(root.path, "Elsewhere")),
    );
    await tester.tap(find.text("Cancel"));
    await tester.pumpAndSettle();

    await tester.tap(find.text("Keep current folder"));
    await tester.pumpAndSettle();
    expect(find.text("Move library here"), findsNothing);
    await tester.pump(const Duration(seconds: 15));
  });

  for (final (name, size) in [
    ("wide", const Size(1540, 2000)),
    ("narrow", const Size(1100, 3200)),
  ]) {
    for (final theme in ["light", "dark"]) {
      testWidgets("desktop settings fit a $name window in $theme", (
        tester,
      ) async {
        final app = await pumpShell(
          tester,
          mobile: false,
          size: size,
          theme: theme,
        );
        app.openPanel(AppPanel.settings);
        await tester.pumpAndSettle();
        await shoot(tester, "desktop_settings_${name}_$theme");
      });
    }
  }

  for (final (name, width) in [("phone", 390.0), ("small_phone", 320.0)]) {
    for (final theme in ["light", "dark"]) {
      testWidgets("mobile settings fit a $name with every section open in "
          "$theme", (tester) async {
        await pumpShell(
          tester,
          mobile: true,
          size: Size(width, 7000),
          theme: theme,
        );
        await tester.tap(find.byTooltip("Settings"));
        await tester.pumpAndSettle();
        await shoot(tester, "mobile_settings_collapsed_${name}_$theme");
        for (final section in [
          "Appearance",
          "Sound",
          "Downloads",
          "Music source",
          "Scrobbling",
          "Maintenance",
          "Data management",
        ]) {
          final title = find.text(section);
          await tester.ensureVisible(title);
          await tester.pumpAndSettle();
          await tester.tap(title);
          await tester.pumpAndSettle();
        }
        await shoot(tester, "mobile_settings_${name}_$theme");
      });
    }
  }

  testWidgets("Maintenance says which engine versions this release supports", (
    tester,
  ) async {
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1540, 960),
    );
    app.openPanel(AppPanel.settings);
    await tester.pumpAndSettle();
    for (final info in [ytDlpRuntimeInfo, ytMusicRuntimeInfo]) {
      expect(
        find.textContaining(
          "supports ${info.label} ${info.supported}",
          skipOffstage: false,
        ),
        findsOneWidget,
      );
    }
  });

  testWidgets("an accent is chosen from its swatch and marked as chosen", (
    tester,
  ) async {
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1540, 960),
    );
    app.openPanel(AppPanel.settings);
    await tester.pumpAndSettle();
    expect(app.settings.accentColor, isNot("rose"));
    final semantics = tester.ensureSemantics();

    await tester.tap(find.byTooltip("Rose"));
    await tester.pumpAndSettle();

    expect(app.services.store.settings.accentColor, "rose");
    expect(find.text("Rose"), findsOneWidget);
    expect(find.byIcon(Icons.check_rounded), findsOneWidget);
    expect(
      tester.getSemantics(find.byTooltip("Rose")),
      isSemantics(
        label: "Rose",
        isButton: true,
        hasSelectedState: true,
        isSelected: true,
      ),
    );
    semantics.dispose();
  });

  for (final mobile in [false, true]) {
    testWidgets(
      "${mobile ? "mobile" : "desktop"} data actions each ask first",
      (tester) async {
        final app = await pumpShell(
          tester,
          mobile: mobile,
          size: mobile ? const Size(320, 844) : const Size(1540, 960),
        );
        if (mobile) {
          await tester.tap(find.byTooltip("Settings"));
          await tester.pumpAndSettle();
          final section = find.text("Data management");
          await tester.ensureVisible(section);
          await tester.pumpAndSettle();
          await tester.tap(section);
        } else {
          app.openPanel(AppPanel.settings);
        }
        await tester.pumpAndSettle();
        final tracks = app.services.manager.listTracks().length;
        for (final action in [
          "Clear library",
          "Clear playlists",
          "Reset settings",
          "Reset everything",
        ]) {
          final button = find.text(action);
          await tester.scrollUntilVisible(
            button,
            200,
            scrollable: find.byType(Scrollable).last,
          );
          await tester.pumpAndSettle();
          await tester.tap(button);
          await tester.pumpAndSettle();
          expect(find.text("$action?"), findsOneWidget);
          await tester.tap(find.text("Cancel"));
          await tester.pumpAndSettle();
        }
        expect(app.services.manager.listTracks().length, tracks);
      },
    );
  }

  testWidgets("desktop screens render", (tester) async {
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1540, 960),
    );
    await shoot(tester, "desktop_home");
    for (final (index, name) in [
      (1, "search"),
      (2, "library"),
      (3, "playlists"),
    ]) {
      app.navigate(index);
      await shoot(tester, "desktop_$name");
    }
    app.playlists.openPlaylist(app.services.manager.listPlaylists().single.id);
    await shoot(tester, "desktop_playlist_detail");
    app.playlists.openPlaylist(favoritesPlaylistId);
    await shoot(tester, "desktop_favorites");
    for (final panel in [
      AppPanel.queue,
      AppPanel.lyrics,
      AppPanel.downloads,
      AppPanel.settings,
    ]) {
      app.openPanel(panel);
      await shoot(tester, "desktop_${panel.name}");
    }
  });

  testWidgets("a smart playlist is made from its dialog and follows its "
      "rules", (tester) async {
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1540, 960),
    );
    app.navigate(3);
    await tester.pumpAndSettle();
    await tester.tap(find.text("Smart playlist"));
    await tester.pumpAndSettle();
    expect(find.text("New smart playlist"), findsOneWidget);
    // The first template names the playlist and fills in the rules.
    expect(find.text("Most played this month"), findsWidgets);
    await tester.tap(find.byType(DropdownButtonFormField<int>).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text("Every matching track").last);
    await tester.pumpAndSettle();
    await tester.tap(find.text("Create"));
    await tester.pumpAndSettle();
    final id = app.playlists.selectedPlaylistId!;
    expect(PlaylistsController.isSmart(id), isTrue);
    final saved = app.playlists.smartPlaylist(id)!;
    expect(saved.name, "Most played this month");
    expect(saved.rules.playedWithinDays, 30);
    expect(saved.rules.trackLimit, 0);
    expect(find.text("SMART PLAYLIST"), findsOneWidget);
    expect(find.text("Edit rules"), findsOneWidget);
    expect(find.text("Add tracks"), findsNothing);
    await shoot(tester, "desktop_smart_playlist");

    // Rules that need no listens show every library track at once.
    app.playlists.updateSmart(
      id,
      name: "Newest",
      rules: const SmartPlaylistRules(order: SmartPlaylistOrder.recentlyAdded),
    );
    await tester.pumpAndSettle();
    final newest = app.services.manager.listTracks();
    expect(app.playlists.playlist(id).trackIds, [
      for (final track in newest) track.id,
    ]);
    expect(find.text(newest.first.displayTitle), findsWidgets);
    // Its order is the rules', so nothing reorders it.
    app.playlists.reorder(id, 0, 2);
    expect(app.playlists.playlist(id).trackIds.first, newest.first.id);
    expect(() => app.playlists.addTrack(id, newest.first.id), throwsStateError);

    app.playlists.delete(id);
    await tester.pumpAndSettle();
    expect(app.playlists.exists(id), isFalse);
    expect(app.smartPlaylists.list(), isEmpty);
  });

  testWidgets("mobile shows a smart playlist and offers a new one", (
    tester,
  ) async {
    final app = await pumpShell(
      tester,
      mobile: true,
      size: const Size(390, 844),
    );
    app.navigate(3);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip("Actions for Playlist actions"));
    await tester.pumpAndSettle();
    await tester.tap(find.text("New smart playlist"));
    await tester.pumpAndSettle();
    // The dialog's rules fit a phone; it scrolls if they don't.
    expect(find.text("Start from"), findsOneWidget);
    await shoot(tester, "mobile_smart_playlist_dialog");
    await tester.tap(find.text("Cancel"));
    await tester.pumpAndSettle();
    expect(app.smartPlaylists.list(), isEmpty);
    final id = app.playlists.createSmart(
      "Newest",
      const SmartPlaylistRules(order: SmartPlaylistOrder.recentlyAdded),
    );
    await tester.pumpAndSettle();
    expect(app.playlists.selectedPlaylistId, id);
    expect(find.text("Newest"), findsWidgets);
    expect(find.textContaining("recently added first"), findsOneWidget);
    expect(find.textContaining("Drag a track to reorder"), findsNothing);
    await shoot(tester, "mobile_smart_playlist");
  });

  testWidgets("Stop is offered only while something is loaded", (tester) async {
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1540, 960),
    );
    final context = tester.element(find.byType(DesktopPlayerBar));
    MenuAction stop() => currentTrackActions(context, app).last;
    final queue = List.of(app.playback.queue.items);
    expect(queue, isNotEmpty);
    expect(stop().label, "Stop playback");
    expect(stop().enabled, isFalse);

    app.playback.toggle();
    await tester.pump();
    expect(stop().enabled, isTrue);

    stop().onSelected();
    await tester.pump();
    expect(stop().enabled, isFalse);
    expect(app.playback.queue.items, queue);
    // The real engine has no decoder here; let its calls time out.
    await tester.pump(const Duration(seconds: 13));
  });

  test("shuffling the queue offers to put it back", () async {
    final app = await _app(root, mobile: false);
    addTearDown(app.close);
    final messages = <AppMessage>[];
    final subscription = app.messages.listen(messages.add);
    addTearDown(subscription.cancel);
    final before = List.of(app.playback.queue.items);
    final current = app.playback.currentTrackId;

    app.shuffleQueue();
    await Future<void>.delayed(Duration.zero);

    expect(app.playback.currentTrackId, current);
    expect(app.playback.queue.currentIndex, 0);
    final (label, undo) = messages.single.action!;
    expect(label, "Undo");
    undo();
    expect(app.playback.queue.items, before);
    expect(app.playback.currentTrackId, current);
  });

  testWidgets("a track can go to a playlist picked or made from its menu", (
    tester,
  ) async {
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1540, 960),
    );
    final track = app.services.manager.listTracks().first;
    final existing = app.services.manager.listPlaylists().single;
    Future<void> pick() async {
      showPlaylistPicker(
        tester.element(find.byType(DesktopShell)),
        app,
        title: "Add to playlist",
        onChosen: (id) => app.playlists.addTrack(id, track.id),
      );
      await tester.pumpAndSettle();
    }

    await pick();
    await tester.tap(find.text("New playlist…"));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, "Fresh");
    await tester.tap(find.text("Create"));
    await tester.pumpAndSettle();
    final fresh = app.services.manager.listPlaylists().firstWhere(
      (playlist) => playlist.name == "Fresh",
    );
    expect(fresh.trackIds, [track.id]);
    expect(app.playlists.selectedPlaylistId, isNull);

    await pick();
    expect(find.text(existing.name), findsWidgets);
    await tester.tap(find.text("Fresh").last);
    await tester.pumpAndSettle();
    expect(app.services.manager.getPlaylist(fresh.id).trackIds, [track.id]);
  });

  testWidgets("Select all picks only the tracks a search shows", (
    tester,
  ) async {
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1540, 960),
    );
    final playlist = app.services.manager.getPlaylist(
      app.playlists.create("Empty", open: false),
    );
    showBulkAddTracksDialog(
      tester.element(find.byType(DesktopShell)),
      app,
      playlist,
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, "weightless");
    await tester.pumpAndSettle();
    await tester.tap(find.text("Select all 1 shown"));
    await tester.pumpAndSettle();
    await tester.tap(find.text("Add selected"));
    await tester.pumpAndSettle();
    final added = app.services.manager.getPlaylist(playlist.id).trackIds;
    expect(added, hasLength(1));
    expect(app.services.manager.getTrack(added.single).title, "Weightless");
  });

  /// Adds [count] tracks named "Extra <n>" to the library.
  Future<List<String>> addTracks(
    WidgetTester tester,
    MelodyApp app,
    int count,
  ) async => (await tester.runAsync(() async {
    final manager = app.services.manager;
    final ids = <String>[];
    for (var index = 0; index < count; index++) {
      final path = p.join(manager.musicFolder, "Extra $index.mp3");
      await File(path).writeAsString("Extra $index");
      ids.add(await manager.addTrack(path, title: "Extra $index"));
    }
    app.touchLibrary();
    return ids;
  }))!;

  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets("a long library scrolls instead of paging", (tester) async {
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1540, 960),
    );
    await addTracks(tester, app, 120);
    app.navigate(2);
    await settle(tester);
    expect(find.text("Next"), findsNothing);
    expect(find.byType(LibraryTrackRow).evaluate().length, lessThan(40));
    // The oldest tracks are last, in view after a long scroll.
    await tester.dragUntilVisible(
      find.text("Extra 0"),
      find.byType(ListView).last,
      const Offset(0, -2000),
    );
    expect(find.text("Extra 0"), findsOneWidget);
  });

  testWidgets("the library can pick several tracks to act on", (tester) async {
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1540, 960),
    );
    app.navigate(2);
    await settle(tester);
    final library = app.library;
    await tester.tap(find.byTooltip("Select tracks"));
    await settle(tester);
    expect(library.selecting, isTrue);
    await tester.tap(find.text("Clair de Lune"));
    await tester.tap(find.text("Midnight City"));
    await settle(tester);
    expect(find.text("2 selected"), findsOneWidget);
    await tester.tap(find.text("Clair de Lune"));
    await settle(tester);
    expect(find.text("1 selected"), findsOneWidget);

    await tester.tap(find.text("Select all"));
    await settle(tester);
    expect(find.text("3 selected"), findsOneWidget);
    final queued = app.playback.queue.items.length;
    await tester.tap(find.byTooltip("Add to queue"));
    await settle(tester);
    expect(app.playback.queue.items, hasLength(queued + 3));
    expect(library.selecting, isFalse);
    await tester.pump(const Duration(seconds: 13));
  });

  test("deleting the selected tracks removes them and their files", () async {
    final app = await _app(root, mobile: false);
    addTearDown(app.close);
    final manager = app.services.manager;
    final ids = List.of(app.library.visibleIds());
    final paths = [for (final id in ids.take(2)) manager.trackPath(id)];
    app.library
      ..startSelecting(ids[0])
      ..toggleSelected(ids[1]);

    await app.library.deleteSelected();

    expect(manager.counts().$1, ids.length - 2);
    expect(manager.hasTrack(ids[2]), isTrue);
    for (final path in paths) {
      expect(File(path).existsSync(), isFalse);
    }
    expect(app.library.selecting, isFalse);
    expect(app.library.selected, isEmpty);
  });

  testWidgets("a mobile row starts selecting on a long press", (tester) async {
    final app = await pumpShell(
      tester,
      mobile: true,
      size: const Size(420, 900),
    );
    app.navigate(2);
    await settle(tester);
    await tester.longPress(find.text("Clair de Lune"));
    await settle(tester);
    expect(app.library.selecting, isTrue);
    expect(find.text("1 selected"), findsOneWidget);
    await tester.tap(find.text("Midnight City"));
    await settle(tester);
    expect(find.text("2 selected"), findsOneWidget);
  });

  testWidgets("a track's title and artist can be edited", (tester) async {
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1540, 960),
    );
    final track = app.services.manager.listTracks().first;
    showEditTrackDialog(tester.element(find.byType(DesktopShell)), app, track);
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, "Title"), "");
    await tester.tap(find.text("Save"));
    await tester.pumpAndSettle();
    // An empty title is refused, and the dialog stays open to say so.
    expect(find.text("Song title cannot be empty"), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextField, "Title"), "New name");
    await tester.enterText(find.widgetWithText(TextField, "Artist"), "Someone");
    await tester.tap(find.text("Save"));
    await tester.pumpAndSettle();
    expect(app.services.manager.getTrack(track.id).title, "New name");
    expect(app.services.library.details(track.id).uploader, "Someone");
  });

  testWidgets("the queue opens at the current track and finds rows", (
    tester,
  ) async {
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1540, 960),
    );
    final ids = await addTracks(tester, app, 200);
    final queue = app.playback.queue
      ..items = ids
      ..currentIndex = 150;
    app.openPanel(AppPanel.queue);
    await settle(tester);
    await tester.pump();
    expect(find.widgetWithText(TrackListRow, "Extra 150"), findsOneWidget);
    expect(find.widgetWithText(TrackListRow, "Extra 0"), findsNothing);

    await tester.enterText(
      find.widgetWithText(TextField, "Find in the queue"),
      "Extra 7",
    );
    await settle(tester);
    expect(find.widgetWithText(TrackListRow, "Extra 7"), findsOneWidget);
    expect(find.widgetWithText(TrackListRow, "Extra 150"), findsNothing);
    // A found row still plays from its real place in the queue.
    final row = tester.widget<TrackListRow>(
      find.widgetWithText(TrackListRow, "Extra 7"),
    );
    row.onPlay!();
    expect(queue.currentIndex, 7);
    await tester.pump(_loadsGiveUp);
  });

  testWidgets("a playlist finds rows and keeps their real places", (
    tester,
  ) async {
    final app = await pumpShell(
      tester,
      mobile: true,
      size: const Size(420, 900),
    );
    final ids = await addTracks(tester, app, 60);
    final playlist = app.services.manager.createPlaylist("Long");
    app.services.manager.addTracksToPlaylist(playlist, ids);
    app.playlists.openPlaylist(playlist);
    await settle(tester);
    await tester.enterText(
      find.widgetWithText(TextFormField, "Find in this playlist"),
      "Extra 42",
    );
    await settle(tester);
    expect(find.widgetWithText(TrackRow, "Extra 42"), findsOneWidget);
    expect(find.widgetWithText(TrackRow, "Extra 0"), findsNothing);
    await tester.tap(find.widgetWithText(TrackRow, "Extra 42"));
    await settle(tester);
    expect(app.playback.queue.items, ids);
    expect(app.playback.queue.currentIndex, 42);
    await tester.pump(_loadsGiveUp);
  });

  testWidgets("a library row plays the list from there", (tester) async {
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1540, 960),
    );
    app.navigate(2);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final ids = app.library.visibleIds();
    app.playback.queue.replace([ids.first]);

    app.library.playFrom(1);

    expect(app.playback.queue.items, ids);
    expect(app.playback.currentTrackId, ids[1]);
    await tester.pump(_loadsGiveUp);
  });

  testWidgets("Reset everything says it deletes the library's audio", (
    tester,
  ) async {
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1540, 960),
    );
    app.openPanel(AppPanel.settings);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(
      find.textContaining(
        "delete every downloaded and imported audio file",
        skipOffstage: false,
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining("Audio files", skipOffstage: false),
      findsNothing,
    );
  });

  testWidgets("scrolling lyrics by hand stops following playback", (
    tester,
  ) async {
    final transport = FakeWorkerTransport()
      ..ytMusicResults["get_lyrics"] = {
        "lyrics": [
          for (var line = 0; line < 60; line++)
            {
              "text": line == 1 ? "" : "Line $line",
              "start_time": line * 2000,
              "end_time": line * 2000 + 2000,
            },
        ],
        "source": "Source: Test",
      };
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1540, 960),
      transport: transport,
    );
    app.openPanel(AppPanel.lyrics);
    await tester.pump();
    // Saved lyrics are read from disk, which needs real async time.
    for (var attempt = 0; attempt < 50; attempt++) {
      if (find.text("Line 0").evaluate().isNotEmpty) break;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    // A blank timed line is an instrumental break.
    expect(find.text("♪"), findsOneWidget);
    expect(find.text("Back to current line"), findsNothing);

    // Playback is at 64 s, so line 32 is the one in view.
    await tester.drag(find.text("Line 32"), const Offset(0, 300));
    await tester.pumpAndSettle();
    expect(find.text("Back to current line"), findsOneWidget);

    await tester.tap(find.text("Back to current line"));
    await tester.pumpAndSettle();
    expect(find.text("Back to current line"), findsNothing);
  });

  for (final mobile in [false, true]) {
    testWidgets("${mobile ? "mobile" : "desktop"} messages leave the player "
        "controls uncovered", (tester) async {
      await pumpShell(
        tester,
        mobile: mobile,
        size: mobile ? const Size(390, 844) : const Size(1540, 960),
      );
      final shell = find.byType(mobile ? MobileShell : DesktopShell);
      ScaffoldMessenger.of(
        tester.element(shell),
      ).showSnackBar(const SnackBar(content: Text("Now playing: Weightless")));
      await tester.pump(const Duration(milliseconds: 500));

      final player = find.byType(mobile ? MiniPlayer : DesktopPlayerBar);
      expect(
        tester.getRect(find.byType(SnackBar)).bottom,
        lessThanOrEqualTo(tester.getRect(player).top),
      );
    });
  }

  for (final mobile in [false, true]) {
    testWidgets("${mobile ? "mobile" : "desktop"} audio formats explain "
        "themselves", (tester) async {
      final app = await pumpShell(
        tester,
        mobile: mobile,
        size: mobile ? const Size(390, 844) : const Size(1540, 960),
      );
      if (mobile) {
        await tester.tap(find.byTooltip("Settings"));
        await tester.pumpAndSettle();
        await tester.tap(find.text("Downloads"));
      } else {
        app.openPanel(AppPanel.settings);
      }
      await tester.pumpAndSettle();
      final field = find.text(DownloadFormat.mp3.label);
      await tester.ensureVisible(field);
      await tester.pumpAndSettle();
      // The closed field explains the current choice.
      expect(find.text(DownloadFormat.mp3.reason), findsOneWidget);
      await shoot(
        tester,
        "${mobile ? "mobile" : "desktop"}_audio_format_field",
      );
      await tester.tap(field);
      await tester.pumpAndSettle();
      for (final format in DownloadFormat.values) {
        expect(find.text(format.reason), findsWidgets);
      }
      await shoot(tester, "${mobile ? "mobile" : "desktop"}_audio_formats");
    });

    testWidgets("${mobile ? "mobile" : "desktop"} playback draws only when the "
        "position visibly moves", (tester) async {
      final app = await pumpShell(
        tester,
        mobile: mobile,
        size: mobile ? const Size(390, 844) : const Size(1540, 960),
      );
      // The library, not Home, whose recommendations never load here.
      app.navigate(2);
      if (mobile) {
        await tester.tap(find.byTooltip("Open Now Playing"));
      }
      final trackId = app.playback.currentTrackId!;
      app.playback.onNativeReattach(
        AudioEngineSnapshot(
          generation: 0,
          trackId: trackId,
          source: app.services.manager.trackPath(trackId),
          position: const Duration(seconds: 64),
          duration: const Duration(seconds: 200),
          playing: true,
        ),
      );
      await tester.pumpAndSettle();
      expect(app.positionAdvancing, isTrue);
      // A per-frame ticker would already have asked for the next frame.
      expect(tester.binding.hasScheduledFrame, isFalse);
      // The position's update repaints its own layer, not the window.
      var painted = 0;
      debugProfilePaintsEnabled = true;
      debugOnProfilePaint = (_) => painted++;
      app.playback.onPosition(65000);
      await tester.pump();
      debugProfilePaintsEnabled = false;
      debugOnProfilePaint = null;
      expect(painted, lessThan(60));
      expect(find.text("1:05"), findsWidgets);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });
  }

  for (final mobile in [false, true]) {
    testWidgets("${mobile ? "mobile" : "desktop"} Low Power Mode follows the "
        "system's battery saver until Settings turns it off", (tester) async {
      final app = await pumpShell(
        tester,
        mobile: mobile,
        size: mobile ? const Size(390, 844) : const Size(1540, 960),
        systemSaving: true,
      );
      await tester.runAsync(() => pumpEventQueue());
      await tester.pump();
      expect(app.lowPower, isTrue);
      expect(app.playback.positionSaveInterval, const Duration(seconds: 30));
      expect(app.services.downloads.workerLimit, 1);
      expect(app.services.loudness.deferred, isTrue);
      expect(app.power.value.pixelProgress, isFalse);

      // Off screen, the position is saved at once and reports slow down.
      app.lifecycleChanged(AppLifecycleState.hidden);
      expect(app.power.value.visible, isFalse);
      expect(
        app.power.value.positionReportInterval,
        const Duration(seconds: 5),
      );
      app.lifecycleChanged(AppLifecycleState.resumed);

      if (mobile) {
        await tester.tap(find.byTooltip("Settings"));
        await tester.pumpAndSettle();
        final section = find.text("Power");
        await tester.ensureVisible(section);
        await tester.pumpAndSettle();
        await tester.tap(section);
      } else {
        app.openPanel(AppPanel.settings);
      }
      await tester.pumpAndSettle();
      final status = find.text(
        "Low Power Mode is on: the system is saving power.",
      );
      await tester.scrollUntilVisible(
        status,
        200,
        scrollable: find.byType(Scrollable).last,
      );
      expect(status, findsOneWidget);

      final field = find.widgetWithText(
        DropdownButtonFormField<String>,
        "Low Power Mode",
      );
      await tester.ensureVisible(field);
      await tester.pumpAndSettle();
      await tester.tap(field);
      await tester.pumpAndSettle();
      await tester.tap(find.text("Off").last);
      await tester.pumpAndSettle();

      expect(app.settings.lowPowerMode, LowPowerSetting.off);
      expect(app.services.store.settings.lowPowerMode, LowPowerSetting.off);
      expect(app.lowPower, isFalse);
      expect(app.playback.positionSaveInterval, const Duration(seconds: 5));
      expect(app.services.downloads.workerLimit, isNull);
      expect(app.services.loudness.deferred, isFalse);
      expect(find.text("Low Power Mode is off."), findsOneWidget);
    });
  }

  for (final mobile in [false, true]) {
    final layout = mobile ? "mobile" : "desktop";
    testWidgets("$layout search offers recent searches", (tester) async {
      final app = await pumpShell(
        tester,
        mobile: mobile,
        size: mobile ? const Size(390, 844) : const Size(1540, 960),
      );
      final search = app.search;
      for (final query in ["old tune", "lofi beats", "night drive"]) {
        app.services.store.addSearch(query);
      }
      app.navigate(1);
      await tester.pumpAndSettle();
      expect(find.text("Recent searches"), findsOneWidget);
      await shoot(tester, "${layout}_recent_searches");

      await tester.tap(
        find.byTooltip("Remove from recent searches").last, // "old tune"
      );
      await tester.pumpAndSettle();
      expect(find.text("old tune"), findsNothing);
      expect(search.recentSearches, ["night drive", "lofi beats"]);

      await tester.tap(find.text("lofi beats"));
      await tester.pump();
      for (var attempt = 0; attempt < 50 && search.busy; attempt++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(search.queryText, "lofi beats");
      expect(find.text("Recent searches"), findsNothing);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        "lofi beats",
      );
      expect(search.recentSearches.first, "lofi beats");

      await tester.tap(find.byTooltip("Clear search"));
      await tester.pumpAndSettle();
      expect(search.queryText, isEmpty);
      expect(search.results, isEmpty);
      expect(find.text("Recent searches"), findsOneWidget);

      await tester.tap(find.text("Clear all"));
      await tester.pumpAndSettle();
      expect(search.recentSearches, isEmpty);
      expect(find.text("Recent searches"), findsNothing);
    });
  }

  group("the music source", () {
    Map<String, Object?> listing(String target, Map options) => {
      "entries": [
        {
          "id": "videoidabcd",
          "title": "Live at the park",
          "channel": "A channel",
          "duration": 240,
        },
      ],
    };

    for (final mobile in [false, true]) {
      testWidgets("is chosen in Settings on ${mobile ? "mobile" : "desktop"}, "
          "with its limits explained", (tester) async {
        final app = await pumpShell(
          tester,
          mobile: mobile,
          size: mobile ? const Size(390, 844) : const Size(1540, 960),
        );
        if (mobile) {
          await tester.tap(find.byTooltip("Settings"));
          await tester.pumpAndSettle();
          final section = find.text("Music source");
          await tester.ensureVisible(section);
          await tester.pumpAndSettle();
          await tester.tap(section);
        } else {
          app.openPanel(AppPanel.settings);
        }
        await tester.pumpAndSettle();
        final limits = find.textContaining("With regular YouTube, searches");
        await tester.scrollUntilVisible(
          limits,
          200,
          scrollable: find.byType(Scrollable).last,
        );
        expect(limits, findsOneWidget);
        final text = tester.widget<Text>(limits).data!;
        for (final limit in [
          "covers",
          "incomplete",
          "duplicates",
          "Lyrics",
          "region",
        ]) {
          expect(text, contains(limit));
        }

        final field = find.widgetWithText(
          DropdownButtonFormField<String>,
          "Search and download from",
        );
        await tester.ensureVisible(field);
        await tester.pumpAndSettle();
        await tester.tap(field);
        await tester.pumpAndSettle();
        await tester.tap(find.text("YouTube").last);
        await tester.pumpAndSettle();

        expect(app.settings.musicSource, MusicSource.youtube);
        expect(app.services.store.settings.musicSource, MusicSource.youtube);
      });
    }

    testWidgets("switching keeps the library, playlists, and queue", (
      tester,
    ) async {
      final app = await pumpShell(
        tester,
        mobile: false,
        size: const Size(1540, 960),
      );
      final manager = app.services.manager;
      final tracks = [for (final track in manager.listTracks()) track.id];
      final sources = [for (final track in manager.listTracks()) track.source];
      final playlists = manager.listPlaylists().length;
      final queue = List.of(app.playback.queue.items);
      final current = app.playback.currentTrackId;

      app.settingsControls.update(
        (next) => next.musicSource = MusicSource.youtube,
      );
      await tester.pump();

      expect([for (final track in manager.listTracks()) track.id], tracks);
      expect([for (final track in manager.listTracks()) track.source], sources);
      expect(manager.listPlaylists(), hasLength(playlists));
      expect(app.playback.queue.items, queue);
      expect(app.playback.currentTrackId, current);
    });

    testWidgets("search follows it, and says which it uses", (tester) async {
      final transport = FakeWorkerTransport()..onExtract = listing;
      final app = await pumpShell(
        tester,
        mobile: false,
        size: const Size(1540, 960),
        transport: transport,
      );
      final search = app.search;
      app.navigate(1);
      await tester.pumpAndSettle();
      expect(find.text("Find songs on YouTube Music."), findsOneWidget);
      expect(search.sourceNote, isNull);

      await tester.runAsync(() => search.searchAgain("park"));
      await tester.pump();
      expect(search.results.single.source, "YouTube Music");
      expect(
        transport.sent.where((frame) => frame["op"] == "extract"),
        isEmpty,
      );

      app.settingsControls.update(
        (next) => next.musicSource = MusicSource.youtube,
      );
      await tester.pumpAndSettle();
      // Results of the previous source are gone; the typed text is kept.
      expect(search.results, isEmpty);
      expect(search.queryText, isEmpty);
      expect(search.draft, "park");
      expect(find.textContaining("Searching regular YouTube"), findsOneWidget);

      await tester.runAsync(() => search.searchAgain("park"));
      await tester.pumpAndSettle();
      expect(search.results.single.title, "Live at the park");
      expect(search.results.single.source, "YouTube");
      expect(find.textContaining("A channel · YouTube"), findsOneWidget);
    });

    testWidgets("a failed search is reported, and the next one can work", (
      tester,
    ) async {
      final transport = FakeWorkerTransport()
        ..onExtract = (_, _) => throw Exception("Video unavailable");
      final app = await pumpShell(
        tester,
        mobile: false,
        size: const Size(1540, 960),
        transport: transport,
      );
      app.settingsControls.update(
        (next) => next.musicSource = MusicSource.youtube,
      );
      final search = app.search;
      await tester.runAsync(() => search.searchAgain("park"));
      await tester.pump();
      expect(search.results, isEmpty);
      expect(search.error, contains("not available"));
      expect(search.busy, isFalse);

      transport.onExtract = listing;
      await tester.runAsync(() => search.searchAgain("park"));
      await tester.pump();
      expect(search.error, isNull);
      expect(search.results, hasLength(1));
    });

    for (final mobile in [false, true]) {
      final layout = mobile ? "mobile" : "desktop";

      testWidgets("the $layout search button swaps it and searches again", (
        tester,
      ) async {
        final transport = FakeWorkerTransport()..onExtract = listing;
        final app = await pumpShell(
          tester,
          mobile: mobile,
          size: mobile ? const Size(390, 844) : const Size(1540, 960),
          transport: transport,
        );
        final search = app.search;
        app.navigate(1);
        await tester.pumpAndSettle();
        await tester.runAsync(() => search.searchAgain("park"));
        await tester.pumpAndSettle();
        expect(search.results.single.source, "YouTube Music");
        await shoot(tester, "${layout}_search_source_music");

        final toYoutube = find.byTooltip(
          "Searching YouTube Music. Switch to YouTube",
        );
        expect(toYoutube, findsOneWidget);
        await tester.runAsync(() async {
          await tester.tap(toYoutube);
          await Future<void>.delayed(const Duration(milliseconds: 50));
        });
        await tester.pumpAndSettle();

        // Saved, as if chosen in Settings, and the search ran there.
        expect(app.settings.musicSource, MusicSource.youtube);
        expect(app.services.store.settings.musicSource, MusicSource.youtube);
        expect(search.results.single.source, "YouTube");
        expect(search.queryText, "park");
        expect(
          find.byTooltip("Searching YouTube. Switch to YouTube Music"),
          findsOneWidget,
        );
        await shoot(tester, "${layout}_search_source_youtube");
      });
    }

    testWidgets("the button waits for text that was not searched yet", (
      tester,
    ) async {
      final transport = FakeWorkerTransport()..onExtract = listing;
      final app = await pumpShell(
        tester,
        mobile: false,
        size: const Size(1540, 960),
        transport: transport,
      );
      final search = app.search;
      search.draft = "not searched";
      await tester.runAsync(search.swapSource);
      await tester.pump();
      expect(app.settings.musicSource, MusicSource.youtube);
      // Home may fetch its new mix; no search ran.
      expect(
        transport.sent.where(
          (frame) => "${frame["target"]}".startsWith("ytsearch"),
        ),
        isEmpty,
      );
      expect(search.draft, "not searched");

      final links = "https://youtu.be/aaaaaaaaaaa https://youtu.be/bbbbbbbbbbb";
      search
        ..draft = links
        ..queryText = links;
      await tester.runAsync(search.swapSource);
      await tester.pump();
      expect(app.settings.musicSource, MusicSource.youtubeMusic);
      expect(app.services.downloads.activeCount(), 0);
    });

    testWidgets("Settings and the button show the same source", (tester) async {
      final app = await pumpShell(
        tester,
        mobile: false,
        size: const Size(1540, 960),
      );
      app.openPanel(AppPanel.settings);
      await tester.pumpAndSettle();
      DropdownButtonFormField<String> field() => tester.widget(
        find.widgetWithText(
          DropdownButtonFormField<String>,
          "Search and download from",
        ),
      );
      final state = tester.state<FormFieldState<String>>(
        find.widgetWithText(
          DropdownButtonFormField<String>,
          "Search and download from",
        ),
      );
      expect(field().initialValue, "youtube_music");
      expect(state.value, "youtube_music");

      await tester.runAsync(app.search.swapSource);
      await tester.pumpAndSettle();
      expect(field().initialValue, "youtube");
      expect(state.value, "youtube");

      await tester.runAsync(app.search.swapSource);
      await tester.pumpAndSettle();
      expect(state.value, "youtube_music");
      expect(app.services.store.settings.musicSource, MusicSource.youtubeMusic);
    });

    testWidgets("Home fetches a new mix from it", (tester) async {
      final targets = <String>[];
      final transport = FakeWorkerTransport()
        ..onExtract = (target, options) {
          targets.add(target);
          return listing(target, options);
        };
      final app = await pumpShell(
        tester,
        mobile: false,
        size: const Size(1540, 960),
        transport: transport,
      );
      app.home.attach();
      addTearDown(app.home.detach);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      expect(targets, isEmpty);

      app.settingsControls.update(
        (next) => next.musicSource = MusicSource.youtube,
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      expect(targets.first, contains("list=RD"));
      expect(app.home.recommendations.single.source, "YouTube");
    });
  });

  testWidgets("mobile player follows swipes", (tester) async {
    final app = await pumpShell(
      tester,
      mobile: true,
      size: const Size(390, 844),
    );
    final playback = app.playback;
    final first = playback.currentTrackId;
    final mini = find.byTooltip("Open Now Playing");
    await tester.fling(mini, const Offset(-200, 0), 1000);
    await tester.pumpAndSettle();
    expect(playback.currentTrackId, isNot(first));

    await tester.fling(mini, const Offset(0, -200), 1000);
    await tester.pumpAndSettle();
    expect(find.byType(NowPlaying), findsOneWidget);

    await tester.fling(find.text("NOW PLAYING"), const Offset(0, 300), 1000);
    await tester.pumpAndSettle();
    expect(find.byType(NowPlaying), findsNothing);
    // The skipped-to track never loads here; let its load watchdog lapse.
    await tester.pump(_loadsGiveUp);
    await tester.pumpAndSettle();
  });

  testWidgets("what went wrong off screen waits for the user's return", (
    tester,
  ) async {
    final app = await pumpShell(
      tester,
      mobile: true,
      size: const Size(390, 844),
    );
    final shown = <String>[];
    final messages = app.messages.listen((message) => shown.add(message.text));
    addTearDown(messages.cancel);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    addTearDown(
      () => tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      ),
    );

    app
      ..showMessage("Added to the queue.")
      ..showMessage("3 songs downloaded.", keep: true)
      ..showError("It failed.");
    await tester.pump();
    expect(shown, isEmpty);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    app.resumed();
    await tester.pump();

    expect(shown, ["3 songs downloaded.", "It failed."]);
    await tester.pump(const Duration(seconds: 13));
  });

  for (final mobile in [false, true]) {
    testWidgets("the playing track has its actions (mobile: $mobile)", (
      tester,
    ) async {
      await pumpShell(
        tester,
        mobile: mobile,
        size: mobile ? const Size(390, 844) : const Size(1440, 900),
      );
      await tester.pump();
      if (mobile) {
        await tester.tap(find.byTooltip("Open Now Playing"));
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(
            of: find.byType(NowPlaying),
            matching: find.byIcon(Icons.more_vert_rounded),
          ),
        );
      } else {
        await tester.tap(
          find.descendant(
            of: find.byType(DesktopPlayerBar),
            matching: find.byTooltip("More actions"),
          ),
        );
      }
      await tester.pumpAndSettle();
      expect(find.text("Edit details"), findsOneWidget);
      await tester.pump(const Duration(seconds: 15));
    });

    testWidgets("a download only a newer engine can fix points to Settings "
        "(mobile: $mobile)", (tester) async {
      final app = await pumpShell(
        tester,
        mobile: mobile,
        size: mobile ? const Size(390, 844) : const Size(1440, 900),
        extraDownloads: [
          DownloadRecord(
            id: "stale",
            url: "https://youtu.be/yyyyyyyyyyy",
            title: "Stale engine",
            status: DownloadStatus.failed,
            error: "The download engine needs an update.",
            recovery: "update_downloader",
          ),
        ],
      );
      await tester.pump();
      if (mobile) {
        await tester.tap(find.byTooltip("Downloads"));
      } else {
        app.openPanel(AppPanel.downloads);
      }
      await tester.pumpAndSettle();
      expect(find.text("Open Settings"), findsOneWidget);

      await tester.tap(find.text("Open Settings"));
      await tester.pumpAndSettle();
      expect(app.activePanel.value, AppPanel.settings);
      await tester.pump(const Duration(seconds: 15));
    });
  }

  testWidgets("desktop shortcuts control playback but leave typing alone", (
    tester,
  ) async {
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1440, 900),
    );
    final playback = app.playback;
    playback.setVolume(50);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(playback.volume, 55);

    // In a text field, Ctrl+→ moves the caret instead of skipping.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(
      FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<EditableText>(),
      isNotNull,
    );
    final track = playback.currentTrackId;
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.sendKeyEvent(LogicalKeyboardKey.slash);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(playback.currentTrackId, track);
    expect(find.text("Keyboard shortcuts"), findsOneWidget);
    expect(find.text("Volume up"), findsOneWidget);
    await tester.tap(find.text("Close"));
    await tester.pumpAndSettle();
  });

  group("the desktop layout", () {
    Finder panel(AppPanel panel) =>
        find.byType(panel == AppPanel.lyrics ? LyricsPanel : QueuePanel);
    final edge = find.byKey(const ValueKey("panel edge"));

    /// Saved lyrics are read from disk, which needs real async time.
    Future<void> lyricsShown(WidgetTester tester) async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      for (var attempt = 0; attempt < 50; attempt++) {
        if (find.text("Line 0").evaluate().isNotEmpty) break;
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
    }

    Future<MelodyApp> pumpLyrics(WidgetTester tester, Size size) async {
      final app = await pumpShell(
        tester,
        mobile: false,
        size: size,
        theme: "dark",
        transport: FakeWorkerTransport()
          ..ytMusicResults["get_lyrics"] = {
            "lyrics": [
              for (var line = 0; line < 60; line++)
                {
                  "text": line == 33
                      ? "A much longer line that has to wrap beside the page"
                      : "Line $line",
                  "start_time": line * 2000,
                  "end_time": line * 2000 + 2000,
                },
            ],
            "source": "Source: Test",
          },
      );
      app.openPanel(AppPanel.lyrics);
      await lyricsShown(tester);
      return app;
    }

    DesktopLayout saved(MelodyApp app) =>
        app.services.store.settings.desktopLayout;

    testWidgets("resizes a panel by its edge, within the window", (
      tester,
    ) async {
      final app = await pumpLyrics(tester, const Size(1540, 960));
      await shoot(tester, "desktop_lyrics_side");
      final before = tester.getSize(panel(AppPanel.lyrics)).width;

      await tester.drag(edge, const Offset(-150, 0));
      await tester.pumpAndSettle();
      expect(tester.getSize(panel(AppPanel.lyrics)).width, before + 150);
      expect(saved(app).panelWidth, DesktopLayout.defaultPanelWidth + 150);
      // The queue opens at the same width.
      app.openPanel(AppPanel.queue);
      await tester.pumpAndSettle();
      expect(tester.getSize(panel(AppPanel.queue)).width, before + 150);

      // The page keeps a usable width, and so does the panel.
      await tester.drag(edge, const Offset(-2000, 0));
      await tester.pumpAndSettle();
      expect(find.byType(HomePage), findsOneWidget);
      expect(
        tester.getSize(find.byType(HomePage)).width,
        greaterThanOrEqualTo(400),
      );
      await tester.drag(edge, const Offset(2000, 0));
      await tester.pumpAndSettle();
      expect(saved(app).panelWidth, DesktopLayout.minPanelWidth);

      await tester.tap(edge);
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tap(edge);
      await tester.pumpAndSettle();
      expect(saved(app).panelWidth, DesktopLayout.defaultPanelWidth);
    });

    testWidgets("expands lyrics and leaves the queue beside the page", (
      tester,
    ) async {
      final app = await pumpLyrics(tester, const Size(1540, 960));
      double lineSize() =>
          tester.widget<Text>(find.text("Line 32")).style!.fontSize!;
      final small = lineSize();
      await tester.tap(find.byTooltip("Expand"));
      await lyricsShown(tester);
      await shoot(tester, "desktop_lyrics_expanded");
      expect(find.byType(HomePage), findsNothing);
      expect(lineSize(), greaterThan(small));
      expect(saved(app).lyrics, PanelPlacement.expanded);
      // The line being sung is in view, centered.
      final line = tester.getCenter(find.text("Line 32"));
      final area = tester.getRect(panel(AppPanel.lyrics));
      expect(line.dx, closeTo(area.center.dx, 1));
      expect(area.contains(line), isTrue);

      app.openPanel(AppPanel.queue);
      await tester.pumpAndSettle();
      expect(find.byType(HomePage), findsOneWidget);
      app.openPanel(AppPanel.lyrics);
      await lyricsShown(tester);
      expect(find.byType(HomePage), findsNothing);

      await tester.tap(find.byTooltip("Show beside the page"));
      await lyricsShown(tester);
      expect(find.byType(HomePage), findsOneWidget);
    });

    testWidgets("puts a panel beside the page only where both fit", (
      tester,
    ) async {
      final app = await pumpShell(
        tester,
        mobile: false,
        size: const Size(1040, 700),
      );
      app.openPanel(AppPanel.queue);
      await tester.pumpAndSettle();
      expect(find.byType(HomePage), findsNothing);
      await tester.tap(find.byTooltip("Show beside the page"));
      await tester.pumpAndSettle();
      // Every page still fits in the least it is left with.
      await tester.drag(edge, const Offset(-900, 0));
      await tester.pumpAndSettle();
      for (var page = 0; page < 4; page++) {
        app.navigate(page);
        await shoot(tester, "desktop_narrow_docked_$page");
        expect(tester.takeException(), isNull, reason: "page $page");
      }
      app.playlists.openPlaylist(app.services.manager.listPlaylists().last.id);
      await shoot(tester, "desktop_narrow_docked_playlist");
      expect(tester.takeException(), isNull);
      app.navigate(2);
      app.library.startSelecting();
      await shoot(tester, "desktop_narrow_docked_selecting");
      expect(tester.takeException(), isNull);
      app.library.stopSelecting();

      // Narrowing the window puts the panel over the page once they don't.
      for (final size in const [Size(980, 700), Size(800, 600)]) {
        tester.view.physicalSize = size;
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: "$size");
      }
      expect(edge, findsNothing);
      expect(find.byTooltip("Show beside the page"), findsNothing);
      expect(find.byTooltip("Expand"), findsNothing);
      expect(saved(app).queue, PanelPlacement.side);
    });

    testWidgets("shows only lyrics and the player bar in full window", (
      tester,
    ) async {
      final app = await pumpLyrics(tester, const Size(1540, 960));
      final sidebar = find.byTooltip("Settings (Ctrl+,)");
      expect(sidebar, findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.f11);
      await lyricsShown(tester);
      await shoot(tester, "desktop_lyrics_full");
      expect(sidebar, findsNothing);
      expect(find.byType(HomePage), findsNothing);
      expect(find.byType(DesktopPlayerBar), findsOneWidget);

      // Esc goes back a step at a time.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await lyricsShown(tester);
      expect(sidebar, findsOneWidget);
      expect(find.byType(HomePage), findsOneWidget);
      expect(panel(AppPanel.lyrics), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(panel(AppPanel.lyrics), findsNothing);

      // Going anywhere else brings the rest of the window back.
      for (final leave in [
        () => app.navigate(2),
        () => app.openPanel(AppPanel.settings),
        app.closePanel,
      ]) {
        app.toggleFullWindowLyrics();
        await lyricsShown(tester);
        expect(sidebar, findsNothing);
        leave();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(sidebar, findsOneWidget);
      }
    });

    testWidgets("steps the lyrics text size up to its limits", (tester) async {
      final app = await pumpLyrics(tester, const Size(1540, 960));
      for (final (tooltip, limit) in [
        ("Larger text", DesktopLayout.lyricsTextScales.last),
        ("Smaller text", DesktopLayout.lyricsTextScales.first),
      ]) {
        IconButton button() => tester.widget(
          find.ancestor(
            of: find.byTooltip(tooltip),
            matching: find.byType(IconButton),
          ),
        );
        while (button().onPressed != null) {
          await tester.tap(find.byTooltip(tooltip));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          // The line being sung stays in view as lines wrap anew.
          expect(
            tester
                .getRect(panel(AppPanel.lyrics))
                .contains(tester.getCenter(find.text("Line 32"))),
            isTrue,
          );
        }
        expect(saved(app).lyricsTextScale, limit);
        await shoot(tester, "desktop_lyrics_text_$limit");
      }
    });

    testWidgets("collapses the sidebar and resets from Settings", (
      tester,
    ) async {
      final app = await pumpShell(
        tester,
        mobile: false,
        size: const Size(1540, 960),
        theme: "dark",
      );
      await tester.tap(find.byTooltip("Collapse the sidebar"));
      await tester.pumpAndSettle();
      await shoot(tester, "desktop_sidebar_collapsed");
      expect(find.text("YOUR PLAYLISTS"), findsNothing);
      expect(saved(app).sidebarCollapsed, isTrue);
      await tester.tap(find.byTooltip("Expand the sidebar"));
      await tester.pumpAndSettle();
      expect(find.text("YOUR PLAYLISTS"), findsOneWidget);

      app.arrangeDesktop(
        (layout) => layout.copyWith(panelWidth: 600, sidebarCollapsed: true),
      );
      app.openPanel(AppPanel.settings);
      await tester.pumpAndSettle();
      await shoot(tester, "desktop_settings_layout");
      await tester.ensureVisible(find.text("Reset layout"));
      await tester.tap(find.text("Reset layout"));
      await tester.pumpAndSettle();
      expect(saved(app), const DesktopLayout());
      expect(find.text("YOUR PLAYLISTS"), findsOneWidget);
    });

    test("is read back as saved, and damaged values fall back", () {
      const layout = DesktopLayout(
        panelWidth: 612,
        lyrics: PanelPlacement.expanded,
        queue: PanelPlacement.side,
        lyricsTextScale: 140,
        sidebarCollapsed: true,
      );
      expect(DesktopLayout.fromJson(layout.toJson()), layout);
      expect(DesktopLayout.fromJson(null), const DesktopLayout());
      expect(
        DesktopLayout.fromJson({
          "panel_width": 5,
          "lyrics": "sideways",
          "queue": 3,
          "lyrics_text_scale": 133,
          "sidebar_collapsed": "yes",
        }),
        const DesktopLayout(panelWidth: DesktopLayout.minPanelWidth),
      );
      final settings = AppSettings(downloadDirectory: "/m");
      expect(settings.sameAs(settings.copy()), isTrue);
      expect(settings.sameAs(settings.copy()..desktopLayout = layout), isFalse);
    });
  });

  testWidgets("desktop sleep timer starts and turns off from its menu", (
    tester,
  ) async {
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1440, 900),
    );
    await tester.tap(find.byTooltip("Sleep timer"));
    await tester.pumpAndSettle();
    await tester.tap(find.text("30 minutes"));
    await tester.pumpAndSettle();
    expect(app.sleepTimer.active, isTrue);
    expect(find.byTooltip("Sleep timer: 30 min left"), findsOneWidget);

    await tester.tap(find.byTooltip("Sleep timer: 30 min left"));
    await tester.pumpAndSettle();
    await tester.tap(find.text("Turn off"));
    await tester.pumpAndSettle();
    expect(app.sleepTimer.active, isFalse);
  });

  testWidgets("queue edits offer an undo", (tester) async {
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1440, 900),
    );
    final messages = <AppMessage>[];
    final subscription = app.messages.listen(messages.add);
    addTearDown(subscription.cancel);
    final queue = app.playback.queue;
    final before = List.of(queue.items);
    expect(before.length, greaterThan(2));

    app.clearQueue();
    await tester.pump();
    expect(queue.items, [app.playback.currentTrackId]);
    expect(
      messages.last.text,
      "Cleared ${before.length - 1} tracks from the queue.",
    );
    messages.last.action!.$2();
    expect(queue.items, before);

    final removed = queue.currentIndex == 0 ? 1 : 0;
    app.removeFromQueue(removed);
    await tester.pump();
    expect(queue.items, hasLength(before.length - 1));
    messages.last.action!.$2();
    expect(queue.items, before);
  });

  testWidgets("narrow desktop window collapses the rail", (tester) async {
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1040, 700),
      theme: "dark",
    );
    await shoot(tester, "desktop_narrow_home");
    app.openPanel(AppPanel.queue);
    await shoot(tester, "desktop_narrow_queue");
  });

  testWidgets("mobile dark theme renders", (tester) async {
    final app = await pumpShell(
      tester,
      mobile: true,
      size: const Size(390, 844),
      theme: "dark",
    );
    await shoot(tester, "mobile_dark_home");
    app.navigate(3);
    app.playlists.openPlaylist(app.services.manager.listPlaylists().single.id);
    await shoot(tester, "mobile_dark_playlist_detail");
    await tester.tap(find.byTooltip("Open Now Playing"));
    await tester.pumpAndSettle();
    await shoot(tester, "mobile_dark_now_playing");
  });

  testWidgets("mobile playlist tracks reorder by dragging", (tester) async {
    final app = await pumpShell(
      tester,
      mobile: true,
      size: const Size(390, 844),
    );
    final playlist = app.services.manager.listPlaylists().single;
    final [first, second, third] = playlist.trackIds;
    app.navigate(3);
    app.playlists.openPlaylist(playlist.id);
    await tester.pumpAndSettle();

    final handles = find.byTooltip("Drag to reorder");
    expect(handles, findsNWidgets(3));
    final gesture = await tester.startGesture(tester.getCenter(handles.first));
    await tester.pump();
    // Past the middle of the last row: the drop slot after it.
    for (var step = 0; step < 10; step++) {
      await gesture.moveBy(const Offset(0, 16));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await gesture.up();
    await tester.pumpAndSettle();

    expect(app.services.manager.getPlaylist(playlist.id).trackIds, [
      second,
      third,
      first,
    ]);
  });

  testWidgets("Favorites lists favorites and can only be reordered", (
    tester,
  ) async {
    final app = await pumpShell(
      tester,
      mobile: true,
      size: const Size(390, 844),
    );
    final [first, second, third] = app.services.manager
        .listPlaylists()
        .single
        .trackIds;
    app.navigate(3);
    await tester.pumpAndSettle();
    // Listed first, before the user's playlists.
    expect(find.text("Favorites"), findsOneWidget);
    await tester.tap(find.text("Favorites"));
    await tester.pumpAndSettle();

    await shoot(tester, "mobile_favorites");
    expect(app.playlists.selectedPlaylistId, favoritesPlaylistId);
    expect(app.playlists.playlist(favoritesPlaylistId).trackIds, [
      third,
      first,
    ]);
    final handles = find.byTooltip("Drag to reorder");
    expect(handles, findsNWidgets(2));
    final gesture = await tester.startGesture(tester.getCenter(handles.first));
    await tester.pump();
    // Past the middle of the last row: the drop slot after it.
    for (var step = 0; step < 8; step++) {
      await gesture.moveBy(const Offset(0, 16));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await gesture.up();
    await tester.pumpAndSettle();
    expect(app.playlists.playlist(favoritesPlaylistId).trackIds, [
      first,
      third,
    ]);
    expect(find.byIcon(Icons.favorite_rounded), findsNWidgets(2));
    expect(
      playlistActions(
        tester.element(find.byType(Scaffold).first),
        app,
        app.playlists.playlist(favoritesPlaylistId),
      ).map((action) => action.label),
      ["Copy links", "Export playlist"],
    );
    expect(() => app.playlists.delete(favoritesPlaylistId), throwsStateError);
    expect(
      () => app.playlists.rename(favoritesPlaylistId, "Mine"),
      throwsStateError,
    );
    expect(
      () => app.playlists.addTrack(favoritesPlaylistId, second),
      throwsStateError,
    );

    await app.toggleFavorite(first);
    await tester.pumpAndSettle();
    expect(app.playlists.playlist(favoritesPlaylistId).trackIds, [third]);
    expect(find.byTooltip("Drag to reorder"), findsOneWidget);
    expect(find.byIcon(Icons.favorite_rounded), findsOneWidget);
  });

  test("queue drops land between the visible rows", () {
    // Rows 2 and 3 of the queue are hidden, e.g. deleted tracks.
    const rows = [0, 1, 4, 5];
    expect(queueDropSlot(rows, 0, 2), 5);
    expect(queueDropSlot(rows, 0, 3), 6);
    expect(queueDropSlot(rows, 3, 2), 4);
    expect(queueDropSlot(rows, 3, 0), 0);
  });

  /// Fills two weeks of listening and waits for the statistics to load.
  Future<void> showStatistics(WidgetTester tester, MelodyApp app) async {
    final tracks = app.services.manager.listTracks();
    final now = DateTime.now();
    for (var day = 0; day < 14; day++) {
      for (var play = 0; play < (day % 4) + 1; play++) {
        final track = tracks[(day + play) % tracks.length];
        app.services.store.recordListen(
          Listen(
            trackId: track.id,
            startedAt: now.subtract(Duration(days: day, minutes: play * 5)),
            listenedMs: 180000,
            durationMs: 200000,
            title: "A rather long song title number ${play + 1} of the day",
            artist: "Artist ${play + 1} with a long name",
            album: "Album ${day % 3}",
          ),
        );
      }
    }
    app.statistics.listened();
  }

  Future<void> statisticsLoaded(WidgetTester tester, MelodyApp app) async {
    await tester.pump();
    for (var attempt = 0; attempt < 200; attempt++) {
      if (app.statistics.stats != null && !app.statistics.loading) break;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(app.statistics.error, isNull);
    expect(app.statistics.stats, isNotNull);
  }

  for (final (name, size) in [
    ("wide", const Size(1540, 960)),
    ("narrow", const Size(1100, 760)),
  ]) {
    testWidgets("desktop statistics fit a $name window", (tester) async {
      final app = await pumpShell(tester, mobile: false, size: size);
      app.openPanel(AppPanel.statistics);
      await statisticsLoaded(tester, app);
      expect(app.statistics.stats!.listens, 0);
      await shoot(tester, "desktop_statistics_empty_$name");
      await showStatistics(tester, app);
      await statisticsLoaded(tester, app);
      expect(find.text("Top tracks"), findsOneWidget);
      await shoot(tester, "desktop_statistics_$name");
      await tester.tap(find.text("Month"));
      await statisticsLoaded(tester, app);
      await shoot(tester, "desktop_statistics_month_$name");
    });
  }

  for (final (name, size) in [
    ("phone", const Size(390, 844)),
    ("small_phone", const Size(320, 568)),
  ]) {
    testWidgets("mobile statistics fit a $name", (tester) async {
      final app = await pumpShell(tester, mobile: true, size: size);
      await showStatistics(tester, app);
      await tester.tap(find.byTooltip("Statistics"));
      await statisticsLoaded(tester, app);
      expect(find.text("Top tracks"), findsOneWidget);
      await shoot(tester, "mobile_statistics_$name");
    });
  }

  for (final mobile in [false, true]) {
    final layout = mobile ? "mobile" : "desktop";
    testWidgets("$layout Sound, Scrobbling, and Adjust loudness render", (
      tester,
    ) async {
      final app = await pumpShell(
        tester,
        mobile: mobile,
        size: mobile ? const Size(320, 3000) : const Size(1100, 3200),
      );
      if (mobile) {
        await tester.tap(find.byTooltip("Settings"));
        await tester.pumpAndSettle();
        for (final section in ["Sound", "Scrobbling"]) {
          final title = find.text(section);
          await tester.ensureVisible(title);
          await tester.pumpAndSettle();
          await tester.tap(title);
          await tester.pumpAndSettle();
        }
      } else {
        app.openPanel(AppPanel.settings);
        await tester.pumpAndSettle();
      }
      expect(find.text("Normalize loudness"), findsOneWidget);
      expect(find.text("Use equalizer"), findsOneWidget);
      // Normalization lives with the equalizer, not with Appearance.
      expect(find.text("STARTUP & PLAYBACK"), findsNothing);
      expect(find.text("ListenBrainz user token"), findsOneWidget);
      expect(find.text("1 kHz"), findsNothing);
      await shoot(tester, "${layout}_settings_sound");
      final bassBoost = find.text("Bass boost");
      await tester.ensureVisible(bassBoost);
      await tester.pumpAndSettle();
      await tester.tap(bassBoost);
      await tester.pumpAndSettle();
      expect(app.adjustments.equalizer.enabled, isTrue);
      expect(find.text("1 kHz"), findsOneWidget);
      if (mobile) {
        expect(find.text("Normalized · Equalizer: Bass boost"), findsOneWidget);
      }
      await shoot(tester, "${layout}_settings_equalizer");
      final track = app.services.manager.listTracks().first;
      unawaited(
        showVolumeAdjustment(
          tester.element(find.byType(Scaffold).first),
          app,
          track.id,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text("Adjust loudness"), findsOneWidget);
      // The dialog's actions share one row.
      expect(
        tester.getTopLeft(find.text("Save")).dy,
        tester.getTopLeft(find.text("Reset")).dy,
      );
      await shoot(tester, "${layout}_adjust_loudness");
    });
  }

  testWidgets("small phone fits Now Playing", (tester) async {
    await pumpShell(tester, mobile: true, size: const Size(320, 568));
    await tester.tap(find.byTooltip("Open Now Playing"));
    await tester.pumpAndSettle();
    await shoot(tester, "mobile_small_now_playing");
  });

  for (final (name, size) in [
    ("tablet", const Size(820, 1180)),
    ("landscape", const Size(844, 390)),
  ]) {
    testWidgets("$name fits the mobile screens", (tester) async {
      final app = await pumpShell(tester, mobile: true, size: size);
      await shoot(tester, "mobile_${name}_home");
      for (final index in [1, 2, 3]) {
        app.navigate(index);
        await tester.pump(const Duration(milliseconds: 400));
      }
      await tester.tap(find.byTooltip("Open Now Playing"));
      await tester.pumpAndSettle();
      await shoot(tester, "mobile_${name}_now_playing");
    });
  }

  testWidgets("mobile screens render", (tester) async {
    final app = await pumpShell(
      tester,
      mobile: true,
      size: const Size(390, 844),
    );
    await shoot(tester, "mobile_home");
    for (final (index, name) in [
      (1, "search"),
      (2, "library"),
      (3, "playlists"),
    ]) {
      app.navigate(index);
      await shoot(tester, "mobile_$name");
    }
    await tester.tap(find.byTooltip("Open Now Playing"));
    await tester.pumpAndSettle();
    await shoot(tester, "mobile_now_playing");
    await tester.tap(find.text("Queue"));
    await tester.pumpAndSettle();
    await shoot(tester, "mobile_queue");
    await tester.tap(find.byTooltip("Back"));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip("Lyrics"));
    await tester.pump();
    // Saved lyrics are read from disk, which needs real async time.
    for (var attempt = 0; attempt < 50; attempt++) {
      if (find.text("Second line").evaluate().isNotEmpty) break;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(find.text("Second line"), findsOneWidget);
    await shoot(tester, "mobile_lyrics");
    await tester.tap(find.byTooltip("Close lyrics"));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip("Close Now Playing"));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip("Settings"));
    await tester.pumpAndSettle();
    await shoot(tester, "mobile_settings");
    await tester.tap(find.text("Appearance"));
    await tester.pumpAndSettle();
    await shoot(tester, "mobile_settings_appearance");
  });

  for (final platform in [TargetPlatform.linux, TargetPlatform.android]) {
    testWidgets("song list headings line up with their columns on "
        "${platform.name}", (tester) async {
      // A button's own size differs between platforms.
      debugDefaultTargetPlatformOverride = platform;
      try {
        final app = await pumpShell(
          tester,
          mobile: false,
          size: const Size(1540, 960),
        );
        final tracks = app.services.manager.listTracks();
        final named = tracks.firstWhere((track) => track.title == "Weightless");
        app.services.store.saveTrackDetails(
          named.id,
          app.services.library.details(named.id)
            ..album = "Ambient Transmissions",
        );
        final page = find.byType(LibraryTrackRow);
        void linedUp() {
          final row = find.widgetWithText(TrackListRow, "Weightless");
          Rect inRow(String text) => tester.getRect(
            find.descendant(of: row, matching: find.text(text)),
          );
          expect(
            tester.getRect(find.text("TITLE")).left,
            inRow("Weightless").left,
          );
          expect(
            tester.getRect(find.byIcon(Icons.schedule_rounded)).right,
            inRow("3:21").right,
          );
          expect(
            tester.getRect(find.text("ALBUM")).left,
            inRow("Ambient Transmissions").left,
          );
        }

        app.navigate(2);
        await settle(tester);
        expect(page, findsNWidgets(3));
        linedUp();
        app.library.startSelecting();
        await settle(tester);
        linedUp();
        app.library.stopSelecting();
        app.playlists.openPlaylist(
          app.services.manager.listPlaylists().single.id,
        );
        await settle(tester);
        linedUp();
        await shoot(tester, "desktop_playlist_album_${platform.name}");

        tester.view.physicalSize = const Size(1040, 700);
        await settle(tester);
        expect(find.text("TITLE"), findsOneWidget);
        expect(find.text("ALBUM"), findsNothing);
        expect(find.text("Ambient Transmissions"), findsNothing);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  testWidgets("only what opens over the desktop page has a close button", (
    tester,
  ) async {
    final app = await pumpShell(
      tester,
      mobile: false,
      size: const Size(1540, 960),
    );
    for (final (panel, closable) in [
      (AppPanel.downloads, false),
      (AppPanel.statistics, false),
      (AppPanel.settings, false),
      (AppPanel.queue, true),
      (AppPanel.lyrics, true),
    ]) {
      app.openPanel(panel);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        find.byTooltip("Close (Esc)"),
        closable ? findsOneWidget : findsNothing,
        reason: panel.name,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(app.activePanel.value, isNull, reason: panel.name);
      await tester.pump(const Duration(milliseconds: 400));
    }
  });

  testWidgets("a small desktop window still offers Stop", (tester) async {
    await pumpShell(tester, mobile: false, size: const Size(800, 600));
    await tester.pump();
    await tester.tap(
      find.descendant(
        of: find.byType(DesktopPlayerBar),
        matching: find.byTooltip("More actions"),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text("Stop playback"), findsOneWidget);
  });

  testWidgets("mobile pages lead with Back", (tester) async {
    await pumpShell(tester, mobile: true, size: const Size(390, 844));
    // Statistics keeps loading here, so nothing ever settles.
    Future<void> pageChanged() async {
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
    }

    for (final page in ["Downloads", "Statistics", "Settings"]) {
      await tester.tap(find.byTooltip(page));
      await pageChanged();
      expect(
        tester.getRect(find.byTooltip("Back")).right,
        lessThanOrEqualTo(tester.getRect(find.text(page).first).left),
        reason: page,
      );
      await tester.tap(find.byTooltip("Back"));
      await pageChanged();
    }
  });

  testWidgets("the mobile bar names the tab, and songs start near the top", (
    tester,
  ) async {
    final app = await pumpShell(
      tester,
      mobile: true,
      size: const Size(390, 844),
    );
    final bar = find.byType(AppBarTitle);
    for (final (index, title) in [
      (1, "Search"),
      (2, "Library"),
      (3, "Playlists"),
    ]) {
      app.navigate(index);
      await tester.pumpAndSettle();
      expect(find.descendant(of: bar, matching: find.text(title)), findsOne);
      expect(find.text("Melody"), findsNothing);
      if (index == 2) {
        expect(tester.getRect(find.byType(TrackRow).first).top, lessThan(230));
      }
    }
  });

  testWidgets("an open mobile playlist closes from the bar and with the "
      "system's back", (tester) async {
    final app = await pumpShell(
      tester,
      mobile: true,
      size: const Size(390, 844),
    );
    final id = app.services.manager.listPlaylists().single.id;
    app.playlists.openPlaylist(id);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip("All playlists"));
    await tester.pumpAndSettle();
    expect(app.playlists.selectedPlaylistId, isNull);
    expect(find.byTooltip("All playlists"), findsNothing);

    app.playlists.openPlaylist(id);
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(app.playlists.selectedPlaylistId, isNull);
    expect(app.selectedNavigation.value, 3);
  });

  testWidgets("large text fits the mobile tabs on a small phone", (
    tester,
  ) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final app = await pumpShell(
      tester,
      mobile: true,
      size: const Size(320, 568),
    );
    await shoot(tester, "mobile_large_text_home");
    for (final index in [1, 2, 3]) {
      app.navigate(index);
      await shoot(tester, "mobile_large_text_$index");
    }
    app.playlists.openPlaylist(app.services.manager.listPlaylists().single.id);
    await shoot(tester, "mobile_large_text_playlist");
  });

  testWidgets("the loading mark keeps the logo's shape as it plays", (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: LoadingView()));
    final bars = find.byKey(const ValueKey("loading bars"));
    final heights = <double>{};
    for (var frame = 0; frame < 60; frame++) {
      await tester.pump(const Duration(milliseconds: 40));
      final row = tester.renderObject<RenderFlex>(bars);
      final [a, b, c, d, e] = [
        for (final bar in row.getChildrenAsList()) bar.size.height,
      ];
      expect(c >= b && b >= a && c >= d && d >= e, isTrue, reason: "$frame");
      heights.add(c);
    }
    // It still moves.
    expect(heights.length, greaterThan(20));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets("loading ripples follow the mark's outline and fade in", (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: LoadingView()));
    // The entrance's fade is not part of this.
    await tester.pump(const Duration(milliseconds: 700));
    BoxDecoration box(Element element) =>
        (element.widget as DecoratedBox).decoration as BoxDecoration;
    double radius(Element element) =>
        (box(element).borderRadius! as BorderRadius).topLeft.x;
    final parts = find.descendant(
      of: find.byKey(const ValueKey("loading mark")),
      matching: find.byType(DecoratedBox),
    );
    final last = <double>[];
    for (var frame = 0; frame < 160; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
      final elements = parts.evaluate().toList();
      final tile = elements.firstWhere((e) => box(e).gradient != null);
      expect(box(tile).boxShadow!.single.offset, Offset.zero);
      final ripples = elements.where((e) => box(e).border != null).toList();
      expect(ripples, hasLength(2));
      for (final (index, ripple) in ripples.indexed) {
        // The same gap at the corners as along the sides.
        final gap = (ripple.size!.width - tile.size!.width) / 2;
        expect(radius(ripple), closeTo(radius(tile) + gap, 0.01));
        final alpha = (box(ripple).border! as Border).top.color.a;
        if (last.length > index) {
          expect((alpha - last[index]).abs(), lessThan(0.05), reason: "$frame");
          last[index] = alpha;
        } else {
          last.add(alpha);
        }
      }
    }
    await tester.pumpWidget(const SizedBox());
  });

  for (final size in const [Size(1540, 960), Size(390, 844)]) {
    testWidgets("the loading backdrop is painted small and fills $size", (
      tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const MaterialApp(home: LoadingView()));
      await tester.pump(const Duration(milliseconds: 700));
      final backdrop = find.byKey(const ValueKey("loading backdrop"));
      final shown = tester.getRect(backdrop);
      expect(shown.width, closeTo(size.width, 0.5));
      expect(shown.height, closeTo(size.height, 0.5));
      // Flutter 3.50 draws nothing of a radial gradient past 256.
      final painted = tester.renderObject<RenderBox>(backdrop).size;
      final box = tester.widget<DecoratedBox>(backdrop);
      final gradient =
          (box.decoration as BoxDecoration).gradient! as RadialGradient;
      expect(gradient.radius * painted.shortestSide, lessThan(256));
      final light = (gradient.center as Alignment).withinRect(shown);
      final mark = tester.getCenter(find.byKey(const ValueKey("loading mark")));
      expect((light - mark).distance, lessThan(12));
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets("a new loading stage replaces the last at once", (tester) async {
    final stage = ValueNotifier("Gathering artwork");
    addTearDown(stage.dispose);
    await tester.pumpWidget(MaterialApp(home: LoadingView(stage: stage)));
    stage.value = "Resuming downloads";
    await tester.pump();
    expect(find.text("Resuming downloads"), findsOneWidget);
    expect(find.text("Gathering artwork"), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets("loading quotes take turns instead of overlapping", (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: LoadingView()));
    var switched = false;
    for (var frame = 0; frame < 300; frame++) {
      await tester.pump(const Duration(milliseconds: 25));
      final quotes = find.textContaining("“").evaluate();
      if (quotes.length > 1) switched = true;
      final visible = quotes.where(
        (quote) =>
            quote
                .findAncestorWidgetOfExactType<FadeTransition>()!
                .opacity
                .value >
            0.01,
      );
      expect(visible.length, lessThanOrEqualTo(1), reason: "frame $frame");
    }
    expect(switched, isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets("startup screens render on both layouts", (tester) async {
    final stage = ValueNotifier("Opening your library");
    addTearDown(stage.dispose);
    for (final (name, size, theme) in [
      ("desktop", const Size(1540, 960), "light"),
      ("mobile", const Size(390, 844), "dark"),
    ]) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      Widget frame(Widget home) => MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildTheme("violet", Brightness.light),
        darkTheme: buildTheme("violet", Brightness.dark),
        themeMode: themeModeFor(theme),
        home: home,
      );
      await tester.pumpWidget(frame(LoadingView(stage: stage)));
      await tester.pump(const Duration(milliseconds: 700));
      expect(find.text("Opening your library"), findsOneWidget);
      await shoot(tester, "${name}_loading");

      var revealed = false;
      var finished = false;
      await tester.pumpWidget(
        frame(
          LoadingView(
            stage: stage,
            finishing: true,
            onReveal: () => revealed = true,
            onFinished: () => finished = true,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(revealed, isFalse);
      await shoot(tester, "${name}_loading_exit");
      await tester.pump(const Duration(milliseconds: 600));
      expect((revealed, finished), (true, true));
      await tester.pumpWidget(
        frame(const StartupError(error: "FileSystemException: Access denied")),
      );
      expect(find.textContaining("Access denied"), findsOneWidget);
      await shoot(tester, "${name}_startup_error");
    }
    // Stop the repeating animations before the test ends.
    await tester.pumpWidget(const SizedBox());
  });
}
