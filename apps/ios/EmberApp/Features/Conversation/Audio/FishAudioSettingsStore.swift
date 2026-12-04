import Foundation
import Observation
import Security

enum EmberVoiceAutoReadMode: String, CaseIterable, Identifiable, Sendable {
    case voiceInputOnly
    case always
    case off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .voiceInputOnly:
            return "语音对话"
        case .always:
            return "总是"
        case .off:
            return "关闭"
        }
    }
}

struct FishAudioVoiceMetadata: Equatable, Sendable {
    let referenceID: String
    let title: String
    let authorName: String?
    let coverImageURL: String?
    let sampleAudioURL: String?
    let languages: [String]
    let description: String?
    let tags: [String]

    var summaryLine: String? {
        var parts: [String] = []
        if let authorName = authorName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !authorName.isEmpty {
            parts.append(authorName)
        }
        let formattedLanguages = Self.formatLanguages(languages)
        if !formattedLanguages.isEmpty {
            parts.append(formattedLanguages)
        }
        if !parts.isEmpty {
            return parts.joined(separator: " · ")
        }
        if let description = description?.trimmingCharacters(in: .whitespacesAndNewlines),
           !description.isEmpty {
            return description
        }
        return nil
    }

    static func formatLanguages(_ codes: [String]) -> String {
        let mapped = codes.compactMap { raw -> String? in
            let code = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !code.isEmpty else { return nil }
            switch code {
            case "zh", "zh-cn", "zh-tw", "chinese": return "中文"
            case "en", "en-us", "en-gb", "english": return "英文"
            case "ja", "jp", "japanese": return "日文"
            case "ko", "kr", "korean": return "韩文"
            case "fr", "french": return "法文"
            case "de", "german": return "德文"
            case "es", "spanish": return "西文"
            default: return code.uppercased()
            }
        }
        var deduped: [String] = []
        for item in mapped where !deduped.contains(item) {
            deduped.append(item)
        }
        return deduped.prefix(3).joined(separator: " / ")
    }
}

enum FishAudioVoiceMetadataError: LocalizedError, Equatable {
    case invalidReferenceID
    case unauthorized
    case notFound
    case serverError(Int)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidReferenceID:
            return "音色 ID 格式无效"
        case .unauthorized:
            return "请先填写有效的 Fish Audio API Key"
        case .notFound:
            return "未找到该音色，请核对 ID"
        case .serverError(let code):
            return "音色信息获取失败（HTTP \(code)）"
        case .invalidResponse:
            return "音色信息解析失败"
        }
    }
}

enum FishAudioVoiceMetadataClient {
    private struct ModelResponseDTO: Decodable {
        struct AuthorDTO: Decodable {
            let nickname: String?
        }

        struct SampleDTO: Decodable {
            let audio: String?
        }

        let id: String?
        let title: String?
        let description: String?
        let coverImage: String?
        let languages: [String]?
        let tags: [String]?
        let author: AuthorDTO?
        let samples: [SampleDTO]?

        enum CodingKeys: String, CodingKey {
            case id = "_id"
            case title
            case description
            case coverImage = "cover_image"
            case languages
            case tags
            case author
            case samples
        }
    }

