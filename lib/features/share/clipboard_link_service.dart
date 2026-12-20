import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'incoming_url.dart';

/// Reads the clipboard **once**, when Fetchy comes to the foreground, and only
/// to answer one question: is there a link in it the user has not already been
/// offered?
///
/// Privacy model, deliberately narrow:
///  - the clipboard is read only from [consumeNewLink], which callers invoke
///    on resume — never on a timer, never from a service, never in the
///    background, and never while Fetchy is not the foreground app,
///  - nothing that is read is stored. What survives is a small, bounded set of
///    *fingerprints* (see [_fingerprintOf]) — integers, never text — used for
///    one purpose: not re-offering a link the user has already been shown. It
///    is persisted so that holds across restarts,
///  - text that is not a supported link is discarded on the spot and never
///    recorded, reported, or sent anywhere.
///
/// There is no clipboard history here and no way to reconstruct one: a
/// fingerprint answers "have I offered this before?" and nothing else.
class ClipboardLinkService {
  ClipboardLinkService._();

  static final ClipboardLinkService instance = ClipboardLinkService._();

  /// Fingerprints of links already offered, newest last. A list of integers
  /// rendered as strings, because [SharedPreferences] has no integer-list.
  static const String _handledKey = 'fetchy.clipboard.handledFingerprints.v2';

  /// The single-slot key this replaced. Read once, so a link already offered
  /// before an app update is not offered again after it.
  static const String _legacyLastHandledKey =
      'fetchy.clipboard.lastHandledFingerprint';

  /// Enough to cover the handful of links anyone copies around one session,
  /// and small enough to stay a trivial preference value. The oldest is
  /// forgotten first; being re-offered a link from twenty links ago is a
  /// non-event.
  static const int _maxRemembered = 16;

  /// Mirror of the persisted set, kept in insertion order so the oldest can be
  /// dropped. Loaded once per process.
  final List<int> _handled = <int>[];
  bool _loadedFromStorage = false;

  /// Guards against two resume events racing into overlapping reads.
  bool _reading = false;

  /// Returns a supported media URL from the current clipboard, or null.
  ///
  /// Null covers every uninteresting case — empty clipboard, plain text, an
  /// unsupported site, a link already offered, or one already sitting in the
  /// field — and callers are expected to do nothing at all when they get it,
  /// including showing no message. A clipboard holding ordinary text is
  /// normal, not an error.
  ///
  /// [currentFieldText] is whatever the URL field holds right now. When it
  /// already contains this same link there is nothing to insert and nothing to
  /// announce, but the link is still recorded as offered — so clearing the
  /// field later cannot make it reappear.
  ///
  /// This never extracts, never prefetches and never fetches. It answers a
  /// question; acting on the answer is the caller's business.
  Future<String?> consumeNewLink({String? currentFieldText}) async {
    if (_reading) return null;
    _reading = true;

    try {
      final ClipboardData? data = await Clipboard.getData(Clipboard.kTextPlain);
      final String? text = data?.text;
      if (text == null || text.isEmpty) return null;

      final String? url = IncomingUrl.firstIn(text);
      if (url == null) return null;

      // Auto-detection is reserved for links Fetchy actually handles — see
      // IncomingUrl.isAutoOpenCandidate for why this is stricter than a
      // shared link.
      if (!IncomingUrl.isAutoOpenCandidate(url)) return null;

      // Identity is the *normalised* link, so the same video copied twice in
      // textually different forms counts once.
      final int fingerprint = _fingerprintOf(url);

      await _load();
      if (_handled.contains(fingerprint)) return null;

      // Recorded the moment it is recognised — before it is handed over, and
      // regardless of what the caller then does with it. Nothing downstream
      // reports back, and "the user cleared the field" is not a reason to
      // offer the same link again.
      await _remember(fingerprint);

      // Already in the field: remembered above, so it will not come back, but
      // there is nothing to insert and no note to show.
      if (_fieldAlreadyHolds(currentFieldText, fingerprint)) return null;

      return url;
    } on PlatformException {
      // A denied or unavailable clipboard is not a failure worth surfacing:
      // the feature is a convenience, and its absence is silence.
      return null;
    } on MissingPluginException {
      return null;
    } finally {
      _reading = false;
    }
  }

  /// The clipboard, read because the user explicitly asked for it.
  ///
  /// Deliberately *not* [consumeNewLink]. That one answers "is there something
  /// here worth offering unprompted?", and its remembered set exists to stop
  /// Fetchy proposing the same link over and over by itself. A paste is the
  /// opposite situation: the user asked. So nothing is deduplicated, nothing is
  /// remembered, and a link already offered passively still pastes.
  ///
  /// Returns the first web URL in the clipboard when there is one, plus the raw
  /// text, so the caller can paste ordinary content exactly as any paste button
  /// would. Any web URL counts here, not only the platforms passive detection
  /// restricts itself to: refusing to paste a link the user deliberately
  /// pasted would be worse than letting extraction report an unsupported site
  /// through the normal error path.
  Future<({String? url, String? text})> readForPaste() async {
    const ({String? url, String? text}) nothing = (url: null, text: null);

    try {
      final ClipboardData? data = await Clipboard.getData(Clipboard.kTextPlain);
      final String? text = data?.text;
      if (text == null || text.isEmpty) return nothing;

      return (url: IncomingUrl.firstIn(text), text: text);
    } on PlatformException {
      return nothing;
    } on MissingPluginException {
      return nothing;
    }
  }

