import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fetchy/app/widgets/fetchy_buttons.dart';

/// Continue on the primary action must look like the same control as Download.
///
/// Both go through the button's one icon slot, so the only thing that may
/// differ is the glyph itself: the size, colour, placement and busy behaviour
/// are the button's, not the state's.
void main() {
  Future<void> pump(WidgetTester tester, Widget child) => tester.pumpWidget(
    MaterialApp(home: Scaffold(body: Center(child: child))),
  );

  Icon iconIn(WidgetTester tester) => tester.widget<Icon>(find.byType(Icon));

  testWidgets('Download shows the download glyph by default', (
    WidgetTester tester,
  ) async {
    await pump(tester, FetchyPrimaryButton(label: 'Download', onPressed: () {}));

    expect(iconIn(tester).icon, DownloadActionIcons.download);
  });

  testWidgets('Continue shows the continue glyph in exactly the same slot', (
    WidgetTester tester,
  ) async {
    await pump(tester, FetchyPrimaryButton(label: 'Download', onPressed: () {}));
    final Icon download = iconIn(tester);

    await pump(
      tester,
      FetchyPrimaryButton(
        label: 'Continue',
        icon: DownloadActionIcons.resume,
        onPressed: () {},
      ),
    );
    final Icon resume = iconIn(tester);

    expect(resume.icon, DownloadActionIcons.resume);
    // Everything but the glyph is the button's own treatment.
    expect(resume.size, download.size);
    expect(resume.color, download.color);
  });

  testWidgets('Continue sits where Download does, after the label', (
    WidgetTester tester,
  ) async {
    await pump(
      tester,
      FetchyPrimaryButton(
        label: 'Continue',
        icon: DownloadActionIcons.resume,
        onPressed: () {},
      ),
    );

    final double labelX = tester.getCenter(find.text('Continue')).dx;
    final double iconX = tester.getCenter(find.byIcon(DownloadActionIcons.resume)).dx;
    expect(iconX, greaterThan(labelX));
  });

  testWidgets('busy replaces either glyph with the same spinner', (
    WidgetTester tester,
  ) async {
    for (final IconData glyph in <IconData>[
      DownloadActionIcons.download,
      DownloadActionIcons.resume,
    ]) {
      await pump(
        tester,
        FetchyPrimaryButton(
          label: 'Download',
          icon: glyph,
          busy: true,
          busyLabel: 'Downloading',
          onPressed: () {},
        ),
      );

      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.byIcon(glyph), findsNothing);
    }
  });

  test('the two glyphs are one family, and the defaults have not drifted', () {
    // The download UI's icons are all Material Rounded; Continue must be too.
    expect(DownloadActionIcons.download, Icons.download_rounded);
    expect(DownloadActionIcons.resume, Icons.play_arrow_rounded);
  });
}
