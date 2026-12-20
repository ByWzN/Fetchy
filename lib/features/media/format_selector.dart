import 'format_parser.dart';

/// How a format's bytes are delivered, as far as protocol preference cares.
enum _Delivery { direct, fragmented, unknown }

/// How a [FormatCandidate] was assembled from the raw format list.
enum FormatSourceKind {
  /// A single format that already contains both video and audio.
  combined,

  /// A video-only format paired with a separate audio-only format.
  /// Actually producing a playable file from this requires merging the
  /// two streams at download time — not implemented by this layer.
  merge,

  /// A video-only format with no usable audio-only format available to
  /// pair it with. Rare, but honestly represented rather than dropped.
  videoOnly,

  /// An audio-only format.
  audioOnly,
}

/// Which audio track a video is paired with when the two are downloaded
/// separately and merged.
///
/// It decides the file the user gets: an MP4 video merges into a real MP4
/// only with AAC (M4A) audio, and a WEBM video into WEBM only with WEBM audio
/// (Opus). Any other pairing still works, in an MKV.
enum AudioTrackPreference {
  /// The track that matches the video, so the file stays MP4 (or WEBM).
  automatic,

  /// AAC, the audio of M4A/MP4.
  aac,

  /// Opus, the audio of WEBM.
  opus;

  /// How it is saved in Download Options; null for [automatic].
  String? get wireValue => this == automatic ? null : name;

  static AudioTrackPreference fromWire(String? raw) {
    for (final AudioTrackPreference value in values) {
      if (value != automatic && value.name == raw) return value;
    }
    return automatic;
  }
}

/// A single user-facing candidate produced by [FormatSelector].
///
/// This never fabricates data: every field traces back to a real
/// [MediaFormat] returned by the extraction engine.
class FormatCandidate {
  const FormatCandidate._({
    required this.kind,
    required this.primary,
    this.audio,
  });

  factory FormatCandidate.combined(ParsedFormat format) {
    return FormatCandidate._(kind: FormatSourceKind.combined, primary: format);
  }

  factory FormatCandidate.merge({
    required ParsedFormat video,
    required ParsedFormat audio,
  }) {
    return FormatCandidate._(
      kind: FormatSourceKind.merge,
      primary: video,
      audio: audio,
    );
  }

  factory FormatCandidate.videoOnly(ParsedFormat format) {
    return FormatCandidate._(kind: FormatSourceKind.videoOnly, primary: format);
  }

  factory FormatCandidate.audioOnly(ParsedFormat format) {
    return FormatCandidate._(kind: FormatSourceKind.audioOnly, primary: format);
  }

  /// For [FormatSourceKind.combined] and [FormatSourceKind.videoOnly] and
  /// [FormatSourceKind.merge], this is the video-carrying format.
  /// For [FormatSourceKind.audioOnly], this is the audio format itself.
  final ParsedFormat primary;

  /// Only set for [FormatSourceKind.merge]: the audio-only format that
  /// would need to be merged with [primary] at download time.
  final ParsedFormat? audio;

  final FormatSourceKind kind;

  bool get requiresMerge => kind == FormatSourceKind.merge;
  bool get hasAudio => kind != FormatSourceKind.videoOnly;
  bool get hasVideo => kind != FormatSourceKind.audioOnly;

  int? get height => primary.height;
  int? get width => primary.width;
  double? get fps => primary.fps;
  String? get videoCodec => primary.videoCodec;
  int? get filesize => primary.filesize;

  String? get audioCodec {
    if (kind == FormatSourceKind.merge) return audio?.audioCodec;
    return primary.audioCodec;
  }

  @override
  String toString() {
    switch (kind) {
      case FormatSourceKind.combined:
        return 'combined(${primary.formatId})';
      case FormatSourceKind.videoOnly:
        return 'videoOnly(${primary.formatId})';
      case FormatSourceKind.audioOnly:
        return 'audioOnly(${primary.formatId})';
      case FormatSourceKind.merge:
        return 'merge(video: ${primary.formatId}, audio: ${audio?.formatId})';
    }
  }
}

