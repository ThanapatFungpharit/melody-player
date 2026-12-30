import "dart:convert";
import "dart:math";

import "package:flutter/foundation.dart";

import "../core/downloader/downloader.dart";
import "../core/media.dart";
import "../core/storage.dart";
import "power.dart";

export "../core/downloader/downloader.dart" show DownloadStatus;
export "power.dart" show LowPowerSetting;

enum RepeatMode {
  off("off"),
  track("track"),
  playlist("playlist");

  const RepeatMode(this.value);

  final String value;

  static RepeatMode parse(Object? value) => RepeatMode.values.firstWhere(
    (mode) => mode.value == value,
    orElse: () => RepeatMode.off,
  );
}

const notificationActionPairs = [
  "shuffle_favorite",
  "shuffle_repeat",
  "repeat_favorite",
];

/// A codec yt-dlp can extract downloads to, by its `preferredcodec` name.
///
/// Every format here can carry cover art and lyrics tags, which downloads
/// verify; raw AAC and WAV cannot, so they are not offered.
enum DownloadFormat {
  mp3(
    "mp3",
    "MP3",
    ".mp3",
    "Plays on everything: car stereos, old players, any app.",
  ),
  m4a(
    "m4a",
    "M4A (AAC)",
    ".m4a",
    "Smaller than MP3 at the same quality; ideal for Apple devices.",
  ),
  opus(
    "opus",
    "Opus",
    ".opus",
    "Best sound for the size. YouTube audio is usually Opus already, "
        "so it is saved without re-encoding.",
  ),
  vorbis(
    "vorbis",
    "Ogg Vorbis",
    ".ogg",
    "Open format for players and games that support Ogg but not Opus.",
  ),
  flac(
    "flac",
    "FLAC (lossless)",
    ".flac",
    "For editing or archiving without another lossy encode. Much larger, "
        "but no better than the source.",
    lossless: true,
  ),
  alac(
    "alac",
    "ALAC (lossless)",
    ".m4a",
    "Lossless like FLAC, for Apple Music and iTunes libraries.",
    lossless: true,
  );

  const DownloadFormat(
    this.codec,
    this.label,
    this.extension,
    this.reason, {
    this.lossless = false,
  });

  final String codec;
  final String label;

  /// When to pick this format, shown in settings.
  final String reason;

  /// The suffix yt-dlp gives the extracted file.
  final String extension;

  /// Lossless codecs ignore the quality setting.
  final bool lossless;

  static DownloadFormat parse(Object? value) => DownloadFormat.values
      .firstWhere((format) => format.codec == value, orElse: () => mp3);
}

// Stored numbers may be hand-edited or written by an older version: a
// non-finite value (`1e999` decodes to infinity) falls back instead of
// throwing on toInt() or spreading NaN into layout and progress math.
int _int(Object? value, int fallback) => switch (value) {
  int number => number,
  num number when number.isFinite => number.toInt(),
  String text => switch (num.tryParse(text.trim())) {
    final num number when number.isFinite => number.toInt(),
    _ => fallback,
  },
  _ => fallback,
};

double _double(Object? value, double fallback) => switch (value) {
  num number when number.isFinite => number.toDouble(),
  String text => switch (double.tryParse(text.trim())) {
    final double number when number.isFinite => number,
    _ => fallback,
  },
  _ => fallback,
};

int _count(Object? value) => max(0, _int(value, 0));

double _seconds(Object? value) => max(0, _double(value, 0));

String _string(Object? value, String fallback) =>
    value is String ? value : (value == null ? fallback : "$value");

bool _bool(Object? value, bool fallback) => value is bool ? value : fallback;

/// How long finished downloads stay listed, in days; 0 means forever.
const downloadHistoryChoices = [1, 7, 30, 90, 0];

/// The largest gain offset, in dB, a track or album can be given either way.
const maxGainOffsetDb = 12.0;

/// Loudness normalization targets in LUFS, loudest first.
const loudnessTargetChoices = [-11, -14, -16, -18, -23];

/// Crossfade lengths offered in Settings, in seconds; 0 keeps the gapless
/// handoff between tracks.
const crossfadeSecondsChoices = [0, 2, 4, 6, 8, 10, 12];

/// Where a desktop panel that follows playback opens.
enum PanelPlacement {
  /// Beside the page in a wide window, over it in a smaller one.
  automatic,

