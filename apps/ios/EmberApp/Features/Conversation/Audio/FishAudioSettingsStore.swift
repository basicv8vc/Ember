import Foundation
import Observation
import Security

@MainActor @Observable
final class FishAudioSettingsStore {
    static let shared = FishAudioSettingsStore()

    private nonisolated static let keychainService = "com.basicv8vc.ember.audio"
    private nonisolated static let keychainAccount = "fish_audio_api_key"
    private nonisolated static let referenceIDKey = "ember.voice.fishAudioReferenceID"
    private nonisolated static let autoSpeakKey = "ember.voice.autoSpeakVoiceReplies"

    private let userDefaults: UserDefaults

    private(set) var apiKey: String
    private(set) var referenceID: String
    private(set) var autoSpeakVoiceReplies: Bool

    var hasAPIKey: Bool {
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(userDefaults: UserDefaults = .standard, loadKeychain: Bool = true) {
        self.userDefaults = userDefaults
        self.apiKey = loadKeychain ? (Self.readKeychainAPIKey() ?? "") : ""
        self.referenceID = userDefaults.string(forKey: Self.referenceIDKey) ?? ""
        if userDefaults.object(forKey: Self.autoSpeakKey) == nil {
            self.autoSpeakVoiceReplies = true
        } else {
            self.autoSpeakVoiceReplies = userDefaults.bool(forKey: Self.autoSpeakKey)
        }
    }

    func save(apiKey: String, referenceID: String, autoSpeakVoiceReplies: Bool) {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRef = referenceID.trimmingCharacters(in: .whitespacesAndNewlines)

        self.apiKey = trimmedKey
        self.referenceID = trimmedRef
        self.autoSpeakVoiceReplies = autoSpeakVoiceReplies

        if trimmedKey.isEmpty {
            Self.deleteKeychainAPIKey()
        } else {
            Self.writeKeychainAPIKey(trimmedKey)
        }

        if trimmedRef.isEmpty {
            userDefaults.removeObject(forKey: Self.referenceIDKey)
        } else {
            userDefaults.set(trimmedRef, forKey: Self.referenceIDKey)
        }
        userDefaults.set(autoSpeakVoiceReplies, forKey: Self.autoSpeakKey)
    }

    func setAutoSpeakVoiceReplies(_ enabled: Bool) {
        autoSpeakVoiceReplies = enabled
        userDefaults.set(enabled, forKey: Self.autoSpeakKey)
    }

    func clearAPIKey() {
        apiKey = ""
        Self.deleteKeychainAPIKey()
    }

    nonisolated static func currentAPIKeySnapshot() -> String? {
        let value = readKeychainAPIKey()?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty == false) ? value : nil
    }

    nonisolated static func currentReferenceIDSnapshot(userDefaults: UserDefaults = .standard) -> String? {
        let value = userDefaults.string(forKey: referenceIDKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty == false) ? value : nil
    }

    private nonisolated static func readKeychainAPIKey() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private nonisolated static func writeKeychainAPIKey(_ key: String) {
        let data = Data(key.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    private nonisolated static func deleteKeychainAPIKey() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
