import 'package:flutter/material.dart';

import '../../../../app/theme/app_dimens.dart';
import '../../../../app/theme/fetchy_tokens.dart';

/// The small square preview image used wherever a download is listed.
///
/// Extracted from the History row so the active-download card can show the
/// identical thing. That matters beyond consistency: Flutter's image cache is
/// keyed by URL, so the picture the media preview already loaded is reused
/// here rather than fetched a second time.
///
/// Falls back to a media-type glyph when there is no thumbnail, when the URL
/// fails to load, or for audio that never had one.
class MediaThumbnail extends StatelessWidget {
  const MediaThumbnail({
    super.key,
    required this.url,
    required this.isAudio,
    this.size = 54,
  });

  final String? url;
  final bool isAudio;
  final double size;

  @override
  Widget build(BuildContext context) {
    final ColorScheme colorScheme = Theme.of(context).colorScheme;
    final FetchyTokens tokens = FetchyTokens.of(context);

    final Widget placeholder = Center(
      child: Icon(
        isAudio ? Icons.audiotrack_rounded : Icons.movie_outlined,
        color: colorScheme.onSurfaceVariant,
        size: size * 0.4,
      ),
    );

    return ClipRRect(
      borderRadius: AppShape.control,
      child: Container(
        width: size,
        height: size,
        color: tokens.surfaceSunken,
        child: url == null
            ? placeholder
            : Image.network(
                url!,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => placeholder,
                loadingBuilder:
                    (
                      BuildContext context,
                      Widget child,
                      ImageChunkEvent? progress,
                    ) {
                      if (progress == null) return child;
                      return Center(
                        child: SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      );
                    },
              ),
      ),
    );
  }
}