/// Normal-mode candidate set: a small, fixed shape the future Normal-mode
/// UI can render directly (Best, 1080p, 720p, 480p, Audio).
class NormalModeCandidates {
  const NormalModeCandidates({
    required this.best,
    required this.byHeight,
    required this.audio,
  });

  final FormatCandidate? best;

  /// Keyed by the requested target height (e.g. 1080, 720, 480). A null
  /// value means no usable video format exists near that height.
  final Map<int, FormatCandidate?> byHeight;

  final FormatCandidate? audio;
}

/// Consumes a [ParsedFormatCollection] and produces deterministic,
/// platform-agnostic selection candidates.
///
/// This layer never ranks by format ordering, never invents bitrate
/// values, and never reads [ParsedFormatCollection.nonDownloadable] —
/// non-downloadable formats can never surface as a candidate.
class FormatSelector {
  const FormatSelector._();

  static const List<int> defaultNormalModeHeights = <int>[1080, 720, 480];

  /// The single best available video option. Prefers a combined
  /// (video+audio) format, but switches to a video-only + audio-only pair
  /// when the video-only track is genuinely higher quality than anything
  /// combined offers — the common case where progressive formats cap out
  /// lower than adaptive/DASH formats.
  static FormatCandidate? selectBest(
    ParsedFormatCollection formats, {
    AudioTrackPreference audioTrack = AudioTrackPreference.automatic,
  }) {
    final ParsedFormat? bestCombined = _bestOf(
      formats.videoAndAudio,
      _compareVideoQuality,
    );
    final ParsedFormat? bestVideoOnly = _bestOf(
      formats.videoOnly,
      _compareVideoQuality,
    );
    final ParsedFormat? bestAudio = _bestOf(
      formats.audioOnly,
      _compareAudioQuality,
    );

    final bool videoOnlyIsBetter =
        bestVideoOnly != null &&
        (bestCombined == null ||
            _compareVideoQuality(bestVideoOnly, bestCombined) > 0);

    if (videoOnlyIsBetter && bestAudio != null) {
      return FormatCandidate.merge(
        video: bestVideoOnly,
        audio: pairAudio(bestVideoOnly, formats.audioOnly, preference: audioTrack)!,
      );
    }

    if (bestCombined != null) {
      return FormatCandidate.combined(bestCombined);
    }

    if (bestVideoOnly != null) {
      // Video exists but no audio-only track to pair it with. Represent
      // this honestly rather than silently dropping the best video option.
      return FormatCandidate.videoOnly(bestVideoOnly);
    }

    return null;
  }

  /// The video option closest to [targetHeight], considering both
  /// combined and video-only+audio candidates and picking whichever is
  /// nearer. Ties prefer the combined format, since it needs no merge.
  static FormatCandidate? selectAroundHeight(
    ParsedFormatCollection formats,
    int targetHeight, {
    AudioTrackPreference audioTrack = AudioTrackPreference.automatic,
  }) {
    final ParsedFormat? closestCombined = _closestByHeight(
      formats.videoAndAudio,
      targetHeight,
    );
    final ParsedFormat? closestVideoOnly = _closestByHeight(
      formats.videoOnly,
      targetHeight,
    );
    final ParsedFormat? bestAudio = _bestOf(
      formats.audioOnly,
      _compareAudioQuality,
    );

    final int? combinedDistance = closestCombined?.height == null
        ? null
        : (closestCombined!.height! - targetHeight).abs();
    final int? videoOnlyDistance = closestVideoOnly?.height == null
        ? null
        : (closestVideoOnly!.height! - targetHeight).abs();

    final bool preferVideoOnly =
        closestVideoOnly != null &&
        bestAudio != null &&
        (combinedDistance == null ||
            videoOnlyDistance! < combinedDistance ||
            (videoOnlyDistance == combinedDistance &&
                _compareVideoQuality(closestVideoOnly, closestCombined!) > 0));

    if (preferVideoOnly) {
      return FormatCandidate.merge(
        video: closestVideoOnly,
        audio: pairAudio(closestVideoOnly, formats.audioOnly, preference: audioTrack)!,
      );
    }

    if (closestCombined != null) {
      return FormatCandidate.combined(closestCombined);
    }

    if (closestVideoOnly != null) {
      return FormatCandidate.videoOnly(closestVideoOnly);
    }

    return null;
  }