  /// Beside the page whenever both fit.
  side,

  /// Over the whole page area.
  expanded;

  static PanelPlacement parse(Object? value) =>
      values.asNameMap()[value] ?? automatic;
}

/// How the listener arranged the desktop window.
@immutable
class DesktopLayout {
  const DesktopLayout({
    this.panelWidth = defaultPanelWidth,
    this.lyrics = PanelPlacement.automatic,
    this.queue = PanelPlacement.automatic,
    this.lyricsTextScale = 100,
    this.sidebarCollapsed = false,
  });

  factory DesktopLayout.fromJson(Object? data) {
    if (data is! Map) return const DesktopLayout();
    return DesktopLayout(
      panelWidth: _int(
        data["panel_width"],
        defaultPanelWidth,
      ).clamp(minPanelWidth, maxPanelWidth),
      lyrics: PanelPlacement.parse(data["lyrics"]),
      queue: PanelPlacement.parse(data["queue"]),
      lyricsTextScale: switch (data["lyrics_text_scale"]) {
        final int scale when lyricsTextScales.contains(scale) => scale,
        _ => 100,
      },
      sidebarCollapsed: _bool(data["sidebar_collapsed"], false),
    );
  }

  static const defaultPanelWidth = 420;
  static const minPanelWidth = 340;
  static const maxPanelWidth = 1600;

  /// Lyrics text sizes to step through, in percent.
  static const lyricsTextScales = [70, 85, 100, 120, 140, 165, 200];

  /// The width of a panel beside the page, shared by the lyrics and queue. A
  /// window too narrow for it shows less without changing it.
  final int panelWidth;
  final PanelPlacement lyrics;
  final PanelPlacement queue;

  /// One of [lyricsTextScales].
  final int lyricsTextScale;

  /// Shows only the sidebar's icons in windows with room for its labels.
  final bool sidebarCollapsed;

  DesktopLayout copyWith({
    int? panelWidth,
    PanelPlacement? lyrics,
    PanelPlacement? queue,
    int? lyricsTextScale,
    bool? sidebarCollapsed,
  }) => DesktopLayout(
    panelWidth: panelWidth ?? this.panelWidth,
    lyrics: lyrics ?? this.lyrics,
    queue: queue ?? this.queue,
    lyricsTextScale: lyricsTextScale ?? this.lyricsTextScale,
    sidebarCollapsed: sidebarCollapsed ?? this.sidebarCollapsed,
  );

  Map<String, Object?> toJson() => {
    "panel_width": panelWidth,
    "lyrics": lyrics.name,
    "queue": queue.name,
    "lyrics_text_scale": lyricsTextScale,
    "sidebar_collapsed": sidebarCollapsed,
  };

  @override
  bool operator ==(Object other) =>
      other is DesktopLayout &&
      other.panelWidth == panelWidth &&
      other.lyrics == lyrics &&
      other.queue == queue &&
      other.lyricsTextScale == lyricsTextScale &&
      other.sidebarCollapsed == sidebarCollapsed;

  @override
  int get hashCode =>
      Object.hash(panelWidth, lyrics, queue, lyricsTextScale, sidebarCollapsed);
}

class AppSettings {
  AppSettings({
    required this.downloadDirectory,
    this.volume = 25,
    this.previousVolume = 25,
    this.muted = false,
    this.theme = "system",
    this.audioFormat = "mp3",
    this.audioQuality = "best",
    // Audio extraction launches external encoder processes; two concurrent
    // jobs keep downloads responsive without overwhelming low-core devices.
    this.concurrentDownloads = 2,
    this.resumeSession = true,
    this.notificationActionPair = "shuffle_favorite",
    this.accentColor = "violet",
    this.downloadHistoryDays = 30,
    this.normalizeLoudness = true,
    this.loudnessTarget = -14,
    this.crossfadeSeconds = 0,
    this.musicSource = MusicSource.youtubeMusic,
    this.lowPowerMode = LowPowerSetting.automatic,
    this.lowPowerLimitDownloads = true,
    this.lowPowerDeferAnalysis = true,
    this.autoplaySuggestions = true,
    this.desktopLayout = const DesktopLayout(),
  });

  String downloadDirectory;
  int volume;
  int previousVolume;
  bool muted;
  String theme;
  String audioFormat;
  String audioQuality;
  int concurrentDownloads;
  bool resumeSession;
  String notificationActionPair;
  String accentColor;

