import '../downloader/extraction_error_mapper.dart';
import '../../core/domains/domain_matcher.dart';

/// Turns arbitrary incoming text — a share payload or the clipboard — into a
/// URL Fetchy can safely hand to its normal extraction pipeline.
///
/// This is the one place that decides whether text from *outside* the app is
/// worth acting on. It is deliberately dependency-free and Flutter-free so the
/// rules can be tested directly.
///
/// Only `http` and `https` are ever produced. Everything else a sharing app
/// might send — `javascript:`, `file:`, `content:`, `intent:`, `data:`, a bare
/// local path — simply never matches, so no rejection list has to be kept in
/// sync with an attacker's imagination.
class IncomingUrl {
  const IncomingUrl._();

  /// Matches an absolute http(s) URL inside surrounding prose. Stops at
  /// whitespace and at the quote/bracket characters that normally *enclose* a
  /// URL rather than belong to it.
  static final RegExp _pattern = RegExp(
    r'https?://[^\s<>"\x27`]+',
    caseSensitive: false,
  );

  /// A ceiling on what is worth parsing at all. Real media URLs are far
  /// shorter; anything past this is not a link someone meant to share.
  static const int _maxUrlLength = 2048;

  /// Characters that routinely trail a URL in a sentence and are not part of
  /// it: "watch this https://x.com/a." or "(https://x.com/a)".
  static const String _trailingNoise = '.,;:!?"’”>]}';

  /// The first usable http(s) URL in [text], or null when there is none.
  ///
  /// "First" is deliberate: a share containing several links is treated as one
  /// link plus noise, never as a playlist.
  static String? firstIn(String? text) {
    final String? source = text?.trim();
    if (source == null || source.isEmpty) return null;

    for (final RegExpMatch match in _pattern.allMatches(source)) {
      final String candidate = _trim(match.group(0)!);
      if (isWebUrl(candidate)) return candidate;
    }

    return null;
  }

  /// Whether [candidate] is an absolute web URL Fetchy could try to extract.
  ///
  /// Says nothing about whether the *site* is supported — that answer only
  /// comes from the extractor, and reporting it is the existing error
  /// pipeline's job.
  static bool isWebUrl(String? candidate) {
    final String? value = candidate?.trim();
    if (value == null || value.isEmpty) return false;
    if (value.length > _maxUrlLength) return false;

    final Uri? uri = Uri.tryParse(value);
    if (uri == null) return false;
    if (!uri.isAbsolute) return false;

    final String scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return false;

    // A host is what makes this fetchable at all, and a dot is what
    // distinguishes a real host from "http://localhost" or a typo.
    final String host = uri.host;
    if (host.isEmpty || !host.contains('.')) return false;
    if (host.startsWith('.') || host.endsWith('.')) return false;

    return true;
  }

  /// Whether a URL found in the **clipboard** should open the preview without
  /// the user asking.
  ///
  /// Deliberately stricter than [isWebUrl]. A share is an explicit choice —
  /// the user picked Fetchy — so any web URL is fair game there. The clipboard
  /// is not a choice: the user may have copied a news article, and hijacking
  /// the app for it would be worse than doing nothing. So auto-opening is
  /// limited to the platforms Fetchy actually advertises.
  ///
  /// To support auto-open for another site, add its domain to
  /// [_additionalAutoOpenDomains] — this is the single place that decides it.
  static bool isAutoOpenCandidate(String? candidate) {
    if (!isWebUrl(candidate)) return false;

    final String url = candidate!.trim();
    if (ExtractionErrorMapper.platformForUrl(url) != null) return true;

    final String host = Uri.tryParse(url)?.host ?? '';
    if (host.isEmpty) return false;

    return _additionalAutoOpenDomains.any(
      (String domain) => DomainMatcher.matches(host, domain),
    );
  }

  /// Platforms Fetchy supports that [ExtractionErrorMapper.platformForUrl]
  /// does not name — that helper exists to phrase error messages, not to
  /// gate this, so the remainder is listed here rather than by widening it.
  static const List<String> _additionalAutoOpenDomains = <String>[
    'snapchat.com',
  ];

  /// Drops sentence punctuation that the regex swept up. A closing bracket is
  /// only removed when nothing opened it inside the URL, so links that
  /// legitimately contain brackets survive.
  static String _trim(String raw) {
    String value = raw;

    while (value.isNotEmpty) {
      final String last = value[value.length - 1];

      if (last == ')' && _isBalanced(value, '(', ')')) break;
      if (last == ']' && _isBalanced(value, '[', ']')) break;
      if (!_trailingNoise.contains(last) && last != ')' && last != ']') break;

      value = value.substring(0, value.length - 1);
    }

    return value;
  }

  static bool _isBalanced(String value, String open, String close) {
    int depth = 0;
    for (int i = 0; i < value.length; i++) {
      if (value[i] == open) depth++;
      if (value[i] == close) depth--;
    }
    return depth == 0;
  }
}
