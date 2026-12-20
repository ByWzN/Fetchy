/// The quality the user picked in a media preview, in a form that can travel
/// between Flutter engines: the share panel reports it, and Home opens the
/// same media with it (see ShareHandoffService).
///
/// Deliberately only what the preview's own chips choose: video or audio
/// only, the video height, and the audio format. The Download Options sheet
/// (filename, subtitles, codec preferences, an exact Advanced format, audio
/// metadata, artwork) does not travel. Applied by MediaPreview only where the
/// media on screen really offers it, so it can never select something the
/// user did not see.
class PreviewChoice {
  const PreviewChoice({
    required this.audioOnly,
    this.height,
    this.audioLabel,
    this.extractionToken,
  });

  /// Video + audio when false.
  final bool audioOnly;

  /// The height of the video quality on screen (an Advanced pick's, when one
  /// is active), or null when it has none.
  final int? height;

  /// The audio format chip on screen ("M4A", "MP3", ...). Unique within one
  /// media's catalog.
  final String? audioLabel;

  /// Which extraction this choice was made on, so a late report from an older
  /// preview never lands on a newer one.
  final String? extractionToken;

  Map<String, Object?> toMap() => <String, Object?>{
    'audioOnly': audioOnly,
    if (height != null) 'height': height,
    if (audioLabel != null) 'audioLabel': audioLabel,
    if (extractionToken != null) 'extractionToken': extractionToken,
  };

  /// Null for anything that is not a well-formed choice.
  static PreviewChoice? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final Object? audioOnly = raw['audioOnly'];
    if (audioOnly is! bool) return null;
    final Object? height = raw['height'];
    final Object? audioLabel = raw['audioLabel'];
    final Object? token = raw['extractionToken'];
    return PreviewChoice(
      audioOnly: audioOnly,
      height: height is int && height > 0 ? height : null,
      audioLabel: audioLabel is String && audioLabel.isNotEmpty ? audioLabel : null,
      extractionToken: token is String && token.isNotEmpty ? token : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is PreviewChoice &&
      other.audioOnly == audioOnly &&
      other.height == height &&
      other.audioLabel == audioLabel &&
      other.extractionToken == extractionToken;

  @override
  int get hashCode => Object.hash(audioOnly, height, audioLabel, extractionToken);
}
