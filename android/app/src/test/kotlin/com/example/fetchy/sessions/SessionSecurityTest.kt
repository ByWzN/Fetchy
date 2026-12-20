package com.example.fetchy.sessions

import java.io.IOException
import java.security.GeneralSecurityException
import java.security.KeyStoreException
import java.security.UnrecoverableKeyException
import javax.crypto.AEADBadTagException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/// Stand-ins for exceptions that only exist on Android or inside Tink's
/// shaded protobuf. The classifier matches by class name, which is exactly
/// what lets it recognise them without depending on either.
private class KeyPermanentlyInvalidatedException : Exception("key invalidated")
private class InvalidProtocolBufferException : IOException("malformed keyset")

class SessionPlatformHostTest {

    @Test
    fun `the platforms' own hosts and real subdomains match`() {
        assertEquals(SessionPlatform.X, SessionPlatform.fromHost("x.com"))
        assertEquals(SessionPlatform.X, SessionPlatform.fromHost("www.x.com"))
        assertEquals(SessionPlatform.X, SessionPlatform.fromHost("twitter.com"))
        assertEquals(SessionPlatform.X, SessionPlatform.fromHost("mobile.twitter.com"))
        assertEquals(SessionPlatform.YOUTUBE, SessionPlatform.fromHost("youtube.com"))
        assertEquals(SessionPlatform.YOUTUBE, SessionPlatform.fromHost("m.youtube.com"))
        assertEquals(SessionPlatform.YOUTUBE, SessionPlatform.fromHost("youtu.be"))
        assertEquals(SessionPlatform.TIKTOK, SessionPlatform.fromHost("www.tiktok.com"))
        assertEquals(SessionPlatform.INSTAGRAM, SessionPlatform.fromHost("instagram.com"))
    }

    @Test
    fun `case and stray whitespace do not matter`() {
        assertEquals(SessionPlatform.X, SessionPlatform.fromHost(" WWW.X.COM "))
    }

    /// The regression: these all ended in a platform's characters, and all
    /// counted as that platform.
    @Test
    fun `unrelated hosts that merely end in the same characters do not match`() {
        for (host in listOf(
            "fox.com",
            "netflix.com",
            "box.com",
            "evilx.com",
            "notyoutube.com",
            "myyoutube.com",
            "faketiktok.com",
            "notinstagram.com",
            "nottwitter.com",
        )) {
            assertNull("$host must not be treated as a platform", SessionPlatform.fromHost(host))
        }
    }

    @Test
    fun `a platform name elsewhere in the host does not match`() {
        assertNull(SessionPlatform.fromHost("x.com.attacker.example"))
        assertNull(SessionPlatform.fromHost("youtube.com.evil.org"))
    }

    @Test
    fun `no host is no platform`() {
        assertNull(SessionPlatform.fromHost(null))
        assertNull(SessionPlatform.fromHost(""))
        assertNull(SessionPlatform.fromHost("   "))
    }
}

class StoreRecoveryTest {

    private val classifier = StoreFailureClassifier

    @Test
    fun `failures that a retry cannot fix are unrecoverable`() {
        for (failure in listOf<Throwable>(
            AEADBadTagException("tag mismatch"),
            UnrecoverableKeyException("no key"),
            KeyPermanentlyInvalidatedException(),
            InvalidProtocolBufferException(),
        )) {
            assertEquals(
                failure.javaClass.simpleName,
                StoreFailureClassifier.Kind.UNRECOVERABLE,
                classifier.classify(failure),
            )
        }
    }

    @Test
    fun `the decisive failure is found anywhere in the cause chain`() {
        val wrapped = GeneralSecurityException("could not open", AEADBadTagException("tag"))
        assertEquals(StoreFailureClassifier.Kind.UNRECOVERABLE, classifier.classify(wrapped))
    }

    /// A valid session must never be erased because of these.
    @Test
    fun `temporary failures are never treated as unrecoverable`() {
        for (failure in listOf<Throwable>(
            IOException("disk full"),
            KeyStoreException("keystore busy"),
            GeneralSecurityException("unspecified"),
            IllegalStateException("not ready"),
            RuntimeException("anything else"),
        )) {
            assertEquals(
                failure.javaClass.simpleName,
                StoreFailureClassifier.Kind.TRANSIENT,
                classifier.classify(failure),
            )
        }
    }

    @Test
    fun `only a missing or invalidated key counts as the key being gone`() {
        assertTrue(classifier.keyIsGone(KeyPermanentlyInvalidatedException()))
        assertTrue(classifier.keyIsGone(UnrecoverableKeyException("x")))
        assertFalse(classifier.keyIsGone(AEADBadTagException("x")))
    }

    // ------------------------------------------------------------ opener

    private class Recorder {
        var discardedData = 0
        var discardedKey = 0
    }

