import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fetchy/app/theme/app_theme.dart';
import 'package:fetchy/core/localization/localization_config.dart';
import 'package:fetchy/core/platform/platform_channels.dart';
import 'package:fetchy/features/sessions/presentation/pages/connected_accounts_page.dart';
import 'package:fetchy/features/sessions/session_service.dart';
import 'package:fetchy/l10n/generated/app_localizations_en.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('why an import was rejected', () {
    final AppLocalizationsEn strings = AppLocalizationsEn();

    String message(Object? details) => invalidCookiesMessage(
      PlatformException(code: 'invalid_cookie_file', details: details),
      strings,
      site: 'example.com',
      fallback: 'fallback',
    );

    test('text with no cookie lines says what the format is', () {
      expect(
        message(<String, Object?>{'reason': 'not_cookies'}),
        strings.sessionsCookiesNotCookieText,
      );
      expect(strings.sessionsCookiesNotCookieText, contains('7 fields'));
    });

    test('cookies for another site name the site', () {
      final String text = message(<String, Object?>{'reason': 'no_matching_cookies'});
      expect(text, strings.sessionsCookiesNoneForSite('example.com'));
      expect(text, contains('example.com'));
    });

    test('anything else keeps the general message', () {
      expect(message(null), 'fallback');
      expect(message(<String, Object?>{'reason': 'something_new'}), 'fallback');
    });
  });

  /// The reported bug: the paste dialog overflowed at the bottom once the
  /// keyboard was up.
  testWidgets('the paste dialog fits with the keyboard open on a small phone', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'fetchy.settings.sessionWarningAcknowledged': true,
    });
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      PlatformChannels.sessionsChannel,
      (MethodCall call) async => switch (call.method) {
        PlatformChannels.sessionsListSessions => <Object?>[],
        PlatformChannels.sessionsListCustomCookieSites => <Object?>[],
        PlatformChannels.sessionsGetStoreHealth => 'ok',
        _ => null,
      },
    );

    // A compact phone.
    tester.view.devicePixelRatio = 2.75;
    tester.view.physicalSize = const Size(360 * 2.75, 640 * 2.75);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light,
      locale: const Locale('en'),
      supportedLocales: LocalizationConfig.supportedLocales,
      localizationsDelegates: LocalizationConfig.delegates,
      home: const ConnectedAccountsPage(),
    ));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pumpAndSettle();

    final Finder addRow = find.text('Add cookies for other sites');
    // The page's list builds rows as they scroll into view.
    await tester.dragUntilVisible(addRow, find.byType(ListView).first, const Offset(0, -200));
    await tester.pumpAndSettle();
    await tester.tap(addRow);
    // The tap first reads a saved setting, which completes asynchronously.
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'example.com');
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Paste cookies'));
    // The paste field takes focus as the dialog opens, and the keyboard
    // takes a keyboard's worth of height from the bottom.
    tester.view.viewInsets = const FakeViewPadding(bottom: 300 * 2.75);
    await tester.pumpAndSettle();

    // Any overflow would already have failed the test as a reported error.
    expect(tester.takeException(), isNull);
    expect(find.byType(TextField), findsOneWidget);
    // Everything stays reachable: the dialog scrolls instead of clipping.
    await tester.ensureVisible(find.text('Import'));
    await tester.pumpAndSettle();
    expect(find.text('Import').hitTestable(), findsOneWidget);
  });
}
