import 'package:shared_preferences/shared_preferences.dart';

/// User-selectable theme, persisted locally.
///
/// Deliberately two choices, not three. Until the user picks one, the
/// device's theme decides — see [ThemeController].
enum AppThemeMode { light, dark }

/// User-selectable language, persisted locally. Until the user picks one,
/// the device language decides — see [LocaleController] and
/// `LocalizationConfig.resolveLocale`.
enum AppLanguageMode { english, arabic }

/// Small local key-value persistence for app-wide preferences (appearance,
/// Quick Fetch, history toggle). Backed by [SharedPreferences] — no
/// database, no server. Download Location has its own service —
/// [StorageSettingsService] — since it also owns native folder-picking
/// calls, not just key-value storage.
class AppSettingsService {
  AppSettingsService._();

  static final AppSettingsService instance = AppSettingsService._();

  static const String _themeModeKey = 'fetchy.settings.themeMode';
  static const String _languageModeKey = 'fetchy.settings.languageMode';
  static const String _quickFetchKey = 'fetchy.settings.quickFetchEnabled';
  static const String _historyEnabledKey = 'fetchy.settings.historyEnabled';
  static const String _clipboardDetectionKey =
      'fetchy.settings.clipboardDetectionEnabled';
  static const String _sessionWarningAckKey =
      'fetchy.settings.sessionWarningAcknowledged';
  static const String _conversionNoticeDismissedKey =
      'fetchy.settings.conversionNoticeDismissed';

  /// The user's pick, or null if they have not made one. A value saved by
  /// an older version as "system" counts as no pick.
  Future<AppThemeMode?> loadThemeMode() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String? raw = prefs.getString(_themeModeKey);
    return _themeModeFrom(raw);
  }

  Future<void> saveThemeMode(AppThemeMode mode) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString(_themeModeKey, mode.name);
  }

  /// The user's pick, or null if they have not made one, as for
  /// [loadThemeMode].
  Future<AppLanguageMode?> loadLanguageMode() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String? raw = prefs.getString(_languageModeKey);
    return _languageModeFrom(raw);
  }

  Future<void> saveLanguageMode(AppLanguageMode mode) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString(_languageModeKey, mode.name);
  }

  Future<bool> loadQuickFetchEnabled() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_quickFetchKey) ?? false;
  }

  Future<void> saveQuickFetchEnabled(bool enabled) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_quickFetchKey, enabled);
  }

  /// Whether Home fills the link field from a link copied before Fetchy was
  /// opened. On by default.
  Future<bool> loadClipboardDetectionEnabled() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_clipboardDetectionKey) ?? true;
  }

  Future<void> saveClipboardDetectionEnabled(bool enabled) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_clipboardDetectionKey, enabled);
  }

  Future<bool> loadHistoryEnabled() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_historyEnabledKey) ?? true;
  }

  Future<void> saveHistoryEnabled(bool enabled) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_historyEnabledKey, enabled);
  }

  /// Whether the user has already seen and accepted the Connected
  /// Accounts/Sessions warning at least once. The warning is shown again
  /// once here, not on every import, but is never skipped the first time.
  Future<bool> loadSessionWarningAcknowledged() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_sessionWarningAckKey) ?? false;
  }

  Future<void> saveSessionWarningAcknowledged(bool acknowledged) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_sessionWarningAckKey, acknowledged);
  }

  /// Whether the user ticked "Don't show this again" on the note that an
  /// audio conversion (MP3) takes longer. Until then it shows each time MP3
  /// is picked.
  Future<bool> loadConversionNoticeDismissed() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_conversionNoticeDismissedKey) ?? false;
  }

  Future<void> saveConversionNoticeDismissed(bool dismissed) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_conversionNoticeDismissedKey, dismissed);
  }

  static AppThemeMode? _themeModeFrom(String? raw) {
    switch (raw) {
      case 'light':
        return AppThemeMode.light;
      case 'dark':
        return AppThemeMode.dark;
      default:
        return null;
    }
  }

  static AppLanguageMode? _languageModeFrom(String? raw) {
    switch (raw) {
      case 'english':
        return AppLanguageMode.english;
      case 'arabic':
        return AppLanguageMode.arabic;
      default:
        return null;
    }
  }
}
