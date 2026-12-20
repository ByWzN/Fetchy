class AppRoutes {
  const AppRoutes._();

  /// The root navigation shell (Home / History / Settings tabs).
  static const String root = '/';

  /// The compact Sharesheet panel. `ShareActivity` enters Dart here, so this
  /// route is reached only from an Android share — the normal app never
  /// navigates to it, and this route never builds the app shell.
  static const String sharePanel = '/share';
}
