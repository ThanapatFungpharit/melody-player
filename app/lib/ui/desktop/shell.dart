import "dart:math";

import "package:flutter/foundation.dart" show clampDouble;
import "package:flutter/gestures.dart" show DragStartBehavior;
import "package:flutter/material.dart";
import "package:flutter/services.dart";

import "../app_state.dart";
import "../../application/models.dart";
import "../shared/dialogs.dart";
import "../shared/format.dart";
import "../shared/navigation.dart";
import "../shared/theme.dart";
import "../shared/widgets.dart";
import "controls.dart";
import "pages/downloads_page.dart";
import "pages/home_page.dart";
import "pages/library_page.dart";
import "pages/lyrics_page.dart";
import "pages/playlists_page.dart";
import "pages/queue_page.dart";
import "pages/search_page.dart";
import "pages/settings_page.dart";
import "pages/statistics_page.dart";
import "player_bar.dart";

class _Intent extends Intent {
  const _Intent(this.action, {this.whileTyping = true});

  final void Function() action;

  /// False for keys a text field uses (arrows with modifiers), which then
  /// reach the field instead.
  final bool whileTyping;
}

class _ShortcutAction extends Action<_Intent> {
  @override
  bool isEnabled(_Intent intent) => intent.whileTyping || !_typing;

  static bool get _typing =>
      FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<EditableText>() !=
      null;

  @override
  Object? invoke(_Intent intent) {
    intent.action();
    return null;
  }
}

/// A key binding, as listed in the keyboard shortcuts dialog. A null
/// [keys] label keeps the binding out of the list.
typedef _Shortcut = ({
  SingleActivator activator,
  String? keys,
  String label,
  _Intent intent,
});

List<_Shortcut> _shortcuts(BuildContext context, MelodyApp app) {
  final playback = app.playback;
  void seekBy(int deltaMs) {
    if (playback.hasMedia) playback.seek(app.estimatedPositionMs() + deltaMs);
  }

  void navigate(int index) {
    if (index == 3) app.playlists.closePlaylist();
    app.navigate(index);
  }

  _Shortcut key(
    LogicalKeyboardKey trigger,
    String? keys,
    String label,
    void Function() action, {
    bool control = false,
    bool shift = false,
    bool whileTyping = true,
  }) => (
    activator: SingleActivator(trigger, control: control, shift: shift),
    keys: keys,
    label: label,
    intent: _Intent(action, whileTyping: whileTyping),
  );

  return [
    key(
      LogicalKeyboardKey.space,
      "Ctrl+Space",
      "Play or pause",
      playback.toggle,
      control: true,
    ),
    key(
      LogicalKeyboardKey.arrowRight,
      "Ctrl+→",
      "Next track",
      () {
        if (playback.hasMedia) playback.next();
      },
      control: true,
      whileTyping: false,
    ),
    key(
      LogicalKeyboardKey.arrowLeft,
      "Ctrl+←",
      "Previous track",
      () {
        if (playback.hasMedia) playback.previous();
      },
      control: true,
      whileTyping: false,
    ),
    key(
      LogicalKeyboardKey.arrowRight,
      "Shift+→",
      "Forward 10 seconds",
      () => seekBy(10000),
      shift: true,
      whileTyping: false,
    ),
    key(
      LogicalKeyboardKey.arrowLeft,
      "Shift+←",
      "Back 10 seconds",
      () => seekBy(-10000),
      shift: true,
      whileTyping: false,
    ),
    key(
      LogicalKeyboardKey.arrowUp,
      "Ctrl+↑",
      "Volume up",
      () => playback.setVolume(playback.volume + 5),
      control: true,
      whileTyping: false,
    ),
    key(
      LogicalKeyboardKey.arrowDown,
      "Ctrl+↓",
      "Volume down",
      () => playback.setVolume(playback.volume - 5),
      control: true,
      whileTyping: false,
    ),
    key(
      LogicalKeyboardKey.keyM,
      "Ctrl+M",
      "Mute or unmute",
      playback.toggleMute,
      control: true,
    ),
    key(
      LogicalKeyboardKey.keyS,
      "Ctrl+S",
      "Shuffle the queue",
      app.shuffleQueue,
      control: true,
    ),
    key(
      LogicalKeyboardKey.keyR,
      "Ctrl+R",
      "Change repeat mode",
      () => playback.cycleRepeat(),
      control: true,
    ),
    key(
      LogicalKeyboardKey.keyF,
      "Ctrl+Shift+F",
      "Favorite the playing track",
      () {
        final id = playback.currentTrackId;
        if (id != null) app.toggleFavorite(id);
      },
      control: true,
      shift: true,
    ),
    for (final (index, destination) in navigationDestinations.indexed)
      key(
        LogicalKeyboardKey(LogicalKeyboardKey.digit1.keyId + index),
        "Ctrl+${index + 1}",
        "Go to ${destination.label}",
        () => navigate(index),
        control: true,
      ),
    for (final (trigger, keys) in [
      (LogicalKeyboardKey.keyL, "Ctrl+L"),
      (LogicalKeyboardKey.keyF, null),
    ])
      key(trigger, keys, "Search", () {
        app.navigate(1);
        // From another page, the field exists only after the next frame.
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => app.search.focusRequest.value++,
        );
        WidgetsBinding.instance.scheduleFrame();
      }, control: true),
    key(
      LogicalKeyboardKey.keyQ,
      "Ctrl+Q",
      "Queue",
      () => app.openPanel(AppPanel.queue),
      control: true,
    ),
    key(
      LogicalKeyboardKey.keyY,
      "Ctrl+Y",
      "Lyrics",
      () => app.openPanel(AppPanel.lyrics),
      control: true,
    ),
    key(
      LogicalKeyboardKey.f11,
      "F11",
      "Full-window lyrics",
      app.toggleFullWindowLyrics,
    ),
    key(
      LogicalKeyboardKey.keyD,
      "Ctrl+D",
      "Downloads",
      () => app.openPanel(AppPanel.downloads),
      control: true,
    ),
    key(
      LogicalKeyboardKey.keyI,
      "Ctrl+I",
      "Statistics",
      () => app.openPanel(AppPanel.statistics),
      control: true,
    ),
    key(
      LogicalKeyboardKey.comma,
      "Ctrl+,",
      "Settings",
      () => app.openPanel(AppPanel.settings),
      control: true,
    ),
    key(LogicalKeyboardKey.escape, "Esc", "Close the open panel", app.back),
    key(
      LogicalKeyboardKey.slash,
      "Ctrl+/",
      "Show keyboard shortcuts",
      () => _showShortcuts(context, app),
      control: true,
    ),
    key(LogicalKeyboardKey.mediaPlayPause, null, "", playback.toggle),
    key(LogicalKeyboardKey.mediaTrackNext, null, "", playback.next),
    key(LogicalKeyboardKey.mediaTrackPrevious, null, "", playback.previous),
  ];
}

