import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fetchy/app/theme/app_theme.dart';
import 'package:fetchy/core/localization/localization_config.dart';
import 'package:fetchy/core/platform/platform_channels.dart';
import 'package:fetchy/features/sessions/presentation/pages/connected_accounts_page.dart';

const String _link = 'https://www.youtube.com/watch?v=test';

/// Testing a connected session: the panel that replaced the screen-blocking
/// spinner.
void main() {
  late Completer<Object?> extraction;
  late List<String> cancelled;
  late List<Object?> recorded;

  Future<void> openTest(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    extraction = Completer<Object?>();
    cancelled = <String>[];
    recorded = <Object?>[];

    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      PlatformChannels.sessionsChannel,
      (MethodCall call) async {
        switch (call.method) {
          case PlatformChannels.sessionsListSessions:
            return <Object?>[
              <Object?, Object?>{'platform': 'youtube', 'status': 'SESSION_IMPORTED'},
            ];
          case PlatformChannels.sessionsListCustomCookieSites:
            return <Object?>[];
          case PlatformChannels.sessionsGetStoreHealth:
            return 'ok';
          case PlatformChannels.sessionsGetCapabilities:
            return <Object?, Object?>{};
          case 'recordValidationResult':
            recorded.add(call.arguments);
            return <Object?, Object?>{
              'platform': 'youtube',
              'status': (call.arguments as Map<Object?, Object?>)['status'],
            };
        }
        return null;
      },
    );
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      PlatformChannels.engineChannel,
      (MethodCall call) async {
        switch (call.method) {
          case 'extractMedia':
            return extraction.future;
          case 'cancelExtraction':
            cancelled.add((call.arguments as Map<Object?, Object?>)['url']! as String);
            return null;
        }
        return null;
      },
    );

    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light,
      locale: const Locale('en'),
      supportedLocales: LocalizationConfig.supportedLocales,
      localizationsDelegates: LocalizationConfig.delegates,
      home: const ConnectedAccountsPage(),
    ));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('YouTube'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Test connection'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), _link);
    await tester.tap(find.text('Test'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('it shows what is happening and for how long, never blocking silently', (
    WidgetTester tester,
  ) async {
    await openTest(tester);

    expect(find.text('Testing YouTube'), findsOneWidget);
    expect(find.text('Opening the link with your YouTube session…'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);

    await tester.pump(const Duration(seconds: 3));
    expect(find.text('3 s'), findsOneWidget, reason: 'the elapsed time counts up');
    expect(find.textContaining('Some sites take a while'), findsNothing);

    await tester.pump(const Duration(seconds: 8));
    expect(find.textContaining('Some sites take a while'), findsOneWidget);

    // Let it finish so nothing is left running.
    extraction.complete(<Object?, Object?>{'sourceUrl': _link, 'title': 'A clip'});
    await tester.pumpAndSettle();
  });

  testWidgets('cancel stops the extraction and records nothing', (WidgetTester tester) async {
    await openTest(tester);

    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(cancelled, <String>[_link], reason: 'the engine is told to stop, not just ignored');
    expect(find.text('Testing YouTube'), findsNothing);
    expect(find.text('Test cancelled.'), findsOneWidget);

    // The stopped extraction answers with a cancellation; nothing follows.
    extraction.completeError(PlatformException(code: 'extraction_canceled', message: 'Cancelled.'));
    await tester.pumpAndSettle();
    expect(recorded, isEmpty, reason: 'a cancelled test says nothing about the session');
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('swiping the panel away cancels too', (WidgetTester tester) async {
    await openTest(tester);

    await tester.tapAt(const Offset(20, 20)); // the dimmed area above the panel
    await tester.pumpAndSettle();

    expect(cancelled, <String>[_link]);
    extraction.completeError(PlatformException(code: 'extraction_canceled', message: 'Cancelled.'));
    await tester.pumpAndSettle();
    expect(recorded, isEmpty);
  });

  testWidgets('the result appears in the same panel', (WidgetTester tester) async {
    await openTest(tester);

    extraction.complete(<Object?, Object?>{'sourceUrl': _link, 'title': 'A clip'});
    await tester.pumpAndSettle();

    expect(find.text('Session works for this test.'), findsOneWidget);
    expect(find.byIcon(Icons.check_circle_rounded), findsOneWidget);
    expect(find.text('Cancel'), findsNothing);
    expect(recorded, hasLength(1));

    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(find.text('Session works for this test.'), findsNothing);
    expect(cancelled, isEmpty, reason: 'a finished test is never cancelled on close');
  });
}
