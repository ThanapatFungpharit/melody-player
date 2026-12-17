import "dart:async";
import "dart:math" show cos, ln10, log, max, min, pi, pow, sin;

import "package:audio_session/audio_session.dart";
import "package:flutter/foundation.dart";
import "package:just_audio/just_audio.dart";

import "equalizer.dart";
import "native_queue_policy.dart";
import "system_media_session.dart";

/// How the engine repeats when a track or the queue ends.
enum AudioRepeatMode { off, track, queue }

/// One row of the engine's queue, with the metadata system controls show.
@immutable
class AudioQueueItem {
  const AudioQueueItem({
    required this.trackId,
    required this.source,
    this.title = "",
    this.artist = "",
    this.album = "",
    this.artworkUri = "",
    this.gain = 1,
  });

  final String trackId;

  /// A local path.
  final String source;
  final String title;
  final String artist;
  final String album;
  final String artworkUri;

  /// Loudness normalization: a linear amplitude factor for this row, from 0
  /// to [AudioEngine.maxGain], applied on top of the volume while it plays.
  final double gain;

  bool get isPlayable => trackId.isNotEmpty && source.isNotEmpty;
}

/// Decoder phases reported to listeners. [loading] reaches only the system
/// media session; the app keeps its play intent until ready or completed.
enum AudioPlaybackState { loading, playing, paused, completed, stopped }

/// A decoder event. Every event carries the generation it belongs to, so
/// listeners can ignore events from a superseded selection.
sealed class AudioEngineEvent {
  const AudioEngineEvent(this.generation);

  final int generation;
}

/// The selected source is ready to play.
final class AudioLoaded extends AudioEngineEvent {
  const AudioLoaded(super.generation);
}

final class AudioDurationChanged extends AudioEngineEvent {
  const AudioDurationChanged(this.duration, super.generation);

  final Duration duration;
}

/// Published at most once per second of playback, and after every seek.
final class AudioPositionChanged extends AudioEngineEvent {
  const AudioPositionChanged(this.position, super.generation);

  final Duration position;
}

final class AudioStateChanged extends AudioEngineEvent {
  const AudioStateChanged(this.state, super.generation);

  final AudioPlaybackState state;
}

/// The engine advanced its queue by itself (completion, repeat, or a system
/// control). Native transitions use odd generations.
final class AudioTrackChanged extends AudioEngineEvent {
  const AudioTrackChanged(this.trackId, this.index, super.generation);

  final String trackId;
  final int index;
}

final class AudioFailed extends AudioEngineEvent {
  const AudioFailed(this.message, super.generation);

  final String message;
}

typedef AudioEngineListener = void Function(AudioEngineEvent event);

/// What the engine is playing right now, for adopting a decoder that outlived
/// the widget tree or refreshing state after the app resumes.
@immutable
class AudioEngineSnapshot {
  const AudioEngineSnapshot({
    required this.generation,
    this.trackId,
    this.source,
    this.title = "",
    this.artist = "",
    this.album = "",
    this.artworkUri = "",
    this.queueIndex = -1,
    this.position,
    this.duration,
    this.playing = false,
  });

  final int generation;
  final String? trackId;

  /// The active path; null when nothing is loaded.
  final String? source;
  final String title;
  final String artist;
  final String album;
  final String artworkUri;
  final int queueIndex;
  final Duration? position;
  final Duration? duration;
  final bool playing;

  bool get hasSource => source != null && source!.isNotEmpty;
}

/// System media commands the engine or the app can carry out.
enum MediaCommand {
  play,
  pause,
  stop,
  skipToNext,
  skipToPrevious,
  seekTo,
  rewind,
  fastForward,
  shuffleUpcoming,
  cycleRepeat,
  toggleFavorite;

  /// Maps a platform action name (`skipToNext`, `shuffleUpcoming`, ...).
  static MediaCommand? parse(String name) {
    final lowered = name.toLowerCase();
    // Windows and Apple report their built-in shuffle and repeat controls
    // under these names.
    if (lowered == "shuffle") return shuffleUpcoming;
    if (lowered == "repeat") return cycleRepeat;
    for (final command in values) {
      if (command.name.toLowerCase() == lowered) return command;
    }
    return null;
  }
}

/// One row of the decoder's playlist, and the queue row it was made from.
@immutable
class _NativeRow {
  const _NativeRow(this.queueIndex, this.trackId, this.source);

  final int queueIndex;
  final String trackId;
  final String source;

  bool sameMedia(_NativeRow other) =>
      trackId == other.trackId && source == other.source;

  /// The same media from the same queue row.
  bool sameRow(_NativeRow other) =>
      queueIndex == other.queueIndex && sameMedia(other);
}

/// The next row's decoder, loaded silent and paused, waiting for its
/// crossfade to start.
class _IncomingDecoder {
  _IncomingDecoder(this.player, this.row);

  final AudioPlayer player;
  final _NativeRow row;
  bool loaded = false;

  /// The incoming track's length, once loaded; null when the decoder does
  /// not know it.
  Duration? duration;
}

/// The previous track fading out under the one now playing.
class _CrossfadeInProgress {
  _CrossfadeInProgress({
    required this.outgoingPlayer,
    required this.outgoingGain,
    required this.length,
  });

  final AudioPlayer outgoingPlayer;

  /// The outgoing track's normalization gain, which its fade scales down.
  final double outgoingGain;
  final Duration length;
  final Stopwatch elapsed = Stopwatch()..start();
  Timer? ticker;

  /// How far through the fade it is, from 0 to 1.
  double get progress => length <= Duration.zero
      ? 1
      : (elapsed.elapsedMicroseconds / length.inMicroseconds)
            .clamp(0.0, 1.0)
            .toDouble();
}

/// Process-scoped player shared by the app and the system media session.
/// just_audio owns decoding, buffering, and gapless transitions.
///
/// The queue can be any length, but the decoder only ever holds the playing
/// row and the next [upcomingRows], so the work of a selection or an edit
/// does not grow with the queue. Its playlist is linear: repeating the queue
/// appends the first rows again rather than using the decoder's loop mode, and
/// the window slides forward as tracks finish. Edits change only rows after
/// the playing one, so they never disturb it or shift its index. (Rows already
/// played stay behind it until the next selection. Removing them would shift
/// the index under the decoder's asynchronous events, and they are few.)
///
/// Explicit requests carry an even generation chosen by the caller; queue
/// transitions the engine makes by itself take the next odd one.
class AudioEngine {
  AudioEngine._();

  static final AudioEngine instance = AudioEngine._();

  /// How many rows the decoder holds after the playing one. A gapless
  /// transition needs only one; the rest keep music going for about half an
  /// hour should this isolate ever fall behind the decoder.
  static const upcomingRows = 8;

  SystemMediaSession get _session => SystemMediaSession.instance;

  AudioEngineListener? _listener;
  AudioPlayer? _player;
  AudioPlayer? _preparingPlayer;
  Future<void>? _sessionFuture;
  StreamSubscription<AudioInterruptionEvent>? _interruptionSubscription;

