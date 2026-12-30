import "dart:async";

import "package:flutter/material.dart";

import "../../app_state.dart";
import "../../../core/library/models.dart";
import "../../controllers/home_controller.dart";
import "../../controllers/playlists_controller.dart";
import "../../shared/actions.dart";
import "../../shared/dialogs.dart";
import "../../shared/format.dart";
import "../../shared/theme.dart";
import "../../shared/widgets.dart";
import "../controls.dart";

class PlaylistsPage extends StatelessWidget {
  const PlaylistsPage(this.app, {super.key});

  final MelodyApp app;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      app.playlists,
      app.libraryRevision,
      app.playbackState,
    ]),
    builder: (context, _) {
      final selected = app.playlists.selectedPlaylistId;
      if (selected != null && app.playlists.exists(selected)) {
        return _PlaylistDetail(app, app.playlists.playlist(selected));
      }
      app.playlists.selectedPlaylistId = null;
      final playlists = app.playlists.all();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              const heading = Heading(
                "Playlists",
                "A collection for every mood and moment.",
              );
              final actions = [
                MenuAnchor(
                  alignmentOffset: const Offset(0, 4),
                  menuChildren: [
                    for (final action in importPlaylistActions(context, app))
                      MenuItemButton(
                        leadingIcon: Icon(action.icon, size: 19),
                        onPressed: () =>
                            unawaited(Future.sync(action.onSelected)),
                        child: Text(action.label),
                      ),
                  ],
                  builder: (context, menu, _) => OutlinedButton.icon(
                    onPressed: () => menu.isOpen ? menu.close() : menu.open(),
                    icon: const Icon(Icons.playlist_add_rounded, size: 20),
                    label: const Text("Import playlist"),
                  ),
                ),
                OutlinedButton.icon(
                  onPressed: () => showSmartPlaylistDialog(context, app),
                  icon: const Icon(Icons.auto_awesome_rounded, size: 20),
                  label: const Text("Smart playlist"),
                ),
                PrimaryButton(
                  "New playlist",
                  Icons.add_rounded,
                  () => showCreatePlaylistDialog(context, app),
                ),
              ];
              // Beside a wide panel, the buttons would squeeze the heading.
              return constraints.maxWidth < 640
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 14,
                      children: [
                        heading,
                        Wrap(spacing: 8, runSpacing: 8, children: actions),
                      ],
                    )
                  : Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      spacing: 8,
                      children: [
                        const Expanded(child: heading),
                        ...actions,
                      ],
                    );
            },
          ),
          const SizedBox(height: 24),
          // Favorites is always listed, so the grid is never empty.
          Expanded(
            child: SingleChildScrollView(
              child: Transform.translate(
                offset: const Offset(-10, 0),
                child: CoverGrid(
                  children: [
                    for (final playlist in playlists)
                      (width) => PlaylistCard(app, playlist, width: width),
                  ],
                ),
              ),
            ),
          ),
        ],
      );
    },
  );
}

class PlaylistCard extends StatelessWidget {
  const PlaylistCard(this.app, this.playlist, {super.key, this.width = 196});

  final MelodyApp app;
  final Playlist playlist;
  final double width;

  @override
  Widget build(BuildContext context) {
    final count = playlist.trackIds.length;
    return CoverCard(
      app: app,
      width: width,
      title: playlist.name,
      subtitle: plural(count, "track"),
      artwork: playlistArtwork(app, playlist),
      playlist: true,
      onTap: () => app.playlists.openPlaylist(playlist.id),
      onPlay: count > 0 ? () => app.playlists.play(playlist) : null,
      playTooltip: "Play ${playlist.name}",
    );
  }
}

class _PlaylistDetail extends StatelessWidget {
  const _PlaylistDetail(this.app, this.playlist);

