import "package:flutter/material.dart";

import "../app_state.dart";
import "../shared/format.dart";
import "../shared/navigation.dart";
import "../shared/theme.dart";
import "../shared/widgets.dart";
import "controls.dart";
import "pages/downloads_page.dart";
import "pages/home_page.dart";
import "pages/library_page.dart";
import "pages/playlists_page.dart";
import "pages/search_page.dart";
import "pages/settings_page.dart";
import "pages/statistics_page.dart";
import "player.dart";

/// Header, content, mini player, and bottom navigation for touch devices.
class MobileShell extends StatelessWidget {
  const MobileShell(this.app, {super.key});

  final MelodyApp app;

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;
    return ValueListenableBuilder(
      valueListenable: app.selectedNavigation,
      builder: (context, index, _) => PopScope(
        // Back from another destination returns Home before leaving the app;
        // playlist detail handles its own back press.
        canPop: index == 0,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop &&
              index != 0 &&
              app.playlists.selectedPlaylistId == null) {
            app.navigate(0);
          }
        },
        child: Scaffold(
          body: SafeArea(
            maintainBottomViewPadding: true,
            bottom: false,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 6, 6, 0),
                  child: Row(
                    spacing: 2,
                    children: [
                      Expanded(child: AppBarTitle(app, index)),
                      ListenableBuilder(
                        listenable: app.services.downloads,
                        builder: (context, _) {
                          final active = app.services.downloads.activeCount();
                          return IconButton(
                            onPressed: () => pushPanel(
                              context,
                              app,
                              AppPanel.downloads,
                              MobileDownloads(app),
                            ),
                            tooltip: active > 0
                                ? "Downloads, $active active"
                                : "Downloads",
                            icon: Badge(
                              isLabelVisible: active > 0,
                              label: Text("$active"),
                              child: const Icon(Icons.download_rounded),
                            ),
                          );
                        },
                      ),
                      TouchIconButton(
                        Icons.insights_rounded,
                        "Statistics",
                        () => pushPanel(
                          context,
                          app,
                          AppPanel.statistics,
                          MobileStatistics(app),
                        ),
                      ),
                      TouchIconButton(
                        Icons.settings_outlined,
                        "Settings",
                        () => pushPanel(
                          context,
                          app,
                          AppPanel.settings,
                          MobileSettings(app),
                        ),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                    child: PageSwitcher(
                      child: KeyedSubtree(
                        key: ValueKey(index),
                        child: switch (index) {
                          0 => MobileHome(app),
                          1 => MobileSearch(app),
                          2 => MobileLibrary(app),
                          _ => MobilePlaylists(app),
                        },
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          // In the bottom slot, snackbars float above the mini player instead
          // of covering its controls.
          bottomNavigationBar: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              MiniPlayer(app),
              DecoratedBox(
                decoration: BoxDecoration(
                  border: Border(
                    top: BorderSide(
                      color: scheme.outlineVariant.withValues(alpha: 0.6),
                    ),
                  ),
                ),
                child: NavigationBar(
                  selectedIndex: index,
                  onDestinationSelected: (target) {
                    if (target == 3 && index == 3) {
                      app.playlists.closePlaylist();
                    }
                    app.navigate(target);
                  },
                  destinations: [
                    for (final destination in navigationDestinations)
                      NavigationDestination(
                        icon: Icon(destination.icon),
                        selectedIcon: Icon(destination.selectedIcon),
                        label: destination.label,
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The open tab's title, led by a back button inside a playlist. It shrinks to
/// fit beside the bar's buttons, so it is never cut off.
class AppBarTitle extends StatelessWidget {
  const AppBarTitle(this.app, this.index, {super.key});

  final MelodyApp app;
  final int index;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: app.playlists,
    builder: (context, _) {
      final open = app.playlists.selectedPlaylistId;
      final inPlaylist =
          index == 3 && open != null && app.playlists.exists(open);
      return Row(
        children: [
          if (inPlaylist)
            Transform.translate(
              offset: const Offset(-12, 0),
              child: TouchIconButton(
                Icons.arrow_back_rounded,
                "All playlists",
                app.playlists.closePlaylist,
              ),
            ),
          Expanded(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Semantics(
                header: true,
                child: Text(
                  index == 0
                      ? timeGreeting()
                      : navigationDestinations[index].label,
                  style: context.text.headlineSmall!.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    },
  );
}
