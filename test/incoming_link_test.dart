import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fetchy/core/localization/localization_config.dart';
import 'package:fetchy/core/platform/platform_channels.dart';
import 'package:fetchy/features/media/presentation/pages/media_preview_page.dart';
import 'package:fetchy/features/share/clipboard_link_service.dart';
import 'package:fetchy/features/share/presentation/share_panel_page.dart';
import 'package:fetchy/features/share/incoming_url.dart';
import 'package:fetchy/features/media/format_parser.dart';
import 'package:fetchy/features/media/format_selector.dart';
import 'package:fetchy/features/media/media_info.dart';
import 'package:fetchy/features/media/media_selection_catalog.dart';
import 'package:fetchy/features/media/presentation/media_preview.dart';

/// Drives the platform clipboard the way Android would.
void mockClipboard(String? text) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(SystemChannels.platform, (
        MethodCall call,
      ) async {
        if (call.method == 'Clipboard.getData') {
          return text == null ? null : <String, Object?>{'text': text};
        }
        return null;
      });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    ClipboardLinkService.instance.resetForTesting();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  group('URL extraction from incoming text', () {
    test('1. a clean URL is taken as-is', () {
      expect(
        IncomingUrl.firstIn('https://www.youtube.com/watch?v=dQw4w9WgXcQ'),
        'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
      );
    });

    test('2. a URL is lifted out of surrounding prose', () {
      expect(
        IncomingUrl.firstIn('Check this out:\nhttps://youtu.be/abc123 enjoy!'),
        'https://youtu.be/abc123',
      );
      // Trailing sentence punctuation is not part of the link.
      expect(
        IncomingUrl.firstIn('Watch this https://www.tiktok.com/@a/video/1.'),
        'https://www.tiktok.com/@a/video/1',
      );
      // ...but brackets that the URL itself opened are.
      expect(
        IncomingUrl.firstIn('see https://ex.com/a_(b)_c please'),
        'https://ex.com/a_(b)_c',
      );
      // A URL wrapped in parentheses keeps neither of them.
      expect(
        IncomingUrl.firstIn('(https://ex.com/watch)'),
        'https://ex.com/watch',
      );
    });

    test('3. text with no URL yields nothing', () {
      expect(IncomingUrl.firstIn('just some copied words'), isNull);
      expect(IncomingUrl.firstIn(''), isNull);
      expect(IncomingUrl.firstIn('   '), isNull);
      expect(IncomingUrl.firstIn(null), isNull);
    });

    test('4. several URLs resolve to the first valid one', () {
      expect(
        IncomingUrl.firstIn(
          'first https://youtu.be/one then https://youtu.be/two',
        ),
        'https://youtu.be/one',
      );
      // A malformed leading URL is skipped rather than returned.
      expect(
        IncomingUrl.firstIn('https://localhost/x then https://youtu.be/real'),
        'https://youtu.be/real',
      );
    });

    test('5. non-web schemes are never produced', () {
      for (final String hostile in <String>[
        'javascript:alert(1)',
        'file:///etc/passwd',
        'content://com.android.providers/1',
        'intent://scan/#Intent;scheme=zxing;end',
        'data:text/html,<script>alert(1)</script>',
        'ftp://example.com/x',
        'market://details?id=x',
        '/data/local/tmp/evil.apk',
      ]) {
        expect(
          IncomingUrl.firstIn(hostile),
          isNull,
          reason: 'must reject: $hostile',
        );
      }
    });

    test('a scheme-prefixed decoy still yields the real https URL', () {
      // The hostile prefix is not a web URL; the https one that follows is.
      expect(
        IncomingUrl.firstIn('javascript:void(0) https://youtu.be/ok'),
        'https://youtu.be/ok',
      );
    });

    test('malformed and oversized input is rejected safely', () {
      expect(IncomingUrl.isWebUrl('https://'), isFalse);
      expect(IncomingUrl.isWebUrl('http://nodot'), isFalse);
      expect(IncomingUrl.isWebUrl('https://.com'), isFalse);
      expect(IncomingUrl.isWebUrl('https://ex.com.'), isFalse);
      expect(IncomingUrl.isWebUrl('https://x.com/${'a' * 4000}'), isFalse);
      expect(IncomingUrl.isWebUrl(null), isFalse);
    });
  });

  group('Clipboard auto-open gate', () {
    test('opens only for platforms Fetchy actually supports', () {
      expect(
        IncomingUrl.isAutoOpenCandidate('https://youtu.be/abc'),
        isTrue,
      );
      expect(
        IncomingUrl.isAutoOpenCandidate('https://www.tiktok.com/@a/video/1'),
        isTrue,
      );
      expect(
        IncomingUrl.isAutoOpenCandidate('https://snapchat.com/t/ABC'),
        isTrue,
      );
      // A perfectly valid web URL that is not a supported media platform must
      // not hijack the app just because it sits in the clipboard.
      expect(
        IncomingUrl.isAutoOpenCandidate('https://news.example.com/article'),
        isFalse,
      );
    });
  });

  group('Clipboard behaviour on resume', () {
    test('7. a new supported link is returned', () async {
      mockClipboard('https://www.youtube.com/watch?v=aaa');

      expect(
        await ClipboardLinkService.instance.consumeNewLink(),
        'https://www.youtube.com/watch?v=aaa',
      );
    });

    test('6. the same link is not returned twice', () async {
      mockClipboard('https://www.youtube.com/watch?v=aaa');

      final String? first = await ClipboardLinkService.instance.consumeNewLink();
      final String? second =
          await ClipboardLinkService.instance.consumeNewLink();

      expect(first, isNotNull);
      // Leaving and returning with the same clipboard must not reopen it.
      expect(second, isNull);
    });

    test('7b. a different link after a duplicate is still returned', () async {
      mockClipboard('https://www.youtube.com/watch?v=aaa');
      await ClipboardLinkService.instance.consumeNewLink();

      mockClipboard('https://www.youtube.com/watch?v=bbb');
      expect(
        await ClipboardLinkService.instance.consumeNewLink(),
        'https://www.youtube.com/watch?v=bbb',
      );
    });

    test('ordinary text and an empty clipboard are silent, not errors', () async {
      mockClipboard('a shopping list, not a link');
      expect(await ClipboardLinkService.instance.consumeNewLink(), isNull);

      mockClipboard(null);
      expect(await ClipboardLinkService.instance.consumeNewLink(), isNull);
    });

    test('an unsupported site in the clipboard is left alone', () async {
      mockClipboard('https://news.example.com/story');
      expect(await ClipboardLinkService.instance.consumeNewLink(), isNull);
    });
  });

  group('Share panel routing', () {
    /// Drives the compact panel exactly as ShareActivity does: native hands
    /// over the shared text, the panel decides what to show.
    Future<void> pumpPanel(WidgetTester tester, String? sharedText) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('app.fetchy/share_panel'),
            (MethodCall call) async {
              if (call.method == 'getSharedText') return sharedText;
              return null;
            },
          );

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: LocalizationConfig.delegates,
          supportedLocales: LocalizationConfig.supportedLocales,
          home: const SharePanelPage(),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('app.fetchy/share_panel'),
            null,
          );
    });

    testWidgets('8. a shared URL hosts the existing MediaPreviewPage', (
      WidgetTester tester,
    ) async {
      await pumpPanel(tester, 'look: https://www.youtube.com/watch?v=abc');

      // The same page a manually entered URL reaches — reused, not rebuilt.
      expect(find.byType(MediaPreviewPage), findsOneWidget);
    });

    testWidgets('13. an unsupported-but-valid link still reaches the preview', (
      WidgetTester tester,
    ) async {
      // Whether the site works is the extractor's answer, surfaced through
      // the existing error UI — not a guess made before extraction.
      await pumpPanel(tester, 'https://news.example.com/story');

      expect(find.byType(MediaPreviewPage), findsOneWidget);
    });

    testWidgets('14. a share with no URL shows the compact error, not a preview', (
      WidgetTester tester,
    ) async {
      await pumpPanel(tester, 'no link in here at all');

      expect(find.byType(MediaPreviewPage), findsNothing);
      expect(find.text('No link found.'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a hostile scheme never reaches the preview', (
      WidgetTester tester,
    ) async {
      await pumpPanel(tester, 'javascript:alert(1)');

      expect(find.byType(MediaPreviewPage), findsNothing);
      expect(find.text('No link found.'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a null payload does not leave a spinner on screen', (
      WidgetTester tester,
    ) async {
      await pumpPanel(tester, null);

      // Resolved-with-nothing must be distinguishable from still-loading.
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('No link found.'), findsOneWidget);
    });
  });

  group('Share transport contract', () {
    test('the engine channel constant the preview extracts through is intact', () {
      // Guards the seam the whole feature depends on: routing only works if
      // the preview can still reach the existing extraction pipeline.
      expect(PlatformChannels.extractMedia, 'extractMedia');
      expect(PlatformChannels.engineChannelName, 'app.fetchy/engine');
    });
  });

  group('Quality card presentation', () {
    /// Builds a resolution option the way the catalog does.
    ResolutionOption option({int? height, String? label, String? ext}) {
      return ResolutionOption(
        height: height,
        width: null,
        standardLabel: label,
        candidate: FormatCandidate.combined(
          ParsedFormat(
            raw: MediaFormat(formatId: '1', extension: ext, height: height),
            kind: FormatKind.videoAndAudio,
          ),
        ),
      );
    }

    test('an audio choice is captioned with its container only', () {
      final AudioOutputOption audio = AudioOutputOption(
        label: '128 kbps',
        kind: AudioOutputKind.nativePassthrough,
        source: FormatCandidate.audioOnly(
          const ParsedFormat(
            raw: MediaFormat(formatId: 'a1', extension: 'mp3'),
            kind: FormatKind.audioOnly,
          ),
        ),
      );

      expect(MediaPreviewCaptions.audioFormatCaption(audio), 'MP3');
    });

    test('the tier/resolution data behind the cards is unchanged', () {
      // The change was presentation only: tiers still derive from height, and
      // a resolution option still carries its label and container.
      expect(QualityTier.fromHeight(2160), QualityTier.bestQuality);
      expect(QualityTier.fromHeight(1080), QualityTier.high);
      expect(QualityTier.fromHeight(720), QualityTier.medium);
      expect(QualityTier.fromHeight(480), QualityTier.low);
      expect(QualityTier.fromHeight(100), isNull);

      final ResolutionOption resolution =
          option(height: 1080, label: '1080p', ext: 'mp4');
      expect(resolution.standardLabel, '1080p');
      expect(resolution.candidate.primary.extension, 'mp4');
      expect(resolution.qualityTier, QualityTier.high);
    });
  });

  group('Clipboard auto-detection is remembered', () {
    const String prefsKey = 'fetchy.clipboard.handledFingerprints.v2';
    const String urlA = 'https://www.youtube.com/watch?v=aaa';
    const String urlB = 'https://www.youtube.com/watch?v=bbb';

    /// Simulates the app being closed and reopened: preferences survive, the
    /// in-memory cache does not.
    Future<void> restartApp() async {
      ClipboardLinkService.instance.resetForTesting();
    }

    test('1. the first clipboard URL is processed', () async {
      mockClipboard(urlA);
      expect(await ClipboardLinkService.instance.consumeNewLink(), urlA);
    });

    test('2. the same URL is not processed again in the same run', () async {
      mockClipboard(urlA);
      expect(await ClipboardLinkService.instance.consumeNewLink(), urlA);
      expect(await ClipboardLinkService.instance.consumeNewLink(), isNull);
    });

    test('3. the same URL is not processed again after a restart', () async {
      mockClipboard(urlA);
      expect(await ClipboardLinkService.instance.consumeNewLink(), urlA);

      // This is the bug that was reported: before the fingerprint was
      // persisted, reopening Fetchy re-detected the very same link.
      await restartApp();
      expect(await ClipboardLinkService.instance.consumeNewLink(), isNull);
    });

    test('4. a different URL is processed, even after a restart', () async {
      mockClipboard(urlA);
      await ClipboardLinkService.instance.consumeNewLink();
      await restartApp();

      mockClipboard(urlB);
      expect(await ClipboardLinkService.instance.consumeNewLink(), urlB);
    });

    test('5. non-link clipboard text is ignored and remembers nothing', () async {
      mockClipboard('just some copied words');
      expect(await ClipboardLinkService.instance.consumeNewLink(), isNull);

      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.get(prefsKey), isNull);
    });

    test('7. a cancelled or failed fetch still counts as processed', () async {
      mockClipboard(urlA);
      // consumeNewLink marks the link the moment it hands it over — nothing
      // downstream reports success back, so a cancelled extraction cannot
      // resurrect it.
      expect(await ClipboardLinkService.instance.consumeNewLink(), urlA);

      await restartApp();
      expect(await ClipboardLinkService.instance.consumeNewLink(), isNull);
    });

    test('9. the persisted fingerprint is identical across restarts', () async {
      mockClipboard(urlA);
      await ClipboardLinkService.instance.consumeNewLink();

      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final List<String>? stored = prefs.getStringList(prefsKey);
      expect(stored, hasLength(1));

      // A literal on purpose. The fingerprint is persisted, so it must mean the
      // same thing in every future run: a runtime hash (String.hashCode,
      // Object.hash) would satisfy every other test here and still re-offer
      // every remembered link after a restart. If this number ever changes, the
      // identity changed with it.
      expect(stored!.single, '40021504');

      // A fresh service — the app reopened — recomputes the same value from
      // storage and still recognises the link.
      ClipboardLinkService.instance.resetForTesting();
      mockClipboard(urlA);
      expect(await ClipboardLinkService.instance.consumeNewLink(), isNull);
      expect(prefs.getStringList(prefsKey), stored);
    });

    test('10. a different link has a different persisted fingerprint', () async {
      mockClipboard(urlB);
      await ClipboardLinkService.instance.consumeNewLink();

      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.getStringList(prefsKey)?.single, '3497349991');
    });

    test('11. a share token does not make the same link look new', () async {
      mockClipboard(urlA);
      expect(await ClipboardLinkService.instance.consumeNewLink(), urlA);

      // Same video, copied from somewhere that appends its own share id.
      ClipboardLinkService.instance.resetForTesting();
      mockClipboard('$urlA&si=AbC123');
      expect(await ClipboardLinkService.instance.consumeNewLink(), isNull);
    });

    test('12. a parameter that selects content is never ignored', () async {
      mockClipboard(urlA);
      expect(await ClipboardLinkService.instance.consumeNewLink(), urlA);

      // "ref" is a real parameter on plenty of sites, so two links differing
      // only by it must stay two links.
      ClipboardLinkService.instance.resetForTesting();
      const String withRef = '$urlA&ref=second';
      mockClipboard(withRef);
      expect(await ClipboardLinkService.instance.consumeNewLink(), withRef);
    });

    test('8. only fingerprints are stored — never the URL', () async {
      mockClipboard(urlA);
      await ClipboardLinkService.instance.consumeNewLink();

      final SharedPreferences prefs = await SharedPreferences.getInstance();

      // Exactly one key, holding numbers rendered as strings.
      expect(prefs.getKeys(), <String>{prefsKey});
      final List<String>? stored = prefs.getStringList(prefsKey);
      expect(stored, hasLength(1));
      expect(int.tryParse(stored!.single), isNotNull);

      // And nothing anywhere in storage contains the link itself.
      for (final String key in prefs.getKeys()) {
        expect('${prefs.get(key)}', isNot(contains('youtube')));
        expect('${prefs.get(key)}', isNot(contains(urlA)));
      }
    });

    test('whitespace and trailing punctuation resolve to the same link', () async {
      mockClipboard('  $urlA  ');
      expect(await ClipboardLinkService.instance.consumeNewLink(), urlA);

      await restartApp();
      // Normalisation happens in IncomingUrl before hashing, so these are the
      // same link and must not re-trigger.
      mockClipboard('Watch this $urlA.');
      expect(await ClipboardLinkService.instance.consumeNewLink(), isNull);
    });
  });

  group('Share is never clipboard-deduplicated', () {
    test('6. the same URL can be shared repeatedly', () async {
      const String url = 'https://www.youtube.com/watch?v=aaa';

      // Mark it as auto-handled from the clipboard first.
      mockClipboard(url);
      expect(await ClipboardLinkService.instance.consumeNewLink(), url);

      // Share does not consult the clipboard fingerprint at all: it goes
      // straight through IncomingUrl, so re-sharing the same link — an
      // explicit user action — still resolves.
      expect(IncomingUrl.firstIn(url), url);
      expect(IncomingUrl.firstIn('again: $url'), url);
    });
  });
}
