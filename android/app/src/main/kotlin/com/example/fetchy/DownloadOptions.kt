// android/app/src/main/kotlin/com/example/fetchy/DownloadOptions.kt
package com.example.fetchy

/// What the user set in the Download Options sheet, if anything. Every
/// field is independently optional — this only ever adds to the default
/// download behavior, never replaces it. Absent/malformed input degrades
/// to [NONE], the exact same as not having Download Options at all.
data class DownloadOptions(
    /// Video mode only: a custom base filename (no extension) to use
    /// instead of the source title. Applied via yt-dlp's own `-o` output
    /// template — no post-processing involved.
    val filename: String?,
    /// Audio mode only: metadata to embed via [DownloadPostProcessor].
    /// Each is independently optional — an unset field means "leave
    /// whatever the source already has," never "clear it."
    val audioTitle: String?,
    val audioArtist: String?,
    val audioAlbum: String?,
    /// A local file path — already materialized (custom image copied from
    /// its SAF Uri) or already downloaded (source thumbnail fetched from
    /// its extraction-provided URL) by the Dart-side Download Options
    /// sheet before Save was pressed. Never a content:// Uri or remote URL
    /// here: by the time this reaches native, the "pick vs. pull" decision
    /// is already resolved to one concrete local file, so
    /// [DownloadPostProcessor] never needs to know which source it came
    /// from or perform any network/SAF access itself.
    val artworkImagePath: String?,
    /// Video mode only: the real yt-dlp language code (e.g. "en", "ar") of
    /// the subtitle/caption track to embed, from the actual `subtitles`/
    /// `automatic_captions` this media reported — never invented. Null
    /// means no subtitles at all, the same as not having this feature.
    val subtitleLanguage: String?,
    /// True when [subtitleLanguage] came from `automatic_captions` rather
    /// than `subtitles` — decides `--write-auto-subs` vs `--write-subs`.
    val subtitleIsAutomatic: Boolean,
    /// Audio mode only: convert the downloaded audio to this format with
    /// yt-dlp's own extract-audio step and the bundled FFmpeg. Only ever one
    /// of [CONVERTIBLE_AUDIO_FORMATS]; null means no conversion.
    val audioConvertFormat: String? = null,
    /// The constant bitrate [audioConvertFormat] is encoded at, in kbps,
    /// within [CONVERT_BITRATE_RANGE_KBPS]; null leaves yt-dlp's default.
    val audioConvertBitrateKbps: Int? = null,
    /// The media's length, for [expectedConvertedBytes].
    val audioConvertDurationSeconds: Long? = null,
    /// Video mode only: the container a merged download is written in, one
    /// of [MERGE_CONTAINERS] — the one the app showed the user. Null leaves
    /// it to yt-dlp, as for any single-file download.
    val mergeOutputFormat: String? = null
) {
    val hasAudioMetadata: Boolean
        get() = audioTitle != null || audioArtist != null || audioAlbum != null

    val hasArtwork: Boolean
        get() = artworkImagePath != null

    /// How big the converted file will be: a constant bitrate over the
    /// duration. Null unless both are known, and then the conversion's
    /// progress cannot be told.
    val expectedConvertedBytes: Long?
        get() {
            if (audioConvertFormat == null) return null
            val kbps = audioConvertBitrateKbps ?: return null
            val seconds = audioConvertDurationSeconds ?: return null
            return kbps * 125L * seconds
        }

    /// The yt-dlp options that make the conversion, as (option, value)
    /// pairs; empty when there is none. `-x` replaces the downloaded stream
    /// with the converted file, which yt-dlp then reports as
    /// `[ExtractAudio] Destination:` — see [EXTRACT_AUDIO_DESTINATION_REGEX].
    fun conversionArguments(): List<Pair<String, String?>> {
        val format = audioConvertFormat ?: return emptyList()
        return buildList {
            add("-x" to null)
            add("--audio-format" to format)
            audioConvertBitrateKbps?.let { add("--audio-quality" to "${it}K") }
        }
    }

    companion object {
        /// What the bundled FFmpeg is known to produce.
        val CONVERTIBLE_AUDIO_FORMATS = setOf("mp3")

        /// Containers a merge may be asked for. Every pairing the app makes
        /// fits one of them (MKV takes anything).
        val MERGE_CONTAINERS = setOf("mp4", "webm", "mkv")
        val CONVERT_BITRATE_RANGE_KBPS = 32..320

        /// The converted file, when a conversion ran. Like the merger's line
        /// for a merge, it names the one file that is actually left.
        val EXTRACT_AUDIO_DESTINATION_REGEX =
            Regex("""\[ExtractAudio]\s+Destination:\s+(.+)""")

        val NONE = DownloadOptions(
            filename = null,
            audioTitle = null,
            audioArtist = null,
            audioAlbum = null,
            artworkImagePath = null,
            subtitleLanguage = null,
            subtitleIsAutomatic = false
        )

        @Suppress("UNCHECKED_CAST")
        fun fromArgument(raw: Any?): DownloadOptions {
            val map = raw as? Map<String, Any?> ?: return NONE
            val audio = map["audio"] as? Map<String, Any?>
            val video = map["video"] as? Map<String, Any?>
            val artwork = map["artwork"] as? Map<String, Any?>
            val convert = audio?.get("convert") as? Map<String, Any?>
            val convertFormat = convert.trimmedStringOrNull("format")
                ?.lowercase()
                ?.takeIf { it in CONVERTIBLE_AUDIO_FORMATS }

            return DownloadOptions(
                filename = video.trimmedStringOrNull("filename"),
                audioTitle = audio.trimmedStringOrNull("title"),
                audioArtist = audio.trimmedStringOrNull("artist"),
                audioAlbum = audio.trimmedStringOrNull("album"),
                artworkImagePath = artwork.trimmedStringOrNull("path"),
                subtitleLanguage = video.trimmedStringOrNull("subtitleLanguage"),
                subtitleIsAutomatic = (video?.get("subtitleIsAutomatic") as? Boolean) ?: false,
                audioConvertFormat = convertFormat,
                audioConvertBitrateKbps = convertFormat?.let {
                    (convert?.get("bitrateKbps") as? Number)?.toInt()
                        ?.takeIf { kbps -> kbps in CONVERT_BITRATE_RANGE_KBPS }
                },
                audioConvertDurationSeconds = convertFormat?.let {
                    (convert?.get("durationSeconds") as? Number)?.toLong()?.takeIf { s -> s > 0 }
                },
                mergeOutputFormat = video.trimmedStringOrNull("mergeFormat")
                    ?.lowercase()
                    ?.takeIf { it in MERGE_CONTAINERS }
            )
        }

        private fun Map<String, Any?>?.trimmedStringOrNull(key: String): String? {
            val value = (this?.get(key) as? String)?.trim()
            return value?.takeIf { it.isNotEmpty() }
        }
    }
}
