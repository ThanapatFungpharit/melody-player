import "dart:async";
import "dart:math";

import "package:flutter/material.dart" hide RepeatMode;
import "package:flutter/scheduler.dart";

import "../app_state.dart";
import "../../application/models.dart";
import "format.dart";

/// What the player shows for the current selection.
class NowPlayingInfo {
  const NowPlayingInfo(
    this.title,
    this.credit,
    this.thumbnail,
    this.favorite,
    this.canFavorite,
  );

  final String title;
  final String credit;
  final String thumbnail;
  final bool favorite;
  final bool canFavorite;

  static NowPlayingInfo of(MelodyApp app) {
    final playback = app.playback;
    var title = "Nothing playing";
    var credit = "Choose music to start listening";
    var thumbnail = "";
    var favorite = false;
    var canFavorite = false;
    final id = playback.currentTrackId;
    if (id != null && app.services.manager.hasTrack(id)) {
      final track = app.services.manager.getTrack(id);
      final details = app.services.library.details(id);
      title = track.displayTitle;
      credit = details.credit;
      thumbnail = app.services.library.artwork(id);
      favorite = details.favorite;
      canFavorite = true;
    }
    if (playback.loading) credit = "Preparing track…";
    return NowPlayingInfo(title, credit, thumbnail, favorite, canFavorite);
  }
}

/// The current track's length: the engine's once it reports one, the
/// library's until then, so a restored track shows where it resumes.
int knownDurationMs(MelodyApp app) {
  final playback = app.playback;
  if (playback.durationMs > 0) return playback.durationMs;
  final id = playback.currentTrackId;
  if (id == null || !app.services.manager.hasTrack(id)) return 0;
  return (app.services.library.details(id).duration * 1000).round();
}

/// Calls [onTick] with the estimated playback position on every playback
/// update and, while the position advances, again once it reaches
/// [nextChange] of the last one: the next position at which the caller
/// shows something different (null: nothing until the next update). Views redraw when they visibly change rather
/// than every frame, so playback leaves the UI idle between those moments.
class PositionTicker {
  PositionTicker(this.app, this.onTick, {required this.nextChange}) {
    app.playbackProgress.addListener(_changed);
    _schedule(app.estimatedPositionMs());
  }

  final MelodyApp app;
  final void Function(int positionMs) onTick;

  /// The first position after the given one that changes what is shown.
  final int? Function(int positionMs) nextChange;
  Timer? _timer;

  void _changed() => _tick();

  /// Reschedules after what the caller shows changed by itself.
  void refresh() => _schedule(app.estimatedPositionMs());

  void _tick() {
    final position = app.estimatedPositionMs();
    onTick(position);
    _schedule(position);
  }

  void _schedule(int positionMs) {
    _timer?.cancel();
    _timer = null;
    // Hidden or minimized, nothing draws; the next engine report after
    // the app resumes reschedules.
    if (!app.positionAdvancing || !SchedulerBinding.instance.framesEnabled) {
      return;
    }
    final next = nextChange(positionMs);
    if (next == null) return;
    // A stalled stream holds the estimate still; poll at frame rate at most.
    _timer = Timer(Duration(milliseconds: max(16, next - positionMs)), _tick);
  }

  void dispose() {
    app.playbackProgress.removeListener(_changed);
    _timer?.cancel();
  }
}

/// Rebuilds with the playback position whenever the clock's second or the
/// bar's device pixel changes (only the second in Low Power Mode), rather
/// than every frame. It paints on its own layer, so those updates leave the
/// rest of the window alone.
class LivePosition extends StatefulWidget {
  const LivePosition(this.app, {super.key, required this.builder});

  final MelodyApp app;
  final Widget Function(BuildContext context, int positionMs) builder;

  @override
  State<LivePosition> createState() => _LivePositionState();
}

class _LivePositionState extends State<LivePosition> {
  late final PositionTicker _ticker;
  late int _position;
  double _pixelRatio = 1;

