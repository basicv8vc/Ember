import Foundation
import XCTest
@testable import Ember

private final class ColdLaunchLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ initial: Value) {
        self.value = initial
    }

    func read() -> Value {
        lock.withLock { value }
    }

    func modify(_ body: (inout Value) -> Void) {
        lock.withLock { body(&value) }
    }
}

@MainActor
final class LiveConversationInstantColdLaunchTests: XCTestCase {
    private var sessions: [URLSession] = []
    private var registrations: [StubURLProtocol.HandlerRegistration] = []
    private var directories: [URL] = []
    private var models: [LiveConversationHostModel] = []

    override func tearDown() async throws {
        for model in models {
            model.suspendForDisappearance()
        }
        models.removeAll()
        try await Task.sleep(nanoseconds: 50_000_000)

        sessions.forEach { $0.invalidateAndCancel() }
        registrations.forEach { $0.remove() }
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        sessions.removeAll()
        registrations.removeAll()
        directories.removeAll()
        try await super.tearDown()
    }

    func testSnapshotCacheRoundTripsAllMessageKindsAndWebEvidence() throws {
        let directory = makeTempDirectory()
        let cache = LiveConversationSnapshotCache(directory: directory)
        let profile = AuthFixture.me(transcriptEpoch: 2)
        let convID = ConversationID(rawValue: profile.conversation.conversationID)
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

        let msg1 = ConversationMessage(
            id: MessageID(rawValue: UUID()),
            conversationID: convID,
            sequence: 1,
            createdAt: baseDate,
            kind: .user(text: "Summarize today")
        )
        let msg2 = ConversationMessage(
            id: MessageID(rawValue: UUID()),
            conversationID: convID,
            sequence: 2,
            turnID: AssistantTurnID(rawValue: UUID()),
            createdAt: baseDate.addingTimeInterval(2),
            kind: .ember(text: "Here is your summary.")
        )
        let msg3 = ConversationMessage(
            id: MessageID(rawValue: UUID()),
            conversationID: convID,
            sequence: 3,
            createdAt: baseDate.addingTimeInterval(3),
            kind: .activity(ActivityMessage(text: "Checked calendar", source: .task))
        )
        let msg4 = ConversationMessage(
            id: MessageID(rawValue: UUID()),
            conversationID: convID,
            sequence: 4,
            createdAt: baseDate.addingTimeInterval(4),
            kind: .taskReference(TaskReference(taskID: UUID()))
        )
        let msg5 = ConversationMessage(
            id: MessageID(rawValue: UUID()),
            conversationID: convID,
            sequence: 5,
            createdAt: baseDate.addingTimeInterval(5),
            kind: .commitmentReference(CommitmentReference(commitmentID: UUID()))
        )
        let msg6 = ConversationMessage(
            id: MessageID(rawValue: UUID()),
            conversationID: convID,
            sequence: 6,
            createdAt: baseDate.addingTimeInterval(6),
            kind: .outcomeReference(.taskResult(taskID: UUID()))
        )
        let msg7 = ConversationMessage(
            id: MessageID(rawValue: UUID()),
            conversationID: convID,
            sequence: 7,
            createdAt: baseDate.addingTimeInterval(7),
            kind: .outcomeReference(.artifact(artifactID: UUID(), taskID: UUID()))
        )
        let msg8 = ConversationMessage(
            id: MessageID(rawValue: UUID()),
            conversationID: convID,
            sequence: 8,
            createdAt: baseDate.addingTimeInterval(8),
            kind: .outcomeReference(.commitmentOutcome(outcomeID: UUID(), commitmentID: UUID()))
        )

        let source = try XCTUnwrap(WebSource(
            sourceID: "src-1",
            index: 1,
            title: "Kairo Notes",
            url: URL(string: "https://example.com/notes")!,
            domain: "example.com",
            snippet: "Quick summary",
            publishedAt: "2026-12-01",
            fetched: true
        ))
        let evidence = try XCTUnwrap(WebEvidence(
            turnID: UUID(),
            status: .completed,
            sources: [source]
        ))

        let snapshot = ConversationSnapshot(
            conversation: Conversation(
                id: convID,
                createdAt: profile.conversation.createdAt,
                updatedAt: profile.conversation.updatedAt
            ),
            messages: [msg1, msg2, msg3, msg4, msg5, msg6, msg7, msg8],
            assistantTurns: [],
            webEvidenceByMessageID: [msg2.id: evidence]
        )

        cache.save(
            profile: profile,
            snapshot: snapshot,
            highestSequence: 8,
            webEvidenceScannedThroughSequence: 8,
            hasConfirmedWebEvidenceEndpoint: true
        )

        let restored = try XCTUnwrap(cache.loadWarmStartSynchronously(for: profile.consumerID))
        XCTAssertEqual(restored.profile, profile)
        XCTAssertEqual(restored.transcriptEpoch, 2)
        XCTAssertEqual(restored.highestSequence, 8)
        XCTAssertEqual(restored.webEvidenceScannedThroughSequence, 8)
        XCTAssertTrue(restored.hasConfirmedWebEvidenceEndpoint)
        XCTAssertEqual(restored.snapshot.messages, snapshot.messages)
        XCTAssertEqual(restored.snapshot.webEvidenceByMessageID, snapshot.webEvidenceByMessageID)

        let resourceValues = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(resourceValues.isExcludedFromBackup, true)
    }

