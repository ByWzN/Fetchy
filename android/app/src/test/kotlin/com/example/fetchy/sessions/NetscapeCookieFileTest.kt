package com.example.fetchy.sessions

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/// Reading pasted or imported cookies.txt text.
class NetscapeCookieFileTest {

    private fun rejection(text: String): InvalidCookieFileException? =
        runCatching { NetscapeCookieFile.parse(text) }.exceptionOrNull() as? InvalidCookieFileException

    @Test
    fun `a tab-separated line is a cookie`() {
        val rows = NetscapeCookieFile.parse(
            "# Netscape HTTP Cookie File\n.example.com\tTRUE\t/\tTRUE\t1924992000\tname\tvalue\n"
        )
        assertEquals(1, rows.size)
        assertEquals(".example.com", rows[0].domain)
        assertEquals("name", rows[0].name)
        assertEquals("value", rows[0].value)
    }

    /// Typed on a phone, or copied through an app that turns tabs into
    /// spaces: the same seven fields, and it used to be rejected outright.
    @Test
    fun `a space-separated line is a cookie too`() {
        val rows = NetscapeCookieFile.parse(".example.com  TRUE  /  TRUE  1924992000  name  value")
        assertEquals(1, rows.size)
        assertEquals("1924992000", rows[0].expiry)
        assertEquals("value", rows[0].value)
    }

    @Test
    fun `an HttpOnly line keeps working either way`() {
        val rows = NetscapeCookieFile.parse("#HttpOnly_.example.com TRUE / TRUE 0 sid abc")
        assertEquals(1, rows.size)
        assertTrue(rows[0].httpOnly)
        assertEquals(".example.com", rows[0].domain)
    }

    @Test
    fun `a line with the wrong number of fields is not a cookie`() {
        assertNull(NetscapeCookieFile.fieldsOf(".example.com TRUE / TRUE 0 name"))
        assertNull(NetscapeCookieFile.fieldsOf(".example.com TRUE / TRUE 0 name value extra"))
    }

    /// The reported case: random text.
    @Test
    fun `text with no cookie lines is rejected, saying so`() {
        val error = rejection("asdkjh qwe zxc\nhello there")
        assertEquals(InvalidCookieFileException.REASON_NOT_COOKIES, error?.reason)
    }

    @Test
    fun `comments and blank lines alone are not cookies`() {
        val error = rejection("# Netscape HTTP Cookie File\n\n# nothing here\n")
        assertEquals(InvalidCookieFileException.REASON_NOT_COOKIES, error?.reason)
    }
}