  /// The audio track to merge with [video].
  ///
  /// The best of the tracks [preference] asks for — for
  /// [AudioTrackPreference.automatic], the ones in [video]'s own container
  /// family, which is what keeps an MP4 an MP4. When none of those exist, the
  /// best track of any kind, exactly as before: a preference never costs the
  /// video its audio. Null only when [audio] is empty.
  static ParsedFormat? pairAudio(
    ParsedFormat video,
    List<ParsedFormat> audio, {
    AudioTrackPreference preference = AudioTrackPreference.automatic,
  }) {
    final bool Function(ParsedFormat)? wanted = switch (preference) {
      AudioTrackPreference.aac => isAacAudio,
      AudioTrackPreference.opus => isOpusAudio,
      AudioTrackPreference.automatic when isMp4Family(video.extension) =>
        (ParsedFormat f) => isMp4Family(f.extension),
      AudioTrackPreference.automatic when isWebmFamily(video.extension) =>
        (ParsedFormat f) => isWebmFamily(f.extension),
      AudioTrackPreference.automatic => null,
    };
    if (wanted != null) {
      final ParsedFormat? match = _bestOf(
        audio.where(wanted).toList(growable: false),
        _compareAudioQuality,
      );
      if (match != null) return match;
    }
    return _bestOf(audio, _compareAudioQuality);
  }

  /// The container of the file [candidate] produces: "mp4", "webm" or "mkv"
  /// for a merge, following the same rule the download is run with (see
  /// `DownloadSelection.requestOptions`), and the format's own extension
  /// otherwise. What the app shows as the format is always this, so it can
  /// never say MP4 and deliver something else.
  static String? outputContainerOf(FormatCandidate candidate) {
    if (candidate.kind != FormatSourceKind.merge) {
      final String? extension = candidate.primary.extension?.trim().toLowerCase();
      return (extension == null || extension.isEmpty) ? null : extension;
    }
    final String? video = candidate.primary.extension;
    final String? audio = candidate.audio?.extension;
    if (isMp4Family(video) && isMp4Family(audio)) return 'mp4';
    if (isWebmFamily(video) && isWebmFamily(audio)) return 'webm';
    // Anything else merges cleanly only into Matroska.
    return 'mkv';
  }

  static bool isMp4Family(String? extension) =>
      const <String>{'mp4', 'm4a', 'm4v', 'mov'}.contains(extension?.trim().toLowerCase());

  static bool isWebmFamily(String? extension) =>
      const <String>{'webm', 'weba'}.contains(extension?.trim().toLowerCase());

  /// AAC audio. A track whose codec was not reported counts by its container.
  static bool isAacAudio(ParsedFormat format) {
    final String codec = format.audioCodec?.trim().toLowerCase() ?? '';
    if (codec.isEmpty || codec == 'none') return isMp4Family(format.extension);
    return codec.startsWith('mp4a') || codec.startsWith('aac');
  }

  static bool isOpusAudio(ParsedFormat format) =>
      (format.audioCodec?.trim().toLowerCase() ?? '').startsWith('opus');

  /// The best available audio-only option.
  static FormatCandidate? selectAudioOnly(ParsedFormatCollection formats) {
    final ParsedFormat? best = _bestOf(formats.audioOnly, _compareAudioQuality);
    if (best == null) return null;
    return FormatCandidate.audioOnly(best);
  }

