import "dart:async";
import "dart:math";

import "package:flutter/material.dart";
import "package:melody_audio/melody_audio.dart";

import "../application/audio_adjustments.dart";
import "../application/download_report.dart";
import "../application/listening.dart";
import "../application/smart_playlists.dart";
import "../application/lyrics.dart";
import "../application/models.dart";
import "../application/autoplay.dart";
import "../application/playback.dart";
import "../application/power.dart";
import "../application/scrobbling.dart";
import "../application/sleep_timer.dart";
import "../audio/audio_backend.dart";
import "../core/errors.dart";
import "../core/listenbrainz.dart";
import "../services.dart";
import "controllers/home_controller.dart";
import "controllers/library_controller.dart";
import "controllers/playlists_controller.dart";
import "controllers/search_controller.dart";
import "controllers/settings_controller.dart";
import "controllers/statistics_controller.dart";
import "../platform/download_keep_alive.dart";
import "../platform/power.dart";
import "shared/app_icon.dart";
import "shared/format.dart" show downloadReportMessage, plural;

/// A listenable that fires on demand.
class Signal extends ChangeNotifier {
  void emit() => notifyListeners();
}

/// A user-visible notification.
class AppMessage {
  const AppMessage(this.text, {this.error = false, this.action});

  final String text;
  final bool error;

  /// A button shown with the message, as (label, what it does).
  final (String, VoidCallback)? action;
}

/// Utility destinations shown beside or over the main content.
enum AppPanel { queue, lyrics, downloads, settings, player, statistics }

/// What to do with library tracks once they are available.
enum TrackAction { play, playNext, queue, addToPlaylist, favorite }

/// A follow-up applied once a requested download reaches a terminal state.
class PendingTrackAction {
  const PendingTrackAction(this.action, this.playlistId);

  final TrackAction action;
  final String? playlistId;
}

