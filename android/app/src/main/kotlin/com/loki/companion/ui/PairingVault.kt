package com.loki.companion.ui

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import com.loki.companion.protocol.wire
import com.loki.companion.transport.Pairing
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString

@Serializable internal data class SavedLink(val url: String, val pair: Pairing, val id: String,
                                           val outbox: List<Outgoing> = emptyList(),
                                           val marks: Map<String, Watermark> = emptyMap(),
                                           val urls: List<String> = listOf(url),
                                           val tailscale: Set<String> = emptySet())

/** Access only on the serial persistence dispatcher. Never persist remote-control grants or chat history. */
internal class PairingVault(context: Context) {
    private val file = AtomicFile(File(context.noBackupFilesDir, "paired.bin"))
    private val alias = "loki.companion.link.v1"
    private val keys by lazy { KeyStore.getInstance("AndroidKeyStore").apply { load(null) } }

    private fun key(): SecretKey {
        (keys.getKey(alias, null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
            generateKey()
        }
    }

    fun load(): SavedLink? {
        val bytes = try { file.readFully() } catch (_: java.io.FileNotFoundException) { return null }
        require(bytes.size >= 28)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, bytes, 0, 12))
        return wire.decodeFromString(cipher.doFinal(bytes, 12, bytes.size - 12).decodeToString())
    }

    fun save(link: SavedLink) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key())
        val bytes = cipher.doFinal(wire.encodeToString(link).encodeToByteArray())
        check(cipher.iv.size == 12)
        val out = file.startWrite()
        try {
            out.write(cipher.iv)
            out.write(bytes)
            file.finishWrite(out)
        } catch (e: Exception) {
            file.failWrite(out)
            throw e
        }
    }

    fun clear() {
        file.delete()
        keys.deleteEntry(alias)
    }
}