// The dialog's route sits above the shell's shortcuts, so Ctrl+/ cannot open
// a second one.
Future<void> _showShortcuts(BuildContext context, MelodyApp app) =>
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text("Keyboard shortcuts"),
        content: SizedBox(
          width: 380,
          child: ListView(
            shrinkWrap: true,
            children: [
              for (final shortcut in _shortcuts(context, app))
                if (shortcut.keys case final keys?)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 5),
                    child: Row(
                      children: [
                        Expanded(child: Text(shortcut.label)),
                        Text(
                          keys,
                          style: dialogContext.text.labelLarge!.copyWith(
                            color: dialogContext.colors.primary,
                          ),
                        ),
                      ],
                    ),
                  ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text("Close"),
          ),
        ],
      ),
    );

/// Sidebar, workspace, utility panel, and player bar for pointer-first
/// devices. Everything sits on the window canvas; the workspace and panels
/// are raised surfaces.
class DesktopShell extends StatelessWidget {
  const DesktopShell(this.app, {super.key});

  final MelodyApp app;

  @override
  Widget build(BuildContext context) {
    // Narrower windows have no room for the sidebar's labels.
    final roomy = MediaQuery.sizeOf(context).width >= 1180;
    return Shortcuts(
      shortcuts: {
        for (final shortcut in _shortcuts(context, app))
          shortcut.activator: shortcut.intent,
      },
      child: Actions(
        actions: {_Intent: _ShortcutAction()},
        child: Focus(
          autofocus: true,
          child: Scaffold(
            backgroundColor: context.palette.canvas,
            body: SafeArea(
              child: Padding(
                padding: const EdgeInsets.only(top: 8, right: 8),
                child: Watch(
                  [app.desktopLayout, app.fullWindowLyrics],
                  builder: (context) => Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (app.fullWindowLyrics.value)
                        const SizedBox(width: 8)
                      else
                        _Sidebar(
                          app,
                          extended:
                              roomy &&
                              !app.desktopLayout.value.sidebarCollapsed,
                          collapsible: roomy,
                        ),
                      Expanded(
                        key: const ValueKey("workspace"),
                        child: _Workspace(app),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            // In the bottom slot, snackbars float above the player bar
            // instead of covering its controls.
            bottomNavigationBar: SafeArea(
              top: false,
              child: DesktopPlayerBar(app),
            ),
          ),
        ),
      ),
    );
  }
}

class _Workspace extends StatefulWidget {
  const _Workspace(this.app);

  final MelodyApp app;

  @override
  State<_Workspace> createState() => _WorkspaceState();
}

class _WorkspaceState extends State<_Workspace> {
  /// The least width a page keeps beside a docked panel.
  static const _minContentWidth = 560.0;

  /// Between the page and a docked panel; dragging it resizes the panel.
  static const _gap = 8.0;

  /// The panel's width while its edge is dragged, saved once let go.
  double? _dragged;

  MelodyApp get app => widget.app;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => Watch([
      app.activePanel,
      app.desktopLayout,
      app.fullWindowLyrics,
    ], builder: (context) => _build(context, constraints.maxWidth)),
  );

  Widget _build(BuildContext context, double width) {
    final scheme = context.colors;
    final layout = app.desktopLayout.value;
    final panel = app.activePanel.value;
    final widest = width - _gap - _minContentWidth;
    final fits = widest >= DesktopLayout.minPanelWidth;
    // Only the queue and lyrics dock beside the content.
    final docked =
        fits &&
        !app.fullWindowLyrics.value &&
        switch (panel) {
          AppPanel.lyrics => _beside(context, layout.lyrics),
          AppPanel.queue => _beside(context, layout.queue),
          _ => false,
        };
    const narrowest = DesktopLayout.minPanelWidth + 0.0;
    double shown(double panelWidth) =>
        clampDouble(panelWidth, narrowest, max(widest, narrowest));
    final panelWidth = shown(_dragged ?? layout.panelWidth.toDouble());
    final showContent = panel == null || docked;
    Widget surface(Widget child, {EdgeInsets padding = workspacePadding}) =>
        Container(
          padding: padding,
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: scheme.surface,
            borderRadius: BorderRadius.circular(Radii.panel),
          ),
          child: child,
        );
    // Content keeps its key while a docked panel comes and goes, so
    // the page is not rebuilt; a full-size panel fades over it.
    return PageSwitcher(
      child: showContent
          ? Row(
              key: const ValueKey("content"),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: surface(_Content(app))),
                _dock(
                  docked
                      ? SizedBox(
                          key: const ValueKey("dock"),
                          width: _gap + panelWidth,
                          height: double.infinity,
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              _ResizeHandle(
                                width: _gap,
                                panelWidth: panelWidth,
                                onResize: (value) =>
                                    setState(() => _dragged = value),
                                onDone: () => _saveDragged(shown),
                                onReset: () => app.arrangeDesktop(
                                  (layout) => layout.copyWith(
                                    panelWidth: DesktopLayout.defaultPanelWidth,
                                  ),
                                ),
                              ),
                              Expanded(
                                child: surface(
                                  PageSwitcher(
                                    child: KeyedSubtree(
                                      key: ValueKey(panel),
                                      child: _panel(panel!, PanelView.side),
                                    ),
                                  ),
                                  padding: const EdgeInsets.fromLTRB(
                                    22,
                                    24,
                                    18,
                                    16,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        )
                      : const SizedBox.shrink(key: ValueKey("none")),
                ),
              ],
            )
          : KeyedSubtree(
              key: ValueKey(panel),
              child: surface(
                _panel(panel, fits ? PanelView.expanded : PanelView.only),
              ),
            ),
    );
  }

  bool _beside(BuildContext context, PanelPlacement placement) =>
      switch (placement) {
        PanelPlacement.side => true,
        PanelPlacement.expanded => false,
        PanelPlacement.automatic => MediaQuery.sizeOf(context).width >= 1400,
      };

  void _saveDragged(double Function(double panelWidth) shown) {
    final dragged = _dragged;
    if (dragged == null) return;
    app.arrangeDesktop(
      (layout) => layout.copyWith(panelWidth: shown(dragged).round()),
    );
    setState(() => _dragged = null);
  }

  /// Slides the docked panel in from the edge, narrowing the content.
  Widget _dock(Widget child) => AnimatedSwitcher(
    duration: const Duration(milliseconds: 280),
    switchInCurve: Curves.easeOutCubic,
    switchOutCurve: Curves.easeInCubic,
    layoutBuilder: (current, previous) => Stack(
      alignment: Alignment.centerLeft,
      children: [...previous, ?current],
    ),
    transitionBuilder: (child, animation) => SizeTransition(
      sizeFactor: animation,
      axis: Axis.horizontal,
      alignment: Alignment.centerLeft,
      child: FadeTransition(opacity: animation, child: child),
    ),
    child: child,
  );

  Widget _panel(AppPanel panel, PanelView view) => switch (panel) {
    AppPanel.queue => QueuePanel(app, view: view),
    AppPanel.lyrics => LyricsPanel(app, view: view),
    AppPanel.downloads => DownloadsPanel(app),
    AppPanel.settings || AppPanel.player => SettingsPanel(app),
    AppPanel.statistics => StatisticsPanel(app),
  };
}

/// How a panel that follows playback is shown.
enum PanelView {
  /// Beside the page.
  side,

  /// Over the page, with room to go beside it.
  expanded,

  /// Over the page, because the window has no room for both.
  only,
}

/// Moves a panel between the side and the whole page area.
class PanelExpandButton extends StatelessWidget {
  const PanelExpandButton({
    super.key,
    required this.view,
    required this.onChanged,
  });

  final PanelView view;
  final ValueChanged<PanelPlacement> onChanged;

  @override
  Widget build(BuildContext context) => view == PanelView.side
      ? IconButton(
          onPressed: () => onChanged(PanelPlacement.expanded),
          tooltip: "Expand",
          icon: const Icon(Icons.open_in_full_rounded, size: 20),
        )
      : IconButton(
          onPressed: () => onChanged(PanelPlacement.side),
          tooltip: "Show beside the page",
          icon: const Icon(Icons.close_fullscreen_rounded, size: 20),
        );
}

/// The gap beside a docked panel. Dragging it resizes the panel, and a double
/// click restores the usual width.
class _ResizeHandle extends StatefulWidget {
  const _ResizeHandle({
    required this.width,
    required this.panelWidth,
    required this.onResize,
    required this.onDone,
    required this.onReset,
  });

  final double width;
  final double panelWidth;
  final ValueChanged<double> onResize;
  final VoidCallback onDone;
  final VoidCallback onReset;

  @override
  State<_ResizeHandle> createState() => _ResizeHandleState();
}

class _ResizeHandleState extends State<_ResizeHandle> {
  bool _hovered = false;

  /// The pointer's position and the panel's width where the drag began. The
  /// handle moves as it is dragged, so steps would drift from the pointer.
  (double, double)? _start;

  void _done() {
    setState(() => _start = null);
    widget.onDone();
  }

  @override
  Widget build(BuildContext context) => Tooltip(
    message: "Drag to resize, double-click to reset",
    waitDuration: const Duration(milliseconds: 700),
    child: MouseRegion(
      cursor: SystemMouseCursors.resizeLeftRight,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        key: const ValueKey("panel edge"),
        behavior: HitTestBehavior.opaque,
        dragStartBehavior: DragStartBehavior.down,
        onDoubleTap: widget.onReset,
        onHorizontalDragStart: (details) => setState(
          () => _start = (details.globalPosition.dx, widget.panelWidth),
        ),
        onHorizontalDragUpdate: (details) {
          final (x, width) = _start!;
          widget.onResize(width + x - details.globalPosition.dx);
        },
        onHorizontalDragEnd: (_) => _done(),
        onHorizontalDragCancel: () {
          if (_start != null) _done();
        },
        child: SizedBox(
          width: widget.width,
          child: Center(
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              width: 3,
              height: 48,
              decoration: BoxDecoration(
                color: _start != null
                    ? context.colors.primary
                    : context.colors.onSurfaceVariant.withValues(
                        alpha: _hovered ? 0.9 : 0.35,
                      ),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

class _Content extends StatelessWidget {
  const _Content(this.app);

  final MelodyApp app;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: app.selectedNavigation,
    builder: (context, index, _) => PageSwitcher(
      child: KeyedSubtree(
        key: ValueKey(index),
        child: switch (index) {
          0 => HomePage(app),
          1 => SearchPage(app),
          2 => LibraryPage(app),
          _ => PlaylistsPage(app),
        },
      ),
    ),
  );
}

class _Sidebar extends StatelessWidget {
  const _Sidebar(this.app, {required this.extended, required this.collapsible});

  final MelodyApp app;
  final bool extended;

  /// Whether the window has room for the labels, so they can be hidden.
  final bool collapsible;

  void _collapse(bool collapsed) => app.arrangeDesktop(
    (layout) => layout.copyWith(sidebarCollapsed: collapsed),
  );

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;
    return SizedBox(
      width: extended ? 248 : 76,
      child: Watch(
        [
          app.selectedNavigation,
          app.activePanel,
          app.services.downloads,
          app.playlists,
          app.libraryRevision,
        ],
        builder: (context) {
          final panel = app.activePanel.value;
          final utility =
              panel == AppPanel.downloads ||
              panel == AppPanel.settings ||
              panel == AppPanel.statistics;
          final active = app.services.downloads.activeCount();
          final page = app.selectedNavigation.value;
          final openPlaylist = page == 3 && !utility
              ? app.playlists.selectedPlaylistId
              : null;
          return Padding(
            padding: EdgeInsets.symmetric(horizontal: extended ? 14 : 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 2,
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(extended ? 8 : 0, 14, 0, 26),
                  child: Row(
                    mainAxisAlignment: extended
                        ? MainAxisAlignment.start
                        : MainAxisAlignment.center,
                    spacing: 10,
                    children: [
                      const BrandMark(),
                      if (extended) ...[
                        Expanded(
                          child: Text(
                            "Melody",
                            style: context.text.titleLarge!.copyWith(
                              fontWeight: FontWeight.w800,
                              letterSpacing: -0.6,
                            ),
                          ),
                        ),
                        IconButton(
                          onPressed: () => _collapse(true),
                          tooltip: "Collapse the sidebar",
                          iconSize: 20,
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.menu_open_rounded),
                        ),
                      ],
                    ],
                  ),
                ),
                if (collapsible && !extended)
                  _SidebarButton(
                    label: "Expand the sidebar",
                    icon: Icons.menu_rounded,
                    selected: false,
                    extended: false,
                    onPressed: () => _collapse(false),
                  ),
                for (final (index, destination)
                    in navigationDestinations.indexed)
                  _SidebarButton(
                    label: destination.label,
                    icon: destination.icon,
                    selectedIcon: destination.selectedIcon,
                    selected: index == page && !utility && openPlaylist == null,
                    extended: extended,
                    tooltip: index == 1 ? "Search (Ctrl+L)" : destination.label,
                    onPressed: () {
                      if (index == 3) app.playlists.closePlaylist();
                      app.navigate(index);
                    },
                  ),
                if (extended)
                  Expanded(child: _SidebarPlaylists(app, openPlaylist))
                else
                  const Spacer(),
                Divider(color: scheme.outlineVariant.withValues(alpha: 0.6)),
                const SizedBox(height: 6),
                _SidebarButton(
                  label: "Downloads",
                  icon: Icons.download_rounded,
                  selected: panel == AppPanel.downloads,
                  extended: extended,
                  badge: active > 0 ? "$active" : null,
                  tooltip: active > 0
                      ? "Downloads, $active active (Ctrl+D)"
                      : "Downloads (Ctrl+D)",
                  onPressed: () => app.openPanel(AppPanel.downloads),
                ),
                _SidebarButton(
                  label: "Statistics",
                  icon: Icons.insights_rounded,
                  selected: panel == AppPanel.statistics,
                  extended: extended,
                  tooltip: "Statistics (Ctrl+I)",
                  onPressed: () => app.openPanel(AppPanel.statistics),
                ),
                _SidebarButton(
                  label: "Settings",
                  icon: Icons.settings_outlined,
                  selectedIcon: Icons.settings_rounded,
                  selected: panel == AppPanel.settings,
                  extended: extended,
                  tooltip: "Settings (Ctrl+,)",
                  onPressed: () => app.openPanel(AppPanel.settings),
                ),
                const SizedBox(height: 12),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// The user's playlists, one click away from anywhere.
class _SidebarPlaylists extends StatelessWidget {
  const _SidebarPlaylists(this.app, this.openPlaylist);

  final MelodyApp app;
  final String? openPlaylist;

  @override
  Widget build(BuildContext context) {
    final playlists = app.playlists.all();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 22, 0, 6),
          child: Row(
            children: [
              Expanded(
                child: Text("YOUR PLAYLISTS", style: context.text.labelSmall),
              ),
              IconButton(
                onPressed: () => showCreatePlaylistDialog(context, app),
                tooltip: "New playlist",
                iconSize: 18,
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.add_rounded),
              ),
            ],
          ),
        ),
        Expanded(
          // Favorites is always listed, so the list is never empty.
          child: ListView.builder(
            itemCount: playlists.length,
            itemBuilder: (context, index) {
              final playlist = playlists[index];
              final count = playlist.trackIds.length;
              final selected = playlist.id == openPlaylist;
              return _SidebarTile(
                selected: selected,
                onTap: () => app.playlists.openPlaylist(playlist.id),
                child: Row(
                  spacing: 10,
                  children: [
                    Artwork(
                      app,
                      playlistArtwork(app, playlist),
                      size: 34,
                      playlist: true,
                      seed: playlist.name,
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            playlist.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: context.text.labelLarge!.copyWith(
                              fontWeight: selected
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                            ),
                          ),
                          Text(
                            plural(count, "track"),
                            style: context.text.bodySmall,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

class _SidebarTile extends StatelessWidget {
  const _SidebarTile({
    required this.selected,
    required this.onTap,
    required this.child,
  });

  final bool selected;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Material(
        color: selected ? scheme.surface : Colors.transparent,
        borderRadius: BorderRadius.circular(Radii.medium),
        child: InkWell(
          borderRadius: BorderRadius.circular(Radii.medium),
          hoverColor: context.palette.hover,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            child: child,
          ),
        ),
      ),
    );
  }
}

class _SidebarButton extends StatelessWidget {
  const _SidebarButton({
    required this.label,
    required this.icon,
    required this.selected,
    required this.extended,
    required this.onPressed,
    this.selectedIcon,
    this.badge,
    this.tooltip,
  });

  final String label;
  final IconData icon;
  final IconData? selectedIcon;
  final bool selected;
  final bool extended;
  final VoidCallback onPressed;
  final String? badge;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;
    final color = selected ? scheme.onSurface : scheme.onSurfaceVariant;
    Widget symbol = Icon(
      selected ? (selectedIcon ?? icon) : icon,
      size: 22,
      color: selected ? scheme.primary : color,
    );
    if (badge != null) symbol = Badge(label: Text(badge!), child: symbol);
    return Tooltip(
      message: tooltip ?? label,
      child: _SidebarTile(
        selected: selected,
        onTap: onPressed,
        child: SizedBox(
          height: 32,
          child: Row(
            mainAxisAlignment: extended
                ? MainAxisAlignment.start
                : MainAxisAlignment.center,
            children: [
              Padding(
                padding: EdgeInsets.only(left: extended ? 4 : 0),
                child: symbol,
              ),
              if (extended) ...[
                const SizedBox(width: 14),
                Expanded(
                  child: Text(
                    label,
                    style: context.text.labelLarge!.copyWith(
                      color: color,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Title row for utility panels. Those that open over or beside the page have
/// a close button; the sidebar's own pages don't.
class ContextHeader extends StatelessWidget {
  const ContextHeader(
    this.app,
    this.title,
    this.subtitle, {
    super.key,
    this.actions = const [],
    this.compact = false,
    this.closable = true,
  });

  final MelodyApp app;
  final String title;
  final String subtitle;
  final List<Widget> actions;

  /// Docked panels use a smaller title.
  final bool compact;
  final bool closable;

  @override
  Widget build(BuildContext context) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: 8,
    children: [
      Expanded(
        child: compact
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 2,
                children: [
                  Text(title, style: context.text.headlineSmall),
                  Text(
                    subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: context.text.bodySmall,
                  ),
                ],
              )
            : Heading(title, subtitle),
      ),
      ...actions,
      if (closable)
        IconButton(
          onPressed: app.closePanel,
          tooltip: "Close (Esc)",
          icon: const Icon(Icons.close_rounded),
        ),
    ],
  );
}