/// The UI's root state, created once [AppServices] are loaded.
///
/// Feature workflows live in the controllers it owns; this class connects
/// playback to the audio engine, keeps system media controls in sync, and
/// routes cross-feature events such as finished downloads.
class MelodyApp {
  MelodyApp(this.services, {required bool mobile, SystemPowerSaver? powerSaver})
    : isMobile = mobile,
      powerSaver = powerSaver ?? SystemPowerSaver() {
    settings = services.store.settings;
    persistence = PlaybackPersistence(services.store, showError);
    backend = NativeAudioBackend(useDeviceVolume: mobile);
    adjustments = AudioAdjustments(
      services.store,
      equalizerSupported: audioEqualizerSupported,
      applyEqualizer: backend.setEqualizer,
    );
    playback = PlaybackController(
      services.manager,
      services.library,
      services.store,
      backend,
      persistence: persistence,
      loudness: services.loudness,
      adjustments: adjustments,
      availableTrackIds: services.availableTrackIds,
      onError: showError,
    );
    backend.callbacks
      ..onLoaded = playback.onLoaded
      ..onPosition = playback.onPosition
      ..onDuration = playback.onDuration
      ..onPlaying = playback.onPlaying
      ..onCompleted = playback.onCompleted
      ..onTrackChanged = playback.onTrackChanged
      ..onStopped = playback.onStopped
      ..onError = playback.onBackendError
      ..onMediaAction = _mediaAction;
    _playbackSubscription = playback.changes.listen(_playbackChanged);
    sleepTimer = SleepTimer(playback)..onChanged = sleepTimerState.emit;
    autoplay = AutoplayController(
      playback: playback,
      manager: services.manager,
      store: services.store,
      fetchSuggestions: services.catalog.recommendations,
      requestDownload: services.downloads.request,
      findAvailableTrack: services.downloads.availableTrack,
      deleteTrack: services.library.deleteTrack,
      isKept: _isSaved,
      isEnabled: () => settings.autoplaySuggestions,
      onMessage: showMessage,
      onLibraryChanged: touchLibrary,
    );
    // Both only watch playback: a listen is counted from what the controller
    // reports, and scrobbling sees nothing but finished listens.
    listening = ListeningTracker.forPlayback(
      playback,
      services.manager,
      services.library,
      services.store,
    );
    scrobbler = Scrobbler(services.store, ListenBrainzClient());
    smartPlaylists = SmartPlaylists(services.store, services.manager);
    _listenSubscription = listening.listens.listen((listen) {
      scrobbler.add(listen);
      statistics.listened();
      // Smart playlists that count recent plays take in the new listen.
      unawaited(smartPlaylists.refreshRecentPlays());
    });
    unawaited(smartPlaylists.refreshRecentPlays());
    unawaited(scrobbler.sendPending());
    services.downloads.onRecord = _downloadChanged;
    home = HomeController(this);
    search = MusicSearchController(this);
    library = LibraryController(this);
    playlists = PlaylistsController(this);
    settingsControls = SettingsController(this);
    statistics = StatisticsController(this);
    services.lyricsEmbedder?.isPlaying = (trackId) =>
        playback.currentTrackId == trackId;
    // Measuring waits for the first view to settle; FFmpeg then runs one
    // file at a time in its own process.
    _loudnessStart = Timer(const Duration(seconds: 10), () {
      _loudnessStart = null;
      // Low Power Mode leaves it until it ends.
      if (power.value.deferLibraryAnalysis) {
        _libraryAnalysisDeferred = true;
      } else {
        unawaited(services.loudness.analyzeLibrary());
      }
    });
    libraryRevision.addListener(services.loudness.analyzeNew);
    // Files are read once the first view has settled, one small batch at a time.
    _metadataStart = Timer(
      const Duration(seconds: 5),
      () => unawaited(
        run(
          () => services.library.readMissingMetadata(
            onChanged: touchLibrary,
            cancelled: () => _closed,
          ),
        ),
      ),
    );
    services.downloads.addListener(_reportActiveDownloads);
    unawaited(run(services.downloads.resumeInterrupted));
    // Songs autoplay cached last time, beyond what it keeps, go once the
    // first view has settled.
    Timer(
      const Duration(seconds: 5),
      () => unawaited(autoplay.evictOverflow()),
    );
    _applyPower();
    this.powerSaver.saving.addListener(_applyPower);
    unawaited(this.powerSaver.start());
  }

  // -- power ---------------------------------------------------------------

  /// Whether the system saves power, for Low Power Mode's automatic setting.
  final SystemPowerSaver powerSaver;

  /// How hard Melody works now; views read [PowerProfile.pixelProgress].
  final ValueNotifier<PowerProfile> power = ValueNotifier(
    PowerProfile.of(lowPower: false, visible: true),
  );

  bool _visible = true;
  bool _libraryAnalysisDeferred = false;

  /// Whether Low Power Mode is on now.
  bool get lowPower => power.value.lowPower;

  /// Whether the system says it is saving power.
  bool get systemSavingPower => powerSaver.saving.value;

  /// Follows the window on and off the screen.
  void lifecycleChanged(AppLifecycleState state) {
    final visible =
        state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    if (visible == _visible) return;
    _visible = visible;
    // What a process ended off screen would lose; the next saves are spaced
    // further apart there.
    if (!visible) playback.savePosition();
    // Back on screen is a good moment to see whether the connection is back.
    if (visible) scrobbler.retryNow();
    _applyPower();
  }

  /// Puts the current settings, system power mode, and visibility into
  /// effect.
  void _applyPower() {
    if (_closed) return;
    final settings = this.settings;
    final profile = PowerProfile.of(
      lowPower: settings.lowPowerMode.active(
        systemSaving: powerSaver.saving.value,
      ),
      visible: _visible,
      limitDownloads: settings.lowPowerLimitDownloads,
      deferAnalysis: settings.lowPowerDeferAnalysis,
    );
    backend.positionInterval = profile.positionReportInterval;
    playback.positionSaveInterval = profile.positionSaveInterval;
    services.downloads
      ..notifyInterval = profile.downloadNotifyInterval
      ..workerLimit = profile.downloadLimit;
    services.loudness.deferred = profile.deferLibraryAnalysis;
    // Tracks already queued wait in the normalizer itself.
    if (!profile.deferLibraryAnalysis && _libraryAnalysisDeferred) {
      _libraryAnalysisDeferred = false;
      unawaited(services.loudness.analyzeLibrary());
    }
    final changed = profile != power.value;
    power.value = profile;
    // The views extrapolate from the last report under the new limit.
    if (changed) playbackProgress.emit();
  }