  /// Convenience bundle for a Normal-mode selector UI: best, a fixed set
  /// of target heights, and audio — each independently computed.
  static NormalModeCandidates selectNormalModeCandidates(
    ParsedFormatCollection formats, {
    List<int> heights = defaultNormalModeHeights,
  }) {
    final Map<int, FormatCandidate?> byHeight = <int, FormatCandidate?>{
      for (final int height in heights)
        height: selectAroundHeight(formats, height),
    };

    return NormalModeCandidates(
      best: selectBest(formats),
      byHeight: byHeight,
      audio: selectAudioOnly(formats),
    );
  }

  static ParsedFormat? _closestByHeight(
    List<ParsedFormat> formats,
    int targetHeight,
  ) {
    ParsedFormat? closest;
    int? closestDistance;

    for (final ParsedFormat format in formats) {
      final int? height = format.height;
      if (height == null) continue;

      final int distance = (height - targetHeight).abs();
      final bool isCloser =
          closestDistance == null || distance < closestDistance;
      final bool isTieButBetter =
          distance == closestDistance &&
          closest != null &&
          _compareVideoQuality(format, closest) > 0;

      if (isCloser || isTieButBetter) {
        closest = format;
        closestDistance = distance;
      }
    }

    return closest;
  }

  static ParsedFormat? _bestOf(
    List<ParsedFormat> formats,
    int Function(ParsedFormat a, ParsedFormat b) compare,
  ) {
    ParsedFormat? best;
    for (final ParsedFormat format in formats) {
      if (best == null || compare(format, best) > 0) {
        best = format;
      }
    }
    return best;
  }

  /// Positive when [a] is the better video candidate than [b].
  /// Compares real signals only — never invents a bitrate.
  static int _compareVideoQuality(ParsedFormat a, ParsedFormat b) {
    final int heightCompare = (a.height ?? -1).compareTo(b.height ?? -1);
    if (heightCompare != 0) return heightCompare;

    final int widthCompare = (a.width ?? -1).compareTo(b.width ?? -1);
    if (widthCompare != 0) return widthCompare;

    final int fpsCompare = (a.fps ?? -1.0).compareTo(b.fps ?? -1.0);
    if (fpsCompare != 0) return fpsCompare;

    // Same picture: the H.264 MP4 over a WEBM. See [_mp4Preference].
    final int? containerPreference = _mp4Preference(a, b);
    if (containerPreference != null) return containerPreference;

    // Same picture, two deliveries: prefer the direct one, and do not let
    // their bitrates decide. See [_directProtocolPreference].
    final int? protocolPreference = _directProtocolPreference(a, b);
    if (protocolPreference != null) return protocolPreference;

    // videoBitrate is essentially always null with the current engine
    // (the library exposes no vbr field); totalBitrate is used only as a
    // ranking signal here, never surfaced to the caller as videoBitrate.
    final double aBitrate = a.videoBitrate ?? a.totalBitrate ?? -1.0;
    final double bBitrate = b.videoBitrate ?? b.totalBitrate ?? -1.0;
    final int bitrateCompare = aBitrate.compareTo(bBitrate);
    if (bitrateCompare != 0) return bitrateCompare;

    final int filesizeCompare = (a.filesize ?? -1).compareTo(b.filesize ?? -1);
    if (filesizeCompare != 0) return filesizeCompare;

    // Final deterministic tiebreaker so results never depend on the
    // engine's original ordering.
    return (a.formatId ?? '').compareTo(b.formatId ?? '');
  }


