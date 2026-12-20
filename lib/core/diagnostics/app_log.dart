import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../platform/platform_channels.dart';

/// How serious a [LogEntry] is.
enum LogLevel { info, warning, error }

/// Which part of the app a [LogEntry] came from.
enum LogSource { fetch, download, engine, appUpdate, sessions, app }

/// One thing that happened, as the app log records it.
@immutable
class LogEntry {
  const LogEntry({
    required this.time,
    required this.level,
    required this.source,
    required this.message,
    this.details,
    this.key,
  });

  final DateTime time;
  final LogLevel level;
  final LogSource source;

  /// One line, in English: what happened.
  final String message;

  /// The raw detail behind it — an engine error, a stack trace — already
  /// scrubbed of anything sensitive. May be long.
  final String? details;

  /// Identifies an event that more than one part of the app can observe —
  /// a download finishing is seen by the main app and by the share panel
  /// alike — so it is recorded once.
  final String? key;

  Map<String, Object?> toJson() => <String, Object?>{
    't': time.toUtc().toIso8601String(),
    'l': level.name,
    's': source.name,
    'm': message,
    if (details != null) 'd': details,
    if (key != null) 'k': key,
  };

  static LogEntry? tryFromJson(Object? json) {
    if (json is! Map) return null;
    final DateTime? time = DateTime.tryParse(json['t'] as String? ?? '');
    final String? message = json['m'] as String?;
    if (time == null || message == null) return null;
    return LogEntry(
      time: time.toLocal(),
      level: LogLevel.values.asNameMap()[json['l']] ?? LogLevel.info,
      source: LogSource.values.asNameMap()[json['s']] ?? LogSource.app,
      message: message,
      details: json['d'] as String?,
      key: json['k'] as String?,
    );
  }
}

/// Fetchy's app log: errors and notable events, kept on this device so they
/// can be looked at, copied or shared after the fact — Settings → Technical
/// information → App log.
///
/// Stored as one JSON object per line in a file in the app's no-backup
/// directory, so it never travels to another device in a backup. Only the
/// newest [maxEntries] are kept. Nothing is read or written until the first
/// entry arrives, so it costs app startup nothing.
///
/// Every message and detail passes through [sanitize] before it is stored:
/// cookie, authorization and token values are redacted and every link loses
/// its query string, where signed URLs carry their credentials. Recording
/// never throws — a log that cannot be written is not worth failing over.
class AppLog {
  AppLog._(this._resolveDirectory);

  /// For tests: a log kept in [directory], or in memory when it is null.
  @visibleForTesting
  AppLog.forTesting(Directory? directory) : _resolveDirectory = (() async => directory);

  static final AppLog instance = AppLog._(_nativeDirectory);

  static const int maxEntries = 300;

  /// Trimming rewrites the file, so it waits until there is some slack.
  static const int _trimAbove = maxEntries + 60;

  /// The longest a single message or detail may be.
  static const int _maxFieldLength = 4000;

  static const String _fileName = 'fetchy_log.jsonl';

  final Future<Directory?> Function() _resolveDirectory;
  Future<File?>? _file;

  /// Used when there is no directory to write to (tests, or a build without
  /// the native side): the log still works for this run.
  final List<LogEntry> _memory = <LogEntry>[];

  /// Bumped after every change, for screens showing the log.
  final ValueNotifier<int> revision = ValueNotifier<int>(0);

  /// Writes happen one at a time, in order.
  Future<void> _queue = Future<void>.value();

