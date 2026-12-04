import Foundation
import XCTest
@testable import Ember

@MainActor
final class FishAudioSettingsStoreTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "com.ember.tests.fishAudioSettings.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testMigratesLegacySingleReferenceIDIntoSavedVoices() {
        defaults.set("7f92a1bc00112233445566778899aabb", forKey: "ember.voice.fishAudioReferenceID")

        let store = FishAudioSettingsStore(userDefaults: defaults, loadKeychain: false)

        XCTAssertEqual(store.savedVoices.count, 1)
        XCTAssertEqual(store.savedVoices.first?.name, "我的音色")
        XCTAssertEqual(store.savedVoices.first?.referenceID, "7f92a1bc00112233445566778899aabb")
        XCTAssertEqual(store.selectedVoiceID, store.savedVoices.first?.id)
        XCTAssertEqual(store.referenceID, "7f92a1bc00112233445566778899aabb")
        XCTAssertEqual(
            FishAudioSettingsStore.currentReferenceIDSnapshot(userDefaults: defaults),
            "7f92a1bc00112233445566778899aabb"
        )
    }

    func testSavesAndSwitchesMultipleVoicesAndDefaultVoice() {
        let store = FishAudioSettingsStore(userDefaults: defaults, loadKeychain: false)
        let gentle = EmberVoicePreset(id: "voice-1", name: "温柔女声", referenceID: "ref-gentle-0001")
        let midnight = EmberVoicePreset(id: "voice-2", name: "深夜低音", referenceID: "ref-midnight-0002")

        store.save(
            apiKey: "",
            savedVoices: [gentle, midnight],
            selectedVoiceID: midnight.id,
            autoReadMode: .always
        )

        let reloaded = FishAudioSettingsStore(userDefaults: defaults, loadKeychain: false)
        XCTAssertEqual(reloaded.savedVoices, [gentle, midnight])
        XCTAssertEqual(reloaded.selectedVoiceID, midnight.id)
        XCTAssertEqual(reloaded.referenceID, "ref-midnight-0002")
        XCTAssertEqual(
            FishAudioSettingsStore.currentReferenceIDSnapshot(userDefaults: defaults),
            "ref-midnight-0002"
        )

        // Switching back to default voice keeps saved presets intact and clears active snapshot
        reloaded.save(
            apiKey: "",
            savedVoices: [gentle, midnight],
            selectedVoiceID: nil,
            autoReadMode: .voiceInputOnly
        )

        let afterDefault = FishAudioSettingsStore(userDefaults: defaults, loadKeychain: false)
        XCTAssertEqual(afterDefault.savedVoices, [gentle, midnight])
        XCTAssertNil(afterDefault.selectedVoiceID)
        XCTAssertEqual(afterDefault.referenceID, "")
        XCTAssertNil(FishAudioSettingsStore.currentReferenceIDSnapshot(userDefaults: defaults))
    }

    func testDeduplicatesReferenceIDsAndPreservesSelection() {
        let store = FishAudioSettingsStore(userDefaults: defaults, loadKeychain: false)
        let first = EmberVoicePreset(id: "v1", name: "播客男声", referenceID: "  ref-dup-123  ")
        let duplicate = EmberVoicePreset(id: "v2", name: "重复项", referenceID: "ref-dup-123")
        let empty = EmberVoicePreset(id: "v3", name: "空白", referenceID: "   ")

        store.save(
            apiKey: "",
            savedVoices: [first, duplicate, empty],
            selectedVoiceID: duplicate.id,
            autoReadMode: .voiceInputOnly
        )

        XCTAssertEqual(store.savedVoices.count, 1)
        XCTAssertEqual(store.savedVoices.first?.id, "v1")
        XCTAssertEqual(store.savedVoices.first?.referenceID, "ref-dup-123")
        XCTAssertEqual(store.selectedVoiceID, "v1")
        XCTAssertEqual(store.referenceID, "ref-dup-123")
    }

    func testExtractsReferenceIDFromFishAudioWebURLsAndRawIDs() {
        XCTAssertEqual(
            FishAudioVoiceMetadataClient.extractReferenceID(from: "https://fish.audio/m/7f92a1bc00112233445566778899aabb/"),
            "7f92a1bc00112233445566778899aabb"
        )
        XCTAssertEqual(
            FishAudioVoiceMetadataClient.extractReferenceID(from: "https://fish.audio/zh-CN/m/abcdef1234567890?ref=share"),
            "abcdef1234567890"
        )
        XCTAssertEqual(
            FishAudioVoiceMetadataClient.extractReferenceID(from: "  raw-voice-id-001  "),
            "raw-voice-id-001"
        )
    }

    func testDecodesMetadataAndPersistsRichVoicePreset() throws {
        let json = """
        {
          "_id": "7f92a1bc00112233445566778899aabb",
          "title": "温柔深夜女声",
          "description": "柔和自然的中文陪伴声线",
          "cover_image": "https://public-platform.r2.fish.audio/cover/sample.png",
          "languages": ["zh", "en"],
          "tags": ["female", "gentle"],
          "samples": [
            { "audio": "https://public-platform.r2.fish.audio/samples/sample1.mp3" }
          ],
          "author": {
            "nickname": "FishStudio"
          }
        }
        """

        let metadata = try FishAudioVoiceMetadataClient.decodeMetadata(
            from: Data(json.utf8),
            fallbackReferenceID: "fallback"
        )

        XCTAssertEqual(metadata.referenceID, "7f92a1bc00112233445566778899aabb")
        XCTAssertEqual(metadata.title, "温柔深夜女声")
        XCTAssertEqual(metadata.authorName, "FishStudio")
        XCTAssertEqual(metadata.coverImageURL, "https://public-platform.r2.fish.audio/cover/sample.png")
        XCTAssertEqual(metadata.sampleAudioURL, "https://public-platform.r2.fish.audio/samples/sample1.mp3")
        XCTAssertEqual(metadata.summaryLine, "FishStudio · 中文 / 英文")

        let genericPreset = EmberVoicePreset(
            id: "legacy-voice",
            name: "我的音色",
            referenceID: "7f92a1bc00112233445566778899aabb"
        )
        let enriched = genericPreset.applying(metadata: metadata, overwriteGenericName: true)

        XCTAssertEqual(enriched.name, "温柔深夜女声")
        XCTAssertEqual(enriched.subtitleText, "FishStudio · 中文 / 英文")

        let store = FishAudioSettingsStore(userDefaults: defaults, loadKeychain: false)
        store.save(
            apiKey: "",
            savedVoices: [enriched],
            selectedVoiceID: enriched.id,
            autoReadMode: .voiceInputOnly
        )

        let reloaded = FishAudioSettingsStore(userDefaults: defaults, loadKeychain: false)
        XCTAssertEqual(reloaded.savedVoices.first?.authorName, "FishStudio")
        XCTAssertEqual(reloaded.savedVoices.first?.coverImageURL, "https://public-platform.r2.fish.audio/cover/sample.png")
        XCTAssertEqual(reloaded.savedVoices.first?.sampleAudioURL, "https://public-platform.r2.fish.audio/samples/sample1.mp3")
        XCTAssertEqual(reloaded.savedVoices.first?.subtitleText, "FishStudio · 中文 / 英文")
    }

    func testChatVoiceSwitchCommandMatchesSavedVoicesAndDefaultWithoutFalsePositives() {
        let store = FishAudioSettingsStore(userDefaults: defaults, loadKeychain: false)
        let gentle = EmberVoicePreset(
            id: "v-gentle",
            name: "温柔深夜女声",
            referenceID: "ref-gentle",
            authorName: "FishStudio"
        )
        let podcast = EmberVoicePreset(
            id: "v-podcast",
            name: "播客男声 · 沉稳",
            referenceID: "ref-podcast",
            authorName: "AlexVoice"
        )
        store.save(
            apiKey: "",
            savedVoices: [gentle, podcast],
            selectedVoiceID: nil,
            autoReadMode: .voiceInputOnly
        )

        // Exact name match in natural Chinese utterance
        let match1 = store.applyVoiceSwitchCommandIfMatched("换成温柔深夜女声跟我说话")
        XCTAssertEqual(match1, .preset(gentle))
        XCTAssertEqual(store.selectedVoiceID, gentle.id)
        XCTAssertEqual(store.referenceID, "ref-gentle")

        // Token match on segmented name
        let match2 = store.applyVoiceSwitchCommandIfMatched("把声音切换成播客男声")
        XCTAssertEqual(match2, .preset(podcast))
        XCTAssertEqual(store.selectedVoiceID, podcast.id)
        XCTAssertEqual(store.referenceID, "ref-podcast")

        // Switch back to default voice
        let matchDefault = store.applyVoiceSwitchCommandIfMatched("切回默认音色吧")
        XCTAssertEqual(matchDefault, .defaultVoice)
        XCTAssertNil(store.selectedVoiceID)
        XCTAssertEqual(store.referenceID, "")

        // English utterance matching authorName
        let matchEnglish = store.applyVoiceSwitchCommandIfMatched("Please switch voice to AlexVoice")
        XCTAssertEqual(matchEnglish, .preset(podcast))
        XCTAssertEqual(store.selectedVoiceID, podcast.id)

        // Ordinary message mentioning a voice name without switch intent must NOT trigger switch
        let nonMatch = store.applyVoiceSwitchCommandIfMatched("今天天气真好，顺便聊聊温柔深夜女声这个概念")
        XCTAssertNil(nonMatch)
        XCTAssertEqual(store.selectedVoiceID, podcast.id)
    }
}
