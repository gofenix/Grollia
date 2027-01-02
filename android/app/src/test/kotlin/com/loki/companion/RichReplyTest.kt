package com.loki.companion

import com.loki.companion.ui.*
import org.junit.Assert.*
import org.junit.Test

class RichReplyTest {
    @Test fun tableQuoteCodePreserveWhitespace() {
        val text = "\n\n| Boat | Time |\n|:---|---:|\n| Juniper | 10am |\n\n> Fair winds\n> **Ready**\n```python\n  x = 1\n\n```"
        val blocks = parseReply(text)
        assertEquals(3, blocks.size)
        assertEquals(listOf("Juniper","10am"), (blocks[0] as ReplyBlock.Table).rows[1])
        assertEquals(ReplyBlock.Body("Fair winds\n**Ready**", true), blocks[1])
        assertEquals(ReplyBlock.Code("python", "  x = 1\n"), blocks[2])
    }
    @Test fun malformedOrUnsupportedMarkupIsPlainText() {
        val raw = "<img src='untrusted'>\n| x | y |\n|bad|bad|"
        assertEquals(listOf(ReplyBlock.Body(raw)), parseReply(raw))
        assertEquals(listOf(ReplyBlock.Body("```js\nalert()")), parseReply("```js\nalert()"))
        assertTrue(parseReply("\n \n").isEmpty())
    }
}