  @override
  void initState() {
    super.initState();
    _position = widget.app.estimatedPositionMs();
    _ticker = PositionTicker(widget.app, _tick, nextChange: _nextChange);
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  void _tick(int position) {
    if (position != _position) setState(() => _position = position);
  }

  int _nextChange(int positionMs) {
    final second = (positionMs ~/ 1000 + 1) * 1000;
    // Low Power Mode moves bars with the clock's seconds, not every pixel.
    if (!widget.app.power.value.pixelProgress) return second;
    final duration = knownDurationMs(widget.app);
    // The physical pixels the position can span: at most the whole width.
    final box = context.findRenderObject();
    final pixels = box is RenderBox && box.hasSize
        ? box.size.width * _pixelRatio
        : 0.0;
    if (duration <= 0 || pixels <= 0) return second;
    final perPixel = duration / pixels;
    final pixel = ((positionMs / perPixel).floor() + 1) * perPixel;
    return min(second, pixel.ceil());
  }

  @override
  Widget build(BuildContext context) {
    _pixelRatio = MediaQuery.devicePixelRatioOf(context);
    return RepaintBoundary(child: widget.builder(context, _position));
  }
}

/// The accent-colored slider the player's seek bar and volume share.
SliderThemeData accentSlider(BuildContext context) {
  final accent = Theme.of(context).colorScheme.primary;
  return SliderTheme.of(context).copyWith(
    activeTrackColor: accent,
    thumbColor: accent,
    overlayColor: accent.withValues(alpha: 0.12),
  );
}

/// Seek slider that keeps the user's drag position until release. Inline
/// puts the times beside the track; [stacked] puts them underneath.
class SeekBar extends StatefulWidget {
  const SeekBar(this.app, {super.key, this.stacked = false});

  final MelodyApp app;
  final bool stacked;

  @override
  State<SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends State<SeekBar> {
  double? _dragging;

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    return LivePosition(
      app,
      builder: (context, positionMs) {
        final playback = app.playback;
        final duration = knownDurationMs(app);
        final max = duration > 0 ? duration.toDouble() : 1.0;
        final value = duration > 0
            ? (_dragging ?? positionMs.toDouble()).clamp(0.0, max)
            : 0.0;
        final scheme = Theme.of(context).colorScheme;
        const fontSize = 11.5;
        final style = TextStyle(
          fontSize: fontSize,
          color: scheme.onSurfaceVariant,
          fontFeatures: const [FontFeature.tabularFigures()],
        );
        // A fixed box ends layout at each time. The clock changes every
        // second, and layout reaching further up would repaint the window.
        final timeHeight =
            MediaQuery.textScalerOf(context).scale(fontSize) * 1.5;
        final position = Text(
          formatMilliseconds(_dragging?.toInt() ?? positionMs),
          textAlign: widget.stacked ? TextAlign.left : TextAlign.right,
          style: style,
        );
        final total = Text(
          playback.loading
              ? "Loading…"
              : duration > 0
              ? formatMilliseconds(duration)
              : "–:––",
          textAlign: widget.stacked ? TextAlign.right : TextAlign.left,
          style: style,
        );
        final slider = SliderTheme(
          data: accentSlider(context).copyWith(
            trackHeight: widget.stacked ? 5 : 4,
            padding: widget.stacked ? EdgeInsets.zero : null,
          ),
          child: Slider(
            value: value,
            max: max,
            onChangeStart: duration > 0
                ? (value) => setState(() => _dragging = value)
                : null,
            onChanged: duration > 0
                ? (value) => setState(() => _dragging = value)
                : null,
            onChangeEnd: duration > 0
                ? (value) {
                    setState(() => _dragging = null);
                    playback.seek(value.toInt());
                  }
                : null,
          ),
        );
        if (widget.stacked) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(height: 28, child: slider),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: SizedBox(height: timeHeight, child: position),
                  ),
                  Expanded(
                    child: SizedBox(height: timeHeight, child: total),
                  ),
                ],
              ),
            ],
          );
        }
        return Row(
          children: [
            SizedBox(
              width: 44,
              height: timeHeight,
              child: Align(alignment: Alignment.centerRight, child: position),
            ),
            Expanded(child: SizedBox(height: 22, child: slider)),
            SizedBox(
              width: 52,
              height: timeHeight,
              child: Align(alignment: Alignment.centerLeft, child: total),
            ),
          ],
        );
      },
    );
  }
}

IconData repeatIcon(RepeatMode mode) =>
    mode == RepeatMode.track ? Icons.repeat_one_rounded : Icons.repeat_rounded;

String repeatLabel(RepeatMode mode) => switch (mode) {
  RepeatMode.off => "Repeat off",
  RepeatMode.track => "Repeat track",
  RepeatMode.playlist => "Repeat queue",
};