  /// Settings changed; Low Power Mode may have too.
  void powerSettingsChanged() => _applyPower();

  void _reportActiveDownloads() =>
      DownloadKeepAlive.report(services.downloads.activeCount());

  final AppServices services;
  final bool isMobile;

  /// The saved settings. Setting them also brings the launcher icon to their
  /// accent.
  AppSettings get settings => _settings;
  set settings(AppSettings value) {
    _settings = value;
    AppIcon.apply(value.accentColor);
    desktopLayout.value = value.desktopLayout;
  }

  /// How the desktop window is arranged; saved with the settings.
  final ValueNotifier<DesktopLayout> desktopLayout = ValueNotifier(
    const DesktopLayout(),
  );

  late AppSettings _settings;
  late final PlaybackPersistence persistence;
  late final NativeAudioBackend backend;
  late final PlaybackController playback;
  late final SleepTimer sleepTimer;
  late final AutoplayController autoplay;
  late final HomeController home;
  late final MusicSearchController search;
  late final LibraryController library;
  late final PlaylistsController playlists;
  late final SettingsController settingsControls;
  late final StatisticsController statistics;
  late final AudioAdjustments adjustments;
  late final ListeningTracker listening;
  late final Scrobbler scrobbler;

  /// Playlists that fill themselves from rules; listed beside the others.
  late final SmartPlaylists smartPlaylists;
  late final StreamSubscription<Listen> _listenSubscription;
  late final StreamSubscription<PlaybackChange> _playbackSubscription;
  Timer? _loudnessStart;
  Timer? _metadataStart;

  /// Track, transport, queue, and loading changes.
  final Signal playbackState = Signal();

  /// Position and duration ticks.
  final Signal playbackProgress = Signal();
  final Signal playbackVolume = Signal();

  /// The sleep timer started, ended, or changed mode.
  final Signal sleepTimerState = Signal();

  // The engine reports position about once a second; views that move
  // continuously extrapolate from the last report.
  final Stopwatch _positionClock = Stopwatch()..start();
  late int _positionAnchorMs = playback.positionMs;
  int _positionAnchorAt = 0;

  /// Bumped whenever tracks, details, or playlists change.
  final ValueNotifier<int> libraryRevision = ValueNotifier(0);
  final ValueNotifier<int> selectedNavigation = ValueNotifier(0);
  final ValueNotifier<AppPanel?> activePanel = ValueNotifier(null);

  /// Whether the desktop window shows only the lyrics and the player bar. Not
  /// saved, so Melody never opens with everything else hidden.
  final ValueNotifier<bool> fullWindowLyrics = ValueNotifier(false);

  /// Theme mode and accent currently previewed.
  late final ValueNotifier<(String, String)> appearance = ValueNotifier((
    settings.theme,
    settings.accentColor,
  ));
  final StreamController<AppMessage> _messages = StreamController.broadcast();
  Stream<AppMessage> get messages => _messages.stream;

  final Map<String, PendingTrackAction> pendingDownloadActions = {};
  final Map<String, int> downloadPlayRequests = {};
  Object? _systemMediaKey;
  (String, String, String, String) _systemMediaMetadata = ("", "", "", "");
  bool _systemMediaFavorite = false;
  bool _closed = false;

  // -- notifications -------------------------------------------------------

  /// Shows a message while the app is on screen. Off screen, an error or a
  /// message to [keep] waits for the user's return; the rest only mattered
  /// while they were looking.
  void showMessage(
    String message, {
    bool error = false,
    bool keep = false,
    (String, VoidCallback)? action,
  }) {
    if (_messages.isClosed) return;
    final shown = AppMessage(message, error: error, action: action);
    if (_inForeground) {
      _messages.add(shown);
    } else if (error || keep) {
      _heldMessages.add(shown);
      if (_heldMessages.length > _maxHeldMessages) _heldMessages.removeAt(0);
    }
  }

