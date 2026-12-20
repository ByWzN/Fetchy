import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../platform/platform_channels.dart';

import 'app_settings_service.dart';

/// App-wide theme state. Loads the persisted [AppThemeMode] on startup and
/// notifies [FetchyApp] whenever the user changes it from Settings.
///
/// There is no "follow the system" choice. Until the user picks Light or
/// Dark, the app starts in whichever the device is using, so a first launch
/// still looks the way the phone does.
class ThemeController extends ChangeNotifier {
  ThemeController({AppSettingsService? settings})
    : _settings = settings ?? AppSettingsService.instance;

  final AppSettingsService _settings;

  AppThemeMode _mode = deviceMode();
  AppThemeMode get mode => _mode;

  /// Whether the user has picked a theme, rather than Fetchy following the
  /// device's.
  bool _picked = false;

  ThemeMode get flutterThemeMode {
    switch (_mode) {
      case AppThemeMode.light:
        return ThemeMode.light;
      case AppThemeMode.dark:
        return ThemeMode.dark;
    }
  }

  /// The theme the device is using right now.
  static AppThemeMode deviceMode() =>
      WidgetsBinding.instance.platformDispatcher.platformBrightness ==
          Brightness.dark
      ? AppThemeMode.dark
      : AppThemeMode.light;

  Future<void> load() async {
    final AppThemeMode? saved = await _settings.loadThemeMode();
    _picked = saved != null;
    _mode = saved ?? deviceMode();
    notifyListeners();
  }

  /// Tells Android which splash to open the next launch on, so it matches
  /// the theme picked here rather than the phone's (Android 13+; a no-op
  /// before). Only once a theme has been picked: until then the system
  /// splash already follows the same device setting Fetchy does.
  ///
  /// Never awaited on the way to the first frame.
  Future<void> syncLaunchTheme() async {
    if (!_picked) return;
    try {
      await PlatformChannels.launchChannel.invokeMethod<void>(
        PlatformChannels.setLaunchTheme,
        <String, Object?>{'theme': _mode.name},
      );
    } on MissingPluginException {
      // Tests, and any host without the launch channel.
    } on PlatformException {
      // A splash that keeps following the system is not worth failing over.
    }
  }

  Future<void> setMode(AppThemeMode mode) async {
    if (mode == _mode) return;
    _mode = mode;
    _picked = true;
    notifyListeners();
    await _settings.saveThemeMode(mode);
    await syncLaunchTheme();
  }
}