  /// Whether the field already holds the same link, compared after
  /// normalisation so a trailing slash or different capitalisation still
  /// counts as the same.
  bool _fieldAlreadyHolds(String? fieldText, int fingerprint) {
    final String value = fieldText?.trim() ?? '';
    if (value.isEmpty) return false;

    final String? fieldUrl = IncomingUrl.firstIn(value);
    if (fieldUrl == null) return false;

    return _fingerprintOf(fieldUrl) == fingerprint;
  }

  /// Loads the remembered fingerprints once per process, migrating the old
  /// single-slot value if that is all there is.
  Future<void> _load() async {
    if (_loadedFromStorage) return;
    _loadedFromStorage = true;

    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final List<String>? stored = prefs.getStringList(_handledKey);

      if (stored != null) {
        _handled
          ..clear()
          ..addAll(stored.map(int.tryParse).whereType<int>());
        return;
      }

      final int? legacy = prefs.getInt(_legacyLastHandledKey);
      if (legacy != null) _handled.add(legacy);
    } catch (_) {
      // Unavailable preferences only cost the cross-restart memory; the
      // in-session guard still works.
    }
  }

  Future<void> _remember(int fingerprint) async {
    _handled
      ..remove(fingerprint)
      ..add(fingerprint);
    while (_handled.length > _maxRemembered) {
      _handled.removeAt(0);
    }

    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(
        _handledKey,
        _handled.map((int value) => value.toString()).toList(growable: false),
      );
    } catch (_) {
      // Not being able to remember across restarts is a degraded
      // convenience, never a failure worth surfacing.
    }
  }

  /// Drops the cached fingerprints so the next call re-reads storage. Only for
  /// tests — nothing in the app needs to replay a clipboard link.
  void resetForTesting() {
    _handled.clear();
    _loadedFromStorage = false;
  }

  /// The identity of a link for "have I offered this already?".
  ///
  /// Normalised first so forms that mean the same thing agree: scheme and host
  /// lower-cased, a trailing slash dropped, the fragment ignored, query
  /// parameters sorted, and the share/analytics parameters that differ between
  /// two copies of the same link removed. Only this derived key is
  /// fingerprinted — the normalisation never touches the URL handed back to
  /// the caller, which stays exactly as it was copied.
  static int _fingerprintOf(String url) => _fingerprint(_normalizedKey(url));

  /// Parameters that identify *where a link was copied from* rather than what
  /// it points at. Dropping them is what makes the same video copied from an
  /// app and from a browser count as one link.
  ///
  /// Deliberately an exact-match allowlist of parameters with a known tracking
  /// meaning, never a prefix rule. The failure this avoids is worse than a
  /// missed de-duplication: erasing a parameter that actually selects content
  /// would make two different resources share one clipboard identity, and the
  /// second one would then be silently ignored. `ref`, `ref_src` and `ref_url`
  /// were removed for exactly that reason — `ref` in particular is used as a
  /// real parameter by plenty of sites, and no platform-specific justification
  /// for stripping it is documented here.
  static const Set<String> _trackingParams = <String>{
    'si', // YouTube share link
    'feature', // YouTube ("share", "youtu.be", ...)
    'fbclid', // Facebook click id
    'gclid', // Google Ads click id
    'igshid', // Instagram share id
  };

  static String _normalizedKey(String url) {
    final String trimmed = url.trim();
    final Uri? uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.isAbsolute) return trimmed.toLowerCase();

    String path = uri.path;
    if (path.length > 1 && path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }

    final List<String> pairs = uri.queryParameters.entries
        .where((MapEntry<String, String> entry) {
          final String name = entry.key.toLowerCase();
          return !_trackingParams.contains(name) && !name.startsWith('utm_');
        })
        .map((MapEntry<String, String> entry) => '${entry.key}=${entry.value}')
        .toList()
      ..sort();

    final String query = pairs.isEmpty ? '' : '?${pairs.join('&')}';
    return '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}$path$query';
  }

  /// FNV-1a over the normalised link. A fixed-width number is enough to answer
  /// "have I offered this one", and unlike the URL itself it is not readable
  /// clipboard content being kept around.
  ///
  /// Written out by hand, and that matters: this value is **persisted**, so it
  /// has to mean the same thing in every future run of the app. Dart makes no
  /// promise that `String.hashCode`, `Object.hash` or any other runtime hash is
  /// stable between executions, so none of them may be used here — a changed
  /// value would make every remembered link look new again. FNV-1a is plain
  /// arithmetic over code units: same input, same number, forever. A unit test
  /// pins a known value to keep it that way.
  static int _fingerprint(String value) {
    int hash = 0x811c9dc5;
    for (int i = 0; i < value.length; i++) {
      hash ^= value.codeUnitAt(i);
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    return hash;
  }
}
