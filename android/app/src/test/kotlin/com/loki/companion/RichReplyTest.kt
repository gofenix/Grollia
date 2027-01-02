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

    @Test fun headingsListsAndStreamingPrefix() {
        val prefix = "# Title\n## Next\n### Detail\n- one\n* two\n1. three\n"
        val expected = listOf(ReplyBlock.Heading(1, "Title"), ReplyBlock.Heading(2, "Next"),
            ReplyBlock.Heading(3, "Detail"), ReplyBlock.ListItem("•", "one"),
            ReplyBlock.ListItem("•", "two"), ReplyBlock.ListItem("1.", "three"))
        assertEquals(expected, parseReply(prefix))
        for (tail in listOf("*un", "*unfinished*", "[link](")) {
            assertEquals(expected + ReplyBlock.Tail(tail), parseReply(prefix + tail, true))
        }
        assertEquals(parseReply(prefix), parseReply(prefix, true))
    }

    @Test fun italicsAndSafeLinks() {
        val result = formatInline("*hello* **strong** [site](https://example.org) [bad](file:///secret)",
            androidx.compose.ui.graphics.Color.Gray) {}
        assertEquals("hello strong site [bad](file:///secret)", result.text)
        assertEquals(androidx.compose.ui.text.font.FontStyle.Italic, result.spanStyles.first().item.fontStyle)
        val link = result.getLinkAnnotations(0, result.length).single().item as androidx.compose.ui.text.LinkAnnotation.Url
        assertEquals("https://example.org", link.url)
    }

    @Test fun codeCardPersistsThroughClosingFence() {
        val source = "```kt\nval x = 1\n"
        assertEquals(ReplyBlock.Code("kt", "val x = 1\npri", open = true), parseReply(source + "pri", true).single())
        assertEquals(parseReply(source + "```"), parseReply(source + "```", true))
    }
}
