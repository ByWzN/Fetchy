import 'package:flutter/material.dart';

import '../../../app/theme/app_dimens.dart';
import '../../../app/theme/fetchy_tokens.dart';
import '../../../app/widgets/fetchy_buttons.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../../media/presentation/pages/media_preview_page.dart';
import '../incoming_url.dart';
import '../share_handoff_service.dart';
import '../share_panel_channel.dart';

/// The compact panel the Android Sharesheet opens.
///
/// It is a thin frame and nothing more: a scrim, a rounded surface, a close
/// affordance — and inside it, the ordinary [MediaPreviewPage]. That page is
/// reused wholesale rather than reimplemented, so a shared link gets the same
/// extraction, the same loading state, the same error handling, the same
/// quality/format/audio/artwork/subtitle controls, and the same downloader as
/// a link typed on Home. There is no share-only preview, picker, or download
/// path anywhere in this file.
class SharePanelPage extends StatefulWidget {
  const SharePanelPage({super.key});

  @override
  State<SharePanelPage> createState() => _SharePanelPageState();
}

class _SharePanelPageState extends State<SharePanelPage> {
  final SharePanelChannel _channel = SharePanelChannel.instance;

  /// Null until native has answered. Distinguishing "still asking" from
  /// "asked, and there was no link" is what keeps an empty panel off screen.
  bool _resolved = false;
  String? _url;

  /// Counts the shares this panel has shown. Part of the preview's key, so a
  /// share of the same link again starts a fresh preview, on the defaults,
  /// exactly as native starts the handoff to Home over (ShareHandoff.record).
  /// Keyed by link alone, the old preview and its quality would stay on
  /// screen while Home was told the defaults.
  int _shareGeneration = 0;

  @override
  void initState() {
    super.initState();
    _channel.onNewShare = _applySharedText;
    _load();
  }

  @override
  void dispose() {
    _channel.onNewShare = null;
    super.dispose();
  }

  Future<void> _load() async {
    final String? text = await _channel.consumeSharedText();
    if (!mounted) return;
    _applySharedText(text);
  }

  /// Also the path a *second* share takes while the panel is already open:
  /// the newest link replaces what is shown instead of opening another panel.
  void _applySharedText(String? text) {
    if (!mounted) return;
    setState(() {
      _url = IncomingUrl.firstIn(text);
      _resolved = true;
      _shareGeneration++;
    });
  }

  Future<void> _close() => _channel.close();

  @override
  Widget build(BuildContext context) {
    final MediaQueryData media = MediaQuery.of(context);

    // A ceiling, not a target. The column below is mainAxisSize.min and the
    // embedded list shrink-wraps, so the panel is only as tall as what it
    // actually holds — an error or "no link" state is a few lines high, not
    // a near-full screen with a blank void underneath. It grows to this cap
    // for a full options list, then scrolls inside.
    final double maxHeight = media.size.height * 0.72;
    final double maxWidth = media.size.width > 620 ? 560 : media.size.width;

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: Stack(
        children: <Widget>[
          // Tapping outside dismisses, the way a sheet does. The dim itself
          // is drawn by the window (ShareDialogTheme's backgroundDimEnabled),
          // because a window-level dim is visible the moment the window
          // appears — before Flutter has painted anything. Drawing it here as
          // well would dim twice, so this layer is only the tap target.
          Positioned.fill(
            child: GestureDetector(
              onTap: _close,
              behavior: HitTestBehavior.opaque,
              child: const ColoredBox(color: Colors.transparent),
            ),
          ),
          SafeArea(
            child: Align(
              alignment: Alignment.bottomCenter,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: maxHeight,
                  maxWidth: maxWidth,
                ),
                // Absorbs taps so they don't fall through to the scrim.
                child: GestureDetector(
                  onTap: () {},
                  child: _PanelSurface(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        _PanelHeader(onClose: _close),
                        Flexible(child: _buildContent()),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildContent() {
    final AppLocalizations strings = AppLocalizations.of(context);

    if (!_resolved) {
      return const SizedBox(
        height: 160,
        child: Center(child: CircularProgressIndicator(strokeWidth: 2.5)),
      );
    }

    final String? url = _url;
    if (url == null) {
      // No usable link in the payload — including the malformed and unsafe
      // schemes IncomingUrl refuses. A small explanation and a way out, never
      // an empty panel or a spinner that never resolves.
      return _ShareMessage(
        icon: Icons.link_off_rounded,
        message: strings.incomingNoLinkFound,
        actionLabel: strings.shareClose,
        onAction: _close,
      );
    }

    // The real thing. Whether the site is supported is not decided here:
    // MediaPreviewPage runs the normal extraction and shows the existing
    // preparing/error states for every outcome.
    // embedded: no app bar of its own (the panel supplies the header) and a
    // shrink-wrapped body, so the panel height follows the content.
    return MediaPreviewPage(
      key: ValueKey<String>('$_shareGeneration|$url'),
      url: url,
      embedded: true,
      // So opening Fetchy after this share shows the same quality.
      onChoiceChanged: ShareHandoffService.instance.reportChoice,
    );
  }
}

/// "Fetchy  ✕" — the panel's own header. Deliberately the app's name: this is
/// ordinary Fetchy URL entry arriving by share, not a separate feature, and
/// nothing here is called Quick Fetch.
class _PanelHeader extends StatelessWidget {
  const _PanelHeader({required this.onClose});

  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final AppLocalizations strings = AppLocalizations.of(context);
    final ThemeData theme = Theme.of(context);

    return Padding(
      padding: const EdgeInsetsDirectional.only(
        start: AppSpacing.lg,
        end: AppSpacing.sm,
        top: AppSpacing.md,
        bottom: AppSpacing.xs,
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              strings.appName,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          IconButton(
            onPressed: onClose,
            icon: const Icon(Icons.close_rounded, size: 22),
            tooltip: strings.shareClose,
            visualDensity: VisualDensity.compact,
          ),
        ],
      ),
    );
  }
}

/// The rounded Fetchy surface the panel content sits on.
class _PanelSurface extends StatelessWidget {
  const _PanelSurface({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final FetchyTokens tokens = FetchyTokens.of(context);

    return Container(
      margin: const EdgeInsets.all(AppSpacing.sm),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        borderRadius: AppShape.sheet,
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: tokens.shadow.withValues(alpha: 0.28),
            blurRadius: 32,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }
}

/// A compact terminal state — used when there is nothing to preview at all.
class _ShareMessage extends StatelessWidget {
  const _ShareMessage({
    required this.icon,
    required this.message,
    required this.actionLabel,
    required this.onAction,
  });

  final IconData icon;
  final String message;
  final String actionLabel;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);

    return Padding(
      padding: const EdgeInsets.all(AppSpacing.xl),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(icon, size: 22, color: theme.colorScheme.onSurfaceVariant),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Text(message, style: theme.textTheme.bodyLarge),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.xl),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: FetchyTonalButton(
              label: actionLabel,
              expand: false,
              height: 44,
              onPressed: onAction,
            ),
          ),
        ],
      ),
    );
  }
}
