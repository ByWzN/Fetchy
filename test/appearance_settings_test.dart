import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fetchy/app/theme/app_theme.dart';
import 'package:fetchy/core/settings/app_settings_service.dart';
import 'package:fetchy/core/settings/locale_controller.dart';
import 'package:fetchy/core/settings/theme_controller.dart';

const String _themeKey = 'fetchy.settings.themeMode';
const String _languageKey = 'fetchy.settings.languageMode';

/// Theme and language are two-way choices with no "System" option; until
/// the user picks, the device decides.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    final TestPlatformDispatcher dispatcher =
        TestWidgetsFlutterBinding.instance.platformDispatcher;
    dispatcher.clearPlatformBrightnessTestValue();
    dispatcher.clearLocaleTestValue();
  });

  group('theme', () {
    test('there is no system choice', () {
      expect(AppThemeMode.values, <AppThemeMode>[AppThemeMode.light, AppThemeMode.dark]);
    });

    test('a saved pick is used', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{_themeKey: 'dark'});
      final ThemeController controller = ThemeController();
      await controller.load();
      expect(controller.mode, AppThemeMode.dark);
      expect(controller.flutterThemeMode, ThemeMode.dark);
    });

    test('with no pick, or an old "system" pick, the device decides', () async {
      TestWidgetsFlutterBinding.instance.platformDispatcher
          .platformBrightnessTestValue = Brightness.dark;
      for (final Map<String, Object> saved in <Map<String, Object>>[
        <String, Object>{},
        <String, Object>{_themeKey: 'system'},
      ]) {
        SharedPreferences.setMockInitialValues(saved);
        final ThemeController controller = ThemeController();
        await controller.load();
        expect(controller.mode, AppThemeMode.dark, reason: '$saved');
      }

      TestWidgetsFlutterBinding.instance.platformDispatcher
          .platformBrightnessTestValue = Brightness.light;
      SharedPreferences.setMockInitialValues(<String, Object>{_themeKey: 'system'});
      final ThemeController controller = ThemeController();
      await controller.load();
      expect(controller.mode, AppThemeMode.light);
    });

    test('the device default is not saved as a pick', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await ThemeController().load();
      expect(await AppSettingsService.instance.loadThemeMode(), isNull);
    });

    test('a pick is saved', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{_themeKey: 'light'});
      final ThemeController controller = ThemeController();
      await controller.load();
      await controller.setMode(AppThemeMode.dark);
      expect(await AppSettingsService.instance.loadThemeMode(), AppThemeMode.dark);
    });
  });

  group('language', () {
    test('there is no system choice', () {
      expect(
        AppLanguageMode.values,
        <AppLanguageMode>[AppLanguageMode.english, AppLanguageMode.arabic],
      );
    });

    test('a saved pick is used', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{_languageKey: 'arabic'});
      final LocaleController controller = LocaleController();
      await controller.load();
      expect(controller.locale, const Locale('ar'));
    });

    test('with no pick, or an old "system" pick, the device language decides', () async {
      final TestPlatformDispatcher dispatcher =
          TestWidgetsFlutterBinding.instance.platformDispatcher;

      dispatcher.localeTestValue = const Locale('ar', 'SA');
      for (final Map<String, Object> saved in <Map<String, Object>>[
        <String, Object>{},
        <String, Object>{_languageKey: 'system'},
      ]) {
        SharedPreferences.setMockInitialValues(saved);
        final LocaleController controller = LocaleController();
        await controller.load();
        expect(controller.mode, AppLanguageMode.arabic, reason: '$saved');
      }

      // Anything Fetchy does not translate falls back to English.
      dispatcher.localeTestValue = const Locale('fr', 'FR');
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final LocaleController controller = LocaleController();
      await controller.load();
      expect(controller.mode, AppLanguageMode.english);
    });
  });

  /// Light and dark used to use different blues — a sky blue on dark and a
  /// royal blue on light that read as purple. The accent must be the same
  /// colour family in both.
  test('light and dark share one accent hue', () {
    double hue(Color c) => HSVColor.fromColor(c).hue;
    final ColorScheme light = AppTheme.light.colorScheme;
    final ColorScheme dark = AppTheme.dark.colorScheme;

    for (final (String role, Color a, Color b) in <(String, Color, Color)>[
      ('primary', light.primary, dark.primary),
      ('primaryContainer', light.primaryContainer, dark.primaryContainer),
      ('onPrimaryContainer', light.onPrimaryContainer, dark.onPrimaryContainer),
    ]) {
      expect((hue(a) - hue(b)).abs(), lessThan(12), reason: role);
    }
    // And nowhere near violet.
    expect(hue(light.primary), lessThan(215));
  });
}
