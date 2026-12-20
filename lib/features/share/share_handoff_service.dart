import 'package:flutter/services.dart';

import '../../core/platform/platform_channels.dart';
import '../media/preview_choice.dart';

/// A link just shared to Fetchy, as Home picks it up.
class SharedLinkHandoff {
  const SharedLinkHandoff({required this.url, this.choice});

  final String url;

  /// The quality picked in the share panel, if the user changed it there.
  final PreviewChoice? choice;
}

/// The link just shared to Fetchy, handed from the share panel to Home.
///
/// The share panel runs its own Flutter engine, so Home cannot see what it
/// fetched. The native engine both share is the one place that knows: it
/// keeps the last share's extraction (ShareHandoff.kt) and gives Home the link
/// once. Home then runs its ordinary Fetch for it, which native answers from
/// that same extraction, so the result appears without fetching again.
///
/// The quality picked in the panel travels the same way: the panel reports
/// it ([reportChoice]) and Home receives it with the link ([take]).
class ShareHandoffService {
  ShareHandoffService._();

  static final ShareHandoffService instance = ShareHandoffService._();

  /// The shared link to show, or null. Returned once: asking again yields
  /// null until something else is shared.
  Future<SharedLinkHandoff?> take() async {
    try {
      final Object? raw = await PlatformChannels.engineChannel.invokeMethod<Object?>(
        PlatformChannels.takeShareHandoff,
      );
      if (raw is! Map) return null;
      final Object? url = raw['url'];
      if (url is! String || url.trim().isEmpty) return null;
      return SharedLinkHandoff(
        url: url.trim(),
        choice: PreviewChoice.fromMap(raw['choice']),
      );
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// From the share panel: the quality the user just picked. Native keeps it
  /// with that extraction only (matched by its token), so a report from an
  /// older preview never lands on a newer one. Fire and forget.
  Future<void> reportChoice(PreviewChoice choice) async {
    if (choice.extractionToken == null) return;
    try {
      await PlatformChannels.engineChannel.invokeMethod<void>(
        PlatformChannels.setShareChoice,
        <String, Object?>{'choice': choice.toMap()},
      );
    } on MissingPluginException {
      // Not in the share panel's engine (tests); nothing to hand over.
    } on PlatformException {
      // Home then opens on the defaults, as before.
    }
  }
}
