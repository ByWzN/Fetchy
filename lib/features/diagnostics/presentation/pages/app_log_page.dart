import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart' show DateFormat;

import '../../../../app/theme/app_dimens.dart';
import '../../../../app/theme/fetchy_tokens.dart';
import '../../../../app/widgets/fetchy_rows.dart';
import '../../../../app/widgets/fetchy_selectors.dart';
import '../../../../app/widgets/fetchy_surface.dart';
import '../../../../core/diagnostics/app_log.dart';
import '../../../../core/platform/file_action_service.dart';
import '../../../../l10n/generated/app_localizations.dart';

/// Which entries the log shows.
enum _LogFilter { all, errors, warnings, events }

/// Settings → Technical information → App log.
///
/// Everything Fetchy recorded in [AppLog], newest first: a level icon, where
/// it came from, when, and one line saying what happened. Tapping an entry
/// opens its details — the engine's own error text or a stack trace — which
/// can be copied on their own. The whole log can be copied, shared through
/// the system share sheet, or cleared.
///
/// The screen's own words follow the app language; the entries themselves
/// are recorded in English, because the log is mostly read by whoever is
/// helping with a problem, and that is also how it is shared.
class AppLogPage extends StatefulWidget {
  const AppLogPage({super.key, this.log});

  /// The log to show; the app's own unless a test supplies one.
  final AppLog? log;

  @override
  State<AppLogPage> createState() => _AppLogPageState();
}

class _AppLogPageState extends State<AppLogPage> {
  AppLog get _log => widget.log ?? AppLog.instance;

  List<LogEntry>? _entries;
  _LogFilter _filter = _LogFilter.all;
  final Set<LogEntry> _expanded = <LogEntry>{};

  @override
  void initState() {
    super.initState();
    _log.revision.addListener(_reload);
    _reload();
  }

  @override
  void dispose() {
    _log.revision.removeListener(_reload);
    super.dispose();
  }

  Future<void> _reload() async {
    final List<LogEntry> entries = await _log.entries();
    if (!mounted) return;
    setState(() => _entries = entries);
  }

  List<LogEntry> get _visible {
    final List<LogEntry> all = _entries ?? const <LogEntry>[];
    return switch (_filter) {
      _LogFilter.all => all,
      _LogFilter.errors => all.where((LogEntry e) => e.level == LogLevel.error).toList(),
      _LogFilter.warnings => all.where((LogEntry e) => e.level == LogLevel.warning).toList(),
      _LogFilter.events => all.where((LogEntry e) => e.level == LogLevel.info).toList(),
    };
  }

  String _asText() => AppLog.asText(_entries ?? const <LogEntry>[], header: 'Fetchy app log');

  Future<void> _copyAll(AppLocalizations strings) async {
    await Clipboard.setData(ClipboardData(text: _asText()));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(strings.appLogCopied)));
  }

  Future<void> _share(AppLocalizations strings) async {
    await FileActionService.instance.shareText(_asText(), subject: strings.appLogTitle);
  }

  Future<void> _confirmClear(AppLocalizations strings) async {
    final ColorScheme colorScheme = Theme.of(context).colorScheme;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(strings.appLogClearTitle),
        content: Text(strings.appLogClearBody),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(strings.commonCancel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: colorScheme.error,
              foregroundColor: colorScheme.onError,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(strings.commonClear),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      // Emptied on screen at once; the file follows.
      setState(() {
        _expanded.clear();
        _entries = const <LogEntry>[];
      });
      await _log.clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    final AppLocalizations strings = AppLocalizations.of(context);
    final bool hasEntries = _entries?.isNotEmpty ?? false;
    final List<LogEntry> visible = _visible;

    return FetchyScaffold(
      title: strings.appLogTitle,
      actions: <Widget>[
        IconButton(
          tooltip: strings.appLogCopy,
          icon: const Icon(Icons.copy_all_rounded),
          onPressed: hasEntries ? () => _copyAll(strings) : null,
        ),
        IconButton(
          tooltip: strings.appLogShare,
          icon: const Icon(Icons.share_rounded),
          onPressed: hasEntries ? () => _share(strings) : null,
        ),
        IconButton(
          tooltip: strings.appLogClear,
          icon: const Icon(Icons.delete_sweep_rounded),
          onPressed: hasEntries ? () => _confirmClear(strings) : null,
        ),
        const SizedBox(width: AppSpacing.xs),
      ],
      body: _entries == null
          ? const Center(child: CircularProgressIndicator(strokeWidth: 2.5))
          : ListView(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.page,
                AppSpacing.sm,
                AppSpacing.page,
                AppSpacing.hero,
              ),
              children: <Widget>[
                FetchySegmented<_LogFilter>(
                  dense: true,
                  selected: _filter,
                  onChanged: (_LogFilter value) => setState(() => _filter = value),
                  segments: <FetchySegment<_LogFilter>>[
                    FetchySegment<_LogFilter>(value: _LogFilter.all, label: strings.appLogFilterAll),
                    FetchySegment<_LogFilter>(
                      value: _LogFilter.errors,
                      label: strings.appLogFilterErrors,
                    ),
                    FetchySegment<_LogFilter>(
                      value: _LogFilter.warnings,
                      label: strings.appLogFilterWarnings,
                    ),
                    FetchySegment<_LogFilter>(
                      value: _LogFilter.events,
                      label: strings.appLogFilterEvents,
                    ),
                  ],
                ),
                const SizedBox(height: AppSpacing.lg),
                if (visible.isEmpty)
                  FetchyCard(
                    padding: const EdgeInsets.symmetric(
                      vertical: AppSpacing.xxxl,
                      horizontal: AppSpacing.xl,
                    ),
                    child: FetchyEmptyState(
                      icon: Icons.fact_check_outlined,
                      title: strings.appLogEmptyTitle,
                      message: strings.appLogEmptyBody,
                    ),
                  )
                else
                  for (final LogEntry entry in visible) ...<Widget>[
                    _LogEntryTile(
                      entry: entry,
                      expanded: _expanded.contains(entry),
                      onTap: () => setState(() {
                        if (!_expanded.remove(entry)) _expanded.add(entry);
                      }),
                    ),
                    const SizedBox(height: AppSpacing.sm),
                  ],
                const SizedBox(height: AppSpacing.md),
                FetchyBanner(
                  icon: Icons.lock_outline_rounded,
                  message: strings.appLogPrivacy,
                ),
              ],
            ),
    );
  }
}