  /// Another app holds the audio output (a call, say). just_audio pauses the
  /// playing decoder and resumes it afterwards, but knows nothing of a
  /// selection that finishes loading meanwhile, or of a decoder the engine
  /// moves on to the next row (its pause makes just_audio forget the
  /// interruption): those wait here, in [_heldStart], until the output comes
  /// back.
  bool _interrupted = false;
  AudioPlayer? _heldStart;
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  List<AudioQueueItem> _queue = const [];
  List<_NativeRow> _rows = const [];

  /// The queue row after a playing track whose own row was removed.
  int _detachedSuccessor = -1;

  /// Serializes changes to the decoder's playlist; [_rowsStale] says a change
  /// to the queue or the playing row has not reached it yet.
  Future<void> _rowSync = Future.value();
  bool _rowsStale = false;
  String? _activeSource;
  String? _activeTrackId;
  AudioRepeatMode _repeatMode = AudioRepeatMode.off;
  int _queueIndex = -1;
  int _playlistIndex = -1;
  int _generation = 0;
  int _loadToken = 0;
  int? _pendingLoadedGeneration;
  int? _reportedErrorGeneration;
  int _positionBucket = -1;
  Duration? _reportedDuration;
  Duration? _pendingSeekPosition;
  double _volume = 1;

  /// The active row's normalization gain, and the preparing selection's.
  double _gain = 1;
  double _preparingGain = 1;

  /// The volume last given to the active decoder, and the ramp moving it.
  double _appliedVolume = 1;
  Timer? _ramp;

  /// Fires as the active track nears a gapless transition to a row with
  /// another gain; [_boundaryGain] is that gain once the volume heads for it.
  Timer? _boundaryTimer;
  double? _boundaryGain;
  bool _playbackWanted = false;

  /// The decoder [_continueQueue] is moving on, so it runs once for it.
  AudioPlayer? _continuing;

  /// How long an automatic transition overlaps the two tracks; zero keeps
  /// the gapless handoff.
  Duration _crossfade = Duration.zero;

  /// The next row's decoder, prepared before its crossfade starts.
  _IncomingDecoder? _incomingDecoder;

  /// The fade running right now, if any. [_player] is already the incoming
  /// track's decoder while the outgoing one fades under it.
  _CrossfadeInProgress? _crossfadeInProgress;

  /// A row whose transition stays gapless: its decoder failed to load, or
  /// too little of the outgoing track was left to fade.
  _NativeRow? _gaplessRow;

  /// The listener has been told the queue finished. Edits wait for the next
  /// Play or Next: appending to a finished media_kit decoder starts the new
  /// row by itself and leaves it unable to advance or report completion.
  bool _queueFinished = false;

  void attach(AudioEngineListener listener, {double volume = 1}) {
    _listener = listener;
    setVolume(volume);
  }

  void detach(AudioEngineListener listener) {
    if (identical(_listener, listener)) _listener = null;
  }

  // -- requests ------------------------------------------------------------

  /// Installs a complete queue and selects [currentIndex], or the first
  /// playable row after it. Reads only the rows the decoder will hold.
  Future<void> setQueue(
    List<AudioQueueItem> items, {
    required int currentIndex,
    required int generation,
    AudioRepeatMode repeatMode = AudioRepeatMode.off,
    bool autoplay = false,
    Duration position = Duration.zero,
  }) async {
    final length = items.length;
    final rows = length == 0
        ? const <int>[]
        : upcomingQueueRows(
            length: length,
            start: currentIndex.clamp(0, length - 1).toInt(),
            wrap: repeatMode == AudioRepeatMode.queue,
            limit: upcomingRows + 1,
            playable: (row) => items[row].isPlayable,
          );
    if (rows.isEmpty) {
      await clearSource();
      return;
    }
    await _select(
      rows: [for (final row in rows) _rowFor(items, row)],
      queue: items,
      generation: generation,
      repeatMode: repeatMode,
      autoplay: autoplay,
      position: position,
      gain: items[rows.first].gain,
    );
  }

  /// Edits the queue around the active decoder without interrupting it. A
  /// new gain for the active row fades in rather than jumping.
  Future<void> updateQueue(
    List<AudioQueueItem> items, {
    required int currentIndex,
    AudioRepeatMode repeatMode = AudioRepeatMode.off,
  }) {
    _queue = items;
    _repeatMode = repeatMode;
    if (_player == null || _activeSource == null) return Future.value();
    final position = reconcileNativeQueue(
      items.length,
      (row) => items[row].trackId,
      _activeTrackId,
      currentIndex,
    );
    _queueIndex = position.activeIndex;
    _detachedSuccessor = position.detachedSuccessorIndex;
    if (_queueIndex >= 0) {
      final gain = items[_queueIndex].gain;
      if (gain != _gain) _applyGain(gain, fade: true);
    }
    return _syncRows();
  }

  _NativeRow _rowFor(List<AudioQueueItem> items, int row) =>
      _NativeRow(row, items[row].trackId, items[row].source);

  /// What should follow the playing row, from the queue as it is now.
  List<_NativeRow> _upcoming() {
    final queue = _queue;
    final start = _queueIndex >= 0 ? _queueIndex + 1 : _detachedSuccessor;
    return [
      for (final row in upcomingQueueRows(
        length: queue.length,
        start: start,
        wrap: _repeatMode == AudioRepeatMode.queue,
        limit: upcomingRows,
        playable: (row) => queue[row].isPlayable,
      ))
        _rowFor(queue, row),
    ];
  }

  /// Brings the decoder's playlist to the queue. Requests coalesce and run one
  /// at a time; one that arrives meanwhile, such as a transition during an
  /// edit, makes the running pass stop early for the next to start from the
  /// new state.
  Future<void> _syncRows() {
    _rowsStale = true;
    final run = _rowSync.then((_) => _applyRows());
    _rowSync = run.catchError((Object _) {});
    return run;
  }

  /// Keeps the rows that already follow the playing one correctly, removes
  /// the rest, and appends what is missing. Appending one row at a time is
  /// the one insertion every backend does correctly: just_audio_media_kit
  /// cannot insert within a playlist.
  Future<void> _applyRows() async {
    final player = _player;
    if (!_rowsStale || player == null || _queueFinished) return;
    _rowsStale = false;
    final wanted = _upcoming();
    final first = _playlistIndex + 1;
    var kept = 0;
    while (kept < wanted.length &&
        first + kept < _rows.length &&
        _rows[first + kept].sameMedia(wanted[kept])) {
      kept++;
    }
    final stale = _rows.length;
    _rows = [..._rows.take(first), ...wanted.take(kept)];
    if (first + kept < stale) {
      await player.removeAudioSourceRange(first + kept, stale);
    }
    for (final row in wanted.skip(kept)) {
      if (player != _player || _rowsStale) return;
      _rows = [..._rows, row];
      await player.addAudioSource(AudioSource.file(row.source));
    }
    if (player != _player || _rowsStale) return;
    final loopMode = _nativeLoopMode;
    if (player.loopMode != loopMode) await player.setLoopMode(loopMode);
    if (player == _player) _planBoundary();
  }

  /// A playing track whose row was removed does not repeat: its next
  /// transition returns to the queue.
  LoopMode get _nativeLoopMode =>
      _queueIndex < 0 && _repeatMode == AudioRepeatMode.track
      ? LoopMode.off
      : _loopMode(_repeatMode);

