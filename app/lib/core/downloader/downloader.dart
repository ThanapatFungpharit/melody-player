/// Background audio downloading, independent of music-library storage.
library;

import "dart:async";
import "dart:io";
import "dart:math";

import "package:flutter/foundation.dart";
import "package:path/path.dart" as p;
import "package:uuid/uuid.dart";

import "../../worker/worker_client.dart";
import "../artwork.dart";
import "../errors.dart";
import "../id3_lyrics.dart";
import "../media.dart";
import "../storage.dart";

/// The lifecycle of one download. The names are persisted in download history.
enum DownloadStatus {
  queued,
  downloading,
  processing,
  completed,
  failed,
  cancelled;

  static DownloadStatus parse(Object? value) =>
      values.firstWhere((status) => status.name == value, orElse: () => queued);

  /// Still waiting, transferring, or converting.
  bool get isActive =>
      this == queued || this == downloading || this == processing;

  bool get isFinished => !isActive;

  /// Finished without a file.
  bool get isUnsuccessful => this == failed || this == cancelled;
}

/// Staging directories are `<stagingDirectory>/job-<song>`, so another attempt
/// at a song carries on from what the last one left (yt-dlp continues its
/// partial stream, and skips what is already downloaded), or `job-<random>` when
/// that is taken or the link names no song.
const _stagingPrefix = "job-";

/// How long what a stopped download left waits for another attempt.
const _resumableStagingAge = Duration(days: 7);

/// Failures another attempt may get past with the same bytes. Others may have
/// come from the bytes themselves, or are about running out of space.
const _resumableFailures = {
  DownloadErrorKind.network,
  DownloadErrorKind.rateLimit,
  DownloadErrorKind.extractor,
  DownloadErrorKind.authentication,
};

/// Cover images yt-dlp leaves beside the audio.
const _coverExtensions = {".jpg", ".jpeg", ".png", ".webp"};

/// Held with an exclusive lock while a download uses its staging directory,
/// so another Melody process can tell a live directory from an abandoned one.
/// The operating system releases the lock when the process ends.
const _stagingLock = ".melody-staging.lock";

/// A staging directory with no usable lock (made by an earlier release, or
/// on a filesystem without locks) counts as abandoned once nothing in it has
/// changed for this long; an active download keeps writing.
const _unlockedStagingAge = Duration(hours: 1);

/// A download's private staging directory and the lock that marks it live.
class _Staging {
  _Staging(this.directory, this._lock);

  final Directory directory;
  RandomAccessFile? _lock;

  static Future<_Staging> create(String parent) async {
    final directory = await Directory(parent).createTemp(_stagingPrefix);
    // Without a lock the directory is still removed below, or swept by age
    // after a crash.
    return _Staging(directory, await _lockOf(directory));
  }

  /// Takes the song's folder [path], with what an earlier attempt left in it.
  /// Null when it cannot be locked, as when another Melody is using it.
  static Future<_Staging?> resume(String path) async {
    final directory = Directory(path);
    await directory.create(recursive: true);
    final lock = await _lockOf(directory);
    return lock == null ? null : _Staging(directory, lock);
  }

  static Future<RandomAccessFile?> _lockOf(Directory directory) async {
    RandomAccessFile? lock;
    try {
      lock = await File(
        p.join(directory.path, _stagingLock),
      ).open(mode: FileMode.append);
      await lock.lock(FileLock.exclusive);
      return lock;
    } on FileSystemException catch (error) {
      debugPrint("Download staging is not locked: $error");
      await lock?.close();
      return null;
    }
  }

  /// Lets the directory go, as it is, for another attempt.
  Future<void> release() async {
    final lock = _lock;
    _lock = null;
    try {
      await lock?.close();
    } on FileSystemException catch (error) {
      debugPrint("Could not release download staging: $error");
    }
  }