  static const _maxHeldMessages = 3;
  final List<AppMessage> _heldMessages = [];

  /// Whether the app's window is on screen.
  static bool get _inForeground {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null ||
        state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
  }

  void showError(String message) =>
      showMessage(publicErrorMessage(message), error: true);

  /// Reports an unexpected failure from a UI action.
  void reportFailure(Object error) {
    debugPrint("Action failed: $error");
    showError(failureMessage(error));
  }

  /// Runs a UI action, turning failures into an error message.
  Future<void> run(FutureOr<void> Function() action) async {
    try {
      await action();
    } catch (error) {
      reportFailure(error);
    }
  }

  void touchLibrary() => libraryRevision.value++;

  // -- navigation ----------------------------------------------------------

  void navigate(int index) {
    fullWindowLyrics.value = false;
    selectedNavigation.value = index.clamp(0, 3);
    // The queue and lyrics follow playback, so they stay open.
    if (!isMobile &&
        activePanel.value != AppPanel.queue &&
        activePanel.value != AppPanel.lyrics) {
      activePanel.value = null;
    }
  }

  void openPanel(AppPanel panel) {
    if (panel != AppPanel.lyrics) fullWindowLyrics.value = false;
    activePanel.value = panel;
  }

  void closePanel() {
    fullWindowLyrics.value = false;
    activePanel.value = null;
  }

  void toggleFullWindowLyrics() {
    final show = !fullWindowLyrics.value;
    if (show) activePanel.value = AppPanel.lyrics;
    fullWindowLyrics.value = show;
  }

  /// Leaves full-window lyrics, or closes the open panel.
  void back() {
    if (fullWindowLyrics.value) {
      fullWindowLyrics.value = false;
    } else {
      closePanel();
    }
  }

  void arrangeDesktop(DesktopLayout Function(DesktopLayout layout) change) =>
      settingsControls.update(
        (next) => next.desktopLayout = change(next.desktopLayout),
      );

  // -- playback and system media ------------------------------------------

  void _playbackChanged(PlaybackChange change) {
    if (change != PlaybackChange.volume) {
      _positionAnchorMs = playback.positionMs;
      _positionAnchorAt = _positionClock.elapsedMilliseconds;

      // The engine publishes the timeline to system controls itself, so the
      // once-a-second progress reports need no session sync of their own.
      if (change != PlaybackChange.progress) {
        syncSystemMedia(refreshMetadata: change == PlaybackChange.track);
      }
    }
    if (change == PlaybackChange.track) {
      _saveLyrics([?playback.currentTrackId]);
      _measureUpcoming();
    }
    switch (change) {
      case PlaybackChange.progress:
        playbackProgress.emit();
        return;
      case PlaybackChange.volume:
        playbackVolume.emit();
        return;
      case PlaybackChange.state ||
          PlaybackChange.track ||
          PlaybackChange.queue ||
          PlaybackChange.loading:
        break;
    }
    playbackState.emit();
    playbackProgress.emit();
  }

  /// Whether the playback position is moving on its own.
  bool get positionAdvancing =>
      playback.playing && !playback.loading && playback.durationMs > 0;

  /// The playback position this frame, between the engine's reports. It
  /// runs at most a little past the last report, so a stalled stream does
  /// not drift away.
  int estimatedPositionMs() {
    if (!positionAdvancing) return playback.positionMs;
    final elapsed = _positionClock.elapsedMilliseconds - _positionAnchorAt;
    return min(
      playback.durationMs,
      _positionAnchorMs + min(elapsed, power.value.maxExtrapolationMs),
    );
  }

