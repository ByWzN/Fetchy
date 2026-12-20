import 'dart:ui' show ErrorCallback, PlatformDispatcher;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'app/app.dart';
import 'core/diagnostics/app_log.dart';
import 'core/diagnostics/fetch_timing.dart';
import 'core/settings/locale_controller.dart';
import 'core/settings/theme_controller.dart';

Future<void> main() async {
  LaunchTiming.instance.checkpoint('DART_MAIN_STARTED');
  WidgetsFlutterBinding.ensureInitialized();
  _logUncaughtErrors();

  final ThemeController themeController = ThemeController();
  final LocaleController localeController = LocaleController();
  // The only thing awaited before the first frame. Kept deliberately: without
  // it the first frame would render in the wrong theme and language and then
  // flip, which is worse than the few milliseconds this costs.
  await Future.wait(<Future<void>>[themeController.load(), localeController.load()]);
  LaunchTiming.instance.checkpoint('SETTINGS_LOADED');

  runApp(
    FetchyApp(themeController: themeController, localeController: localeController),
  );
}

/// Records errors nothing else caught in the app log, and then lets them
/// carry on exactly as before: Flutter's own reporting still runs.
void _logUncaughtErrors() {
  final FlutterExceptionHandler? previous = FlutterError.onError;
  FlutterError.onError = (FlutterErrorDetails details) {
    AppLog.instance.error(
      LogSource.app,
      'Unexpected error: ${details.exceptionAsString().split('\n').first}',
      details: details.stack?.toString(),
    );
    (previous ?? FlutterError.presentError)(details);
  };

  final ErrorCallback? previousPlatform = PlatformDispatcher.instance.onError;
  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    AppLog.instance.error(
      LogSource.app,
      'Unexpected error: ${error.toString().split('\n').first}',
      details: stack.toString(),
    );
    return previousPlatform?.call(error, stack) ?? false;
  };
}
