package com.loki.companion

import com.loki.companion.ui.parsePairingQr
import org.junit.Assert.*
import org.junit.Test

class QrPairingParserTest {
    @Test fun encodedOrLiteralAddressPreservesLeadingZeroes() {
        assertEquals("https://example.ts.net:8443" to "001234",
            parsePairingQr("loki://pair?code=001234&url=https%3A%2F%2Fexample.ts.net%3A8443"))
        assertEquals("http://192.168.1.1:4000" to "100000",
            parsePairingQr("loki://pair?url=http://192.168.1.1:4000&code=100000"))
    }

    @Test fun rejectsWrongSchemeMissingOrAmbiguousFields() {
        listOf("https://pair?url=https://mac&code=123456", "loki://open?url=https://mac&code=123456",
            "loki://pair?url=file:///tmp&code=123456", "loki://pair?url=https://mac", "loki://pair?code=123456",
            "loki://pair?url=https://mac&code=12345", "loki://pair?url=https://mac&code=123456&code=765432",
            "loki://pair?url=https://mac@other&code=123456", "loki://pair?url=%zz&code=123456",
            "loki://pair").forEach { assertNull(it, parsePairingQr(it)) }
    }

    @Test fun decodesPaddedCameraLuminanceWithoutPlayServices() {
        val bits = com.google.zxing.qrcode.QRCodeWriter().encode(
            "loki://pair?url=https://mac.local&code=000042", com.google.zxing.BarcodeFormat.QR_CODE, 320, 320)
        val stride = 336
        val pixels = ByteArray(stride * bits.height) { -1 }
        assertNull(com.loki.companion.ui.decodePairingQr(pixels, stride, bits.width, bits.height))
        for (y in 0 until bits.height) for (x in 0 until bits.width) {
            if (bits[x, y]) pixels[y * stride + x] = 0
        }
        assertEquals("https://mac.local" to "000042",
            com.loki.companion.ui.decodePairingQr(pixels, stride, bits.width, bits.height))
    }
}
