import 'dart:async';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';

import '../core/diagnostics/fetch_timing.dart';
import '../core/localization/localization_config.dart';
import '../features/downloader/download_job_store.dart';
import '../features/share/presentation/share_panel_page.dart';
import '../core/settings/locale_controller.dart';
import '../core/settings/theme_controller.dart';
import 'routes.dart';
import 'startup_gate.dart';
import 'theme/app_theme.dart';

class FetchyApp extends StatefulWidget {
  const FetchyApp({
    super.key,
    required this.themeController,
    required this.localeController,
  });

  final ThemeController themeController;
  final LocaleController localeController;

  @override
  State<FetchyApp> createState() => _FetchyAppState();
}

class _FetchyAppState extends State<FetchyApp> {
  @override
  void initState() {
    super.initState();

    // The single, app-wide download subscription — started here rather than
    // in StartupGate because it has to run in *every* Flutter engine.
    //
    // ShareActivity runs its own engine and enters Dart straight at the share
    // route, which never builds StartupGate. While the store was started
    // there, a download begun from the share panel had no subscriber in its
    // own isolate at all: if the main app happened to be running it picked the
    // events up, and if it was not, the completion was heard by nobody and
    // History was never written. Starting it at the root makes both entry
    // points behave identically.
    //
    // Deferred until the first frame is on screen. Starting it re-reads
    // SharedPreferences over a platform channel, decodes the persisted jobs
    // and asks native which downloads are live — none of which the first
    // frame needs, all of which competed with it on a cold share. Nothing is
    // lost by waiting: a download can only be started from a frame the user
    // has already seen.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      LaunchTiming.instance.checkpoint('FIRST_FRAME_BUILT');
      unawaited(DownloadJobStore.instance.start());
      // For a theme picked before the splash could follow it.
      unawaited(widget.themeController.syncLaunchTheme());
    });
  }

  ThemeController get themeController => widget.themeController;
  LocaleController get localeController => widget.localeController;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge(<Listenable>[themeController, localeController]),
      builder: (BuildContext context, _) {
        return MaterialApp(
          title: 'Fetchy',
          debugShowCheckedModeBanner: false,
          theme: AppTheme.light,
          darkTheme: AppTheme.dark,
          themeMode: themeController.flutterThemeMode,
          // Always the user's pick, or the device language until there is
          // one; the callback below only matters if that is unsupported.
          locale: localeController.locale,
          supportedLocales: LocalizationConfig.supportedLocales,
          localizationsDelegates: LocalizationConfig.delegates,
          localeResolutionCallback: LocalizationConfig.resolveLocale,
          // The theme is built before the locale is known, so the
          // locale-sensitive part of it (Latin tracking, which harms
          // Arabic's connected letterforms) is applied here, where the
          // resolved locale finally is known — whether it came from the
          // user's pick or from the device.
          builder: (BuildContext context, Widget? child) {
            if (child == null) return const SizedBox.shrink();
            return Theme(
              data: AppTheme.forLocale(
                Theme.of(context),
                Localizations.localeOf(context),
              ),
              child: child,
            );
          },
          // Which of the two entry points this engine was launched for.
          // ShareActivity sets it to AppRoutes.sharePanel, so a share never
          // builds StartupGate or the app shell; MainActivity leaves it at
          // "/" and behaves exactly as before.
          initialRoute: PlatformDispatcher.instance.defaultRouteName,
          onGenerateInitialRoutes: (String initial) {
            return <Route<dynamic>>[
              MaterialPageRoute<void>(
                settings: RouteSettings(name: initial),
                builder: initial == AppRoutes.sharePanel
                    ? (BuildContext context) => const SharePanelPage()
                    : (BuildContext context) => StartupGate(
                        themeController: themeController,
                        localeController: localeController,
                      ),
              ),
            ];
          },
          routes: <String, WidgetBuilder>{
            AppRoutes.root: (BuildContext context) => StartupGate(
              themeController: themeController,
              localeController: localeController,
            ),
            AppRoutes.sharePanel: (BuildContext context) =>
                const SharePanelPage(),
          },
        );
      },
    );
  }
}
