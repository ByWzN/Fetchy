import 'package:flutter/services.dart';

/// The Dart side of `ShareActivity`'s own channel.
///
/// Separate from the main app's share channel on purpose: `ShareActivity`
/// runs its own FlutterEngine, so it needs its own messenger. Nothing here
/// touches extraction or downloading — it only carries the shared text in and
/// a close request out.
class SharePanelChannel {
  SharePanelChannel._() {
    _channel.setMethodCallHandler(_handleCall);
  }

  static final SharePanelChannel instance = SharePanelChannel._();

  static const MethodChannel _channel = MethodChannel('app.fetchy/share_panel');

  /// Invoked when a second share arrives while the panel is already open, so
  /// the newest link replaces what is shown instead of opening another panel.
  void Function(String? text)? onNewShare;

  Future<void> _handleCall(MethodCall call) async {
    if (call.method != 'onNewShare') return;
    final Object? arguments = call.arguments;
    onNewShare?.call(arguments is String ? arguments : null);
  }

  /// The text this Activity was launched with. Native returns it once; a
  /// repeat call yields null, so a rebuild cannot restart extraction for the
  /// same share.
  Future<String?> consumeSharedText() async {
    try {
      return await _channel.invokeMethod<String>('getSharedText');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Dismisses the panel and returns the user to the app they shared from.
  Future<void> close() async {
    try {
      await _channel.invokeMethod<void>('close');
    } on MissingPluginException {
      // Nothing to close (tests, or the main engine).
    } on PlatformException {
      // Best effort: a panel that cannot be closed natively is still gone
      // as soon as the user backs out.
    }
  }
}
