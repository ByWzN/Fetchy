import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'platform_channels.dart';

/// Asks for Fetchy's runtime permissions when the app first opens, so the
/// user taps Allow in the system dialog instead of hunting for the setting:
/// notifications on Android 13+, and storage on Android 9 and older (newer
/// versions save downloads without any permission). Native decides what is
/// missing (MainActivity.requestStartupPermissions).
///
/// Each permission is asked once. Once a dialog has been shown for it, it is
/// never shown again from here, whatever the answer: a refusal is the user's
/// decision, and every path already copes with it. Remembered per
/// permission, so a phone that later moves to an Android version with a new
/// one (or restores this app's settings onto a newer phone) is still asked
/// for that one.
class StartupPermissions {
  StartupPermissions._();

  static const String _askedKey = 'fetchy.startup.permissionsAsked';

  static Future<void> requestOnce() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final List<String> alreadyAsked = prefs.getStringList(_askedKey) ?? const <String>[];

    final List<String>? shown;
    try {
      shown = await PlatformChannels.launchChannel.invokeListMethod<String>(
        PlatformChannels.requestStartupPermissions,
        <String, Object>{'alreadyAsked': alreadyAsked},
      );
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
    if (shown == null || shown.isEmpty) return;
    await prefs.setStringList(_askedKey, <String>{...alreadyAsked, ...shown}.toList());
  }
}