  /// Releases the lock and deletes the directory with everything in it.
  /// Idempotent; a failure only logs, and the next launch sweeps it.
  Future<void> remove() async {
    await release();
    // FFmpeg, ending with the job, may hold a file open a moment longer
    // (Windows refuses to delete it until then).
    for (final wait in const [Duration.zero, Duration(seconds: 2)]) {
      await Future<void>.delayed(wait);
      try {
        if (await directory.exists()) await directory.delete(recursive: true);
        return;
      } on FileSystemException catch (error) {
        if (wait > Duration.zero) {
          debugPrint("Could not remove download staging: $error");
        }
      }
    }
  }
}

/// Deletes the staging subfolders of [parent] that a download
/// abandoned when its process ended (closed mid-download, crashed, or
/// killed): partial streams, intermediate audio, and thumbnails. Folders another
/// running process still holds are kept, as are the ones in [except]. The ones
/// in [resumable] are kept too, until nothing has touched them for a week.
/// Returns how many were removed.
Future<int> _removeAbandonedStagingIn(
  String parent, {
  Set<String> except = const {},
  Set<String> resumable = const {},
  DateTime? now,
}) async {
  final moment = now ?? DateTime.now();
  final cutoff = moment.subtract(_unlockedStagingAge);
  final resumableCutoff = moment.subtract(_resumableStagingAge);
  var removed = 0;
  try {
    if (!await Directory(parent).exists()) return 0;
    await for (final entity in Directory(parent).list(followLinks: false)) {
      if (entity is! Directory ||
          !p.basename(entity.path).startsWith(_stagingPrefix) ||
          except.contains(entity.path)) {
        continue;
      }
      try {
        if (resumable.contains(entity.path) &&
            (await _lastChange(entity)).isAfter(resumableCutoff)) {
          continue;
        }
        if (!await _isAbandoned(entity, cutoff)) continue;
      } on FileSystemException {
        continue; // Removed meanwhile, or unreadable: left alone.
      }
      await _Staging(entity, null).remove();
      if (!await entity.exists()) removed++;
    }
  } on FileSystemException catch (error) {
    debugPrint("Could not look for abandoned download staging: $error");
  }
  return removed;
}

/// A live owner holds the staging lock. Without one, a directory nothing
/// has written to since [cutoff] is abandoned.
Future<bool> _isAbandoned(Directory staging, DateTime cutoff) async {
  final lockFile = File(p.join(staging.path, _stagingLock));
  if (await lockFile.exists()) {
    RandomAccessFile? lock;
    try {
      lock = await lockFile.open(mode: FileMode.append);
      await lock.lock(FileLock.exclusive);
      return true;
    } on FileSystemException {
      // Held by a running download, or locks are unsupported here.
    } finally {
      await lock?.close();
    }
  }
  return (await _lastChange(staging)).isBefore(cutoff);
}

Future<DateTime> _lastChange(Directory staging) async {
  var newest = (await staging.stat()).modified;
  await for (final entity in staging.list(
    recursive: true,
    followLinks: false,
  )) {
    final modified = (await entity.stat()).modified;
    if (modified.isAfter(newest)) newest = modified;
  }
  return newest;
}

/// A point-in-time view of a download.
class DownloadProgress {
  const DownloadProgress({
    required this.task,
    required this.url,
    required this.status,
    this.progress = 0,
    this.filename = "",
    this.downloadedBytes = 0,
    this.totalBytes = 0,
    this.error = "",
    this.mediaTitle = "",
    this.uploader = "",
    this.thumbnail = "",
  });

  final String task;
  final String url;
  final DownloadStatus status;
  final double progress;
  final String filename;
  final int downloadedBytes;
  final int totalBytes;
  final String error;
  final String mediaTitle;
  final String uploader;
  final String thumbnail;

  DownloadProgress copyWith({
    DownloadStatus? status,
    double? progress,
    String? filename,
    int? downloadedBytes,
    int? totalBytes,
    String? error,
    String? mediaTitle,
    String? uploader,
    String? thumbnail,
  }) => DownloadProgress(
    task: task,
    url: url,
    status: status ?? this.status,
    progress: progress ?? this.progress,
    filename: filename ?? this.filename,
    downloadedBytes: downloadedBytes ?? this.downloadedBytes,
    totalBytes: totalBytes ?? this.totalBytes,
    error: error ?? this.error,
    mediaTitle: mediaTitle ?? this.mediaTitle,
    uploader: uploader ?? this.uploader,
    thumbnail: thumbnail ?? this.thumbnail,
  );
}

