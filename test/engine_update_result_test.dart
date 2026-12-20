import 'package:flutter_test/flutter_test.dart';

import 'package:fetchy/core/engine/engine_update_service.dart';
import 'package:fetchy/features/sessions/session_service.dart';

/// "Up to date" may only ever be shown when native has verified that the
/// engine actually running is the current one.
void main() {
  EngineUpdateResult map(Map<Object?, Object?>? payload) =>
      EngineUpdateService.resultFromNative(payload);

  group('engine update result', () {
    test('verified up to date is up to date', () {
      final EngineUpdateResult result = map(<Object?, Object?>{
        'status': 'ALREADY_UP_TO_DATE',
        'version': '2026.08.19',
        'verdict': 'up_to_date',
      });
      expect(result.kind, EngineUpdateResultKind.alreadyUpToDate);
      expect(result.version, '2026.08.19');
    });

    test('verified update is updated', () {
      final EngineUpdateResult result = map(<Object?, Object?>{
        'status': 'DONE',
        'version': '2026.08.19',
        'verdict': 'updated',
      });
      expect(result.kind, EngineUpdateResultKind.updated);
    });

    test(
      'the library saying up to date is not enough without the verdict',
      () {
        // The payload an older native side sent: the library's status alone.
        // That status is exactly what can be wrong after a restore.
        final EngineUpdateResult result = map(<Object?, Object?>{
          'status': 'ALREADY_UP_TO_DATE',
          'version': '2025.11.12',
        });
        expect(result.kind, EngineUpdateResultKind.verificationFailed);
      },
    );

    test('a running engine that disagrees with its record is not up to date', () {
      final EngineUpdateResult result = map(<Object?, Object?>{
        'status': 'ALREADY_UP_TO_DATE',
        'version': '2025.11.12',
        'verdict': 'inconsistent',
      });
      expect(result.kind, EngineUpdateResultKind.verificationFailed);
      expect(result.version, isNull, reason: 'an unverified version is never shown');
    });

    test('unknown or missing verdicts are never up to date', () {
      for (final Object? verdict in <Object?>[null, '', 'unverified', 'something_new']) {
        final EngineUpdateResult result = map(<Object?, Object?>{
          'status': 'ALREADY_UP_TO_DATE',
          'version': '2026.08.19',
          'verdict': verdict,
        });
        expect(
          result.kind,
          EngineUpdateResultKind.verificationFailed,
          reason: 'verdict $verdict',
        );
      }
    });

    test('an up-to-date verdict without a version cannot be shown as one', () {
      for (final Object? version in <Object?>[null, '', '  ']) {
        final EngineUpdateResult result = map(<Object?, Object?>{
          'verdict': 'up_to_date',
          'version': version,
        });
        expect(result.kind, EngineUpdateResultKind.verificationFailed);
      }
    });

    test('an empty or missing payload is not up to date', () {
      expect(map(null).kind, EngineUpdateResultKind.verificationFailed);
      expect(
        map(const <Object?, Object?>{}).kind,
        EngineUpdateResultKind.verificationFailed,
      );
    });

    test('downloads in progress defer the update rather than failing it', () {
      final EngineUpdateResult result = map(<Object?, Object?>{
        'status': null,
        'version': null,
        'verdict': 'deferred_downloads',
      });
      expect(result.kind, EngineUpdateResultKind.deferredForDownloads);
    });
  });

  group('session store health', () {
    test('maps the native states', () {
      expect(SessionStoreHealth.fromWire('ok'), SessionStoreHealth.ok);
      expect(SessionStoreHealth.fromWire('reset'), SessionStoreHealth.reset);
      expect(
        SessionStoreHealth.fromWire('unavailable'),
        SessionStoreHealth.unavailable,
      );
    });

    test('anything unrecognised raises no notice on a guess', () {
      expect(SessionStoreHealth.fromWire(null), SessionStoreHealth.ok);
      expect(SessionStoreHealth.fromWire('something_new'), SessionStoreHealth.ok);
    });
  });
}