  /// Days a finished download stays in the history; 0 keeps it forever.
  int downloadHistoryDays;

  /// Plays every track at a similar loudness (`application/loudness.dart`).
  bool normalizeLoudness;

  /// The loudness tracks are brought down to, in LUFS; one of
  /// [loudnessTargetChoices].
  int loudnessTarget;

  /// How many seconds the playing track fades into the next one; one of
  /// [crossfadeSecondsChoices]. 0 (the default) plays tracks back to back
  /// with no gap.
  int crossfadeSeconds;

  /// Where search, playlists, recommendations, and new downloads come from.
  MusicSource musicSource;

  /// When Melody works in Low Power Mode (`application/power.dart`).
  LowPowerSetting lowPowerMode;

  /// Whether Low Power Mode runs one download at a time.
  bool lowPowerLimitDownloads;

  /// Whether Low Power Mode leaves the library's loudness measurements for
  /// later, measuring only what plays next.
  bool lowPowerDeferAnalysis;

  /// Whether songs suggested from what just played follow when the queue
  /// runs out (`application/autoplay.dart`).
  bool autoplaySuggestions;

  DesktopLayout desktopLayout;

  DownloadFormat get downloadFormat => DownloadFormat.parse(audioFormat);

  factory AppSettings.fromJson(
    Map<String, Object?> data, {
    required String defaultDownloadDirectory,
  }) {
    final defaults = AppSettings(downloadDirectory: defaultDownloadDirectory);
    final pair = _string(
      data["notification_action_pair"],
      defaults.notificationActionPair,
    );
    return AppSettings(
      downloadDirectory: _string(
        data["download_directory"],
        defaults.downloadDirectory,
      ),
      volume: _int(data["volume"], defaults.volume).clamp(0, 100),
      previousVolume: _int(
        data["previous_volume"],
        defaults.previousVolume,
      ).clamp(1, 100),
      muted: _bool(data["muted"], defaults.muted),
      theme: _string(data["theme"], defaults.theme),
      audioFormat: DownloadFormat.parse(data["audio_format"]).codec,
      audioQuality: _string(data["audio_quality"], defaults.audioQuality),
      concurrentDownloads: _int(
        data["concurrent_downloads"],
        defaults.concurrentDownloads,
      ).clamp(1, 8),
      resumeSession: _bool(data["resume_session"], defaults.resumeSession),
      notificationActionPair: notificationActionPairs.contains(pair)
          ? pair
          : defaults.notificationActionPair,
      accentColor: _string(data["accent_color"], defaults.accentColor),
      downloadHistoryDays: switch (data["download_history_days"]) {
        final int days when downloadHistoryChoices.contains(days) => days,
        _ => defaults.downloadHistoryDays,
      },
      normalizeLoudness: _bool(
        data["normalize_loudness"],
        defaults.normalizeLoudness,
      ),
      loudnessTarget: switch (data["loudness_target"]) {
        final int target when loudnessTargetChoices.contains(target) => target,
        _ => defaults.loudnessTarget,
      },
      crossfadeSeconds: switch (data["crossfade_seconds"]) {
        final int seconds when crossfadeSecondsChoices.contains(seconds) =>
          seconds,
        _ => defaults.crossfadeSeconds,
      },
      musicSource: MusicSource.parse(data["music_source"]),
      lowPowerMode: LowPowerSetting.parse(data["low_power_mode"]),
      lowPowerLimitDownloads: _bool(
        data["low_power_limit_downloads"],
        defaults.lowPowerLimitDownloads,
      ),
      lowPowerDeferAnalysis: _bool(
        data["low_power_defer_analysis"],
        defaults.lowPowerDeferAnalysis,
      ),
      autoplaySuggestions: _bool(
        data["autoplay_suggestions"],
        defaults.autoplaySuggestions,
      ),
      desktopLayout: DesktopLayout.fromJson(data["desktop_layout"]),
    );
  }