/// The terminal outcome of one download. [artwork] is read back from the
/// completed media container so caches never become the authoritative copy.
class DownloadResult {
  const DownloadResult({
    required this.task,
    required this.url,
    required this.status,
    this.files = const [],
    this.error = "",
    this.failure,
    this.artwork,
  });

  final String task;
  final String url;
  final DownloadStatus status;
  final List<String> files;
  final String error;
  final DownloadFailure? failure;
  final Uint8List? artwork;
}

class _Cancelled implements Exception {}

class _Job {
  _Job(this.progress, this.onProgress, this.onComplete, this.lyrics);

  DownloadProgress progress;
  final void Function(DownloadProgress)? onProgress;
  final void Function(DownloadResult)? onComplete;
  final Future<String?> Function()? lyrics;
  bool cancelled = false;

  /// Stopped by the app closing, not by the user: its folder stays, for the
  /// next launch to carry on from.
  bool closing = false;
  bool started = false;
  DownloadResult? result;
}

/// Runs yt-dlp jobs through the worker with bounded concurrency.
///
/// The downloader owns only staging files. Completed files are moved into
/// [outputDirectory]; callers decide whether to register them.
class Downloader {
  Downloader(
    this._worker,
    this._outputDirectory, {
    int maxWorkers = 4,
    Set<String> audioExtensions = const {".mp3"},
    this._options = const {},
    this.lyricsTimeout = const Duration(seconds: 15),
    required this.stagingDirectory,
  }) : _maxWorkers = max(1, maxWorkers),
       _audioExtensions = {
         for (final item in audioExtensions) item.toLowerCase(),
       } {
    Directory(_outputDirectory).createSync(recursive: true);
    Directory(stagingDirectory).createSync(recursive: true);
  }

  final WorkerClient _worker;
  String _outputDirectory;

  /// Where completed audio files are placed: the music folder.
  String get outputDirectory => _outputDirectory;

  /// Private folder for each job's partial streams, intermediate audio, and
  /// thumbnails, one locked subfolder per job; nothing else is in it. It is
  /// never the music folder, which on Android accepts only audio.
  final String stagingDirectory;

  /// Sends later downloads to [directory]. Refused while any job is queued
  /// or running, since a job stages and finishes in one directory.
  void changeOutputDirectory(String directory) {
    if (_inFlight > 0) {
      throw StateError("Downloads are still in progress");
    }
    Directory(directory).createSync(recursive: true);
    _outputDirectory = directory;
  }

  int _maxWorkers;
  Set<String> _audioExtensions;

  /// yt-dlp options for jobs that start from now on.
  Map<String, Object?> _options;

  /// Changes what jobs that start from now on use; a running job keeps what it
  /// started with. A higher limit starts waiting jobs at once, and a lower one
  /// lets running jobs finish.
  void configure({
    required int maxWorkers,
    required Set<String> audioExtensions,
    required Map<String, Object?> options,
  }) {
    _maxWorkers = max(1, maxWorkers);
    _audioExtensions = {for (final item in audioExtensions) item.toLowerCase()};
    _options = options;
    scheduleMicrotask(_pump);
  }

  /// How long a job waits for its lyrics before downloading without them.
  final Duration lyricsTimeout;
  final Map<String, _Job> _jobs = {};
  final List<String> _queue = [];
  final Set<String> _reservedNames = {};

  /// Staging directories of this downloader's running jobs. POSIX locks do
  /// not exclude their own process, so the sweep skips these by name.
  final Set<String> _activeStaging = {};
  int _running = 0;
  int _inFlight = 0;
  bool _shutdown = false;