  /// Abandons a selection that is still preparing; the active decoder keeps
  /// playing.
  void cancelLoad() {
    _loadToken++;
    _pendingSeekPosition = null;
    final candidate = _preparingPlayer;
    _preparingPlayer = null;
    if (candidate != null) {
      _restorePlaybackIntent();
      unawaited(candidate.dispose().catchError((Object _) {}));
    }
  }

  /// Releases every decoder.
  Future<void> clearSource() async {
    _loadToken++;
    _pendingSeekPosition = null;
    _playbackWanted = false;
    _discardIncoming();
    _endCrossfade(replan: false);
    _gaplessRow = null;
    final player = _player;
    final preparing = _preparingPlayer;
    _player = null;
    _preparingPlayer = null;
    _cancelRamp();
    _cancelBoundary();
    _cancelProgress();
    _queue = const [];
    _rows = const [];
    _rowSync = Future.value();
    _rowsStale = false;
    _queueFinished = false;
    _detachedSuccessor = -1;
    _queueIndex = -1;
    _playlistIndex = -1;
    _activeSource = null;
    _activeTrackId = null;
    _pendingLoadedGeneration = null;
    _cancelSubscriptionsSoon();
    if (player != null) {
      // The released decoder can no longer report its own final state, and
      // system controls must not keep advertising it as playing.
      _session.onEngineEvent(
        AudioStateChanged(AudioPlaybackState.stopped, _generation),
      );
    }
    for (final decoder in <AudioPlayer>{?player, ?preparing}) {
      try {
        await decoder.dispose();
      } catch (error) {
        debugPrint("AudioEngine: player cleanup failed: $error");
      }
    }
  }

  AudioEngineSnapshot snapshot() {
    final player = _player;
    final metadata = _session.currentMetadata;
    return AudioEngineSnapshot(
      generation: _generation,
      trackId: _activeTrackId,
      source: _activeSource,
      title: metadata.title,
      artist: metadata.artist,
      album: metadata.album,
      artworkUri: metadata.artworkUri,
      queueIndex: _queueIndex,
      position: player?.position,
      duration: player?.duration,
      playing: player?.playing ?? false,
    );
  }

  /// Starts playback. A positive [position] seeks first; zero keeps the
  /// position a preparing selection was requested at.
  Future<void> play({Duration position = Duration.zero}) async {
    if (position > Duration.zero) _endCrossfade();
    _endHold();
    _playbackWanted = true;
    _retainPlayback();
    if (_preparingPlayer != null) {
      if (position > Duration.zero) _pendingSeekPosition = position;
      return;
    }
    final player = _player;
    if (player != null) await _resume(player, position: position);
  }

  Future<void> resume() async {
    _endHold();
    _playbackWanted = true;
    _retainPlayback();
    final player = _player;
    if (_preparingPlayer == null && player != null) await _resume(player);
  }

  Future<void> pause() async {
    _playbackWanted = false;
    _endCrossfade();
    await _player?.pause();
  }

  /// Tracks interruptions for selections that load during one. Ducking
  /// leaves playback going, so it is not one. Only a short interruption
  /// (Android's transient focus loss) holds a selection: after a lasting one,
  /// such as another app's music, Android never gives the output back, and a
  /// later Play claims it again.
  @visibleForTesting
  void interruption(AudioInterruptionEvent event) {
    if (event.type == AudioInterruptionType.duck) return;
    if (event.begin) {
      // The outgoing track stops with the interruption rather than coming
      // back in the middle of its fade.
      _endCrossfade();
      _interrupted = event.type == AudioInterruptionType.pause;
      if (!_interrupted) _heldStart = null;
      return;
    }
    _interrupted = false;
    final held = _heldStart;
    _heldStart = null;
    // Only an output given back resumes, as just_audio does for the decoder
    // it paused; the user may also have paused or chosen another track.
    if (event.type == AudioInterruptionType.pause &&
        held != null &&
        identical(held, _player) &&
        _playbackWanted &&
        !held.playing) {
      _startPlaying(held);
    }
  }

  Future<void> seek(Duration position) async {
    _endCrossfade();
    final player = _player;
    if (_preparingPlayer != null) {
      _pendingSeekPosition = position;
    } else if (player != null) {
      await _seekCurrent(player, position);
    }
  }

  /// Sets the listener's volume, which the active row's normalization gain
  /// scales. Applied at once, cutting short a gain fade.
  void setVolume(double value) {
    _volume = value.clamp(0, 1).toDouble();
    _cancelRamp();
    if (_crossfadeInProgress != null) {
      // Both tracks follow the new volume from their place in the fade.
      _tickCrossfade();
    } else {
      // Nearing a transition, the next track's level is the one to keep.
      _setPlayerVolume(_level(_boundaryGain ?? _gain));
    }
    final preparing = _preparingPlayer;
    if (preparing != null && !identical(preparing, _player)) {
      _sendVolume(preparing, _level(_preparingGain));
    }
    _planBoundary();
  }

  /// How long a new gain for the playing row takes to fade in.
  static const gainRamp = Duration(milliseconds: 1500);

  /// How long before a gapless transition to a quieter row the outgoing
  /// track eases down to that row's level. The engine learns of a native
  /// transition only after it is audible, so without this the next track's
  /// first moments would play at the previous track's gain.
  static const boundaryLead = Duration(milliseconds: 150);
  static const _boundarySlack = Duration(milliseconds: 50);

  /// Moves the active decoder to the volume times [gain]: at once for a new
  /// track, or as a fade when the playing track's gain changes.
  void _applyGain(double gain, {required bool fade}) {
    _gain = _clampGain(gain);
    _boundaryGain = null;
    if (_crossfadeInProgress != null) {
      // The fade reaches the new gain on its own.
      _tickCrossfade();
      return;
    }
    final to = _level(_gain);
    if (fade) {
      _rampVolume(to, gainRamp, const Duration(milliseconds: 50));
    } else {
      _cancelRamp();
      _setPlayerVolume(to);
    }
    _planBoundary();
  }

  /// Moves the active decoder's volume to [to] over [duration], in equal
  /// steps of decibels (which sound even).
  void _rampVolume(double to, Duration duration, Duration step) {
    _cancelRamp();
    final from = _appliedVolume;
    final steps = max(1, duration.inMicroseconds ~/ step.inMicroseconds);
    if (steps == 1 || from <= 0 || to <= 0 || (from - to).abs() < 0.001) {
      _setPlayerVolume(to);
      return;
    }
    var done = 0;
    _ramp = Timer.periodic(step, (timer) {
      done++;
      _setPlayerVolume(
        done >= steps ? to : from * pow(to / from, done / steps),
      );
      if (done >= steps) _cancelRamp();
    });
  }

  /// The gain of the row a native transition would play next, when it
  /// differs from the active row's.
  double? _nextGain(AudioPlayer player) {
    final next = player.nextIndex;
    if (next == null || next == player.currentIndex || next >= _rows.length) {
      return null;
    }
    final row = _rows[next].queueIndex;
    if (row >= _queue.length) return null;
    final gain = _clampGain(_queue[row].gain);
    return (gain - _gain).abs() < 0.001 ? null : gain;
  }