  /// Keeps lock-screen and notification controls aligned with playback.
  void syncSystemMedia({bool refreshMetadata = true}) {
    if (_closed) return;
    final key = playback.currentTrackId;
    if (refreshMetadata || key != _systemMediaKey) {
      _systemMediaKey = key;
      final (metadata, favorite) = _resolveSystemMediaMetadata();
      _systemMediaMetadata = metadata;
      _systemMediaFavorite = favorite;
    }
    final (title, artist, album, artworkUri) = _systemMediaMetadata;
    final hasMedia = title.isNotEmpty && playback.mediaSessionActive;
    backend.syncMediaSession(
      MediaSessionState(
        title: hasMedia ? title : "",
        artist: artist,
        album: album,
        artworkUri: artworkUri,
        duration: Duration(milliseconds: playback.durationMs),
        position: Duration(milliseconds: playback.positionMs),
        playing: playback.playing,
        loading: playback.loading,
        // Skip buttons stay published even at the queue's ends (Next there
        // pauses and rewinds). Android fills a missing skip slot with a
        // custom shortcut, which would shift the notification's buttons.
        hasNext: hasMedia,
        hasPrevious: hasMedia,
        repeatMode: audioRepeatMode(playback.queue.repeat),
        canRepeat: hasMedia,
        canShuffle: hasMedia && playback.queue.canShuffle,
        canFavorite: hasMedia,
        favorite: hasMedia && _systemMediaFavorite,
        shortcuts: _notificationShortcuts(settings.notificationActionPair),
        // A paused track keeps its notification; only Stop clears it.
        keepAlive: hasMedia,
      ),
    );
  }

  static List<MediaShortcut> _notificationShortcuts(String pair) =>
      switch (pair) {
        "shuffle_repeat" => const [
          MediaShortcut.shuffle,
          MediaShortcut.repeat,
          MediaShortcut.favorite,
        ],
        "repeat_favorite" => const [
          MediaShortcut.repeat,
          MediaShortcut.favorite,
          MediaShortcut.shuffle,
        ],
        _ => const [
          MediaShortcut.shuffle,
          MediaShortcut.favorite,
          MediaShortcut.repeat,
        ],
      };

  ((String, String, String, String), bool) _resolveSystemMediaMetadata() {
    final id = playback.currentTrackId;
    if (id == null) return (("", "", "", ""), false);
    try {
      final track = services.manager.getTrack(id);
      final details = services.library.details(id);
      return (
        (
          track.displayTitle,
          details.uploader,
          // Without an album, the source is useful context.
          details.album.isNotEmpty ? details.album : details.sourceName,
          services.library.artworkUri(id),
        ),
        details.favorite,
      );
    } on Object {
      return (("", "", "", ""), false);
    }
  }

  /// A command from system media controls the native engine left to the app.
  void _mediaAction(MediaCommand command, int? seekPositionMs) {
    final active = playback.mediaSessionActive && playback.hasMedia;
    switch (command) {
      case MediaCommand.play:
        if (!playback.playing) playback.toggle();
      case MediaCommand.pause:
        if (playback.playing) playback.toggle();
      case MediaCommand.stop:
        playback.stop();
      case MediaCommand.skipToNext:
        playback.next();
      case MediaCommand.skipToPrevious:
        playback.previous(resume: false);
      case MediaCommand.seekTo:
        if (seekPositionMs != null) playback.seek(seekPositionMs);
      case MediaCommand.rewind:
        playback.seek(playback.positionMs - 10000);
      case MediaCommand.fastForward:
        playback.seek(playback.positionMs + 10000);
      case MediaCommand.cycleRepeat:
        if (playback.mediaSessionActive && playback.queue.items.isNotEmpty) {
          playback.cycleRepeat();
        }
      case MediaCommand.shuffleUpcoming:
        if (active) shuffleQueue();
      case MediaCommand.toggleFavorite:
        if (active) unawaited(toggleFavorite(playback.currentTrackId!));
    }
  }

  // -- queue edits ---------------------------------------------------------

