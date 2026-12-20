import 'package:flutter/material.dart';

import '../localization/localization_config.dart';
import 'app_settings_service.dart';

/// App-wide language. There is no "follow the system" choice: until the
/// user picks English or Arabic, the app starts in the device language
/// (resolved by `LocalizationConfig.resolveLocale`, so any Arabic locale
/// gives Arabic and anything else English). A pick is persisted the same
/// way [ThemeController] persists the theme.
class LocaleController extends ChangeNotifier {
  LocaleController({AppSettingsService? settings})
    : _settings = settings ?? AppSettingsService.instance;

  final AppSettingsService _settings;

  AppLanguageMode _mode = deviceMode();
  AppLanguageMode get mode => _mode;

  Locale get locale {
    switch (_mode) {
      case AppLanguageMode.english:
        return LocalizationConfig.english;
      case AppLanguageMode.arabic:
        return LocalizationConfig.arabic;
    }
  }

  /// The language the device is using right now, as one Fetchy supports.
  static AppLanguageMode deviceMode() {
    final Locale resolved = LocalizationConfig.resolveLocale(
      WidgetsBinding.instance.platformDispatcher.locale,
      LocalizationConfig.supportedLocales,
    );
    return resolved == LocalizationConfig.arabic
        ? AppLanguageMode.arabic
        : AppLanguageMode.english;
  }

  Future<void> load() async {
    _mode = await _settings.loadLanguageMode() ?? deviceMode();
    notifyListeners();
  }

  Future<void> setMode(AppLanguageMode mode) async {
    if (mode == _mode) return;
    _mode = mode;
    notifyListeners();
    await _settings.saveLanguageMode(mode);
  }
}