  final MelodyApp app;
  final Playlist playlist;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) =>
        _page(context, constraints.maxWidth >= albumColumnMinWidth),
  );

  Widget _page(BuildContext context, bool showAlbum) {
    final favorites = PlaylistsController.isFavorites(playlist.id);
    final smartPlaylist = app.playlists.smartPlaylist(playlist.id);
    final smart = smartPlaylist != null;
    final tracks = app.playlists.tracks(playlist.id);
    final query = app.playlists.trackQuery;
    final filtering = query.trim().isNotEmpty;
    // Each row's place in the playlist.
    final rows = [
      for (final (position, track) in tracks.indexed)
        if (!filtering || app.services.library.matches(track.id, query))
          position,
    ];
    final scheme = context.colors;
    final hue = seedHue(playlist.name);
    final wash = HSLColor.fromAHSL(1, hue, 0.45, 0.5).toColor();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Stack(
          clipBehavior: Clip.none,
          children: [
            // A soft wash tinted like the playlist's cover placeholder. It
            // reaches through the page's padding to the workspace's edges.
            Positioned(
              left: -workspacePadding.left,
              top: -workspacePadding.top,
              right: -workspacePadding.right,
              bottom: 0,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      wash.withValues(alpha: 0.22),
                      wash.withValues(alpha: 0),
                    ],
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(bottom: 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 12,
                children: [
                  Transform.translate(
                    offset: const Offset(-8, 0),
                    child: IconButton(
                      onPressed: app.playlists.closePlaylist,
                      tooltip: "All playlists",
                      icon: const Icon(Icons.arrow_back_rounded),
                    ),
                  ),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    spacing: 28,
                    children: [
                      DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(Radii.large),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.14),
                              blurRadius: 28,
                              offset: const Offset(0, 10),
                            ),
                          ],
                        ),
                        child: Artwork(
                          app,
                          playlistArtwork(app, playlist),
                          size: 176,
                          playlist: true,
                          seed: playlist.name,
                        ),
                      ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 8,
                          children: [
                            Text(
                              smart ? "SMART PLAYLIST" : "PLAYLIST",
                              style: context.text.labelSmall,
                            ),
                            Text(
                              playlist.name,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: context.text.displaySmall,
                            ),
                            Text(
                              favorites
                                  ? "${plural(tracks.length, "track")} · "
                                        "Follows the tracks you favorite"
                                  : smart
                                  ? "${plural(tracks.length, "track")} · "
                                        "${smartPlaylist.rules.describe()}"
                                  : plural(tracks.length, "track"),
                              style: context.text.bodyMedium!.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Row(
          spacing: 6,
          children: [
            PlayCircle(
              onPressed: tracks.isEmpty
                  ? null
                  : () => app.playlists.play(playlist),
              tooltip: "Play",
              size: 54,
            ),
            const SizedBox(width: 4),
            IconButton(
              onPressed: tracks.isEmpty
                  ? null
                  : () => app.playlists.shuffle(playlist),
              tooltip: "Shuffle playlist",
              icon: const Icon(Icons.shuffle_rounded),
            ),
            IconButton(
              onPressed: tracks.isEmpty
                  ? null
                  : () => queueCollection(app, tracks),
              tooltip: "Add playlist to queue",
              icon: const Icon(Icons.add_to_queue_rounded),
            ),
            ActionMenu(() => playlistActions(context, app, playlist)),
            const Spacer(),
            if (smart)
              OutlinedButton.icon(
                onPressed: () => showSmartPlaylistDialog(
                  context,
                  app,
                  existing: smartPlaylist,
                ),
                icon: const Icon(Icons.tune_rounded, size: 20),
                label: const Text("Edit rules"),
              )
            else if (!favorites)
              OutlinedButton.icon(
                onPressed: () =>
                    showBulkAddTracksDialog(context, app, playlist),
                icon: const Icon(Icons.playlist_add_rounded, size: 20),
                label: const Text("Add tracks"),
              ),
          ],
        ),
        const SizedBox(height: 18),
        ImportProgress(app, playlist.id),
        if (tracks.length > findableRows) ...[
          TextFormField(
            key: ValueKey("find:${playlist.id}"),
            initialValue: query,
            onChanged: app.playlists.setTrackQuery,
            decoration: const InputDecoration(
              hintText: "Find in this playlist",
              prefixIcon: Icon(Icons.search_rounded, size: 20),
              isDense: true,
              contentPadding: EdgeInsets.symmetric(vertical: 12),
            ),
          ),
          const SizedBox(height: 14),
        ],
        if (tracks.isNotEmpty) ...[
          TrackListHeader(leadingWidth: 28, showAlbum: showAlbum),
          const SizedBox(height: 8),
        ],
        Expanded(
          child: tracks.isEmpty
              ? favorites
                    ? const EmptyState(
                        Icons.favorite_border_rounded,
                        "Favorite a track and it appears here.",
                      )
                    : smart
                    ? const EmptyState(
                        Icons.auto_awesome_rounded,
                        "No tracks match these rules yet. They fill in as "
                        "you listen, or edit the rules.",
                      )
                    : const EmptyState(
                        Icons.playlist_add_rounded,
                        "This playlist is empty. Add tracks from Search or Library.",
                      )
              : ReorderableListView.builder(
                  buildDefaultDragHandles: false,
                  itemCount: rows.length,
                  prototypeItem: TrackListRow(
                    app: app,
                    number: 1,
                    leading: const SizedBox(width: 28, height: 40),
                    title: LazyShelf.sampleText,
                    subtitle: LazyShelf.sampleText,
                    artwork: "",
                    favorite: false,
                    menu: () => const [],
                  ),
                  // onReorderItem reports the index after removal; the
                  // controller takes the drop slot, as the queue does.
                  onReorderItem: (oldIndex, newIndex) => app.run(
                    () => app.playlists.reorder(
                      playlist.id,
                      oldIndex,
                      newIndex > oldIndex ? newIndex + 1 : newIndex,
                    ),
                  ),
                  itemBuilder: (context, index) {
                    final position = rows[index];
                    final track = tracks[position];
                    final info = app.services.library.details(track.id);
                    return TrackListRow(
                      key: ValueKey("${playlist.id}:$position:${track.id}"),
                      app: app,
                      number: position + 1,
                      // A smart playlist's order is its rules'.
                      leading: smart
                          ? const SizedBox(width: 28, height: 40)
                          : ReorderableDragStartListener(
                              index: index,
                              enabled: !filtering,
                              child: MouseRegion(
                                cursor: filtering
                                    ? MouseCursor.defer
                                    : SystemMouseCursors.grab,
                                child: Tooltip(
                                  message: "Drag to reorder",
                                  child: SizedBox(
                                    width: 28,
                                    height: 40,
                                    child: Icon(
                                      Icons.drag_indicator_rounded,
                                      size: 18,
                                      color: scheme.outline,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                      title: track.displayTitle,
                      subtitle: info.credit,
                      artwork: app.services.library.artwork(track.id),
                      album: showAlbum ? info.album : null,
                      duration: formatDuration(info.duration),
                      current: app.playback.currentTrackId == track.id,
                      favorite: info.favorite,
                      onFavorite: () => app.toggleFavorite(track.id),
                      onPlay: () => app.playback.playTracks([
                        for (final item in tracks) item.id,
                      ], startIndex: position),
                      playTooltip: "Play from here",
                      menu: () => playlistTrackActions(
                        context,
                        app,
                        playlist,
                        track,
                        position,
                        info,
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}