  /// Removes a queue row, offering to put it back unless it was playing.
  void removeFromQueue(int index) {
    final snapshot = playback.snapshotQueue();
    final wasCurrent = index == playback.queue.currentIndex;
    final before = playback.queue.items.length;
    playback.removeQueueItem(index);
    if (wasCurrent || playback.queue.items.length == before) return;
    _offerQueueUndo("Removed from the queue.", snapshot);
  }

  /// Reorders the queue at random, offering to put it back.
  void shuffleQueue() {
    final snapshot = playback.snapshotQueue();
    if (playback.shuffle()) _offerQueueUndo("Queue shuffled.", snapshot);
  }

  /// Clears every row but the playing one, offering to put them back.
  void clearQueue() {
    final snapshot = playback.snapshotQueue();
    final removed = playback.queue.items.length - 1;
    playback.clearQueue();
    if (removed <= 0) return;
    _offerQueueUndo(
      "Cleared ${plural(removed, "track")} from the queue.",
      snapshot,
    );
  }

  void _offerQueueUndo(String text, QueueSnapshot snapshot) => showMessage(
    text,
    action: (
      "Undo",
      () {
        if (!playback.restoreQueue(snapshot)) {
          showMessage("The queue can’t be restored after the track changed.");
        }
      },
    ),
  );

  // -- sleep timer ---------------------------------------------------------

  void startSleepTimer(Duration duration) {
    sleepTimer.start(duration);
    showMessage("Playback will pause in ${duration.inMinutes} minutes.");
  }

  void sleepAtEndOfTrack() {
    sleepTimer.stopAtEndOfTrack();
    showMessage("Playback will pause when this track ends.");
  }

  void cancelSleepTimer() {
    sleepTimer.cancel();
    showMessage("Sleep timer turned off.");
  }

  /// Toggles a favorite and refreshes every view that shows it.
  Future<void> toggleFavorite(String trackId) => run(() {
    services.library.toggleFavorite(trackId);
    touchLibrary();
    playbackState.emit();
    if (trackId == playback.currentTrackId) {
      syncSystemMedia(refreshMetadata: true);
    }
  });

  /// Called when the app returns to the foreground.
  void resumed() {
    // Only Android announces battery saver changes; elsewhere they are read
    // when the user comes back.
    unawaited(powerSaver.refresh());
    unawaited(backend.refreshState());
    backend.invalidateMediaSession();
    syncSystemMedia(refreshMetadata: false);
    if (!_messages.isClosed) _heldMessages.forEach(_messages.add);
    _heldMessages.clear();
  }

  /// Adopts a decoder retained across a widget-tree rebuild.
  void reattachNativeState() {
    final state = backend.reattachNativeState();
    if (state != null) playback.onNativeReattach(state);
  }

  // -- downloads -----------------------------------------------------------

  void _downloadChanged(DownloadRecord record) {
    if (record.status == DownloadStatus.completed) {
      _saveLyrics(record.trackIds);
    }
    if (record.status.isFinished) {
      // Playing or importing a song already tells the user how it went.
      final reported =
          pendingDownloadActions.containsKey(record.id) ||
          playlists.ownsDownload(record.id) ||
          autoplay.ownsDownload(record.id);
      if (!reported) _downloadReporter.add(record);
      _finishPendingDownloadAction(record);
      autoplay.downloadChanged(record);
      touchLibrary();
      playlists.notifyDownloadChanged();
      _reportDownloads();
    }
  }

  final _downloadReporter = DownloadReporter();

  /// One message once the downloads settle, not one per song.
  void _reportDownloads() {
    final report = _downloadReporter.settle(
      active: services.downloads.activeCount(),
    );
    if (report == null) return;
    showMessage(
      downloadReportMessage(report),
      error: report.hasFailures,
      keep: true,
      action: activePanel.value == AppPanel.downloads
          ? null
          : ("View", () => openPanel(AppPanel.downloads)),
    );
  }