  Map<String, Object?> toJson() => {
    "download_directory": downloadDirectory,
    "volume": volume,
    "previous_volume": previousVolume,
    "muted": muted,
    "theme": theme,
    "audio_format": audioFormat,
    "audio_quality": audioQuality,
    "concurrent_downloads": concurrentDownloads,
    "resume_session": resumeSession,
    "notification_action_pair": notificationActionPair,
    "accent_color": accentColor,
    "download_history_days": downloadHistoryDays,
    "normalize_loudness": normalizeLoudness,
    "loudness_target": loudnessTarget,
    "crossfade_seconds": crossfadeSeconds,
    "music_source": musicSource.id,
    "low_power_mode": lowPowerMode.id,
    "low_power_limit_downloads": lowPowerLimitDownloads,
    "low_power_defer_analysis": lowPowerDeferAnalysis,
    "autoplay_suggestions": autoplaySuggestions,
    "desktop_layout": desktopLayout.toJson(),
  };

  AppSettings copy() => AppSettings.fromJson(
    toJson(),
    defaultDownloadDirectory: downloadDirectory,
  );

  bool sameAs(AppSettings other) =>
      jsonEncode(toJson()) == jsonEncode(other.toJson());
}

class TrackDetails {
  TrackDetails({
    this.uploader = "",
    this.duration = 0,
    this.thumbnail = "",
    this.favorite = false,
    this.playCount = 0,
    this.lastPlayed = 0,
    this.sourceName = "Local",
    this.album = "",
    this.gainDb = 0,
  });

  String uploader;
  double duration;
  String thumbnail;
  bool favorite;
  int playCount;
  double lastPlayed;
  String sourceName;

  /// The album its source or tags named; empty when none did.
  String album;

  /// The listener's gain offset for this track, in dB, on top of loudness
  /// normalization (see `application/audio_adjustments.dart`).
  double gainDb;

  factory TrackDetails.fromJson(Map<String, Object?> data) => TrackDetails(
    uploader: _string(data["uploader"], ""),
    duration: _seconds(data["duration"]),
    thumbnail: _string(data["thumbnail"], ""),
    favorite: data["favorite"] == true,
    playCount: _count(data["play_count"]),
    lastPlayed: _seconds(data["last_played"]),
    sourceName: _string(data["source_name"], "Local"),
    album: _string(data["album"], ""),
    gainDb: _double(
      data["gain_db"],
      0,
    ).clamp(-maxGainOffsetDb, maxGainOffsetDb),
  );

  Map<String, Object?> toJson() => {
    "uploader": uploader,
    "duration": duration,
    "thumbnail": thumbnail,
    "favorite": favorite,
    "play_count": playCount,
    "last_played": lastPlayed,
    "source_name": sourceName,
    // Written only when set, so rows of tracks without them stay as earlier
    // releases wrote them.
    if (album.isNotEmpty) "album": album,
    if (gainDb != 0) "gain_db": gainDb,
  };

  /// The visible credit line for a track.
  String get credit {
    final name = uploader.trim();
    if (name.isNotEmpty) return name;
    final source = sourceName.trim();
    return source.isNotEmpty ? source : "Unknown source";
  }
}

class SearchResult {
  const SearchResult({
    required this.id,
    required this.title,
    required this.uploader,
    required this.duration,
    required this.thumbnail,
    required this.url,
    required this.source,
    this.providerId = youtubeProviderId,
    this.playlistTitle = "",
    this.album = "",
  });

  final String id;
  final String title;
  final String uploader;
  final double duration;
  final String thumbnail;
  final String url;
  final String source;
  final String providerId;
  final String playlistTitle;

  /// The album the source lists the track on; empty when it names none.
  final String album;

  SearchResult withPlaylistTitle(String title) => SearchResult(
    id: id,
    title: this.title,
    uploader: uploader,
    duration: duration,
    thumbnail: thumbnail,
    url: url,
    source: source,
    providerId: providerId,
    playlistTitle: title,
    album: album,
  );

  MediaIdentity? get identity =>
      MediaIdentity.fromUrl(url) ??
      (isYoutubeVideoId(id) ? MediaIdentity(providerId, id) : null);
}

class DownloadRecord {
  DownloadRecord({
    required this.id,
    required this.url,
    required this.title,
    this.uploader = "",
    this.thumbnail = "",
    this.source = youtubeMusicName,
    this.status = DownloadStatus.queued,
    this.progress = 0,
    this.filename = "",
    this.downloadedBytes = 0,
    this.totalBytes = 0,
    this.error = "",
    this.errorKind = "",
    this.recovery = "",
    double? createdAt,
    this.completedAt = 0,
    List<String>? trackIds,
    this.batchId = "",
    this.batchPosition = 0,
    this.batchSize = 0,
    this.album = "",
  }) : createdAt = createdAt ?? unixSeconds(),
       trackIds = trackIds ?? [];

