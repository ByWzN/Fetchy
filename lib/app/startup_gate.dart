import 'dart:async';

import 'package:flutter/material.dart';

import '../core/settings/locale_controller.dart';
import '../core/settings/theme_controller.dart';
import '../core/update/update_service.dart';
import '../features/quick_fetch/quick_fetch_service.dart';
import 'root_shell.dart';

/// Runs the one-off startup chores — standing the parked Quick Fetch
/// detector down and kicking off the silent update check — then shows
/// [RootShell] directly.
///
/// There is no in-app branding animation in this build -- only the native
/// Android launch screen (see the app's `android/app/src/main/res` splash
/// resources) runs before this.
class StartupGate extends StatefulWidget {
  const StartupGate({
    super.key,
    required this.themeController,
    required this.localeController,
  });

  final ThemeController themeController;
  final LocaleController localeController;

  @override
  State<StartupGate> createState() => _StartupGateState();
}

class _StartupGateState extends State<StartupGate> {
  @override
  void initState() {
    super.initState();
    // The accessibility-based Quick Fetch detector is not part of this
    // release and is never started (see QuickFetchAvailability). This call
    // only stands it down: any "on" state persisted by an earlier build is
    // cleared, so a previously granted accessibility service cannot keep
    // surfacing quick actions now that nothing routes them. Its
    // implementation is preserved but inert.
    unawaited(QuickFetchService.instance.disableForUnavailableFeature());

    // The download store is started at the app root (see FetchyApp), not
    // here: the share panel's engine never builds this widget, and it needs
    // the same subscription.

    // Shares no longer arrive here: the Sharesheet target is ShareActivity,
    // which runs its own engine and its own compact panel, so MainActivity
    // has no ACTION_SEND filter to receive one. A copied link is picked up
    // by HomePage on resume instead. Nothing to start.

    // The lightweight automatic update check. Deliberately fire-and-forget:
    // nothing here is awaited, so startup never waits on GitHub, and the
    // service returns immediately without a request unless a full cooldown
    // has passed since the last successful check. It shows nothing on its
    // own — the result is only recorded, for Settings to surface — so it
    // can never interrupt the user with a dialog.
    unawaited(UpdateService.instance.checkAutomatically());
  }

  @override
  Widget build(BuildContext context) {
    return RootShell(
      themeController: widget.themeController,
      localeController: widget.localeController,
    );
  }
}
