import AVFoundation
import NaturalLanguage

enum SpeechVoiceSelector {
    static func voice(for sentence: String, config: SkydiveVoiceConfig) -> AVSpeechSynthesisVoice? {
        let locale = config.localeIdentifier.replacingOccurrences(of: "_", with: "-")
        let language = language(for: sentence, fallback: locale)
        let prefix = language.prefix { $0 != "-" }
        let voices = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.prefix { $0 != "-" } == prefix
        }
        let requested = config.voiceName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !requested.isEmpty, let voice = voices.first(where: { $0.identifier == requested || $0.name == requested }) {
            return voice
        }

        // Mandarin variants use different scripts. For other languages prefer a
        // high-quality voice over a compact voice with a closer regional accent.
        func rank(_ voice: AVSpeechSynthesisVoice) -> (Int, Int, Int, Int, Int) {
            let id = voice.identifier.lowercased()
            let novelty = voice.voiceTraits.contains(.isNoveltyVoice) || id.contains(".eloquence.")
                || id.hasPrefix("com.apple.speech.synthesis.voice.")
            let natural = id.contains("neural") || id.contains("siri") || id.contains("tingting")
            return (novelty ? 0 : 1, prefix == "zh" && voice.language == language ? 1 : 0,
                    voice.quality.rawValue, natural ? 1 : 0, voice.language == language ? 1 : 0)
        }
        return voices.max { rank($0) < rank($1) } ?? AVSpeechSynthesisVoice(language: language)
    }

    private static func language(for sentence: String, fallback: String) -> String {
        let detected = NLLanguageRecognizer.dominantLanguage(for: sentence)
        if sentence.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) })
            || detected == .simplifiedChinese || detected == .traditionalChinese {
            // Short phrases shared by both scripts (e.g. 你好) can score as Hant.
            if detected == .traditionalChinese,
               let simplified = sentence.applyingTransform(.init("Traditional-Simplified"), reverse: false),
               simplified != sentence { return "zh-TW" }
            return "zh-CN"
        }
        // Very short English interjections such as "Hi!" are ambiguous to NL.
        if detected == .english || (sentence.count <= 4 && sentence.contains(where: { $0.isASCII && $0.isLetter })) {
            return fallback.hasPrefix("en-") ? fallback : "en-US"
        }
        guard let detected, detected != .undetermined else { return fallback.isEmpty ? "en-US" : fallback }
        return detected.rawValue
    }
}