  /// Prefers an H.264 MP4 over a WEBM when the two are the same picture —
  /// same height, width and fps, already compared — so that the file the
  /// user gets is a real MP4 whenever one exists at that quality.
  ///
  /// Deliberately narrow:
  ///
  ///  * **H.264 only.** AV1 is also MP4, but phones without a hardware AV1
  ///    decoder stutter on it at high qualities; AV1 against VP9 is left to
  ///    the bitrate, as before. A quality offered only as WEBM stays WEBM, and
  ///    says so.
  ///  * **Same dynamic range.** Never trade HDR for SDR to get a container.
  ///  * **Against VP9, or anything WEBM.** VP9 counts in whatever container
  ///    it arrives, so that the H.264 MP4 beats every VP9 copy of the same
  ///    picture outright and the result cannot depend on the list's order.
  static int? _mp4Preference(ParsedFormat a, ParsedFormat b) {
    bool h264Mp4(ParsedFormat f) =>
        isMp4Family(f.extension) && codecFamilyOf(f.videoCodec) == 'avc';
    final bool aMp4 = h264Mp4(a);
    final bool bMp4 = h264Mp4(b);
    if (aMp4 == bMp4) return null;
    final ParsedFormat other = aMp4 ? b : a;
    // VP9 in any container: YouTube also serves VP9 over HLS labelled "mp4"
    // (609 at 720p). Leaving that pair to the bitrate made the order circular
    // — H.264 beat the VP9 WEBM, the WEBM beat the HLS VP9 (direct wins), and
    // the HLS VP9 beat H.264 on its inflated manifest bitrate — so whichever
    // came last in the list won, and 720p came out WEBM next to a real MP4.
    if (!isWebmFamily(other.extension) &&
        codecFamilyOf(other.videoCodec) != 'vp9') {
      return null;
    }
    if (_normalizedRange(a.dynamicRange) != _normalizedRange(b.dynamicRange)) {
      return null;
    }
    return aMp4 ? 1 : -1;
  }

  /// Prefers a direct (`https`/`http`) format over a fragmented one
  /// (`m3u8*`, `dash`, ...) when the two are the *same picture delivered two
  /// ways*, and suppresses the bitrate comparison for that pair. Returns null
  /// — meaning "not my call, carry on down the chain" — for everything else.
  ///
  /// Only reached once height, width and fps have already compared equal.
  ///
  /// ## Why bitrate cannot decide this pair
  ///
  /// The two numbers do not measure the same thing. A fragmented format's
  /// `tbr` is the manifest's advertised *peak* bandwidth; a direct format's is
  /// the stream's real *average*. Measured on one YouTube video with this
  /// project's own engine:
  ///
  ///   480p  HLS 231 tbr 700.633  vs  HTTPS 135 tbr 155.024  (4.5x)
  ///   1080p HLS 270 tbr 2257.982 vs  HTTPS 137 tbr  806.243  (2.8x)
  ///
  /// Both pairs are 854x480 / 1920x1080, 25 fps, the same AVC profile and
  /// level, SDR. Downloading HLS 231 produced 33,731,696 bytes against the
  /// 33,582,862 HTTPS 135 advertises — 0.44% apart, so the 4.5x advantage was
  /// never real. Comparing those bitrates simply picked whichever manifest
  /// advertised loudest, and cost 14 s against ~2-3 s for the same media.
  ///
  /// ## Why each condition is required
  ///
  ///  * **Same codec family** — AV1 at 480p (397) is not a substitute for AVC
  ///    (135/231): different decode cost and downstream compatibility. Codec
  ///    ranking itself is left exactly as it was.
  ///  * **Same dynamic range** — never trade HDR for SDR to save time.
  ///  * **A known size on the direct side** — the only thing here that stands
  ///    in for "this is a finite, non-live stream". Fetchy has no `is_live`
  ///    signal to consult, and inventing one is out of scope; a live edge
  ///    exposes no sized direct counterpart, so this keeps live untouched
  ///    while also guaranteeing the format switched *to* is the one whose size
  ///    the app can state exactly.
  ///
  /// Same-protocol pairs never reach a preference here, so ordering inside one
  /// protocol is unchanged.
  static int? _directProtocolPreference(ParsedFormat a, ParsedFormat b) {
    final _Delivery deliveryA = _deliveryOf(a.protocol);
    final _Delivery deliveryB = _deliveryOf(b.protocol);

    // Only a direct-vs-fragmented pair is in question.
    if (deliveryA == deliveryB) return null;
    if (deliveryA == _Delivery.unknown || deliveryB == _Delivery.unknown) {
      return null;
    }

    final String? familyA = codecFamilyOf(a.videoCodec);
    final String? familyB = codecFamilyOf(b.videoCodec);
    if (familyA == null || familyB == null || familyA != familyB) return null;

    if (_normalizedRange(a.dynamicRange) != _normalizedRange(b.dynamicRange)) {
      return null;
    }

    final ParsedFormat direct = deliveryA == _Delivery.direct ? a : b;
    if (direct.filesize == null && direct.filesizeApprox == null) return null;

    return deliveryA == _Delivery.direct ? 1 : -1;
  }