  /// Starts a download and returns its task id immediately.
  ///
  /// [lyrics] supplies text (plain or LRC) to embed in the audio file; it is
  /// asked once the job starts. Lyrics are optional: a failure or a slow
  /// answer never fails the download.
  String start(
    String url, {
    void Function(DownloadProgress)? onProgress,
    void Function(DownloadResult)? onComplete,
    Future<String?> Function()? lyrics,
  }) {
    final source = url.trim();
    if (source.isEmpty) throw ArgumentError("A download URL is required");
    if (_shutdown) throw StateError("The downloader has been shut down");
    final task = const Uuid().v4();
    final job = _Job(
      DownloadProgress(task: task, url: source, status: DownloadStatus.queued),
      onProgress,
      onComplete,
      lyrics,
    );
    _jobs[task] = job;
    _inFlight++;
    _queue.add(task);
    _notify(job);
    scheduleMicrotask(_pump);
    return task;
  }

  /// Requests cancellation. Returns false for a terminal or unknown task.
  bool cancel(String task) {
    final job = _jobs[task];
    if (job == null || job.result != null) return false;
    job.cancelled = true;
    if (!job.started) {
      _queue.remove(task);
      _finish(job, DownloadStatus.cancelled);
    } else {
      unawaited(_worker.cancel(task).catchError((Object _) {}));
    }
    return true;
  }

  void shutdown({bool cancelPending = false}) {
    _shutdown = true;
    if (!cancelPending) return;
    for (final MapEntry(key: task, value: job) in _jobs.entries.toList()) {
      if (!job.cancelled) job.closing = true;
      cancel(task);
    }
  }

  void _pump() {
    while (_running < _maxWorkers && _queue.isNotEmpty) {
      final job = _jobs[_queue.removeAt(0)]!;
      job.started = true;
      _running++;
      unawaited(
        _run(job).whenComplete(() {
          _running--;
          _pump();
        }),
      );
    }
  }

  Future<void> _run(_Job job) async {
    var files = <String>[];
    Uint8List? artwork;
    try {
      _raiseIfCancelled(job);
      _update(job, job.progress.copyWith(status: DownloadStatus.downloading));
      (files, artwork) = await _downloadOne(job);
      _raiseIfCancelled(job);
    } on _Cancelled {
      await _removeFiles(files);
      _finish(job, DownloadStatus.cancelled);
      return;
    } catch (error) {
      debugPrint("Download failed: ${job.progress.url}: $error");
      await _removeFiles(files);
      _finish(job, DownloadStatus.failed, error: error);
      return;
    }
    _finish(job, DownloadStatus.completed, files: files, artwork: artwork);
  }

  Future<(List<String>, Uint8List?)> _downloadOne(_Job job) async {
    final owned = await _openStaging(job.progress.url);
    final staging = owned.directory;
    var keepStaging = false;
    try {
      // FFmpeg tags MP3 lyrics as a TXXX frame players ignore; those get a
      // proper USLT frame after the download instead, so their lookup runs
      // alongside it. Other formats need the lyrics before FFmpeg runs.
      final audioExtensions = _audioExtensions;
      final options = _options;
      final tagsMp3 = audioExtensions.contains(".mp3");
      final lyricsLookup = _lyrics(job);
      final tagLyrics = tagsMp3 ? null : await lyricsLookup;
      _raiseIfCancelled(job);
      final completed = await _worker.download(
        task: job.progress.task,
        url: job.progress.url,
        directory: staging.path,
        options: options,
        metadata: {"lyrics": ?tagLyrics},
        onProgress: (progress) => _onWorkerProgress(job, progress),
      );
      if (!completed) throw _Cancelled();
      _raiseIfCancelled(job);
      if (tagsMp3) {
        final lyrics = await lyricsLookup;
        _raiseIfCancelled(job);
        if (lyrics != null) await _writeMp3Lyrics(staging, lyrics);
      }
      final artwork = await _embeddedArtwork(staging, audioExtensions);
      final files = await _moveDownloadedFiles(job, staging, audioExtensions);
      if (files.isEmpty) {
        throw DownloadError("The download did not produce an audio file");
      }
      return (files, artwork.isEmpty ? null : artwork);
    } on _Cancelled {
      keepStaging = job.closing;
      rethrow;
    } catch (error) {
      keepStaging = _resumableFailures.contains(
        classifyDownloadError(error).kind,
      );
      rethrow;
    } finally {
      // Every outcome ends here; the directory outlives only one another
      // attempt can carry on from, and a process that dies first.
      if (keepStaging) {
        await owned.release();
      } else {
        await owned.remove();
      }
      _activeStaging.remove(staging.path);
    }
  }

