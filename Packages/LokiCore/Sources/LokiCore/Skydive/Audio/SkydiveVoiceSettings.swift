import Foundation
import Security
import Synchronization

public enum SkydiveVoiceProvider: String, Codable, Sendable, CaseIterable {
    case openAIRealtime, geminiLive, localSpeech
}

public struct SkydiveVoiceConfig: Codable, Sendable, Equatable {
    public var provider: SkydiveVoiceProvider
    public var openAIModel: String
    public var geminiModel: String
    public var voiceName: String
    public var vadThreshold: Double
    public var preBufferMs: Int
    public var localeIdentifier: String
    public var controlModeRaw: String
    public var fastPathEnabled: Bool
    public var globalHotkeyEnabled: Bool
    public var showScreenBorder: Bool
    public var showAnimatedCursor: Bool
    public var scopedBundleID: String?

    public init(provider: SkydiveVoiceProvider = .localSpeech, openAIModel: String = "gpt-realtime",
                geminiModel: String = "gemini-2.5-flash-native-audio-preview", voiceName: String = "",
                vadThreshold: Double = 0.015, preBufferMs: Int = 250, localeIdentifier: String = Locale.current.identifier,
                controlModeRaw: String = "fullControl", fastPathEnabled: Bool = true, globalHotkeyEnabled: Bool = true,
                showScreenBorder: Bool = true, showAnimatedCursor: Bool = true, scopedBundleID: String? = nil) {
        self.provider = provider
        self.openAIModel = openAIModel
        self.geminiModel = geminiModel
        self.voiceName = voiceName
        self.vadThreshold = vadThreshold
        self.preBufferMs = preBufferMs
        self.localeIdentifier = localeIdentifier
        self.controlModeRaw = controlModeRaw
        self.fastPathEnabled = fastPathEnabled
        self.globalHotkeyEnabled = globalHotkeyEnabled
        self.showScreenBorder = showScreenBorder
        self.showAnimatedCursor = showAnimatedCursor
        self.scopedBundleID = scopedBundleID
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        provider = try values.decodeIfPresent(SkydiveVoiceProvider.self, forKey: .provider) ?? provider
        openAIModel = try values.decodeIfPresent(String.self, forKey: .openAIModel) ?? openAIModel
        geminiModel = try values.decodeIfPresent(String.self, forKey: .geminiModel) ?? geminiModel
        voiceName = try values.decodeIfPresent(String.self, forKey: .voiceName) ?? voiceName
        vadThreshold = try values.decodeIfPresent(Double.self, forKey: .vadThreshold) ?? vadThreshold
        preBufferMs = try values.decodeIfPresent(Int.self, forKey: .preBufferMs) ?? preBufferMs
        localeIdentifier = try values.decodeIfPresent(String.self, forKey: .localeIdentifier) ?? localeIdentifier
        controlModeRaw = try values.decodeIfPresent(String.self, forKey: .controlModeRaw) ?? controlModeRaw
        fastPathEnabled = try values.decodeIfPresent(Bool.self, forKey: .fastPathEnabled) ?? fastPathEnabled
        globalHotkeyEnabled = try values.decodeIfPresent(Bool.self, forKey: .globalHotkeyEnabled) ?? globalHotkeyEnabled
        showScreenBorder = try values.decodeIfPresent(Bool.self, forKey: .showScreenBorder) ?? showScreenBorder
        showAnimatedCursor = try values.decodeIfPresent(Bool.self, forKey: .showAnimatedCursor) ?? showAnimatedCursor
        scopedBundleID = try values.decodeIfPresent(String.self, forKey: .scopedBundleID)
    }
}

public protocol SkydiveKeyStore: Sendable {
    func key(for provider: SkydiveVoiceProvider) throws -> String?
    func setKey(_ key: String?, for provider: SkydiveVoiceProvider) throws
}

public final class InMemorySkydiveKeyStore: SkydiveKeyStore {
    private let values: Mutex<[SkydiveVoiceProvider: String]>
    public init(_ keys: [SkydiveVoiceProvider: String] = [:]) { values = Mutex(keys) }
    public func key(for provider: SkydiveVoiceProvider) -> String? { values.withLock { $0[provider] } }
    public func setKey(_ key: String?, for provider: SkydiveVoiceProvider) {
        values.withLock { $0[provider] = key }
    }
}

public struct SkydiveKeychainStore: SkydiveKeyStore {
    public init() {}
    private func query(_ provider: SkydiveVoiceProvider) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.loki.skydive.keys", kSecAttrAccount as String: provider.rawValue]
    }

    public func key(for provider: SkydiveVoiceProvider) throws -> String? {
        guard provider != .localSpeech else { return nil }
        if let stored = try storedKey(for: provider) { return stored }
        return ProcessInfo.processInfo.environment[provider == .openAIRealtime ? "OPENAI_API_KEY" : "GEMINI_API_KEY"]
    }

    public func storedKey(for provider: SkydiveVoiceProvider) throws -> String? {
        guard provider != .localSpeech else { return nil }
        var request = query(provider)
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw VoiceError.keychain(status) }
        if let data = result as? Data, let value = String(data: data, encoding: .utf8),
           !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return value }
        return nil
    }

    public func setKey(_ key: String?, for provider: SkydiveVoiceProvider) throws {
        let request = query(provider)
        var status: OSStatus
        if let key, !key.isEmpty {
            let attrs = [kSecValueData as String: Data(key.utf8)]
            status = SecItemUpdate(request as CFDictionary, attrs as CFDictionary)
            if status == errSecItemNotFound {
                var item = request
                item[kSecValueData as String] = Data(key.utf8)
                item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                status = SecItemAdd(item as CFDictionary, nil)
            }
        } else {
            status = SecItemDelete(request as CFDictionary)
            if status == errSecItemNotFound { return }
        }
        guard status == errSecSuccess else { throw VoiceError.keychain(status) }
    }
}