  /// Schedules the volume change for the next gapless transition from the
  /// playhead, so it lands on the boundary rather than when the engine
  /// hears about it. Replanned on every play, pause, seek, track, queue,
  /// gain, and volume change; an approach that did not end in a transition
  /// (a pause or seek near the end) is undone.
  void _planBoundary() {
    _cancelBoundaryTimer();
    // The fade sets both levels until it ends, and replans then.
    if (_crossfadeInProgress != null) return;
    final player = _player;
    final duration = player?.duration;
    final active =
        player != null &&
        duration != null &&
        player.playing &&
        player.processingState == ProcessingState.ready;
    final next = active ? _nextGain(player) : null;
    if (_boundaryGain case final heading?) {
      // Still heading for the same transition: let the approach finish.
      if (active &&
          next == heading &&
          duration - player.position <= boundaryLead + _boundarySlack) {
        return;
      }
      _boundaryGain = null;
      _cancelRamp();
      _setPlayerVolume(_level(_gain));
    }
    // A crossfade takes the next row from its own decoder, which starts at
    // its own level, so the boundary needs no approach.
    if (active && _planCrossfade(player, duration)) return;
    if (!active || next == null) return;
    // A louder next track switches at the boundary; a quieter one is
    // reached by then.
    final lead = next < _gain ? boundaryLead : Duration.zero;
    final wait = duration - player.position - lead;
    _boundaryTimer = Timer(
      wait.isNegative ? Duration.zero : wait,
      () => _approachBoundary(player, duration),
    );
  }

  void _approachBoundary(AudioPlayer player, Duration duration) {
    _boundaryTimer = null;
    if (player != _player || !player.playing) return;
    final next = _nextGain(player);
    if (next == null) return;
    final remaining = duration - player.position;
    // Timers can fire early; wait for the edge if it is still far off.
    if (remaining > boundaryLead + _boundarySlack) {
      _planBoundary();
      return;
    }
    _boundaryGain = next;
    final to = _level(next);
    if (next < _gain && remaining > Duration.zero) {
      _rampVolume(to, remaining, const Duration(milliseconds: 25));
    } else {
      _cancelRamp();
      _setPlayerVolume(to);
    }
  }

  void _cancelBoundaryTimer() {
    _boundaryTimer?.cancel();
    _boundaryTimer = null;
  }

  void _cancelBoundary() {
    _cancelBoundaryTimer();
    _boundaryGain = null;
  }

  void _cancelRamp() {
    _ramp?.cancel();
    _ramp = null;
  }

  void _setPlayerVolume(double value) {
    _appliedVolume = value;
    final player = _player;
    if (player != null) _sendVolume(player, value);
  }

  void _sendVolume(AudioPlayer player, double level) {
    unawaited(
      _applyLevel(player, level).catchError((Object error) {
        _playerError(player, error);
      }),
    );
  }

  // -- crossfade -----------------------------------------------------------

  /// The longest crossfade a listener can choose.
  static const maxCrossfade = Duration(seconds: 12);

  /// A fade shorter than this is not worth a second decoder: the transition
  /// stays gapless.
  static const minimumCrossfade = Duration(milliseconds: 500);

  /// How long before its fade the next row's decoder is loaded, so it is
  /// ready on time even from a slow disk.
  static const crossfadePrepareLead = Duration(seconds: 5);

  /// The fade ends this far before the outgoing track's own end, so its
  /// decoder never reaches its gapless handoff audibly.
  static const crossfadeTail = Duration(milliseconds: 100);
  static const _crossfadeStep = Duration(milliseconds: 50);

  /// How long automatic transitions overlap the outgoing and incoming
  /// tracks. Zero, the default, keeps the gapless handoff.
  Duration get crossfade => _crossfade;

  /// Whether a crossfade is fading one track into the next right now.
  bool get crossfading => _crossfadeInProgress != null;

  /// Sets how long automatic transitions overlap, up to [maxCrossfade].
  ///
  /// A crossfade happens only where the decoder would otherwise move on by
  /// itself: Next, Previous, a selection, a seek, or a pause end a fade
  /// where it stands, and repeating one track stays gapless. Each fade is
  /// at most half of either track, so short tracks still play mostly alone.
  void setCrossfade(Duration duration) {
    final clamped = duration < Duration.zero
        ? Duration.zero
        : duration > maxCrossfade
        ? maxCrossfade
        : duration;
    if (clamped == _crossfade) return;
    _crossfade = clamped;
    _gaplessRow = null;
    if (clamped == Duration.zero) _discardIncoming();
    _planBoundary();
  }

  /// The row a crossfade would bring in after the playing one, or null when
  /// this transition stays gapless.
  _NativeRow? _crossfadeRow(AudioPlayer player) {
    if (_crossfade == Duration.zero ||
        _queueFinished ||
        _preparingPlayer != null ||
        player.loopMode == LoopMode.one) {
      return null;
    }
    final next = player.nextIndex;
    final current = player.currentIndex;
    if (next == null ||
        current == null ||
        next != current + 1 ||
        next >= _rows.length) {
      return null;
    }
    return _rows[next];
  }

  /// How long the fade into the next row lasts: the listener's choice, but
  /// no more than half of either track.
  Duration _crossfadeLength(Duration outgoing, Duration? incoming) {
    var length = _crossfade;
    if (outgoing ~/ 2 < length) length = outgoing ~/ 2;
    if (incoming != null && incoming ~/ 2 < length) length = incoming ~/ 2;
    return length;
  }

  /// Plans the crossfade into the next row from the playhead: loads its
  /// decoder [crossfadePrepareLead] ahead and starts the fade on time.
  /// Returns false when this transition stays gapless.
  bool _planCrossfade(AudioPlayer player, Duration duration) {
    final next = _crossfadeRow(player);
    final incoming = _incomingDecoder;
    if (incoming != null && (next == null || !incoming.row.sameRow(next))) {
      // An edit changed what comes next.
      _discardIncoming();
    }
    if (next == null) return false;
    if (_gaplessRow case final gapless? when gapless.sameRow(next)) {
      return false;
    }
    final prepared = _incomingDecoder;
    final length = _crossfadeLength(duration, prepared?.duration);
    if (length < minimumCrossfade) return false;
    final remaining = duration - player.position;
    final untilFade = remaining - length;
    if (prepared == null) {
      final untilPrepare = untilFade - crossfadePrepareLead;
      if (untilPrepare > Duration.zero) {
        _boundaryTimer = Timer(untilPrepare, _planBoundary);
      } else {
        _prepareIncoming(next);
      }
      return true;
    }
    // Its load replans when it finishes.
    if (!prepared.loaded) return true;
    if (remaining - crossfadeTail < minimumCrossfade) {
      // Too late to fade (a seek into the last moment): hand over gaplessly.
      _discardIncoming();
      _gaplessRow = next;
      return false;
    }
    _boundaryTimer = Timer(
      untilFade.isNegative ? Duration.zero : untilFade,
      () => _beginCrossfade(player),
    );
    return true;
  }