    private fun opener(failures: MutableList<Throwable?>, recorder: Recorder) =
        SecureStoreOpener(
            create = {
                val next = if (failures.isEmpty()) null else failures.removeAt(0)
                if (next != null) throw next
                "store"
            },
            discardData = { recorder.discardedData++ },
            discardKey = { recorder.discardedKey++ },
        )

    @Test
    fun `a readable store opens untouched`() {
        val recorder = Recorder()
        val result = opener(mutableListOf(null), recorder).open()

        assertTrue(result is SecureStoreOpener.Result.Ready)
        assertFalse((result as SecureStoreOpener.Result.Ready).reset)
        assertEquals(0, recorder.discardedData)
        assertEquals(0, recorder.discardedKey)
    }

    @Test
    fun `a temporary failure deletes nothing and reports unavailable`() {
        val recorder = Recorder()
        val result = opener(mutableListOf(IOException("disk"), null), recorder).open()

        assertTrue(result is SecureStoreOpener.Result.Unavailable)
        assertEquals("nothing discarded", 0, recorder.discardedData)
        assertEquals(0, recorder.discardedKey)
    }

    /// The restore-onto-a-new-device case: the keyset can't be decrypted with
    /// this device's key, so the data is discarded and the store recreated.
    @Test
    fun `undecryptable data is reset and the store reopened`() {
        val recorder = Recorder()
        val result = opener(mutableListOf(AEADBadTagException("tag"), null), recorder).open()

        assertTrue(result is SecureStoreOpener.Result.Ready)
        assertTrue("the user must be told", (result as SecureStoreOpener.Result.Ready).reset)
        assertEquals(1, recorder.discardedData)
        assertEquals("the key is kept when the data was the problem", 0, recorder.discardedKey)
    }

    @Test
    fun `a gone key is discarded only after discarding the data did not help`() {
        val recorder = Recorder()
        val result = opener(
            mutableListOf(
                KeyPermanentlyInvalidatedException(),
                KeyPermanentlyInvalidatedException(),
                null,
            ),
            recorder,
        ).open()

        assertTrue(result is SecureStoreOpener.Result.Ready)
        assertEquals(1, recorder.discardedData)
        assertEquals(1, recorder.discardedKey)
    }

    @Test
    fun `an unrecoverable failure that persists, without a gone key, stops at one reset`() {
        val recorder = Recorder()
        val result = opener(
            mutableListOf(AEADBadTagException("a"), AEADBadTagException("b"), null),
            recorder,
        ).open()

        assertTrue(result is SecureStoreOpener.Result.Unavailable)
        assertEquals(1, recorder.discardedData)
        assertEquals(0, recorder.discardedKey)
    }

    @Test
    fun `a temporary failure after a reset is reported, not escalated`() {
        val recorder = Recorder()
        val result = opener(
            mutableListOf(AEADBadTagException("a"), IOException("disk"), null),
            recorder,
        ).open()

        assertTrue(result is SecureStoreOpener.Result.Unavailable)
        assertEquals(1, recorder.discardedData)
        assertEquals(0, recorder.discardedKey)
    }

    // ------------------------------------------------------------ health

    @Test
    fun `health reports the most important state`() {
        assertEquals(SessionStoreHealth.State.OK, SessionStoreHealth.decide(false, false))
        assertEquals(SessionStoreHealth.State.RESET, SessionStoreHealth.decide(false, true))
        assertEquals(SessionStoreHealth.State.UNAVAILABLE, SessionStoreHealth.decide(true, false))
        assertEquals(
            "unreadable outranks reset: reconnecting cannot work yet",
            SessionStoreHealth.State.UNAVAILABLE,
            SessionStoreHealth.decide(true, true),
        )
    }
}

class SessionCaptureTest {

    @Test
    fun `the WebView is cleared only after the session is saved`() {
        val order = mutableListOf<String>()
        val saved = SessionCapture.persistThenClear(
            persist = { order += "persist"; true },
            clear = { order += "clear" },
        )

        assertTrue(saved)
        assertEquals(listOf("persist", "clear"), order)
    }

    @Test
    fun `a save that did not happen leaves the WebView's copy alone`() {
        var cleared = false
        val saved = SessionCapture.persistThenClear(persist = { false }, clear = { cleared = true })

        assertFalse(saved)
        assertFalse("the only other copy must survive a failed save", cleared)
    }

    @Test
    fun `a save that throws leaves the WebView's copy alone and propagates`() {
        var cleared = false
        val thrown = runCatching {
            SessionCapture.persistThenClear(
                persist = { throw IOException("The session could not be saved.") },
                clear = { cleared = true },
            )
        }.exceptionOrNull()

        assertTrue(thrown is IOException)
        assertFalse(cleared)
    }
}