  /// The song's folder, unless it has none or another job or process holds it.
  Future<_Staging> _openStaging(String url) async {
    final path = _songStaging(url);
    // Claimed before waiting, so a job started alongside this one looks elsewhere.
    if (path != null && _activeStaging.add(path)) {
      if (await _Staging.resume(path) case final staging?) return staging;
      _activeStaging.remove(path);
    }
    final staging = await _Staging.create(stagingDirectory);
    _activeStaging.add(staging.directory.path);
    return staging;
  }

  String? _songStaging(String url) {
    final identity = MediaIdentity.fromUrl(url);
    if (identity == null) return null;
    final name = identity.key.replaceAll(":", "_");
    final path = p.join(stagingDirectory, "$_stagingPrefix$name");
    // The folder is deleted with everything in it when the download ends,
    // so it must be a direct child of the staging folder, whatever the ID.
    if (p.basename(path) != "$_stagingPrefix$name" ||
        !p.equals(
          p.dirname(p.normalize(path)),
          p.normalize(stagingDirectory),
        )) {
      return null;
    }
    return path;
  }

  /// Deletes staging directories that a download abandoned when its
  /// process ended ([_removeAbandonedStagingIn]), except this downloader's
  /// own running jobs and what [resumableUrls] left for another attempt.
  /// Returns how many were removed.
  Future<int> removeAbandonedStaging({
    Iterable<String> resumableUrls = const [],
    DateTime? now,
  }) => _removeAbandonedStagingIn(
    stagingDirectory,
    except: _activeStaging,
    resumable: {for (final url in resumableUrls) ?_songStaging(url)},
    now: now,
  );

  Future<String?> _lyrics(_Job job) async {
    final source = job.lyrics;
    if (source == null) return null;
    try {
      final text = await source().timeout(lyricsTimeout);
      return text == null || text.trim().isEmpty ? null : text;
    } on Object catch (error) {
      debugPrint("Downloading without lyrics: ${job.progress.url}: $error");
      return null;
    }
  }

  /// Embeds lyrics in staged MP3s before their artwork is verified, so the
  /// verification also covers the rewritten tag.
  Future<void> _writeMp3Lyrics(Directory staging, String lyrics) async {
    await for (final entity in staging.list()) {
      if (entity is! File || p.extension(entity.path).toLowerCase() != ".mp3") {
        continue;
      }
      try {
        if (!await writeId3Lyrics(entity.path, lyrics)) {
          debugPrint("Lyrics were not embedded: unsupported ID3 tag");
        }
      } on Object catch (error) {
        debugPrint("Lyrics were not embedded in ${entity.path}: $error");
      }
    }
  }

  void _onWorkerProgress(_Job job, WorkerProgress data) {
    if (job.cancelled || job.result != null) return;
    final total = data.totalBytes;
    _update(
      job,
      job.progress.copyWith(
        status: data.processing
            ? DownloadStatus.processing
            : DownloadStatus.downloading,
        progress: total > 0
            ? (data.downloadedBytes / total).clamp(0.0, 1.0)
            : 0.0,
        filename: data.filename,
        downloadedBytes: data.downloadedBytes,
        totalBytes: total,
        mediaTitle: data.title,
        uploader: data.uploader,
        thumbnail: data.thumbnail,
      ),
    );
  }

  /// Reads back the cover art burned into the staged audio, for the UI cache,
  /// or the image yt-dlp could not burn in. A song without either is still the
  /// song: it plays with a placeholder.
  Future<Uint8List> _embeddedArtwork(
    Directory staging,
    Set<String> audioExtensions,
  ) async {
    var largest = Uint8List(0);
    await for (final entity in staging.list()) {
      if (entity is! File ||
          !audioExtensions.contains(p.extension(entity.path).toLowerCase())) {
        continue;
      }
      try {
        final artwork = await readEmbeddedArtwork(entity.path);
        if (artwork.length > largest.length) largest = artwork;
        if (artwork.isEmpty) {
          debugPrint("${entity.path} holds no readable cover art");
        }
      } on Object catch (error) {
        debugPrint("Could not read the cover art of ${entity.path}: $error");
      }
    }
    return largest.isEmpty ? _coverBeside(staging) : largest;
  }