  /// How the stream is delivered, from the protocol the extractor reported.
  /// Deliberately small: anything unrecognised is [_Delivery.unknown] and
  /// takes no part in the preference.
  static _Delivery _deliveryOf(String? protocol) {
    final String value = protocol?.trim().toLowerCase() ?? '';
    if (value.isEmpty) return _Delivery.unknown;

    if (value == 'https' || value == 'http') return _Delivery.direct;

    if (value.startsWith('m3u8') ||
        value.startsWith('dash') ||
        value == 'http_dash_segments' ||
        value == 'ism' ||
        value == 'f4m' ||
        value.contains('_frag')) {
      return _Delivery.fragmented;
    }

    return _Delivery.unknown;
  }

  /// The codec family behind an engine codec string ("avc1.640028" -> "avc").
  /// Null when nothing recognisable was reported, which keeps such a format
  /// out of the protocol preference — and out of the user-facing codec
  /// choices — entirely.
  ///
  /// The single place codec identity is derived from the extracted formats:
  /// the protocol tie-break below and the Advanced "Video Codec" option both
  /// read it, so they can never disagree about what a format is.
  static String? codecFamilyOf(String? codec) {
    final String value = codec?.trim().toLowerCase() ?? '';
    if (value.isEmpty || value == 'none') return null;

    if (value.startsWith('avc') || value.startsWith('h264') ||
        value.startsWith('x264')) {
      return 'avc';
    }
    if (value.startsWith('av01') || value.startsWith('av1')) return 'av1';
    if (value.startsWith('vp09') || value.startsWith('vp9')) return 'vp9';
    if (value.startsWith('vp08') || value.startsWith('vp8')) return 'vp8';
    if (value.startsWith('hev') || value.startsWith('hvc') ||
        value.startsWith('h265') || value.startsWith('hevc')) {
      return 'hevc';
    }
    return null;
  }

  /// "SDR"/"sdr" compare equal; two unreported ranges also compare equal,
  /// since neither claims anything the other contradicts.
  static String? _normalizedRange(String? dynamicRange) {
    final String value = dynamicRange?.trim().toLowerCase() ?? '';
    return value.isEmpty ? null : value;
  }

  /// Positive when [a] is the better audio candidate than [b].
  static int _compareAudioQuality(ParsedFormat a, ParsedFormat b) {
    final double aBitrate = a.audioBitrate ?? a.totalBitrate ?? -1.0;
    final double bBitrate = b.audioBitrate ?? b.totalBitrate ?? -1.0;
    final int bitrateCompare = aBitrate.compareTo(bBitrate);
    if (bitrateCompare != 0) return bitrateCompare;

    final int filesizeCompare = (a.filesize ?? -1).compareTo(b.filesize ?? -1);
    if (filesizeCompare != 0) return filesizeCompare;

    return (a.formatId ?? '').compareTo(b.formatId ?? '');
  }
}