  /// Loads [row] into a silent, paused decoder for its crossfade.
  void _prepareIncoming(_NativeRow row) {
    final player = _newPlayer();
    final incoming = _IncomingDecoder(player, row);
    _incomingDecoder = incoming;
    unawaited(() async {
      try {
        await _applyLevel(player, 0);
        final duration = await player
            .setAudioSources(
              [AudioSource.file(row.source)],
              initialIndex: 0,
              initialPosition: Duration.zero,
            )
            .timeout(const Duration(seconds: 20));
        if (!identical(_incomingDecoder, incoming)) return;
        incoming
          ..duration = duration
          ..loaded = true;
        _planBoundary();
      } catch (error) {
        if (!identical(_incomingDecoder, incoming)) return;
        // The handoff stays gapless; the outgoing decoder already holds the
        // row and reports its failure as usual if it cannot play it either.
        debugPrint("AudioEngine: the next track could not be prepared: $error");
        _discardIncoming();
        _gaplessRow = row;
        _planBoundary();
      }
    }());
  }

  /// Releases the next row's decoder, if one is prepared.
  void _discardIncoming() {
    final incoming = _incomingDecoder;
    _incomingDecoder = null;
    if (incoming == null || identical(incoming.player, _player)) return;
    unawaited(incoming.player.dispose().catchError((Object _) {}));
  }

  /// Hands playback to the prepared decoder and fades between the two. The
  /// incoming track becomes the active one at once, as at a gapless
  /// transition the engine makes by itself, with the next odd generation.
  void _beginCrossfade(AudioPlayer outgoing) {
    final incoming = _incomingDecoder;
    final duration = outgoing.duration;
    if (outgoing != _player ||
        !outgoing.playing ||
        outgoing.processingState != ProcessingState.ready ||
        _crossfadeInProgress != null ||
        incoming == null ||
        !incoming.loaded ||
        duration == null) {
      return;
    }
    final next = _crossfadeRow(outgoing);
    if (next == null || !incoming.row.sameRow(next)) {
      _planBoundary();
      return;
    }
    final remaining = duration - outgoing.position;
    final wanted = _crossfadeLength(duration, incoming.duration);
    // Timers can fire early; wait for the edge if it is still far off.
    if (remaining > wanted + _boundarySlack) {
      _planBoundary();
      return;
    }
    final length = remaining - crossfadeTail;
    final queue = _queue;
    final position = reconcileNativeQueue(
      queue.length,
      (row) => queue[row].trackId,
      next.trackId,
      next.queueIndex,
    );
    if (length < minimumCrossfade || position.activeIndex < 0) {
      // Too little left, or the row has just left the queue: the decoder's
      // own transition handles it.
      _discardIncoming();
      _gaplessRow = next;
      _planBoundary();
      return;
    }
    final player = incoming.player;
    _incomingDecoder = null;
    _cancelRamp();
    _cancelBoundary();
    _cancelProgress();
    _cancelSubscriptionsSoon();
    _crossfadeInProgress = _CrossfadeInProgress(
      outgoingPlayer: outgoing,
      outgoingGain: _gain,
      length: length,
    );
    _player = player;
    // The window fills in behind the new row, as after any transition.
    _rows = [next];
    _rowSync = Future.value();
    _rowsStale = false;
    _playlistIndex = 0;
    _queueIndex = position.activeIndex;
    _detachedSuccessor = position.detachedSuccessorIndex;
    final item = queue[_queueIndex];
    _activeSource = item.source;
    _activeTrackId = item.trackId;
    _generation = _generation.isEven ? _generation + 1 : _generation + 2;
    _positionBucket = -1;
    _reportedDuration = null;
    _reportedErrorGeneration = null;
    _pendingLoadedGeneration = null;
    _gain = _clampGain(item.gain);
    _appliedVolume = 0;
    _announceTrack(item);
    _event(AudioTrackChanged(item.trackId, _queueIndex, _generation));
    _listen(player);
    _announceLoaded(player, _generation, duration: incoming.duration);
    _startOrHold(player);
    final fade = _crossfadeInProgress!;
    fade.ticker = Timer.periodic(_crossfadeStep, (_) => _tickCrossfade());
    _tickCrossfade();
    _syncRowsInBackground(player);
  }

  /// Sets both decoders' levels for how far the fade has come. The curves
  /// are equal power, so the overlap keeps the loudness of either track
  /// instead of dipping in the middle.
  void _tickCrossfade() {
    final fade = _crossfadeInProgress;
    if (fade == null) return;
    final progress = fade.progress;
    final angle = progress * pi / 2;
    _setPlayerVolume(_level(_gain * sin(angle)));
    _sendVolume(fade.outgoingPlayer, _level(fade.outgoingGain * cos(angle)));
    if (progress >= 1) _endCrossfade();
  }

  /// Ends a fade: the outgoing track stops, and the incoming one plays at
  /// its full level. A fade that runs its course ends here too.
  void _endCrossfade({bool replan = true}) {
    final fade = _crossfadeInProgress;
    if (fade == null) return;
    _crossfadeInProgress = null;
    fade.ticker?.cancel();
    fade.elapsed.stop();
    final outgoing = fade.outgoingPlayer;
    unawaited(() async {
      try {
        await outgoing.setVolume(0);
        await outgoing.pause();
      } catch (_) {
        // It is released below either way.
      }
      await outgoing.dispose().catchError((Object _) {});
    }());
    if (_player != null) _setPlayerVolume(_level(_gain));
    if (replan) _planBoundary();
  }

  /// How far normalization may raise a quiet track on this platform, in dB.
  /// Android adds gain with its LoudnessEnhancer effect; media_kit (mpv)
  /// plays volumes up to 130%; AVPlayer on Apple platforms only attenuates.
  static double get maxBoostDb => _android
      ? 12
      : _mpvVolume
      ? 6
      : 0;

  /// How far, in dB, a boost may push peaks over full scale because the
  /// engine limits them. LoudnessEnhancer compresses what its gain would
  /// clip; mpv's volume has no limiter, so a boost there must fit under the
  /// track's peaks.
  static double get limiterHeadroomDb => _android ? 6 : 0;

  static bool get _android =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// [maxBoostDb] as a linear amplitude factor.
  static double get maxGain => pow(10, maxBoostDb / 20).toDouble();

  static double _clampGain(double gain) =>
      gain.isFinite ? gain.clamp(0, maxGain).toDouble() : 1;