    /// Extracts a Fish Audio reference ID from either a raw ID or a Fish Audio web URL
    /// such as `https://fish.audio/m/<id>` or `https://fish.audio/zh-CN/m/<id>/`.
    static func extractReferenceID(from rawInput: String) -> String {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        if let url = URL(string: trimmed),
           let host = url.host?.lowercased(),
           host.contains("fish.audio") {
            let segments = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
            if let markerIndex = segments.firstIndex(where: { $0 == "m" || $0 == "model" }),
               segments.indices.contains(markerIndex + 1) {
                return segments[markerIndex + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return trimmed
    }

    static func decodeMetadata(from data: Data, fallbackReferenceID: String) throws -> FishAudioVoiceMetadata {
        let dto = try JSONDecoder().decode(ModelResponseDTO.self, from: data)
        let title = dto.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedID = dto.id?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawCover = dto.coverImage?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validCover = (rawCover?.hasPrefix("http://") == true || rawCover?.hasPrefix("https://") == true)
            ? rawCover
            : nil
        let validSample = dto.samples?
            .compactMap { $0.audio?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { $0.hasPrefix("http://") || $0.hasPrefix("https://") }
        let author = dto.author?.nickname?.trimmingCharacters(in: .whitespacesAndNewlines)
        let desc = dto.description?.trimmingCharacters(in: .whitespacesAndNewlines)

        return FishAudioVoiceMetadata(
            referenceID: (resolvedID?.isEmpty == false ? resolvedID! : fallbackReferenceID),
            title: title,
            authorName: (author?.isEmpty == false ? author : nil),
            coverImageURL: validCover,
            sampleAudioURL: validSample,
            languages: dto.languages ?? [],
            description: (desc?.isEmpty == false ? desc : nil),
            tags: dto.tags ?? []
        )
    }

    static func fetchMetadata(
        referenceID rawInput: String,
        apiKey: String?,
        session: URLSession = .shared
    ) async throws -> FishAudioVoiceMetadata {
        let referenceID = extractReferenceID(from: rawInput)
        guard !referenceID.isEmpty,
              let encodedID = referenceID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://api.fish.audio/model/\(encodedID)") else {
            throw FishAudioVoiceMetadataError.invalidReferenceID
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        if let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmedKey.isEmpty {
            request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw FishAudioVoiceMetadataError.invalidResponse
        }

        switch httpResponse.statusCode {
        case 200...299:
            do {
                return try decodeMetadata(from: data, fallbackReferenceID: referenceID)
            } catch {
                throw FishAudioVoiceMetadataError.invalidResponse
            }
        case 401, 403:
            throw FishAudioVoiceMetadataError.unauthorized
        case 404:
            throw FishAudioVoiceMetadataError.notFound
        default:
            throw FishAudioVoiceMetadataError.serverError(httpResponse.statusCode)
        }
    }
}

struct EmberVoicePreset: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var name: String
    var referenceID: String
    var authorName: String?
    var coverImageURL: String?
    var sampleAudioURL: String?
    var languages: [String]?
    var voiceDescription: String?
    var tags: [String]?

    init(
        id: String = UUID().uuidString,
        name: String,
        referenceID: String,
        authorName: String? = nil,
        coverImageURL: String? = nil,
        sampleAudioURL: String? = nil,
        languages: [String]? = nil,
        voiceDescription: String? = nil,
        tags: [String]? = nil
    ) {
        self.id = id
        self.name = name
        self.referenceID = referenceID
        self.authorName = authorName
        self.coverImageURL = coverImageURL
        self.sampleAudioURL = sampleAudioURL
        self.languages = languages
        self.voiceDescription = voiceDescription
        self.tags = tags
    }

    var shortReferenceID: String {
        let trimmed = referenceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 14 else { return trimmed }
        return "\(trimmed.prefix(6))…\(trimmed.suffix(4))"
    }

    var hasMetadata: Bool {
        let hasAuthor = !(authorName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasCover = !(coverImageURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasLangs = !(languages ?? []).isEmpty
        let hasDesc = !(voiceDescription?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return hasAuthor || hasCover || hasLangs || hasDesc
    }

    var metadataSummary: String? {
        var parts: [String] = []
        if let authorName = authorName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !authorName.isEmpty {
            parts.append(authorName)
        }
        let formattedLanguages = FishAudioVoiceMetadata.formatLanguages(languages ?? [])
        if !formattedLanguages.isEmpty {
            parts.append(formattedLanguages)
        }
        if !parts.isEmpty {
            return parts.joined(separator: " · ")
        }
        if let voiceDescription = voiceDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
           !voiceDescription.isEmpty {
            return voiceDescription
        }
        return nil
    }

    var subtitleText: String {
        metadataSummary ?? shortReferenceID
    }

    func applying(
        metadata: FishAudioVoiceMetadata,
        overwriteGenericName: Bool = false
    ) -> EmberVoicePreset {
        var copy = self
        let isGenericName = name.isEmpty || name == "我的音色" || name.hasPrefix("专属音色 ")
        if (overwriteGenericName && isGenericName || name.isEmpty), !metadata.title.isEmpty {
            copy.name = metadata.title
        }
        copy.authorName = metadata.authorName ?? copy.authorName
        copy.coverImageURL = metadata.coverImageURL ?? copy.coverImageURL
        copy.sampleAudioURL = metadata.sampleAudioURL ?? copy.sampleAudioURL
        if !metadata.languages.isEmpty {
            copy.languages = metadata.languages
        }
        copy.voiceDescription = metadata.description ?? copy.voiceDescription
        if !metadata.tags.isEmpty {
            copy.tags = metadata.tags
        }
        return copy
    }
}

@MainActor @Observable
final class FishAudioSettingsStore {
    static let shared = FishAudioSettingsStore()

    private nonisolated static let keychainService = "com.basicv8vc.ember.audio"
    private nonisolated static let keychainAccount = "fish_audio_api_key"
    private nonisolated static let referenceIDKey = "ember.voice.fishAudioReferenceID"
    private nonisolated static let savedVoicesKey = "ember.voice.fishAudioSavedVoices"
    private nonisolated static let selectedVoiceIDKey = "ember.voice.fishAudioSelectedVoiceID"
    private nonisolated static let autoSpeakKey = "ember.voice.autoSpeakVoiceReplies"
    private nonisolated static let autoReadModeKey = "ember.voice.autoReadMode"

    private let userDefaults: UserDefaults
    private let persistKeychain: Bool

    private(set) var apiKey: String
    private(set) var referenceID: String
    private(set) var savedVoices: [EmberVoicePreset]
    private(set) var selectedVoiceID: String?
    private(set) var autoReadMode: EmberVoiceAutoReadMode

    var selectedVoice: EmberVoicePreset? {
        guard let selectedVoiceID else { return nil }
        return savedVoices.first { $0.id == selectedVoiceID }
    }

    var autoSpeakVoiceReplies: Bool {
        autoReadMode != .off
    }

    var hasAPIKey: Bool {
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(userDefaults: UserDefaults = .standard, loadKeychain: Bool = true) {
        self.userDefaults = userDefaults
        self.persistKeychain = loadKeychain
        self.apiKey = loadKeychain ? (Self.readKeychainAPIKey() ?? "") : ""

        let decodedVoices: [EmberVoicePreset]? = userDefaults.data(forKey: Self.savedVoicesKey)
            .flatMap { try? JSONDecoder().decode([EmberVoicePreset].self, from: $0) }

        if let decodedVoices {
            let normalized = Self.normalizeVoices(decodedVoices)
            let storedSelectedID = userDefaults.string(forKey: Self.selectedVoiceIDKey)
            if let storedSelectedID,
               let active = normalized.first(where: { $0.id == storedSelectedID }) {
                self.savedVoices = normalized
                self.selectedVoiceID = active.id
                self.referenceID = active.referenceID
            } else {
                self.savedVoices = normalized
                self.selectedVoiceID = nil
                self.referenceID = ""
            }
        } else {
            let legacyRef = userDefaults.string(forKey: Self.referenceIDKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !legacyRef.isEmpty {
                let migrated = EmberVoicePreset(
                    id: "legacy-voice",
                    name: "我的音色",
                    referenceID: legacyRef
                )
                self.savedVoices = [migrated]
                self.selectedVoiceID = migrated.id
                self.referenceID = legacyRef
                Self.persistVoices([migrated], selectedVoiceID: migrated.id, to: userDefaults)
            } else {
                self.savedVoices = []
                self.selectedVoiceID = nil
                self.referenceID = ""
            }
        }

        if let rawMode = userDefaults.string(forKey: Self.autoReadModeKey),
           let parsed = EmberVoiceAutoReadMode(rawValue: rawMode) {
            self.autoReadMode = parsed
        } else if userDefaults.object(forKey: Self.autoSpeakKey) != nil {
            self.autoReadMode = userDefaults.bool(forKey: Self.autoSpeakKey) ? .voiceInputOnly : .off
        } else {
            self.autoReadMode = .voiceInputOnly
        }
    }

    func save(
        apiKey: String,
        savedVoices: [EmberVoicePreset],
        selectedVoiceID: String?,
        autoReadMode: EmberVoiceAutoReadMode
    ) {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let (normalizedVoices, resolvedSelectedID) = Self.normalizeVoices(
            savedVoices,
            preservingSelection: selectedVoiceID
        )
        let activeReferenceID = normalizedVoices.first(where: { $0.id == resolvedSelectedID })?.referenceID ?? ""

        self.apiKey = trimmedKey
        self.savedVoices = normalizedVoices
        self.selectedVoiceID = resolvedSelectedID
        self.referenceID = activeReferenceID
        self.autoReadMode = autoReadMode

        if persistKeychain {
            if trimmedKey.isEmpty {
                Self.deleteKeychainAPIKey()
            } else {
                Self.writeKeychainAPIKey(trimmedKey)
            }
        }

        Self.persistVoices(normalizedVoices, selectedVoiceID: resolvedSelectedID, to: userDefaults)
        if activeReferenceID.isEmpty {
            userDefaults.removeObject(forKey: Self.referenceIDKey)
        } else {
            userDefaults.set(activeReferenceID, forKey: Self.referenceIDKey)
        }
        userDefaults.set(autoReadMode.rawValue, forKey: Self.autoReadModeKey)
        userDefaults.set(autoReadMode != .off, forKey: Self.autoSpeakKey)
    }

    func save(apiKey: String, referenceID: String, autoReadMode: EmberVoiceAutoReadMode) {
        let trimmedRef = referenceID.trimmingCharacters(in: .whitespacesAndNewlines)
        var updatedVoices = savedVoices
        let resolvedSelectedID: String?

        if trimmedRef.isEmpty {
            resolvedSelectedID = nil
        } else if let existing = updatedVoices.first(where: { $0.referenceID == trimmedRef }) {
            resolvedSelectedID = existing.id
        } else {
            let preset = EmberVoicePreset(
                name: "专属音色 \(updatedVoices.count + 1)",
                referenceID: trimmedRef
            )
            updatedVoices.append(preset)
            resolvedSelectedID = preset.id
        }

        save(
            apiKey: apiKey,
            savedVoices: updatedVoices,
            selectedVoiceID: resolvedSelectedID,
            autoReadMode: autoReadMode
        )
    }

    enum VoiceSwitchMatch: Equatable, Sendable {
        case defaultVoice
        case preset(EmberVoicePreset)

        var displayName: String {
            switch self {
            case .defaultVoice: return "默认音色"
            case .preset(let preset): return preset.name
            }
        }
    }

    func selectVoice(id: String?) {
        if let id, let target = savedVoices.first(where: { $0.id == id }) {
            selectedVoiceID = target.id
            referenceID = target.referenceID
            userDefaults.set(target.id, forKey: Self.selectedVoiceIDKey)
            userDefaults.set(target.referenceID, forKey: Self.referenceIDKey)
        } else {
            selectedVoiceID = nil
            referenceID = ""
            userDefaults.removeObject(forKey: Self.selectedVoiceIDKey)
            userDefaults.removeObject(forKey: Self.referenceIDKey)
        }
    }

    /// Matches explicit user voice-switching utterances such as "换成温柔深夜女声",
    /// "切回默认音色", or "switch voice to AlexVoice" against the saved voice library.
    func matchVoiceSwitchCommand(in rawText: String) -> VoiceSwitchMatch? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lowered = trimmed.lowercased()
        let hasVoiceNoun = [
            "音色", "声音", "嗓音", "声线", "配音", "说话", "朗读", "播报",
            "voice", "timbre", "speaker",
        ].contains { lowered.contains($0) }

        // Avoid false positives on long pasted notes unless a voice noun is explicitly present.
        guard trimmed.count <= 60 || hasVoiceNoun else { return nil }

        let hasChineseSwitchVerb = ["换", "切", "改用", "用", "变"].contains { lowered.contains($0) }
        let hasDirectSwitchPrefix = ["换成", "换回", "切换", "切回", "改用"].contains { lowered.hasPrefix($0) }
        let hasEnglishSwitchVerb = ["switch", "change", "use", "set"].contains { lowered.contains($0) }

        let hasSwitchIntent = (hasChineseSwitchVerb && (hasVoiceNoun || hasDirectSwitchPrefix))
            || (hasEnglishSwitchVerb && hasVoiceNoun)
        guard hasSwitchIntent else { return nil }

        let defaultKeywords = [
            "默认音色", "默认声音", "默认声线", "原本的声音", "原来的声音", "原始音色",
            "换回默认", "切回默认", "切换回默认", "default voice", "original voice",
        ]
        if defaultKeywords.contains(where: { lowered.contains($0) })
            || (hasVoiceNoun && (lowered.contains("默认") || lowered.contains("default"))) {
            return .defaultVoice
        }

        guard !savedVoices.isEmpty else { return nil }

        // 1. Prefer longest exact full-name match.
        let fullNameMatches = savedVoices
            .filter { preset in
                let candidate = preset.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return candidate.count >= 2 && lowered.contains(candidate)
            }
            .sorted { $0.name.count > $1.name.count }
        if let best = fullNameMatches.first {
            return .preset(best)
        }

        // 2. Try unique token match (e.g. "播客男声 · 沉稳" -> "播客男声" or "沉稳") or unique authorName match.
        let separators = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "·•-_/|（）()【】[]：:,，"))
        var tokenMatches: [(preset: EmberVoicePreset, score: Int)] = []
        for preset in savedVoices {
            let nameTokens = preset.name
                .components(separatedBy: separators)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { $0.count >= 2 }
            if let longestToken = nameTokens
                .filter({ lowered.contains($0) })
                .max(by: { $0.count < $1.count }) {
                tokenMatches.append((preset, longestToken.count))
                continue
            }
            if let author = preset.authorName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               author.count >= 2,
               lowered.contains(author) {
                tokenMatches.append((preset, author.count))
            }
        }
        if tokenMatches.count == 1, let only = tokenMatches.first {
            return .preset(only.preset)
        }
        if let best = tokenMatches.max(by: { $0.score < $1.score }),
           tokenMatches.filter({ $0.score == best.score }).count == 1 {
            return .preset(best.preset)
        }

        return nil
    }

    @discardableResult
    func applyVoiceSwitchCommandIfMatched(_ text: String) -> VoiceSwitchMatch? {
        guard let match = matchVoiceSwitchCommand(in: text) else { return nil }
        switch match {
        case .defaultVoice:
            selectVoice(id: nil)
        case .preset(let preset):
            selectVoice(id: preset.id)
        }
        return match
    }

    private static func normalizeVoices(_ voices: [EmberVoicePreset]) -> [EmberVoicePreset] {
        normalizeVoices(voices, preservingSelection: nil).0
    }

    private static func normalizeVoices(
        _ voices: [EmberVoicePreset],
        preservingSelection selectedID: String?
    ) -> ([EmberVoicePreset], String?) {
        var result: [EmberVoicePreset] = []
        var seenReferenceIDs: [String: String] = [:]
        var remappedSelection = selectedID

        for voice in voices {
            let trimmedRef = FishAudioVoiceMetadataClient.extractReferenceID(from: voice.referenceID)
            guard !trimmedRef.isEmpty else {
                if remappedSelection == voice.id {
                    remappedSelection = nil
                }
                continue
            }

            if let existingID = seenReferenceIDs[trimmedRef] {
                if remappedSelection == voice.id {
                    remappedSelection = existingID
                }
                continue
            }

            let trimmedName = voice.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedName = trimmedName.isEmpty ? "专属音色 \(result.count + 1)" : trimmedName
            let normalized = EmberVoicePreset(
                id: voice.id,
                name: resolvedName,
                referenceID: trimmedRef,
                authorName: voice.authorName,
                coverImageURL: voice.coverImageURL,
                sampleAudioURL: voice.sampleAudioURL,
                languages: voice.languages,
                voiceDescription: voice.voiceDescription,
                tags: voice.tags
            )
            result.append(normalized)
            seenReferenceIDs[trimmedRef] = normalized.id
        }

        let validSelection = remappedSelection.flatMap { candidate in
            result.contains(where: { $0.id == candidate }) ? candidate : nil
        }
        return (result, validSelection)
    }

    private static func persistVoices(
        _ voices: [EmberVoicePreset],
        selectedVoiceID: String?,
        to userDefaults: UserDefaults
    ) {
        if let encoded = try? JSONEncoder().encode(voices) {
            userDefaults.set(encoded, forKey: savedVoicesKey)
        }
        if let selectedVoiceID {
            userDefaults.set(selectedVoiceID, forKey: selectedVoiceIDKey)
        } else {
            userDefaults.removeObject(forKey: selectedVoiceIDKey)
        }
    }

    func setAutoReadMode(_ mode: EmberVoiceAutoReadMode) {
        autoReadMode = mode
        userDefaults.set(mode.rawValue, forKey: Self.autoReadModeKey)
        userDefaults.set(mode != .off, forKey: Self.autoSpeakKey)
    }

    func setAutoSpeakVoiceReplies(_ enabled: Bool) {
        setAutoReadMode(enabled ? .voiceInputOnly : .off)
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