class _LogEntryTile extends StatelessWidget {
  const _LogEntryTile({required this.entry, required this.expanded, required this.onTap});

  final LogEntry entry;
  final bool expanded;
  final VoidCallback onTap;

  static String sourceLabel(LogSource source, AppLocalizations strings) => switch (source) {
    LogSource.fetch => strings.appLogSourceFetch,
    LogSource.download => strings.appLogSourceDownload,
    LogSource.engine => strings.appLogSourceEngine,
    LogSource.appUpdate => strings.appLogSourceAppUpdate,
    LogSource.sessions => strings.appLogSourceSessions,
    LogSource.app => strings.appLogSourceApp,
  };

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colorScheme = theme.colorScheme;
    final FetchyTokens tokens = FetchyTokens.of(context);
    final AppLocalizations strings = AppLocalizations.of(context);
    final String locale = Localizations.localeOf(context).toLanguageTag();

    final (IconData icon, Color color) = switch (entry.level) {
      LogLevel.error => (Icons.error_rounded, colorScheme.error),
      LogLevel.warning => (Icons.warning_rounded, tokens.warningFg),
      LogLevel.info => (Icons.info_rounded, colorScheme.primary),
    };

    final String when = DateFormat.MMMd(locale).add_Hm().format(entry.time);
    final String? details = entry.details;

    return FetchySurface(
      onTap: onTap,
      borderRadius: AppShape.group,
      elevated: false,
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(icon, size: 20, color: color),
              ),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '${sourceLabel(entry.source, strings)} · $when',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 2),
                    // Recorded in English, so always set left to right.
                    Text(
                      entry.message,
                      textDirection: TextDirection.ltr,
                      maxLines: expanded ? null : 2,
                      overflow: expanded ? null : TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: colorScheme.onSurface,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
              if (details != null)
                Icon(
                  expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                  size: 20,
                  color: colorScheme.onSurfaceVariant,
                ),
            ],
          ),
          if (expanded) ...<Widget>[
            if (details != null) ...<Widget>[
              const SizedBox(height: AppSpacing.md),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(AppSpacing.md),
                decoration: BoxDecoration(
                  color: tokens.surfaceSunken,
                  borderRadius: AppShape.control,
                ),
                child: SelectableText(
                  details,
                  textDirection: TextDirection.ltr,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontFamily: 'monospace',
                    color: colorScheme.onSurface,
                    height: 1.4,
                  ),
                ),
              ),
            ],
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: TextButton.icon(
                icon: const Icon(Icons.copy_rounded, size: 16),
                label: Text(strings.appLogCopyEntry),
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: AppLog.asText(<LogEntry>[entry])));
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text(strings.appLogEntryCopied)),
                  );
                },
              ),
            ),
          ],
        ],
      ),
    );
  }
}
