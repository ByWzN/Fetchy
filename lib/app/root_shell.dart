import 'package:flutter/material.dart';

import '../core/platform/startup_permissions.dart';
import '../core/settings/locale_controller.dart';
import '../core/settings/theme_controller.dart';
import '../l10n/generated/app_localizations.dart';
import 'theme/app_dimens.dart';
import 'theme/fetchy_tokens.dart';
import '../features/history/presentation/pages/history_page.dart';
import '../features/home/presentation/pages/home_page.dart';
import '../features/settings/presentation/pages/settings_page.dart';

/// Root navigation shell: switching between Home, History, and Settings.
/// Tab state is preserved via [IndexedStack]; each tab is built on first
/// visit.
///
/// Links arriving from outside the app are deliberately NOT handled here:
/// a share opens its own compact ShareActivity, and a copied link is picked
/// up by [HomePage], which owns the URL field and the Fetch action it fills
/// in. So is a link just shared to Fetchy, when the app is opened after it;
/// Home only asks the shell to switch to its tab. The shell stays a plain
/// container.
class RootShell extends StatefulWidget {
  const RootShell({
    super.key,
    required this.themeController,
    required this.localeController,
  });

  final ThemeController themeController;
  final LocaleController localeController;

  @override
  State<RootShell> createState() => _RootShellState();
}

class _RootShellState extends State<RootShell> {
  int _index = 0;

  /// The tabs opened so far. A tab is built the first time it is shown and
  /// kept from then on, so its state survives switching away exactly as it
  /// did — but launching only builds Home. Building all three up front made
  /// History and Settings do their loading during startup, including the
  /// engine tile's yt-dlp version check, which starts a Python process.
  final Set<int> _opened = <int>{0};

  @override
  void initState() {
    super.initState();
    // After the first frame, so the system dialog opens over the app rather
    // than over the splash. Asked once (see StartupPermissions).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      StartupPermissions.requestOnce();
    });
  }

  void _select(int index) {
    setState(() {
      _index = index;
      _opened.add(index);
    });
  }

  @override
  Widget build(BuildContext context) {
    final List<Widget> pages = <Widget>[
      HomePage(onShowRequested: () => _select(0)),
      _opened.contains(1) ? const HistoryPage() : const SizedBox.shrink(),
      _opened.contains(2)
          ? SettingsPage(
              themeController: widget.themeController,
              localeController: widget.localeController,
            )
          : const SizedBox.shrink(),
    ];

    final AppLocalizations strings = AppLocalizations.of(context);

    final FetchyTokens tokens = FetchyTokens.of(context);
    final bool isDark = Theme.of(context).brightness == Brightness.dark;

    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.surface,
      // The bar floats over the page, so each page's wash runs all the way
      // to the bottom edge behind it. Every tab page is a FetchyScaffold,
      // whose SafeArea keeps its content clear of the bar.
      extendBody: true,
      body: IndexedStack(index: _index, children: pages),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.lg,
            0,
            AppSpacing.lg,
            AppSpacing.md,
          ),
          // A floating pill: lifted by a soft shadow on light, and by a
          // hairline edge on dark, where a shadow would not show.
          child: DecoratedBox(
            // The dark edge is drawn over the bar's own fill; the light
            // shadow, under it.
            position: isDark
                ? DecorationPosition.foreground
                : DecorationPosition.background,
            decoration: BoxDecoration(
              borderRadius: AppShape.tag,
              border: isDark ? Border.all(color: tokens.hairline) : null,
              boxShadow: isDark
                  ? const <BoxShadow>[]
                  : <BoxShadow>[
                      BoxShadow(
                        color: tokens.shadow.withValues(alpha: 0.10),
                        blurRadius: 24,
                        offset: const Offset(0, 8),
                      ),
                    ],
            ),
            child: ClipRRect(
              borderRadius: AppShape.tag,
              child: NavigationBar(
                selectedIndex: _index,
                onDestinationSelected: _select,
                // Outlined when resting, filled when selected — the same
                // convention in all three slots, so selection reads from the icon
                // as well as from the indicator.
                destinations: <NavigationDestination>[
                  NavigationDestination(
                    icon: const Icon(Icons.home_outlined),
                    selectedIcon: const Icon(Icons.home_rounded),
                    label: strings.navHome,
                  ),
                  NavigationDestination(
                    icon: const Icon(Icons.history_outlined),
                    selectedIcon: const Icon(Icons.history_rounded),
                    label: strings.navHistory,
                  ),
                  NavigationDestination(
                    icon: const Icon(Icons.settings_outlined),
                    selectedIcon: const Icon(Icons.settings_rounded),
                    label: strings.navSettings,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
