package com.example.fetchy.download

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/// The saved request a background Continue replays.
///
/// What matters: everything the engine needs comes back exactly, the
/// extraction token never reaches disk, and a damaged record is refused rather
/// than turned into a half-guessed download.
class ResumeRequestCodecTest {

    /// The arguments the engine's start call really receives.
    private fun startArguments(): Map<String, Any?> = linkedMapOf(
        "downloadId" to "dl_1759000000000000",
        "url" to "https://www.youtube.com/watch?v=abc",
        "formatId" to "137+bestaudio/best",
        "title" to "A clip",
        "playlistIndex" to 3,
        "storage" to linkedMapOf(
            "location" to "movies",
            "useFetchySubfolders" to true,
            "treeUri" to null,
        ),
        "downloadOptions" to linkedMapOf(
            "video" to linkedMapOf(
                "filename" to "My clip",
                "subtitleLanguage" to "en",
                "subtitleIsAutomatic" to false,
            ),
        ),
        "extractionToken" to "4f1c2a9e-0000-4000-8000-000000000000",
        "resume" to false,
    )

    @Test
    fun `everything the engine needs comes back exactly`() {
        val decoded = ResumeRequestCodec.decode(
            ResumeRequestCodec.encode(startArguments(), selectionKey = "abcd1234abcd1234"),
        )
        assertNotNull(decoded)
        val args = decoded!!.arguments

        assertEquals("dl_1759000000000000", args["downloadId"])
        assertEquals("https://www.youtube.com/watch?v=abc", args["url"])
        assertEquals("137+bestaudio/best", args["formatId"])
        assertEquals("A clip", args["title"])
        assertEquals(3, (args["playlistIndex"] as Number).toInt())

        val storage = args["storage"] as Map<*, *>
        assertEquals("movies", storage["location"])
        assertEquals(true, storage["useFetchySubfolders"])
        assertTrue("an explicit null survives", storage.containsKey("treeUri"))
        assertNull(storage["treeUri"])

        val video = (args["downloadOptions"] as Map<*, *>)["video"] as Map<*, *>
        assertEquals("My clip", video["filename"])
        assertEquals(false, video["subtitleIsAutomatic"])
    }

    @Test
    fun `the extraction token never reaches disk`() {
        val stored = ResumeRequestCodec.encode(startArguments(), selectionKey = null)

        // It indexes an in-memory cache that dies with the process; written
        // down it could only ever be a value that is no longer valid.
        assertFalse(stored.contains("extractionToken"))
        assertFalse(stored.contains("4f1c2a9e"))
        assertFalse(
            ResumeRequestCodec.decode(stored)!!.arguments.containsKey("extractionToken"),
        )
    }

    @Test
    fun `whether to resume is decided by the replay, not stored`() {
        val decoded = ResumeRequestCodec.decode(
            ResumeRequestCodec.encode(startArguments(), selectionKey = null),
        )!!
        assertFalse(decoded.arguments.containsKey("resume"))
    }

    @Test
    fun `the selection key is kept beside the arguments, not inside them`() {
        val decoded = ResumeRequestCodec.decode(
            ResumeRequestCodec.encode(startArguments(), selectionKey = "abcd1234abcd1234"),
        )!!

        assertEquals("abcd1234abcd1234", decoded.selectionKey)
        // Never handed to the engine as if it were one of its arguments.
        assertFalse(decoded.arguments.containsKey(ResumeRequestCodec.KEY_SELECTION))
    }

    @Test
    fun `a request without a key decodes with none`() {
        val decoded = ResumeRequestCodec.decode(
            ResumeRequestCodec.encode(startArguments(), selectionKey = null),
        )!!
        assertNull(decoded.selectionKey)
    }

    @Test
    fun `a missing record is refused`() {
        assertNull(ResumeRequestCodec.decode(null))
        assertNull(ResumeRequestCodec.decode(""))
        assertNull(ResumeRequestCodec.decode("   "))
    }

    @Test
    fun `a corrupt record is refused, never half-guessed`() {
        assertNull(ResumeRequestCodec.decode("{not json"))
        assertNull(ResumeRequestCodec.decode("[1,2,3]"))
        assertNull(ResumeRequestCodec.decode("\"just a string\""))
    }

    @Test
    fun `a record missing anything the engine requires is refused`() {
        for (field in listOf("downloadId", "url", "formatId")) {
            val partial = startArguments().toMutableMap().apply { remove(field) }
            assertNull(
                "a request without $field must not be replayed",
                ResumeRequestCodec.decode(ResumeRequestCodec.encode(partial, null)),
            )

            val blank = startArguments().toMutableMap().apply { put(field, "  ") }
            assertNull(
                "a request with a blank $field must not be replayed",
                ResumeRequestCodec.decode(ResumeRequestCodec.encode(blank, null)),
            )
        }
    }

    @Test
    fun `optional arguments may be absent`() {
        val minimal = mapOf(
            "downloadId" to "dl_1",
            "url" to "https://example.com/v",
            "formatId" to "22",
        )
        val decoded = ResumeRequestCodec.decode(ResumeRequestCodec.encode(minimal, null))
        assertNotNull(decoded)
        assertNull(decoded!!.arguments["playlistIndex"])
        assertNull(decoded.arguments["storage"])
    }

    /// The key arrives as a start argument on a resume, and is stored once,
    /// beside the arguments — never duplicated inside them.
    @Test
    fun `a selection key passed as an argument is not stored as one`() {
        val args = startArguments().toMutableMap().apply { put("selectionKey", "abcd1234abcd1234") }
        val decoded = ResumeRequestCodec.decode(
            ResumeRequestCodec.encode(args, selectionKey = "abcd1234abcd1234"),
        )!!

        assertFalse(decoded.arguments.containsKey("selectionKey"))
        assertEquals("abcd1234abcd1234", decoded.selectionKey)
    }
}