  /// mpv applies `(volume / 100)^3`, so an amplitude factor is its cube root
  /// there; other decoders take amplitude as it is.
  static bool get _mpvVolume =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux);

  /// The decoder level for the listener's volume scaled by [gain]. Above 1
  /// it is a boost: mpv takes it as a volume over 100%, and Android splits
  /// it into full volume plus LoudnessEnhancer gain.
  double _level(double gain) =>
      _volume * (_mpvVolume ? pow(gain, 1 / 3).toDouble() : gain);

  /// Each Android decoder's gain stage for boosts.
  final _enhancers = Expando<AndroidLoudnessEnhancer>();

  /// Each Android decoder's equalizer effect.
  final _equalizers = Expando<AndroidEqualizer>();

  EqualizerSettings _equalizer = EqualizerSettings.off;

  /// Whether this platform's decoder has an equalizer. Android's
  /// ExoPlayer takes the system `Equalizer` effect on its audio session; the
  /// bundled libmpv on Windows and Linux has no FFmpeg filters, and AVPlayer
  /// has no equalizer.
  static bool get equalizerSupported => _android;

  /// The equalizer settings decoders follow.
  EqualizerSettings get equalizer => _equalizer;

  /// Applies [settings] to the playing decoder and every later one. Where
  /// [equalizerSupported] is false it is remembered and does nothing. The
  /// effect is off while the settings are flat, so flat playback takes the
  /// same path as without it. It never changes the level: the app leaves
  /// headroom for boosted bands in each row's gain.
  Future<void> setEqualizer(EqualizerSettings settings) async {
    if (settings == _equalizer) return;
    _equalizer = settings;
    for (final player in {
      ?_player,
      ?_preparingPlayer,
      ?_incomingDecoder?.player,
      ?_crossfadeInProgress?.outgoingPlayer,
    }) {
      await _applyEqualizer(player);
    }
  }

  Future<void> _applyEqualizer(AudioPlayer player) async {
    final effect = _equalizers[player];
    if (effect == null) return;
    final settings = _equalizer;
    try {
      if (!settings.active) {
        if (effect.enabled) await effect.setEnabled(false);
        return;
      }
      // Known once the decoder has a source; until then this waits.
      final parameters = await effect.parameters;
      if (!identical(settings, _equalizer)) return;
      for (final band in parameters.bands) {
        final gain = equalizerGainAt(
          settings.bands,
          band.centerFrequency,
        ).clamp(parameters.minDecibels, parameters.maxDecibels).toDouble();
        if ((band.gain - gain).abs() > 0.01) await band.setGain(gain);
      }
      if (!effect.enabled) await effect.setEnabled(true);
    } on Object catch (error) {
      // A device without the effect plays on unequalized.
      debugPrint("The equalizer could not be applied: $error");
    }
  }

  AudioPlayer _newPlayer() {
    if (!_android) return AudioPlayer();
    final enhancer = AndroidLoudnessEnhancer();
    final equalizer = AndroidEqualizer();
    final player = AudioPlayer(
      audioPipeline: AudioPipeline(androidAudioEffects: [equalizer, enhancer]),
    );
    _enhancers[player] = enhancer;
    _equalizers[player] = equalizer;
    unawaited(_applyEqualizer(player));
    return player;
  }

  Future<void> _applyLevel(AudioPlayer player, double level) async {
    final enhancer = _enhancers[player];
    if (enhancer == null) {
      await player.setVolume(level);
      return;
    }
    final boostDb = level > 1 ? 20 * log(level) / ln10 : 0.0;
    // The effect is only switched on while it boosts, so unboosted
    // playback takes exactly the same path as without normalization.
    if (boostDb > 0.01) {
      if ((enhancer.targetGain - boostDb).abs() > 0.01) {
        await enhancer.setTargetGain(boostDb);
      }
      if (!enhancer.enabled) await enhancer.setEnabled(true);
    } else if (enhancer.enabled) {
      await enhancer.setEnabled(false);
    }
    await player.setVolume(min(level, 1));
  }

  /// Carries out a system media command on the decoder. Returns false when
  /// the command needs application policy instead.
  Future<bool> handleMediaAction(
    MediaCommand command, {
    Duration? seekPosition,
  }) async {
    // A transport command other than Play ends a fade where it stands.
    if (command
        case MediaCommand.pause ||
            MediaCommand.stop ||
            MediaCommand.skipToNext ||
            MediaCommand.skipToPrevious ||
            MediaCommand.seekTo ||
            MediaCommand.rewind ||
            MediaCommand.fastForward) {
      _endCrossfade();
    }
    final player = _player;
    switch (command) {
      case MediaCommand.play:
        if (player == null) return false;
        _endHold();
        _playbackWanted = true;
        _retainPlayback();
        // A preparing selection starts itself when ready, like an app resume.
        if (_preparingPlayer == null) await _resume(player);
        return true;
      case MediaCommand.pause:
        _playbackWanted = false;
        if (player == null) return false;
        await player.pause();
        return true;
      case MediaCommand.skipToNext:
        if (player == null || _queue.isEmpty) return false;
        if (player.processingState == ProcessingState.completed &&
            _upcoming().isNotEmpty) {
          _playbackWanted = true;
          _retainPlayback();
          await _continueQueue(player);
          return true;
        }
        final next = _playlistIndex + 1;
        if (next < _rows.length) {
          await player.seek(Duration.zero, index: next);
        } else {
          _playbackWanted = false;
          await player.pause();
          await _seekCurrent(player, Duration.zero);
        }
        return true;
      case MediaCommand.skipToPrevious:
        if (player == null || _queue.isEmpty) return false;
        // A rewind stays on this decoder. An earlier row is not in its
        // playlist, so the app selects it like any other row.
        if (player.position > const Duration(seconds: 5) ||
            (_queueIndex == 0 && _repeatMode != AudioRepeatMode.queue)) {
          await _seekCurrent(player, Duration.zero);
          return true;
        }
        return false;
      case MediaCommand.seekTo:
        if (player == null || seekPosition == null) return false;
        await _seekCurrent(player, seekPosition);
        return true;
      case MediaCommand.rewind:
      case MediaCommand.fastForward:
        if (player == null) return false;
        final delta = Duration(
          seconds: command == MediaCommand.rewind ? -10 : 10,
        );
        await _seekCurrent(player, player.position + delta);
        return true;
      case MediaCommand.stop:
        final generation = _generation;
        try {
          await clearSource();
        } finally {
          _event(AudioStateChanged(AudioPlaybackState.stopped, generation));
          await _session.deactivateForStop();
        }
        return true;
      case MediaCommand.shuffleUpcoming:
      case MediaCommand.cycleRepeat:
      case MediaCommand.toggleFavorite:
        return false;
    }
  }

  // -- decoder management --------------------------------------------------

  Future<void> _ensureSession() async {
    if (kIsWeb) return;
    final future = _sessionFuture ??= () async {
      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration.music());
      _interruptionSubscription ??= session.interruptionEventStream.listen(
        interruption,
      );
    }();
    try {
      await future;
    } catch (_) {
      _sessionFuture = null;
      rethrow;
    }
  }

  void _retainPlayback() {
    if (kIsWeb) return;
    unawaited(
      _session.ensurePlaybackActive().catchError((Object error) {
        debugPrint("AudioEngine: media session unavailable: $error");
      }),
    );
  }

  /// Repeating the queue needs no native mode: its playlist wraps by itself.
  LoopMode _loopMode(AudioRepeatMode mode) =>
      mode == AudioRepeatMode.track ? LoopMode.one : LoopMode.off;

  /// Prepares [rows], the playing row first, beside the active decoder and
  /// swaps them in when ready, so the old selection keeps playing until then.
  Future<void> _select({
    required List<_NativeRow> rows,
    required List<AudioQueueItem> queue,
    required int generation,
    required AudioRepeatMode repeatMode,
    required bool autoplay,
    required Duration position,
    required double gain,
  }) async {
    final token = ++_loadToken;
    _pendingSeekPosition = null;
    _discardIncoming();
    _endCrossfade(replan: false);
    _gaplessRow = null;
    _playbackWanted = autoplay;
    if (autoplay) _retainPlayback();
    final candidate = _newPlayer();
    _preparingPlayer = candidate;
    _preparingGain = _clampGain(gain);
    try {
      await _ensureSession();
      await _applyLevel(candidate, _level(_preparingGain));
      await candidate.setLoopMode(_loopMode(repeatMode));
      final duration = await candidate
          .setAudioSources(
            [for (final row in rows) AudioSource.file(row.source)],
            initialIndex: 0,
            initialPosition: position < Duration.zero
                ? Duration.zero
                : position,
          )
          .timeout(const Duration(seconds: 20));
      if (token != _loadToken) return;
      final previous = _player;
      final active = rows.first;
      _preparingPlayer = null;
      _cancelSubscriptionsSoon();
      _cancelProgress();
      _player = candidate;
      _queue = queue;
      _repeatMode = repeatMode;
      _rows = rows;
      // Whatever the old decoder is doing, even hung, is no longer relevant.
      _rowSync = Future.value();
      _rowsStale = false;
      _queueFinished = false;
      _playlistIndex = 0;
      _queueIndex = active.queueIndex;
      _detachedSuccessor = -1;
      _activeSource = active.source;
      _activeTrackId = active.trackId;
      _generation = generation;
      _reportedErrorGeneration = null;
      _pendingLoadedGeneration = null;
      _positionBucket = -1;
      _reportedDuration = null;
      _listen(candidate);
      // The candidate was prepared at this level.
      _cancelRamp();
      _gain = _preparingGain;
      _appliedVolume = _level(_gain);
      _announceTrack(queue[_queueIndex]);
      if (previous != null) {
        try {
          await previous.pause();
        } catch (error) {
          debugPrint("AudioEngine: retiring player pause failed: $error");
        }
        unawaited(previous.dispose().catchError((Object _) {}));
      }
      _announceLoaded(candidate, generation, duration: duration);
      final pendingSeek = _pendingSeekPosition;
      _pendingSeekPosition = null;
      if (pendingSeek != null) await _seekCurrent(candidate, pendingSeek);
      if (token == _loadToken && _playbackWanted) _startOrHold(candidate);
    } catch (_) {
      if (token != _loadToken) return;
      if (!identical(_player, candidate)) _restorePlaybackIntent();
      rethrow;
    } finally {
      if (identical(_preparingPlayer, candidate)) _preparingPlayer = null;
      if (!identical(_player, candidate)) {
        unawaited(candidate.dispose().catchError((Object _) {}));
      }
    }
  }

  void _listen(AudioPlayer player) {
    _subscriptions.add(
      player.currentIndexStream.listen(
        (index) => _onIndex(player, index),
        onError: (Object error) => _playerError(player, error),
      ),
    );
    // durationStream is distinct across items, so a transition to an equally
    // long track would never report its duration. Playback events carry the
    // index and duration together.
    PlaybackEvent? previous;
    _subscriptions.add(
      player.playbackEventStream.listen((event) {
        if (player != _player) return;
        final last = previous;
        previous = event;
        _onIndex(player, event.currentIndex);
        _reportDuration(player, _generation);
        // media_kit reports every few milliseconds of playback as an event;
        // one that only moves the playhead on as expected changes no plan.
        if (last != null && _steady(player, last, event)) return;
        // The playhead may have jumped (a seek, a stall, a native skip).
        _planBoundary();
        _reportPosition(player);
      }, onError: (Object error) => _playerError(player, error)),
    );
    _subscriptions.add(
      player.playerStateStream.listen((state) {
        // Idle only follows the stop that releases a finished decoder, whose
        // reload reports its own phases.
        if (player != _player ||
            state.processingState == ProcessingState.idle) {
          return;
        }
        final completed = state.processingState == ProcessingState.completed;
        if (_queueFinished && !completed) {
          // Playing again: edits held since the queue finished can land.
          _queueFinished = false;
          if (_rowsStale) _syncRowsInBackground(player);
        }
        _onIndex(player, player.currentIndex);
        // Playing, pausing, buffering, and completing move the boundary.
        _planBoundary();
        _scheduleProgress(player);
        if (state.processingState == ProcessingState.ready &&
            _pendingLoadedGeneration == _generation) {
          _pendingLoadedGeneration = null;
          _announceLoaded(player, _generation);
        }
        // System controls extrapolate from the position published with each
        // phase change, so every phase starts from the decoder's exact
        // playhead rather than the last one-second tick.
        _publishPosition(player);
        if (state.processingState == ProcessingState.loading ||
            state.processingState == ProcessingState.buffering) {
          // The media session shows buffering; the app's play intent stays
          // unchanged until the decoder reports ready or completed.
          _session.onEngineEvent(
            AudioStateChanged(AudioPlaybackState.loading, _generation),
          );
          return;
        }
        // The decoder ran out of rows while the queue has more: this isolate
        // fell behind, or an edit removed the row it had just moved to.
        if (completed && !_queueFinished) {
          if (_upcoming().isNotEmpty) {
            unawaited(_continueQueue(player));
            return;
          }
          _queueFinished = true;
        }
        final phase = completed
            ? AudioPlaybackState.completed
            : state.playing
            ? AudioPlaybackState.playing
            : AudioPlaybackState.paused;
        _event(AudioStateChanged(phase, _generation));
      }, onError: (Object error) => _playerError(player, error)),
    );
  }

  /// Whether [event] only moves the playhead on from [last] as playback
  /// would, with nothing else about the decoder changed.
  static bool _steady(
    AudioPlayer player,
    PlaybackEvent last,
    PlaybackEvent event,
  ) {
    if (event.processingState != last.processingState ||
        event.currentIndex != last.currentIndex ||
        event.duration != last.duration ||
        !player.playing) {
      return false;
    }
    final elapsed = event.updateTime.difference(last.updateTime);
    final expected = last.updatePosition + elapsed * player.speed;
    return (event.updatePosition - expected).abs() <= _steadySlack;
  }

  static const _steadySlack = Duration(milliseconds: 250);

  /// How often a playing decoder's position is reported, at most once per
  /// second of playback. Views extrapolate between reports, so a longer
  /// interval costs only how soon they notice a stall.
  Duration get positionInterval => _positionInterval;
  set positionInterval(Duration value) {
    if (value <= Duration.zero || value == _positionInterval) return;
    _positionInterval = value;
    final player = _player;
    if (player != null) _scheduleProgress(player, restart: true);
  }

  static const defaultPositionInterval = Duration(milliseconds: 500);
  Duration _positionInterval = defaultPositionInterval;

  /// Reports the position every [positionInterval] while the active decoder
  /// plays, and not at all otherwise.
  Timer? _progressTimer;
  Duration? _progressPeriod;

  void _scheduleProgress(AudioPlayer player, {bool restart = false}) {
    final running =
        player == _player &&
        player.playing &&
        player.processingState == ProcessingState.ready;
    if (!running) {
      _cancelProgress();
      return;
    }
    if (_progressTimer != null &&
        !restart &&
        _progressPeriod == _positionInterval) {
      return;
    }
    _cancelProgress();
    _progressPeriod = _positionInterval;
    _progressTimer = Timer.periodic(_positionInterval, (_) {
      if (player != _player || !player.playing) {
        _cancelProgress();
        return;
      }
      _reportPosition(player);
    });
  }

  void _cancelProgress() {
    _progressTimer?.cancel();
    _progressTimer = null;
    _progressPeriod = null;
  }

  /// Reports the playhead once per second of playback it reaches.
  void _reportPosition(AudioPlayer player) {
    if (player != _player) return;
    _onIndex(player, player.currentIndex);
    final position = player.position;
    final bucket = position.inMilliseconds ~/ 1000;
    if (bucket == _positionBucket) return;
    _positionBucket = bucket;
    _event(AudioPositionChanged(position, _generation));
  }

  void _onIndex(AudioPlayer player, int? index) {
    if (player != _player ||
        index == null ||
        index == _playlistIndex ||
        index >= _rows.length) {
      return;
    }
    final row = _rows[index];
    _playlistIndex = index;
    // An edit waiting its turn may already have renumbered the queue.
    final queue = _queue;
    final position = reconcileNativeQueue(
      queue.length,
      (row) => queue[row].trackId,
      row.trackId,
      row.queueIndex,
    );
    _queueIndex = position.activeIndex;
    _detachedSuccessor = position.detachedSuccessorIndex;
    if (_queueIndex < 0) {
      // Its row left the queue just as the decoder moved to it.
      _activeSource = row.source;
      _activeTrackId = row.trackId;
      _syncRowsInBackground(player);
      return;
    }
    final item = queue[_queueIndex];
    _activeSource = item.source;
    _activeTrackId = item.trackId;
    // Explicit app requests use even generations; native transitions use
    // odd ones so a concurrent request can never share a generation.
    _generation = _generation.isEven ? _generation + 1 : _generation + 2;
    _positionBucket = -1;
    _reportedDuration = null;
    _reportedErrorGeneration = null;
    // A later lap of a repeated queue may fade into the same row again.
    _gaplessRow = null;
    _pendingLoadedGeneration = _generation;
    // The new track starts at its own level straight away.
    _applyGain(item.gain, fade: false);
    _announceTrack(item);
    _event(AudioTrackChanged(item.trackId, _queueIndex, _generation));
    if (player.processingState == ProcessingState.ready) {
      _pendingLoadedGeneration = null;
      _announceLoaded(player, _generation);
    }
    // Slides the window forward.
    _syncRowsInBackground(player);
  }

  void _syncRowsInBackground(AudioPlayer player) => unawaited(
    _syncRows().catchError((Object error) => _playerError(player, error)),
  );

  /// Moves a decoder that ended early on to the queue's next row.
  Future<void> _continueQueue(AudioPlayer player) async {
    if (identical(_continuing, player)) return;
    _continuing = player;
    _queueFinished = false;
    try {
      // A completed decoder drops play() until a pause clears it.
      await player.pause();
      // Released first, so the new rows reach the reload rather than a
      // finished media_kit decoder.
      if (_completionOutlivesSeek) await player.stop();
      await _syncRows();
      final next = _playlistIndex + 1;
      if (player != _player || next >= _rows.length) return;
      await player.seek(Duration.zero, index: next);
      if (_playbackWanted) _startOrHold(player);
    } catch (error) {
      _playerError(player, error);
    } finally {
      if (identical(_continuing, player)) _continuing = null;
    }
  }

  void _announceTrack(AudioQueueItem item) {
    _session.onEngineTrack(
      title: item.title,
      artist: item.artist,
      album: item.album,
      artworkUri: item.artworkUri,
    );
  }

  void _playerError(AudioPlayer player, Object error) {
    if (player != _player || _reportedErrorGeneration == _generation) return;
    _reportedErrorGeneration = _generation;
    _playbackWanted = false;
    _event(AudioFailed("Native audio playback failed: $error", _generation));
  }

  /// The user pressed Play during an interruption: that plays at once, as
  /// just_audio's own play() does.
  void _endHold() {
    _interrupted = false;
    _heldStart = null;
  }

  /// Starts [player], or holds it until a short interruption ends.
  void _startOrHold(AudioPlayer player) {
    if (_interrupted) {
      _heldStart = player;
    } else {
      _startPlaying(player);
    }
  }

  void _startPlaying(AudioPlayer player) {
    unawaited(
      player.play().catchError((Object error) {
        _playerError(player, error);
      }),
    );
  }

  /// Starts the active decoder. just_audio ignores play() on a completed
  /// source, so a Play press after completion restarts it like a new request.
  Future<void> _resume(AudioPlayer player, {Duration? position}) async {
    // Rows added since the queue finished come next, unless the caller asked
    // for a place in the finished track.
    if (player.processingState == ProcessingState.completed &&
        (position == null || position <= Duration.zero) &&
        _upcoming().isNotEmpty) {
      await _continueQueue(player);
      return;
    }
    if (player.processingState == ProcessingState.completed && player.playing) {
      // just_audio keeps `playing` true after completion and drops play()
      // until a pause clears it; media_kit also stays at the end after a seek.
      await player.pause();
    }
    if (position != null && position > Duration.zero) {
      await _seekCurrent(player, position);
    } else if (player.processingState == ProcessingState.completed) {
      await _seekCurrent(player, Duration.zero);
    }
    _startPlaying(player);
  }

  /// Play intent of an abandoned selection must not leak into later queue
  /// edits, which rebuild the retained decoder with the current intent.
  void _restorePlaybackIntent() {
    _playbackWanted = _player?.playing ?? false;
  }

  void _cancelSubscriptionsSoon() {
    final old = List<StreamSubscription<dynamic>>.from(_subscriptions);
    _subscriptions.clear();
    for (final subscription in old) {
      unawaited(subscription.cancel().catchError((Object _) {}));
    }
  }

  void _event(AudioEngineEvent event) {
    _session.onEngineEvent(event);
    _listener?.call(event);
  }

  /// Reports that the selection is ready, followed by its duration. The app
  /// drops durations that arrive while it waits for a transition to load, so
  /// one reported before this is sent again.
  void _announceLoaded(
    AudioPlayer player,
    int generation, {
    Duration? duration,
  }) {
    _event(AudioLoaded(generation));
    _reportedDuration = null;
    _reportDuration(player, generation, duration: duration);
  }

  /// Reports the active item's duration once per value and track.
  void _reportDuration(
    AudioPlayer player,
    int generation, {
    Duration? duration,
  }) {
    final current = duration ?? player.duration;
    if (player != _player || current == null || current == _reportedDuration) {
      return;
    }
    _reportedDuration = current;
    _event(AudioDurationChanged(current, generation));
    _planBoundary();
  }

  void _publishPosition(AudioPlayer player) {
    if (player != _player) return;
    final position = player.position;
    _positionBucket = position.inMilliseconds ~/ 1000;
    _event(AudioPositionChanged(position, _generation));
  }

  /// just_audio_media_kit stays `completed` after a seek out of the end, so
  /// the decoder would play without ever reporting playing or completion
  /// again, and the next Play would only seek a paused, finished source.
  bool get _completionOutlivesSeek =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux);

  Future<void> _seekCurrent(AudioPlayer player, Duration position) async {
    if (_completionOutlivesSeek &&
        player.processingState == ProcessingState.completed) {
      // Release the finished decoder. just_audio keeps the index and the
      // position below, and the next play reloads the source from there.
      await player.stop();
    }
    await player.seek(position < Duration.zero ? Duration.zero : position);
    if (player == _player) _planBoundary();
    // A paused seek can remain in the same one-second bucket. Publish its
    // exact position instead of waiting for the next periodic decoder tick.
    _publishPosition(player);
  }
}
