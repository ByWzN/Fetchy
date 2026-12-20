import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/settings/app_settings_service.dart';
import 'history_entry.dart';

/// Simple local persistence for download history: a JSON-encoded list in
/// [SharedPreferences]. No database — the whole list is small and read
/// once per app session, then kept in memory and republished through
/// [entries] whenever it changes.
class HistoryService {
  HistoryService._();

  static final HistoryService instance = HistoryService._();

  static const String _storageKey = 'fetchy.history.entries.v1';

  /// Keeps the store from growing without bound on a long-lived install.
  static const int _maxEntries = 200;

  final ValueNotifier<List<HistoryEntry>> entries =
      ValueNotifier<List<HistoryEntry>>(const <HistoryEntry>[]);

  bool _loaded = false;

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    // The share panel's isolate has its own SharedPreferences cache; without
    // this, a completion it wrote would not be seen here.
    await prefs.reload();
    final String? raw = prefs.getString(_storageKey);
    if (raw == null || raw.isEmpty) {
      // Explicit rather than an early return: on a re-read, "nothing stored"
      // has to clear the in-memory copy, not preserve it.
      entries.value = const <HistoryEntry>[];
      return;
    }

    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return;

      final List<HistoryEntry> loaded = decoded
          .whereType<Map<String, Object?>>()
          .map(HistoryEntry.tryFromJson)
          .whereType<HistoryEntry>()
          .toList(growable: false);

      entries.value = loaded;
    } catch (_) {
      // Corrupt or foreign data under this key — treat as empty rather
      // than crashing history for the whole app.
    }
  }

  /// Adds a completed download.
  ///
  /// Keyed by the job id: the same job can only ever produce one row, no
  /// matter how many Flutter engines observed its completion. Both the share
  /// panel's isolate and the main app's run their own copy of the download
  /// store, so without this a single completion seen by both would be
  /// recorded twice.
  ///
  /// Does nothing while "Save download history" is off. Checked here, at
  /// the one write every completion goes through, rather than by each
  /// caller — and after [reload], which refreshes this isolate's copy of
  /// the preferences, so a switch flipped in the main app also binds the
  /// share panel's isolate.
  Future<void> add(HistoryEntry entry) async {
    // Re-read first: another isolate may have written since this one last
    // looked, and prepending to a stale list would drop its entries.
    await reload();
    if (!await AppSettingsService.instance.loadHistoryEnabled()) return;

    final List<HistoryEntry> updated = <HistoryEntry>[
      entry,
      ...entries.value.where((HistoryEntry e) => e.id != entry.id),
    ];
    if (updated.length > _maxEntries) {
      updated.removeRange(_maxEntries, updated.length);
    }

    entries.value = updated;
    await _persist(updated);
  }

  Future<void> clear() async {
    entries.value = const <HistoryEntry>[];
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.remove(_storageKey);
  }

  /// Re-reads History from storage, discarding the in-memory copy.
  ///
  /// [load] is deliberately once-only, which is right for a single isolate
  /// and wrong across two: the share panel's isolate writes a completed
  /// download straight to storage, and the main app would otherwise keep
  /// showing the list it read at launch until the process restarted. Called
  /// when the app returns to the foreground.
  Future<void> reload() async {
    _loaded = false;
    await load();
  }

  /// Tests only: the singleton otherwise outlives each test case.
  @visibleForTesting
  Future<void> resetForTesting() async {
    _loaded = false;
    entries.value = const <HistoryEntry>[];
  }

  Future<void> _persist(List<HistoryEntry> value) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String encoded = jsonEncode(
      value.map((HistoryEntry e) => e.toJson()).toList(growable: false),
    );
    await prefs.setString(_storageKey, encoded);
  }
}
