import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fetchy/core/engine/downloader_engine.dart';
import 'package:fetchy/core/settings/app_settings_service.dart';
import 'package:fetchy/features/downloader/extraction_error_mapper.dart';
import 'package:fetchy/features/history/history_entry.dart';
import 'package:fetchy/features/history/history_service.dart';

HistoryEntry _entry(String id) => HistoryEntry(
  id: id,
  title: 'A clip',
  sourceUrl: 'https://example.com/v/$id',
  downloadedAt: DateTime(2026, 10, 14),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Save download history', () {
    final HistoryService history = HistoryService.instance;

    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await history.resetForTesting();
    });

    test('a completed download is recorded by default', () async {
      await history.add(_entry('a'));
      expect(history.entries.value.map((HistoryEntry e) => e.id), <String>['a']);
    });

    /// The reported bug: switching it off changed nothing.
    test('nothing is recorded while it is off', () async {
      await AppSettingsService.instance.saveHistoryEnabled(false);

      await history.add(_entry('a'));

      expect(history.entries.value, isEmpty);
      await history.reload();
      expect(history.entries.value, isEmpty, reason: 'nothing was written to storage either');
    });

    test('switching it back on records again, and keeps what was there', () async {
      await history.add(_entry('a'));
      await AppSettingsService.instance.saveHistoryEnabled(false);
      await history.add(_entry('b'));
      await AppSettingsService.instance.saveHistoryEnabled(true);
      await history.add(_entry('c'));

      expect(history.entries.value.map((HistoryEntry e) => e.id), <String>['c', 'a']);
    });
  });

  group('channel and playlist links', () {
    const String native =
        'FETCHY_COLLECTION_LINK: this link opens a channel, profile or playlist, '
        'not a single post.';

    test('are told apart from unsupported links', () {
      final MappedExtractionError mapped = ExtractionErrorMapper.map(
        native,
        platform: 'YouTube',
      );
      expect(mapped.kind, ExtractionFailureKind.collectionLink);
      expect(mapped.suggestedAction, SuggestedAction.none);
    });

    test('the native code is not treated as a crash', () {
      expect(mapEngineErrorCode('collection_link'), EngineErrorCode.unsupportedUrl);
    });
  });

  group('a fetch that takes too long', () {
    const String native =
        'FETCHY_EXTRACTION_TIMEOUT: getting the media info took longer than 90 '
        'seconds, so it was stopped.';

    test('is reported as timed out, with a retry', () {
      final MappedExtractionError mapped = ExtractionErrorMapper.map(native);
      expect(mapped.kind, ExtractionFailureKind.timedOut);
      expect(mapped.suggestedAction, SuggestedAction.retry);
    });

    test('a network timeout from yt-dlp itself is still a network error', () {
      final MappedExtractionError mapped = ExtractionErrorMapper.map(
        'ERROR: Unable to download webpage: The read operation timed out',
      );
      expect(mapped.kind, ExtractionFailureKind.networkError);
    });

    test('the native code is known', () {
      expect(mapEngineErrorCode('extraction_timed_out'), EngineErrorCode.extractionFailed);
    });
  });
}