    func testSnapshotCacheIsolatesConsumersFailsOpenOnCorruptionAndClears() throws {
        let directory = makeTempDirectory()
        let cache = LiveConversationSnapshotCache(directory: directory)
        let profile = AuthFixture.me(transcriptEpoch: 0)
        let convID = ConversationID(rawValue: profile.conversation.conversationID)
        let snapshot = ConversationSnapshot(
            conversation: Conversation(
                id: convID,
                createdAt: profile.conversation.createdAt,
                updatedAt: profile.conversation.updatedAt
            ),
            messages: [
                ConversationMessage(
                    id: MessageID(rawValue: UUID()),
                    conversationID: convID,
                    sequence: 1,
                    createdAt: Date(timeIntervalSince1970: 1_760_000_000),
                    kind: .user(text: "Private message")
                ),
            ],
            assistantTurns: []
        )

        cache.save(
            profile: profile,
            snapshot: snapshot,
            highestSequence: 1,
            webEvidenceScannedThroughSequence: 1,
            hasConfirmedWebEvidenceEndpoint: true
        )

        // Different consumer must never read another consumer's transcript.
        XCTAssertNil(cache.loadWarmStartSynchronously(for: UUID()))
        XCTAssertNotNil(cache.loadWarmStartSynchronously(for: profile.consumerID))

        // Corrupt disk payload must fail open cleanly as a cache miss.
        try Data("{corrupt json".utf8).write(to: cache.fileURL, options: .atomic)
        XCTAssertNil(cache.loadWarmStartSynchronously(for: profile.consumerID))

        // Save again then verify explicit clear removes file.
        cache.save(
            profile: profile,
            snapshot: snapshot,
            highestSequence: 1,
            webEvidenceScannedThroughSequence: 1,
            hasConfirmedWebEvidenceEndpoint: true
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.fileURL.path))
        cache.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.fileURL.path))
        XCTAssertNil(cache.loadWarmStartSynchronously(for: profile.consumerID))
    }

    func testSnapshotCacheBoundsStoredMessagesToTailWindowAndPrunesOldEvidence() throws {
        let directory = makeTempDirectory()
        let cache = LiveConversationSnapshotCache(directory: directory)
        let profile = AuthFixture.me(transcriptEpoch: 0)
        let convID = ConversationID(rawValue: profile.conversation.conversationID)
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)

        let total = LiveConversationSnapshotCache.maxCachedMessages + 50
        let messages: [ConversationMessage] = (1...total).map { seq in
            ConversationMessage(
                id: MessageID(rawValue: UUID()),
                conversationID: convID,
                sequence: seq,
                createdAt: baseDate.addingTimeInterval(Double(seq)),
                kind: seq % 2 == 0 ? .ember(text: "Reply \(seq)") : .user(text: "Prompt \(seq)")
            )
        }
        let source = try XCTUnwrap(WebSource(
            sourceID: "s1",
            index: 1,
            title: "Doc",
            url: URL(string: "https://example.com")!,
            domain: "example.com",
            fetched: true
        ))
        let evidence = try XCTUnwrap(WebEvidence(turnID: UUID(), status: .completed, sources: [source]))
        let oldMessageID = messages[0].id
        let recentMessageID = messages[total - 1].id

        let snapshot = ConversationSnapshot(
            conversation: Conversation(
                id: convID,
                createdAt: profile.conversation.createdAt,
                updatedAt: profile.conversation.updatedAt
            ),
            messages: messages,
            assistantTurns: [],
            webEvidenceByMessageID: [
                oldMessageID: evidence,
                recentMessageID: evidence,
            ]
        )

        cache.save(
            profile: profile,
            snapshot: snapshot,
            highestSequence: total,
            webEvidenceScannedThroughSequence: total,
            hasConfirmedWebEvidenceEndpoint: true
        )

        let restored = try XCTUnwrap(cache.loadWarmStartSynchronously(for: profile.consumerID))
        XCTAssertEqual(restored.snapshot.messages.count, LiveConversationSnapshotCache.maxCachedMessages)
        XCTAssertEqual(restored.snapshot.messages.first?.sequence, 51)
        XCTAssertEqual(restored.snapshot.messages.last?.sequence, total)
        XCTAssertEqual(restored.highestSequence, total)
        XCTAssertNil(restored.snapshot.webEvidenceByMessageID[oldMessageID])
        XCTAssertNotNil(restored.snapshot.webEvidenceByMessageID[recentMessageID])
    }

    func testWarmColdLaunchShowsCachedHistoryImmediatelyAndFetchesDeltaOnly() async throws {
        let directory = makeTempDirectory()
        let conversationID = AuthFixture.conversationID.uuidString.lowercased()
        let msg1ID = "55555555-5555-4555-8555-555555555001"
        let msg2ID = "55555555-5555-4555-8555-555555555002"
        let msg3ID = "55555555-5555-4555-8555-555555555003"
        let hasThirdMessage = ColdLaunchLockedBox(false)
        let messageAfterCursors = ColdLaunchLockedBox<[String]>([])
        let evidenceAfterCursors = ColdLaunchLockedBox<[String]>([])

        register { request in
            let path = request.url?.path ?? ""
            let queryItems = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
            let after = queryItems?.first(where: { $0.name == "after" })?.value ?? "0"

            if request.httpMethod == "GET", path == "/v1/me/tasks" {
                return .json(statusCode: 200, body: #"{"tasks":[]}"#)
            }
            if request.httpMethod == "GET", path == "/v1/conversations/\(conversationID)/messages" {
                messageAfterCursors.modify { $0.append(after) }
                let afterInt = Int(after) ?? 0
                var items: [String] = []
                if afterInt < 1 {
                    items.append("""
                    {"message_id":"\(msg1ID)","sequence":1,"created_at":"2026-12-01T09:00:00Z","kind":"user","text":"Good morning","client_submission_id":"66666666-6666-4666-8666-666666666001"}
                    """)
                }
                if afterInt < 2 {
                    items.append("""
                    {"message_id":"\(msg2ID)","sequence":2,"created_at":"2026-12-01T09:00:01Z","kind":"ember","text":"Morning! Ready to help.","model_label":"deepseek-chat","simulated":false}
                    """)
                }
                if hasThirdMessage.read(), afterInt < 3 {
                    items.append("""
                    {"message_id":"\(msg3ID)","sequence":3,"created_at":"2026-12-01T09:05:00Z","kind":"ember","text":"Your daily brief is ready.","model_label":"deepseek-chat","simulated":false}
                    """)
                }
                let nextAfter = hasThirdMessage.read() ? max(afterInt, 3) : max(afterInt, 2)
                return .json(statusCode: 200, body: """
                {
                  "conversation_id":"\(conversationID)",
                  "transcript_epoch":0,
                  "messages":[\(items.joined(separator: ","))],
                  "next_after":\(nextAfter),
                  "has_more":false
                }
                """)
            }
            if request.httpMethod == "GET", path == "/v2/conversations/\(conversationID)/web-evidence" {
                evidenceAfterCursors.modify { $0.append(after) }
                let afterInt = Int(after) ?? 0
                var items: [String] = []
                if afterInt < 2 {
                    items.append("""
                    {
                      "response_message_id":"\(msg2ID)",
                      "sequence":2,
                      "web_evidence":{
                        "schema_version":1,
                        "turn_id":"88888888-8888-4888-8888-888888888002",
                        "status":"completed",
                        "sources":[
                          {"source_id":"s2","index":1,"title":"Morning Weather","url":"https://weather.example.com","domain":"weather.example.com","fetched":true}
                        ]
                      }
                    }
                    """)
                }
                let nextAfter = hasThirdMessage.read() ? max(afterInt, 3) : max(afterInt, 2)
                return .json(statusCode: 200, body: """
                {
                  "conversation_id":"\(conversationID)",
                  "transcript_epoch":0,
                  "items":[\(items.joined(separator: ","))],
                  "next_after":\(nextAfter),
                  "has_more":false
                }
                """)
            }
            return .json(statusCode: 404, body: "{}")
        }

        // First launch populates local encrypted snapshot cache.
        let first = try makeHostSetup(directory: directory)
        await first.model.start()
        XCTAssertEqual(first.model.snapshot?.messages.map(\.sequence), [1, 2])
        XCTAssertEqual(messageAfterCursors.read(), ["0"])
        XCTAssertEqual(evidenceAfterCursors.read(), ["0"])

        // Simulate a new proactive message arriving while app was terminated.
        hasThirdMessage.modify { $0 = true }

        // Cold relaunch with fresh repository and host model.
        let second = try makeHostSetup(directory: directory)

        // Frame 0 BEFORE start(): cached profile, messages, and web evidence are immediately ready!
        XCTAssertFalse(second.model.isLoading)
        XCTAssertEqual(second.model.profile?.agent.displayName, "Ember")
        XCTAssertEqual(second.model.snapshot?.messages.map(\.sequence), [1, 2])
        XCTAssertEqual(second.model.screen.timeline.map(\.id), [
            "conversation-message-\(msg1ID)",
            "conversation-message-\(msg2ID)",
            "conversation-web-sources-\(msg2ID)",
        ])

        // Revalidation fetches ONLY delta after=2, never re-fetching from after=0.
        await second.model.start()
        XCTAssertEqual(messageAfterCursors.read(), ["0", "2"])
        XCTAssertEqual(evidenceAfterCursors.read(), ["0", "2"])
        XCTAssertEqual(second.model.snapshot?.messages.map(\.sequence), [1, 2, 3])
        XCTAssertEqual(second.model.screen.timeline.map(\.id), [
            "conversation-message-\(msg1ID)",
            "conversation-message-\(msg2ID)",
            "conversation-web-sources-\(msg2ID)",
            "conversation-message-\(msg3ID)",
        ])
    }

    func testTranscriptEpochChangeInvalidatesStaleCacheAndReloadsFromZero() async throws {
        let directory = makeTempDirectory()
        let conversationID = AuthFixture.conversationID.uuidString.lowercased()
        let oldMsgID = "55555555-5555-4555-8555-555555555101"
        let newEpochMsgID = "55555555-5555-4555-8555-555555555201"
        let currentEpoch = ColdLaunchLockedBox(0)
        let messageAfterCursors = ColdLaunchLockedBox<[String]>([])

        register { request in
            let path = request.url?.path ?? ""
            let queryItems = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
            let after = queryItems?.first(where: { $0.name == "after" })?.value ?? "0"

            if request.httpMethod == "GET", path == "/v1/me/tasks" {
                return .json(statusCode: 200, body: #"{"tasks":[]}"#)
            }
            if request.httpMethod == "GET", path == "/v1/conversations/\(conversationID)/messages" {
                messageAfterCursors.modify { $0.append(after) }
                let epoch = currentEpoch.read()
                let msgID = epoch == 0 ? oldMsgID : newEpochMsgID
                let text = epoch == 0 ? "Old epoch message" : "Fresh epoch message"
                return .json(statusCode: 200, body: """
                {
                  "conversation_id":"\(conversationID)",
                  "transcript_epoch":\(epoch),
                  "messages":[
                    {"message_id":"\(msgID)","sequence":1,"created_at":"2026-12-01T09:00:00Z","kind":"ember","text":"\(text)","model_label":"deepseek-chat","simulated":false}
                  ],
                  "next_after":1,
                  "has_more":false
                }
                """)
            }
            return .json(statusCode: 404, body: "{}")
        }

        let first = try makeHostSetup(directory: directory, bootstrapResults: [.success(AuthFixture.me(transcriptEpoch: 0))])
        await first.model.start()
        XCTAssertEqual(first.model.snapshot?.messages.first?.id.rawValue.uuidString.lowercased(), oldMsgID)

        // Cloud clears transcript and advances epoch to 1.
        currentEpoch.modify { $0 = 1 }
        let second = try makeHostSetup(directory: directory, bootstrapResults: [.success(AuthFixture.me(transcriptEpoch: 1))])
        XCTAssertEqual(second.model.snapshot?.messages.first?.id.rawValue.uuidString.lowercased(), oldMsgID)

        await second.model.start()
        XCTAssertEqual(messageAfterCursors.read(), ["0", "0"])
        XCTAssertEqual(second.model.snapshot?.messages.count, 1)
        XCTAssertEqual(second.model.snapshot?.messages.first?.id.rawValue.uuidString.lowercased(), newEpochMsgID)
    }

    func testOfflineWarmLaunchPreservesCachedTranscriptAndRecoversOnRetry() async throws {
        let directory = makeTempDirectory()
        let conversationID = AuthFixture.conversationID.uuidString.lowercased()
        let msg1ID = "55555555-5555-4555-8555-555555555301"

        register { request in
            let path = request.url?.path ?? ""
            let queryItems = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
            let after = Int(queryItems?.first(where: { $0.name == "after" })?.value ?? "0") ?? 0

            if request.httpMethod == "GET", path == "/v1/me/tasks" {
                return .json(statusCode: 200, body: #"{"tasks":[]}"#)
            }
            if request.httpMethod == "GET", path == "/v1/conversations/\(conversationID)/messages" {
                let messages = after < 1
                    ? """
                    {"message_id":"\(msg1ID)","sequence":1,"created_at":"2026-12-01T09:00:00Z","kind":"ember","text":"Cached reply","model_label":"deepseek-chat","simulated":false}
                    """
                    : ""
                return .json(statusCode: 200, body: """
                {
                  "conversation_id":"\(conversationID)",
                  "transcript_epoch":0,
                  "messages":[\(messages)],
                  "next_after":1,
                  "has_more":false
                }
                """)
            }
            return .json(statusCode: 404, body: "{}")
        }

        let first = try makeHostSetup(directory: directory)
        await first.model.start()
        XCTAssertEqual(first.model.snapshot?.messages.count, 1)

        // Relaunch offline, then recover on Retry.
        let second = try makeHostSetup(
            directory: directory,
            bootstrapResults: [
                .failure(.offline),
                .success(AuthFixture.me(transcriptEpoch: 0)),
            ]
        )
        await second.model.start()

        // Cached history must remain readable with a non-destructive refresh banner.
        XCTAssertEqual(second.model.snapshot?.messages.count, 1)
        XCTAssertEqual(second.model.reply, .idle)
        XCTAssertEqual(second.model.refreshErrorMessage, LiveConversationCopy.connectionUnavailable)
        XCTAssertFalse(second.model.requiresSignIn)

        // Tapping Retry completes bootstrap and clears the banner.
        await second.model.refreshConversationAndTasks()
        XCTAssertNil(second.model.refreshErrorMessage)
        XCTAssertEqual(second.model.snapshot?.messages.count, 1)
    }

    func testAuthRevocationAndSignOutClearMemoryAndDiskCache() async throws {
        let directory = makeTempDirectory()
        let conversationID = AuthFixture.conversationID.uuidString.lowercased()
        let msg1ID = "55555555-5555-4555-8555-555555555401"
        let messageAfterCursors = ColdLaunchLockedBox<[String]>([])

        register { request in
            let path = request.url?.path ?? ""
            let queryItems = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
            let after = queryItems?.first(where: { $0.name == "after" })?.value ?? "0"
            if request.httpMethod == "GET", path == "/v1/me/tasks" {
                return .json(statusCode: 200, body: #"{"tasks":[]}"#)
            }
            if request.httpMethod == "GET", path == "/v1/conversations/\(conversationID)/messages" {
                messageAfterCursors.modify { $0.append(after) }
                return .json(statusCode: 200, body: """
                {
                  "conversation_id":"\(conversationID)",
                  "transcript_epoch":0,
                  "messages":[
                    {"message_id":"\(msg1ID)","sequence":1,"created_at":"2026-12-01T09:00:00Z","kind":"ember","text":"Secret chat","model_label":"deepseek-chat","simulated":false}
                  ],
                  "next_after":1,
                  "has_more":false
                }
                """)
            }
            return .json(statusCode: 404, body: "{}")
        }

        // Seed cache on launch 1.
        let first = try makeHostSetup(directory: directory)
        await first.model.start()
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.cache.fileURL.path))

        // Launch 2 receives 401 (both initial and post-refresh retry) -> must wipe memory + disk cache and require sign-in.
        let revoked = try makeHostSetup(
            directory: directory,
            bootstrapResults: [.failure(.unauthenticated)]
        )
        XCTAssertEqual(revoked.model.snapshot?.messages.count, 1)
        await revoked.model.start()
        XCTAssertTrue(revoked.model.requiresSignIn)
        XCTAssertNil(revoked.model.snapshot)
        XCTAssertNil(revoked.model.profile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: revoked.cache.fileURL.path))

        // Re-seed cache, then verify 403 (accessDenied) clears BOTH disk cache and repository's in-memory cache
        // (subsequent load starts from after=0 rather than using stale cached sequence).
        let reseeded = try makeHostSetup(directory: directory)
        await reseeded.model.start()
        XCTAssertTrue(FileManager.default.fileExists(atPath: reseeded.cache.fileURL.path))

        let denied = try makeHostSetup(
            directory: directory,
            bootstrapResults: [
                .failure(.accessDenied),
                .success(AuthFixture.me(transcriptEpoch: 0)),
            ]
        )
        XCTAssertEqual(denied.model.snapshot?.messages.count, 1)
        await denied.model.start()
        XCTAssertTrue(denied.model.requiresSignIn)
        XCTAssertNil(denied.model.snapshot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: denied.cache.fileURL.path))

        messageAfterCursors.modify { $0.removeAll() }
        _ = try await denied.repository.load(includeWebEvidence: false)
        XCTAssertEqual(messageAfterCursors.read(), ["0"])

        // Seed cache again and verify explicit sign-out also wipes disk cache.
        let third = try makeHostSetup(directory: directory)
        await third.model.start()
        XCTAssertTrue(FileManager.default.fileExists(atPath: third.cache.fileURL.path))
        await third.model.signOut()
        XCTAssertTrue(third.model.requiresSignIn)
        XCTAssertNil(third.model.snapshot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: third.cache.fileURL.path))
    }

    func testFencedOrMissingSessionNeverHydratesCachedTranscript() async throws {
        let directory = makeTempDirectory()
        let conversationID = AuthFixture.conversationID.uuidString.lowercased()
        let msg1ID = "55555555-5555-4555-8555-555555555501"

        register { request in
            let path = request.url?.path ?? ""
            if request.httpMethod == "GET", path == "/v1/me/tasks" {
                return .json(statusCode: 200, body: #"{"tasks":[]}"#)
            }
            if request.httpMethod == "GET", path == "/v1/conversations/\(conversationID)/messages" {
                return .json(statusCode: 200, body: """
                {
                  "conversation_id":"\(conversationID)",
                  "transcript_epoch":0,
                  "messages":[
                    {"message_id":"\(msg1ID)","sequence":1,"created_at":"2026-12-01T09:00:00Z","kind":"ember","text":"Protected reply","model_label":"deepseek-chat","simulated":false}
                  ],
                  "next_after":1,
                  "has_more":false
                }
                """)
            }
            return .json(statusCode: 404, body: "{}")
        }

        // Populate disk cache on launch 1.
        let seeded = try makeHostSetup(directory: directory)
        await seeded.model.start()
        XCTAssertTrue(FileManager.default.fileExists(atPath: seeded.cache.fileURL.path))

        // Armed recovery fence must block synchronous warm-start hydration.
        let fenced = try makeHostSetup(directory: directory, isFenceArmed: true)
        XCTAssertNil(fenced.model.snapshot)
        XCTAssertNil(fenced.model.profile)

        // Missing Keychain session must block synchronous warm-start hydration.
        let signedOut = try makeHostSetup(directory: directory, storedRecord: nil)
        XCTAssertNil(signedOut.model.snapshot)
        XCTAssertNil(signedOut.model.profile)
    }

    func testSignOutDuringInFlightWebEvidenceHydrationDoesNotResurrectDiskCache() async throws {
        let directory = makeTempDirectory()
        let conversationID = AuthFixture.conversationID.uuidString.lowercased()
        let msg1ID = "55555555-5555-4555-8555-555555555601"
        let webEvidenceStarted = ColdLaunchLockedBox(false)

        register { request in
            let path = request.url?.path ?? ""
            if request.httpMethod == "GET", path == "/v1/me/tasks" {
                return .json(statusCode: 200, body: #"{"tasks":[]}"#)
            }
            if request.httpMethod == "GET", path == "/v1/conversations/\(conversationID)/messages" {
                return .json(statusCode: 200, body: """
                {
                  "conversation_id":"\(conversationID)",
                  "transcript_epoch":0,
                  "messages":[
                    {"message_id":"\(msg1ID)","sequence":1,"created_at":"2026-12-01T09:00:00Z","kind":"ember","text":"Warm reply","model_label":"deepseek-chat","simulated":false}
                  ],
                  "next_after":1,
                  "has_more":false
                }
                """)
            }
            if request.httpMethod == "GET", path == "/v2/conversations/\(conversationID)/web-evidence" {
                webEvidenceStarted.modify { $0 = true }
                var response = URLProtocolStubResponse.json(statusCode: 200, body: """
                {
                  "conversation_id":"\(conversationID)",
                  "transcript_epoch":0,
                  "items":[
                    {
                      "response_message_id":"\(msg1ID)",
                      "sequence":1,
                      "web_evidence":{
                        "schema_version":1,
                        "turn_id":"88888888-8888-4888-8888-888888888601",
                        "status":"completed",
                        "sources":[
                          {"source_id":"s1","index":1,"title":"Source","url":"https://example.com","domain":"example.com","fetched":true}
                        ]
                      }
                    }
                  ],
                  "next_after":1,
                  "has_more":false
                }
                """)
                response.delayNanoseconds = 250_000_000
                return response
            }
            return .json(statusCode: 404, body: "{}")
        }

        let setup = try makeHostSetup(directory: directory)
        let startTask = Task { await setup.model.start() }

        // Wait until phase-2 web-evidence hydration is suspended in-flight, then sign out.
        let deadline = ContinuousClock.now + .seconds(2)
        while !webEvidenceStarted.read() && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(webEvidenceStarted.read(), "Expected web-evidence hydration to start")

        await setup.model.signOut()
        await startTask.value
        try? await Task.sleep(for: .milliseconds(320))

        XCTAssertTrue(setup.model.requiresSignIn)
        XCTAssertNil(setup.model.snapshot)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: setup.cache.fileURL.path),
            "In-flight hydration resuming after sign-out must never resurrect the disk cache"
        )
    }

    func testConcurrentLoadDuringWebEvidenceHydrationNeverPersistsStaleMessagesWithNewerCursor() async throws {
        let directory = makeTempDirectory()
        let conversationID = AuthFixture.conversationID.uuidString.lowercased()
        let msg1ID = "55555555-5555-4555-8555-555555555701"
        let msg2ID = "55555555-5555-4555-8555-555555555702"
        let msg3ID = "55555555-5555-4555-8555-555555555703"
        let msg4ID = "55555555-5555-4555-8555-555555555704"
        let hasMessages34 = ColdLaunchLockedBox(false)
        let webEvidenceCallCount = ColdLaunchLockedBox(0)

        register { request in
            let path = request.url?.path ?? ""
            let queryItems = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
            let after = Int(queryItems?.first(where: { $0.name == "after" })?.value ?? "0") ?? 0

            if request.httpMethod == "GET", path == "/v1/conversations/\(conversationID)/messages" {
                var items: [String] = []
                if after < 1 {
                    items.append("""
                    {"message_id":"\(msg1ID)","sequence":1,"created_at":"2026-12-01T09:00:00Z","kind":"user","text":"One","client_submission_id":"66666666-6666-4666-8666-666666666701"}
                    """)
                }
                if after < 2 {
                    items.append("""
                    {"message_id":"\(msg2ID)","sequence":2,"created_at":"2026-12-01T09:00:01Z","kind":"ember","text":"Two","model_label":"deepseek-chat","simulated":false}
                    """)
                }
                if hasMessages34.read(), after < 3 {
                    items.append("""
                    {"message_id":"\(msg3ID)","sequence":3,"created_at":"2026-12-01T09:01:00Z","kind":"user","text":"Three","client_submission_id":"66666666-6666-4666-8666-666666666703"}
                    """)
                }
                if hasMessages34.read(), after < 4 {
                    items.append("""
                    {"message_id":"\(msg4ID)","sequence":4,"created_at":"2026-12-01T09:01:01Z","kind":"ember","text":"Four","model_label":"deepseek-chat","simulated":false}
                    """)
                }
                let nextAfter = hasMessages34.read() ? max(after, 4) : max(after, 2)
                return .json(statusCode: 200, body: """
                {
                  "conversation_id":"\(conversationID)",
                  "transcript_epoch":0,
                  "messages":[\(items.joined(separator: ","))],
                  "next_after":\(nextAfter),
                  "has_more":false
                }
                """)
            }
            if request.httpMethod == "GET", path == "/v2/conversations/\(conversationID)/web-evidence" {
                var callNum = 0
                webEvidenceCallCount.modify {
                    $0 += 1
                    callNum = $0
                }
                var response = URLProtocolStubResponse.json(statusCode: 200, body: """
                {
                  "conversation_id":"\(conversationID)",
                  "transcript_epoch":0,
                  "items":[],
                  "next_after":\(max(after, 2)),
                  "has_more":false
                }
                """)
                if callNum == 1 {
                    response.delayNanoseconds = 200_000_000
                }
                return response
            }
            return .json(statusCode: 404, body: "{}")
        }

        let setup = try makeHostSetup(directory: directory)
        _ = try await setup.repository.bootstrap()
        let initial = try await setup.repository.load(includeWebEvidence: false)
        XCTAssertEqual(initial.messages.map(\.sequence), [1, 2])

        // Start hydration for older snapshot [1, 2], then concurrently load [3, 4] while hydration is suspended.
        let hydrateTask = Task { try await setup.repository.hydrateWebEvidence(for: initial) }
        try? await Task.sleep(for: .milliseconds(30))
        hasMessages34.modify { $0 = true }
        let newer = try await setup.repository.load(includeWebEvidence: false)
        XCTAssertEqual(newer.messages.map(\.sequence), [1, 2, 3, 4])

        _ = try await hydrateTask.value

        let persisted = try XCTUnwrap(setup.cache.loadWarmStartSynchronously(for: AuthFixture.consumerID))
        XCTAssertEqual(persisted.highestSequence, 4)
        XCTAssertEqual(
            persisted.snapshot.messages.map(\.sequence),
            [1, 2, 3, 4],
            "Persisted cache must never pair older messages [1, 2] with newer highestSequence 4"
        )
    }

    func testOfflineWarmLaunchSendRestoresDraftWithoutFalseUnknownAcknowledgementAndRetryRunsStart() async throws {
        let directory = makeTempDirectory()
        let conversationID = AuthFixture.conversationID.uuidString.lowercased()
        let msg1ID = "55555555-5555-4555-8555-555555555801"

        register { request in
            let path = request.url?.path ?? ""
            let queryItems = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
            let after = Int(queryItems?.first(where: { $0.name == "after" })?.value ?? "0") ?? 0

            if request.httpMethod == "GET", path == "/v1/me/tasks" {
                return .json(statusCode: 200, body: #"{"tasks":[]}"#)
            }
            if request.httpMethod == "GET", path == "/v1/conversations/\(conversationID)/messages" {
                let messages = after < 1
                    ? """
                    {"message_id":"\(msg1ID)","sequence":1,"created_at":"2026-12-01T09:00:00Z","kind":"ember","text":"Cached reply","model_label":"deepseek-chat","simulated":false}
                    """
                    : ""
                return .json(statusCode: 200, body: """
                {
                  "conversation_id":"\(conversationID)",
                  "transcript_epoch":0,
                  "messages":[\(messages)],
                  "next_after":1,
                  "has_more":false
                }
                """)
            }
            return .json(statusCode: 404, body: "{}")
        }

        // Seed cache on launch 1.
        let seeded = try makeHostSetup(directory: directory)
        await seeded.model.start()
        XCTAssertEqual(seeded.model.snapshot?.messages.count, 1)

        // Launch 2 offline: bootstrap fails twice (initial start + send retry), then succeeds on retry().
        let offline = try makeHostSetup(
            directory: directory,
            bootstrapResults: [
                .failure(.offline),
                .failure(.offline),
                .success(AuthFixture.me(transcriptEpoch: 0)),
            ]
        )
        await offline.model.start()
        XCTAssertEqual(offline.model.snapshot?.messages.count, 1)
        XCTAssertEqual(offline.model.refreshErrorMessage, LiveConversationCopy.connectionUnavailable)

        // Attempting to send while bootstrap hasn't succeeded must restore draft cleanly without
        // falsely claiming unknown acknowledgement.
        await offline.model.send("Draft while offline")
        XCTAssertEqual(offline.model.command, .idle)
        XCTAssertNil(offline.model.pendingOutgoingText)
        XCTAssertEqual(offline.model.rejectedDraftText, "Draft while offline")
        XCTAssertEqual(offline.model.pendingRejectedDraftRestoration?.text, "Draft while offline")
        XCTAssertEqual(offline.model.snapshot?.messages.count, 1)

        // retry() must run start() cleanly when initial bootstrap hasn't completed yet.
        await offline.model.retry()
        XCTAssertNil(offline.model.refreshErrorMessage)
        XCTAssertEqual(offline.model.snapshot?.messages.count, 1)
    }

    func testEpochChangeWithSubsequentLoadFailureImmediatelyDiscardsStaleCache() async throws {
        let directory = makeTempDirectory()
        let conversationID = AuthFixture.conversationID.uuidString.lowercased()
        let oldMsgID = "55555555-5555-4555-8555-555555555901"
        let failMessagesWith503 = ColdLaunchLockedBox(false)

        register { request in
            let path = request.url?.path ?? ""
            if request.httpMethod == "GET", path == "/v1/me/tasks" {
                return .json(statusCode: 200, body: #"{"tasks":[]}"#)
            }
            if request.httpMethod == "GET", path == "/v1/conversations/\(conversationID)/messages" {
                if failMessagesWith503.read() {
                    return .json(statusCode: 503, body: "{}")
                }
                return .json(statusCode: 200, body: """
                {
                  "conversation_id":"\(conversationID)",
                  "transcript_epoch":0,
                  "messages":[
                    {"message_id":"\(oldMsgID)","sequence":1,"created_at":"2026-12-01T09:00:00Z","kind":"ember","text":"Deleted epoch-0 message","model_label":"deepseek-chat","simulated":false}
                  ],
                  "next_after":1,
                  "has_more":false
                }
                """)
            }
            return .json(statusCode: 404, body: "{}")
        }

        let first = try makeHostSetup(directory: directory, bootstrapResults: [.success(AuthFixture.me(transcriptEpoch: 0))])
        await first.model.start()
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.cache.fileURL.path))

        // Cloud advances transcriptEpoch to 1, then /messages returns 503.
        failMessagesWith503.modify { $0 = true }
        let second = try makeHostSetup(directory: directory, bootstrapResults: [.success(AuthFixture.me(transcriptEpoch: 1))])
        XCTAssertEqual(second.model.snapshot?.messages.count, 1)

        await second.model.start()
        XCTAssertNil(
            second.model.snapshot,
            "Stale epoch-0 snapshot must be discarded immediately once GET /v1/me reports epoch 1"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: second.cache.fileURL.path),
            "Stale epoch-0 disk cache must be cleared immediately on bootstrap epoch mismatch"
        )
    }

    func testPartiallyMalformedMessageInsideCacheEnvelopeFailsOpenAsCacheMiss() throws {
        let directory = makeTempDirectory()
        let cache = LiveConversationSnapshotCache(directory: directory)
        let profile = AuthFixture.me(transcriptEpoch: 0)
        let convID = ConversationID(rawValue: profile.conversation.conversationID)
        let snapshot = ConversationSnapshot(
            conversation: Conversation(
                id: convID,
                createdAt: profile.conversation.createdAt,
                updatedAt: profile.conversation.updatedAt
            ),
            messages: [
                ConversationMessage(
                    id: MessageID(rawValue: UUID()),
                    conversationID: convID,
                    sequence: 1,
                    createdAt: Date(timeIntervalSince1970: 1_760_000_000),
                    kind: .user(text: "Valid message")
                ),
            ],
            assistantTurns: []
        )
        cache.save(
            profile: profile,
            snapshot: snapshot,
            highestSequence: 1,
            webEvidenceScannedThroughSequence: 1,
            hasConfirmedWebEvidenceEndpoint: true
        )

        // Tamper with one message's sequence to 0 (invalid) while keeping valid JSON structure.
        let raw = try String(contentsOf: cache.fileURL, encoding: .utf8)
        let tampered = raw.replacingOccurrences(of: "\"sequence\":1", with: "\"sequence\":0")
        XCTAssertNotEqual(raw, tampered)
        try Data(tampered.utf8).write(to: cache.fileURL, options: .atomic)

        XCTAssertNil(
            cache.loadWarmStartSynchronously(for: profile.consumerID),
            "Cache envelope containing an invalid message must fail open as a cache miss"
        )
    }

    // MARK: - Helpers

    private func makeHostSetup(
        directory: URL,
        bootstrapResults: [Result<EmberMeDTO, AuthError>]? = nil,
        storedRecord: EmberSessionRecord? = AuthFixture.record(),
        isFenceArmed: Bool = false
    ) throws -> (model: LiveConversationHostModel, repository: LiveConversationRepository, cache: LiveConversationSnapshotCache) {
        let session = StubSession.make()
        sessions.append(session)
        let api = FakeEmberSessionAPI()
        if let bootstrapResults {
            api.setBootstrapResults(bootstrapResults)
        }
        let transport = try EmberAuthenticatedTransport(
            baseURL: AuthFixture.baseURL,
            client: EmberAPIClient(session: session)
        )
        let store = InMemoryEmberSessionStore(initialRecord: storedRecord)
        let fence = InMemorySessionRecoveryFence()
        if isFenceArmed {
            try fence.arm()
        }
        let journal = LiveConversationJournal(directory: directory)
        let cache = LiveConversationSnapshotCache(directory: directory)
        let warmStart: LiveConversationWarmStart? = if !fence.isArmed,
                                                       let record = try? store.load() {
            cache.loadWarmStartSynchronously(for: record.consumerID)
        } else {
            nil
        }
        let auth = LiveAuthSessionCoordinator(dependencies: .init(
            api: api,
            transport: transport,
            store: store,
            appleSignIn: FakeAppleSignInAuthorizer(behavior: .fail(.appleCancelled)),
            fence: fence,
            signOutCleanupHooks: [{
                try? await journal.reset()
                cache.clear()
            }],
            now: { AuthFixture.epoch }
        ))
        let repository = LiveConversationRepository(
            client: LiveB1ConversationClient(auth: auth),
            journal: journal,
            snapshotCache: cache,
            initialWarmStart: warmStart,
            supportsStreaming: false
        )
        let model = LiveConversationHostModel(
            repository: repository,
            auth: auth,
            initialWarmStart: warmStart,
            onClearLocalCache: { cache.clear() }
        )
        models.append(model)
        return (model, repository, cache)
    }

    private func makeTempDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ember-cold-launch-\(UUID().uuidString)", isDirectory: true)
        directories.append(dir)
        return dir
    }

    private func register(_ handler: @escaping StubURLProtocol.Handler) {
        registrations.append(StubURLProtocol.register(handler, forHost: AuthFixture.baseURL.host!))
    }
}