  static Future<Directory?> _nativeDirectory() async {
    try {
      final String? path = await PlatformChannels.engineChannel.invokeMethod<String>(
        PlatformChannels.getLogDirectory,
      );
      return path == null ? null : Directory(path);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Future<File?> _logFile() => _file ??= () async {
    final Directory? directory = await _resolveDirectory();
    if (directory == null) return null;
    await directory.create(recursive: true);
    return File('${directory.path}${Platform.pathSeparator}$_fileName');
  }();

  void info(LogSource source, String message, {String? details, String? key}) =>
      unawaited(add(LogLevel.info, source, message, details: details, key: key));

  void warning(LogSource source, String message, {String? details, String? key}) =>
      unawaited(add(LogLevel.warning, source, message, details: details, key: key));

  void error(LogSource source, String message, {String? details, String? key}) =>
      unawaited(add(LogLevel.error, source, message, details: details, key: key));

  /// Records one entry. Completes once it is stored; never throws.
  Future<void> add(
    LogLevel level,
    LogSource source,
    String message, {
    String? details,
    String? key,
  }) {
    final LogEntry entry = LogEntry(
      time: DateTime.now(),
      level: level,
      source: source,
      message: sanitize(message),
      details: details == null || details.trim().isEmpty ? null : sanitize(details),
      key: key,
    );
    return _enqueue(() => _append(entry));
  }

  /// Every entry, newest first.
  Future<List<LogEntry>> entries() async {
    await _queue;
    try {
      final File? file = await _logFile();
      if (file == null) return _memory.reversed.toList(growable: false);
      return (await _readAll(file)).reversed.toList(growable: false);
    } catch (_) {
      return const <LogEntry>[];
    }
  }

  Future<void> clear() => _enqueue(() async {
    _memory.clear();
    final File? file = await _logFile();
    if (file != null && await file.exists()) await file.delete();
  });

  Future<void> _enqueue(Future<void> Function() work) {
    final Future<void> next = _queue.then((_) => work()).catchError((Object _) {});
    _queue = next;
    return next.whenComplete(() => revision.value++);
  }

  Future<void> _append(LogEntry entry) async {
    final File? file = await _logFile();
    if (file == null) {
      if (entry.key != null && _memory.any((LogEntry e) => e.key == entry.key)) return;
      _memory.add(entry);
      if (_memory.length > maxEntries) _memory.removeRange(0, _memory.length - maxEntries);
      return;
    }

    final List<LogEntry> existing = await file.exists() ? await _readAll(file) : <LogEntry>[];
    if (entry.key != null && existing.any((LogEntry e) => e.key == entry.key)) return;

    if (existing.length + 1 > _trimAbove) {
      final List<LogEntry> kept = <LogEntry>[
        ...existing.skip(existing.length + 1 - maxEntries),
        entry,
      ];
      await file.writeAsString(
        kept.map((LogEntry e) => '${jsonEncode(e.toJson())}\n').join(),
        flush: true,
      );
    } else {
      await file.writeAsString(
        '${jsonEncode(entry.toJson())}\n',
        mode: FileMode.append,
        flush: true,
      );
    }
  }

  static Future<List<LogEntry>> _readAll(File file) async {
    if (!await file.exists()) return <LogEntry>[];
    final List<LogEntry> entries = <LogEntry>[];
    for (final String line in await file.readAsLines()) {
      if (line.trim().isEmpty) continue;
      try {
        final LogEntry? entry = LogEntry.tryFromJson(jsonDecode(line));
        if (entry != null) entries.add(entry);
      } catch (_) {
        // A torn or foreign line is skipped, never fatal.
      }
    }
    return entries;
  }

  static final List<(RegExp, String)> _redactions = <(RegExp, String)>[
    (RegExp(r'(cookie|set-cookie|authorization)\s*[:=]\s*[^\n]+', caseSensitive: false), r'$1: [redacted]'),
    (RegExp(r'bearer\s+[A-Za-z0-9._~+/=-]+', caseSensitive: false), 'Bearer [redacted]'),
    (
      RegExp(
        r'\b(access_token|refresh_token|token|session(id)?|sid|password|passwd|auth|key|signature|sig)=([^&\s"]+)',
        caseSensitive: false,
      ),
      r'$1=[redacted]',
    ),
    // A link keeps where it went, not what it carried.
    (RegExp(r'(https?://[^\s?#"]+)\?[^\s#"]*'), r'$1?…'),
  ];

  /// [text] with credentials and link parameters removed, and cut to a
  /// sensible length.
  static String sanitize(String text) {
    String clean = text;
    for (final (RegExp pattern, String replacement) in _redactions) {
      clean = clean.replaceAllMapped(pattern, (Match m) {
        return replacement.replaceAllMapped(
          RegExp(r'\$(\d)'),
          (Match g) => m.group(int.parse(g.group(1)!)) ?? '',
        );
      });
    }
    if (clean.length > _maxFieldLength) {
      clean = '${clean.substring(0, _maxFieldLength)}…';
    }
    return clean;
  }

  /// The log as plain text, oldest first, for copying or sharing.
  static String asText(List<LogEntry> newestFirst, {String? header}) {
    final StringBuffer out = StringBuffer();
    if (header != null) out.writeln(header);
    for (final LogEntry e in newestFirst.reversed) {
      out.writeln(
        '${e.time.toIso8601String()}  ${e.level.name.toUpperCase().padRight(7)}'
        '  [${e.source.name}]  ${e.message}',
      );
      if (e.details != null) {
        for (final String line in e.details!.split('\n')) {
          out.writeln('    $line');
        }
      }
    }
    return out.toString();
  }
}
