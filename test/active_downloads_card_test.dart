import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fetchy/app/widgets/fetchy_buttons.dart';
import 'package:fetchy/features/downloader/download_job.dart';
import 'package:fetchy/features/downloader/download_job_store.dart';
import 'package:fetchy/features/downloader/presentation/active_downloads_section.dart';
import 'package:fetchy/l10n/generated/app_localizations.dart';

/// What the card actually says.
///
/// These are the states the user reads while a download is going, and the
/// wording is the whole point of them: a download that is downloading must not
/// claim to be starting, and a paused one must say Paused and keep the
/// progress it reached.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late DownloadJobStore store;

  DownloadJob job({
    DownloadJobState state = DownloadJobState.downloading,
    double? progress,
    int? totalBytes,
    int? speed,
  }) {
    final DownloadJob j = DownloadJob(
      id: 'dl_1',
      sourceUrl: 'https://youtu.be/abc',
      title: 'A clip',
      mediaType: 'video',
      qualityLabel: '1080p',
      protocol: 'https',
      request: const DownloadResumeRequest(
        url: 'https://youtu.be/abc',
        formatId: '137+bestaudio/best',
      ),
    );
    j.state = state;
    j.progress = progress;
    j.totalBytes = totalBytes;
    j.speedBytesPerSecond = speed;
    return j;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    store = DownloadJobStore.instance;
    await store.resetForTesting();
  });

  tearDown(() async => store.resetForTesting());

  Future<void> pumpCard(WidgetTester tester, DownloadJob j) async {
    // Registering persists, which is real asynchronous work; inside
    // testWidgets it has to run outside the fake clock or it never completes.
    await tester.runAsync(() => store.register(j));
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const <LocalizationsDelegate<Object>>[
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
        ],
        home: Scaffold(
          body: SingleChildScrollView(
            child: ActiveDownloadsSection(onStartOver: (DownloadJob _) {}),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('a download with no progress yet still says Downloading', (
    WidgetTester tester,
  ) async {
    await pumpCard(tester, job());

    // It is downloading. Saying so without numbers is honest; claiming it is
    // still starting is what this replaced.
    expect(find.textContaining('Downloading'), findsWidgets);
    expect(find.textContaining('Starting download'), findsNothing);
  });

  testWidgets('a downloading job shows percent, bytes and speed', (
    WidgetTester tester,
  ) async {
    await pumpCard(
      tester,
      job(progress: 0.47, totalBytes: 260 * 1024 * 1024, speed: 2 * 1024 * 1024),
    );

    expect(find.textContaining('Downloading'), findsWidgets);
    expect(find.textContaining('47%'), findsWidgets);
    expect(find.textContaining('/s'), findsWidgets);
    expect(find.textContaining('Starting download'), findsNothing);
  });

  testWidgets('a paused job says Paused, keeps its progress, and offers '
      'Continue and Cancel', (WidgetTester tester) async {
    await pumpCard(
      tester,
      job(
        state: DownloadJobState.paused,
        progress: 0.47,
        totalBytes: 260 * 1024 * 1024,
      ),
    );

    expect(find.textContaining('Paused'), findsWidgets);
    expect(find.textContaining('47%'), findsWidgets);
    expect(find.text('Continue'), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);
    // The same Continue glyph the primary action uses, from one definition.
    expect(find.byIcon(DownloadActionIcons.resume), findsOneWidget);

    // Not an error, and not a job to start over or dismiss: those belong to a
    // download that stopped without being asked to.
    expect(find.text('Start over'), findsNothing);
    expect(find.textContaining('Starting download'), findsNothing);
  });

  testWidgets('a paused job with no progress still says Paused', (
    WidgetTester tester,
  ) async {
    await pumpCard(tester, job(state: DownloadJobState.paused));

    expect(find.textContaining('Paused'), findsWidgets);
    // No invented 0%.
    expect(find.textContaining('0%'), findsNothing);
    expect(find.text('Continue'), findsOneWidget);
  });

  testWidgets('a resuming job reads as resuming, not as starting', (
    WidgetTester tester,
  ) async {
    await pumpCard(
      tester,
      job(state: DownloadJobState.resuming, progress: 0.47),
    );

    expect(find.textContaining('Starting download'), findsNothing);
    expect(find.text('Cancel'), findsOneWidget);
  });

  testWidgets('an interrupted job is offered Continue, not Paused', (
    WidgetTester tester,
  ) async {
    await pumpCard(
      tester,
      job(state: DownloadJobState.interrupted, progress: 0.47),
    );

    expect(find.textContaining('Paused'), findsNothing);
    expect(find.text('Continue'), findsOneWidget);
    expect(find.textContaining('Starting download'), findsNothing);
  });
}