  Future<Uint8List> _coverBeside(Directory staging) async {
    final covers = [
      await for (final entity in staging.list())
        if (entity is File &&
            _coverExtensions.contains(p.extension(entity.path).toLowerCase()))
          entity,
    ]..sort((a, b) => a.path.compareTo(b.path));
    for (final cover in covers) {
      try {
        return await cover.readAsBytes();
      } on FileSystemException catch (error) {
        debugPrint("Could not read the cover ${cover.path}: $error");
      }
    }
    return Uint8List(0);
  }

  Future<List<String>> _moveDownloadedFiles(
    _Job job,
    Directory staging,
    Set<String> audioExtensions,
  ) async {
    final files = <String>[];
    // Listed up front: moving entries out of a directory while it is being
    // enumerated can skip or repeat entries on some filesystems. Sorted so
    // the destination names do not depend on listing order.
    final staged = [
      await for (final entity in staging.list())
        if (entity is File &&
            audioExtensions.contains(p.extension(entity.path).toLowerCase()))
          entity,
    ]..sort((a, b) => a.path.compareTo(b.path));
    try {
      for (final entity in staged) {
        _raiseIfCancelled(job);
        if (await entity.length() <= 0) {
          throw DownloadError(
            "The download produced an empty audio file: ${p.basename(entity.path)}",
          );
        }
        final destination = _reserveDestination(p.basename(entity.path));
        try {
          // Copies when the music folder is on another volume.
          await moveFile(entity.path, destination);
        } finally {
          // Once moved, the file itself prevents collisions.
          _reservedNames.remove(destination);
        }
        files.add(destination);
      }
    } catch (_) {
      await _removeFiles(files);
      rethrow;
    }
    return files;
  }

  String _reserveDestination(String name) {
    final destination = availablePath(
      outputDirectory,
      name,
      reserved: _reservedNames,
    );
    _reservedNames.add(destination);
    return destination;
  }

  void _update(_Job job, DownloadProgress progress) {
    if (job.result != null) return;
    job.progress = progress;
    _notify(job);
  }

  void _finish(
    _Job job,
    DownloadStatus status, {
    List<String> files = const [],
    Object? error,
    Uint8List? artwork,
  }) {
    if (job.result != null) return;
    // Cancellation accepted before completion wins and owns cleanup.
    if (job.cancelled && status != DownloadStatus.cancelled) {
      unawaited(_removeFiles(files));
      status = DownloadStatus.cancelled;
      files = const [];
      error = null;
    }
    final message = error == null ? "" : "$error";
    job.progress = job.progress.copyWith(
      status: status,
      progress: status == DownloadStatus.completed
          ? 1.0
          : job.progress.progress,
      error: message,
    );
    job.result = DownloadResult(
      task: job.progress.task,
      url: job.progress.url,
      status: status,
      files: files,
      error: message,
      failure: status == DownloadStatus.failed
          ? classifyDownloadError(error ?? message)
          : null,
      artwork: status == DownloadStatus.completed ? artwork : null,
    );
    _inFlight--;
    _jobs.remove(job.progress.task);
    _notify(job);
    try {
      job.onComplete?.call(job.result!);
    } catch (error) {
      debugPrint("Download completion callback failed: $error");
    }
  }

  static void _raiseIfCancelled(_Job job) {
    if (job.cancelled) throw _Cancelled();
  }

  /// Best effort: a locked output must not hide the real outcome.
  static Future<void> _removeFiles(List<String> files) async {
    for (final path in files) {
      await deleteQuietly(path);
    }
  }

  static void _notify(_Job job) {
    try {
      job.onProgress?.call(job.progress);
    } catch (error) {
      debugPrint("Download progress callback failed: $error");
    }
  }
}