  void _finishPendingDownloadAction(DownloadRecord record) {
    final pending = pendingDownloadActions.remove(record.id);
    if (pending == null) return;
    final generation = downloadPlayRequests.remove(record.id);
    if (record.status == DownloadStatus.cancelled) return;
    final completed =
        record.status == DownloadStatus.completed &&
        record.trackIds.any(services.manager.hasTrack);
    if (pending.action == TrackAction.play) {
      if (!completed) {
        showError("Couldn’t play ${record.title}.");
      } else if (generation != null && playback.isCurrentRequest(generation)) {
        applyTrackAction(record.trackIds, TrackAction.play);
      } else {
        // The listener moved on while it downloaded; it must not interrupt.
        showMessage("“${record.title}” is now in your library.");
      }
      return;
    }
    if (completed) {
      applyTrackAction(record.trackIds, pending.action, pending.playlistId);
    } else {
      showError("Couldn’t finish the requested action for ${record.title}.");
    }
  }

  /// Whether the listener keeps [trackId]: a favorite, or in a playlist.
  bool _isSaved(String trackId) =>
      services.library.details(trackId).favorite ||
      services.manager.listPlaylists().any(
        (playlist) => playlist.trackIds.contains(trackId),
      );

  /// Applies a queue, playlist, favorite, or play action to library tracks.
  void applyTrackAction(
    List<String> trackIds,
    TrackAction action, [
    String? playlistId,
  ]) {
    final available = trackIds.where(services.manager.hasTrack).toList();
    if (available.isEmpty) return;
    switch (action) {
      case TrackAction.playNext:
        playback.addNextMany(available);
        showMessage("Ready to play next.");
      case TrackAction.queue:
        playback.addLastMany(available);
        showMessage("Added to the queue.");
      case TrackAction.addToPlaylist:
        if (playlistId == null) return;
        unawaited(
          run(() {
            services.manager.addTracksToPlaylist(playlistId, available);
            touchLibrary();
            showMessage("Added to playlist.");
          }),
        );
      case TrackAction.favorite:
        unawaited(
          run(() {
            final added = services.library.favoriteTracks(available);
            touchLibrary();
            showMessage(switch (added) {
              0 => "Already in favorites.",
              1 => "Added 1 track to favorites.",
              _ => "Added $added tracks to favorites.",
            });
          }),
        );
      case TrackAction.play:
        playback.playNow(available);
    }
  }

  /// Measures what plays next first, so it starts at its own level; the
  /// playing track is measured for its next play.
  void _measureUpcoming() {
    final queue = playback.queue;
    final current = queue.currentIndex;
    if (current < 0) return;
    services.loudness.analyze([
      ...queue.items.skip(current + 1).take(3),
      queue.items[current],
    ], first: true);
  }

  /// Saves lyrics for library tracks in the background so they show offline.
  void _saveLyrics(Iterable<String> trackIds) {
    if (_closed) return;
    services.lyrics.prefetch([for (final id in trackIds) ?lyricsTrack(id)]);
  }

  /// A library track's source and file, for lyrics lookups.
  LyricsTrack? lyricsTrack(String trackId) {
    if (!services.manager.hasTrack(trackId)) return null;
    try {
      return (
        source: services.manager.getTrack(trackId).source,
        path: services.manager.trackPath(trackId),
      );
    } on ArgumentError {
      // Its stored path is outside the music folders.
      return null;
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    playlists.abandonImport();
    sleepTimer.close();
    autoplay.close();
    unawaited(_listenSubscription.cancel());
    unawaited(listening.close());
    scrobbler.dispose();
    smartPlaylists.dispose();
    statistics.dispose();
    backend.close();
    playback.close();
    persistence.close();
    unawaited(adjustments.close());
    services.lyricsEmbedder?.close();
    _loudnessStart?.cancel();
    _metadataStart?.cancel();
    powerSaver.saving.removeListener(_applyPower);
    powerSaver.dispose();
    libraryRevision.removeListener(services.loudness.analyzeNew);
    unawaited(services.loudness.close());
    // Running jobs observe cancellation at their next yt-dlp callback.
    services.downloads.removeListener(_reportActiveDownloads);
    DownloadKeepAlive.report(0);
    services.downloads.shutdown();
    unawaited(_playbackSubscription.cancel());
    unawaited(_messages.close());
  }
}
