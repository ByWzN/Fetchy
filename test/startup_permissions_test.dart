import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fetchy/core/platform/platform_channels.dart';
import 'package:fetchy/core/platform/startup_permissions.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  int asks = 0;
  // What the device still lacks, as native would report it.
  List<String> missing = <String>[];

  setUp(() {
    asks = 0;
    missing = <String>['android.permission.POST_NOTIFICATIONS'];
    SharedPreferences.setMockInitialValues(<String, Object>{});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      PlatformChannels.launchChannel,
      (MethodCall call) async {
        if (call.method != PlatformChannels.requestStartupPermissions) return null;
        final List<Object?> alreadyAsked =
            (call.arguments as Map<Object?, Object?>)['alreadyAsked']! as List<Object?>;
        final List<String> shown =
            missing.where((String p) => !alreadyAsked.contains(p)).toList();
        if (shown.isNotEmpty) asks++;
        return shown;
      },
    );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      PlatformChannels.launchChannel,
      null,
    );
  });

  test('asks on the first launch and never again once a dialog was shown', () async {
    await StartupPermissions.requestOnce();
    await StartupPermissions.requestOnce();
    expect(asks, 1);
  });

  test('a permission that appears later is still asked once', () async {
    // Android 10-12: nothing to ask for, so no dialog and nothing recorded.
    missing = <String>[];
    await StartupPermissions.requestOnce();
    expect(asks, 0);

    // Then the phone updates to Android 13.
    missing = <String>['android.permission.POST_NOTIFICATIONS'];
    await StartupPermissions.requestOnce();
    await StartupPermissions.requestOnce();
    expect(asks, 1);
  });

  test('asking for one permission does not suppress another', () async {
    missing = <String>['android.permission.WRITE_EXTERNAL_STORAGE'];
    await StartupPermissions.requestOnce();
    missing = <String>[
      'android.permission.WRITE_EXTERNAL_STORAGE',
      'android.permission.POST_NOTIFICATIONS',
    ];
    await StartupPermissions.requestOnce();
    await StartupPermissions.requestOnce();
    expect(asks, 2, reason: 'settings restored onto a newer phone');
  });
}
