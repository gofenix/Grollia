package com.loki.companion.execution

enum class TextResult { verified, rejected, accepted_unverified, unknown }

class TextInputExecutor {
    fun write(text: String, setText: (String) -> Boolean, read: () -> String?,
              fallback: ((String) -> TextResult)? = null): TextResult {
        val accepted = try { setText(text) } catch (_: Exception) { return TextResult.unknown }
        if (!accepted) return fallback?.invoke(text) ?: TextResult.rejected
        return try {
            if (read() == text) TextResult.verified else TextResult.accepted_unverified
        } catch (_: Exception) { TextResult.unknown }
    }
}
