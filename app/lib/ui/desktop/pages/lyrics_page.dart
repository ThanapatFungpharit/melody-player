import "package:flutter/material.dart";

import "../../app_state.dart";
import "../../../application/models.dart";
import "../../shared/lyrics_view.dart";
import "../../shared/playback_widgets.dart";
import "../../shared/theme.dart";
import "../../shared/widgets.dart";
import "../shell.dart";

class LyricsPanel extends StatelessWidget {
  const LyricsPanel(this.app, {super.key, required this.view});

  final MelodyApp app;
  final PanelView view;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final compact = constraints.maxWidth < 600;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          Watch(
            [
              app.playbackState,
              app.playbackVolume,
              app.libraryRevision,
              app.fullWindowLyrics,
            ],
            builder: (context) {
              final playback = app.playback;
              final info = NowPlayingInfo.of(app);
              final full = app.fullWindowLyrics.value;
              final muted = playback.muted || playback.volume == 0;
              return ContextHeader(
                app,
                "Lyrics",
                "${info.title} · ${info.credit}",
                compact: compact,
                actions: [
                  IconButton(
                    onPressed: info.canFavorite
                        ? () => app.toggleFavorite(playback.currentTrackId!)
                        : null,
                    tooltip: info.favorite ? "Remove favorite" : "Favorite",
                    icon: Icon(
                      info.favorite
                          ? Icons.favorite_rounded
                          : Icons.favorite_border_rounded,
                      color: info.favorite ? context.palette.favorite : null,
                    ),
                  ),
                  // The player bar has this too; beside the page, the title
                  // needs the room more.
                  if (!compact)
                    IconButton(
                      onPressed: playback.toggleMute,
                      tooltip: muted ? "Unmute" : "Mute",
                      icon: Icon(
                        muted
                            ? Icons.volume_off_rounded
                            : Icons.volume_up_rounded,
                      ),
                    ),
                  IconButton(
                    onPressed: app.toggleFullWindowLyrics,
                    tooltip: full
                        ? "Leave full window (Esc)"
                        : "Full window (F11)",
                    icon: Icon(
                      full
                          ? Icons.fullscreen_exit_rounded
                          : Icons.fullscreen_rounded,
                    ),
                  ),
                  if (view != PanelView.only && !full)
                    PanelExpandButton(
                      view: view,
                      onChanged: (placement) => app.arrangeDesktop(
                        (layout) => layout.copyWith(lyrics: placement),
                      ),
                    ),
                ],
              );
            },
          ),
          Expanded(
            child: ValueListenableBuilder(
              valueListenable: app.desktopLayout,
              builder: (context, layout, _) => LyricsView(
                app,
                spacious: !compact,
                textScale: layout.lyricsTextScale / 100,
                actions: [
                  _textSizeButton(layout, larger: false),
                  _textSizeButton(layout, larger: true),
                ],
              ),
            ),
          ),
        ],
      );
    },
  );

  Widget _textSizeButton(DesktopLayout layout, {required bool larger}) {
    const scales = DesktopLayout.lyricsTextScales;
    final next = scales.indexOf(layout.lyricsTextScale) + (larger ? 1 : -1);
    return IconButton(
      onPressed: next < 0 || next >= scales.length
          ? null
          : () => app.arrangeDesktop(
              (layout) => layout.copyWith(lyricsTextScale: scales[next]),
            ),
      tooltip: larger ? "Larger text" : "Smaller text",
      icon: Icon(
        larger ? Icons.text_increase_rounded : Icons.text_decrease_rounded,
        size: 20,
      ),
    );
  }
}
