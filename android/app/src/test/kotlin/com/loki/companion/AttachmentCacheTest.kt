package com.loki.companion

import com.loki.companion.transport.ChatImage
import com.loki.companion.ui.*
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.util.Base64

class AttachmentCacheTest {
    @get:Rule val folder = TemporaryFolder()

    @Test fun lruHitSkipsDecode() {
        val lru = androidx.collection.LruCache<String, ByteArray>(1)
        var count = 0
        fun load(key: String) = cachedDecode(key, lru::get, { k, v -> lru.put(k, v) }) {
            count++
            byteArrayOf(1)
        }
        assertSame(load("one"), load("one"))
        assertEquals(1, count)
        load("two")
        load("one")
        assertEquals(3, count)
    }

    @Test fun survivesRestartIsScopedAndBounded() {
        val store = ThumbnailStore(folder.root, "owner")
        val bytes = ByteArray(200) { it.toByte() }
        val image = ChatImage("photo.jpg", Base64.getEncoder().encodeToString(bytes))
        store.save("bot", "request", listOf(image, image))
        val fresh = ThumbnailStore(folder.root, "owner").apply { refresh() }
        assertEquals(2, fresh.find("bot", "request").size)
        assertArrayEquals(bytes, fresh.find("bot", "request").first().readBytes())
        assertTrue(fresh.find("other", "request").isEmpty())
        assertTrue(ThumbnailStore(folder.root, "other").apply { refresh() }.find("bot", "request").isEmpty())
        store.removeThreads(setOf("bot"))
        assertTrue(store.find("bot", "request").isEmpty())
        repeat(51) { store.save("bot", "$it", listOf(image)) }
        assertEquals(50, folder.root.walk().count { it.isFile })
        store.clear()
        assertTrue(folder.root.listFiles()!!.isEmpty())
    }
}