  final String id;
  String url;
  String title;
  String uploader;
  String thumbnail;
  String source;
  DownloadStatus status;
  double progress;
  String filename;
  int downloadedBytes;
  int totalBytes;
  String error;
  String errorKind;
  String recovery;

  /// Whether only a newer download engine can make this download work.
  bool get needsEngineUpdate =>
      status.isUnsuccessful && recovery == "update_downloader";
  double createdAt;
  double completedAt;
  List<String> trackIds;
  String batchId;
  int batchPosition;
  int batchSize;

  /// The album the source listed, for the library track's details.
  String album;

  factory DownloadRecord.fromJson(Map<String, Object?> data) => DownloadRecord(
    id: _string(data["id"], ""),
    url: _string(data["url"], ""),
    title: _string(data["title"], ""),
    uploader: _string(data["uploader"], ""),
    thumbnail: _string(data["thumbnail"], ""),
    source: _string(data["source"], youtubeMusicName),
    status: DownloadStatus.parse(data["status"]),
    progress: _double(data["progress"], 0).clamp(0.0, 1.0),
    filename: _string(data["filename"], ""),
    downloadedBytes: _count(data["downloaded_bytes"]),
    totalBytes: _count(data["total_bytes"]),
    error: _string(data["error"], ""),
    errorKind: _string(data["error_kind"], ""),
    recovery: _string(data["recovery"], ""),
    createdAt: _seconds(data["created_at"]),
    completedAt: _seconds(data["completed_at"]),
    trackIds: [
      if (data["track_ids"] case final List<Object?> ids)
        for (final id in ids)
          if (id is String) id,
    ],
    batchId: _string(data["batch_id"], ""),
    batchPosition: _count(data["batch_position"]),
    batchSize: _count(data["batch_size"]),
    album: _string(data["album"], ""),
  );

  Map<String, Object?> toJson() => {
    "id": id,
    "url": url,
    "title": title,
    "uploader": uploader,
    "thumbnail": thumbnail,
    "source": source,
    "status": status.name,
    "progress": progress,
    "filename": filename,
    "downloaded_bytes": downloadedBytes,
    "total_bytes": totalBytes,
    "error": error,
    "error_kind": errorKind,
    "recovery": recovery,
    "created_at": createdAt,
    "completed_at": completedAt,
    "track_ids": trackIds,
    "batch_id": batchId,
    "batch_position": batchPosition,
    "batch_size": batchSize,
    if (album.isNotEmpty) "album": album,
  };

  DownloadRecord copy() => DownloadRecord.fromJson(toJson());
}

/// A play that lasted long enough to count: half the track or four minutes,
/// whichever comes first (the rule ListenBrainz and Last.fm use). It keeps the
/// title, artist, and album the track had then.
class Listen {
  Listen({
    required this.trackId,
    required this.startedAt,
    required this.listenedMs,
    required this.durationMs,
    required this.title,
    this.artist = "",
    this.album = "",
    this.source = "",
  });

  final String trackId;

  /// When the play began.
  final DateTime startedAt;

  /// How much of the track was heard, not counting skipped parts.
  final int listenedMs;

  /// The track's length; 0 when unknown.
  final int durationMs;
  final String title;
  final String artist;
  final String album;

  /// The track's stored link; empty for an imported file.
  final String source;

  /// The listener's calendar day the play began on, as days since
  /// 1970-01-01, so statistics group by local days whatever the time zone.
  int get day => localDay(startedAt);
}

/// [time]'s local calendar day as days since 1970-01-01.
int localDay(DateTime time) {
  final local = time.toLocal();
  return DateTime.utc(
        local.year,
        local.month,
        local.day,
      ).millisecondsSinceEpoch ~/
      Duration.millisecondsPerDay;
}

/// The local midnight starting [day] (days since 1970-01-01).
DateTime dayStart(int day) {
  final utc = DateTime.fromMillisecondsSinceEpoch(
    day * Duration.millisecondsPerDay,
    isUtc: true,
  );
  return DateTime(utc.year, utc.month, utc.day);
}
