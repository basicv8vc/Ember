import Foundation

actor MockAuthController: LiveAuthControlling {
    private var isSignedIn = true
    private var cleanupHooks: [@Sendable () async -> Void] = []

    func signInWithApple() async throws -> EmberSessionRecord {
        isSignedIn = true
        return EmberSessionRecord(
            sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000b302")!,
            consumerID: UUID(uuidString: "00000000-0000-4000-8000-00000000b303")!,
            accessToken: EmberAccessToken("ems_mock_b3_session_token")!,
            expiresAt: Date().addingTimeInterval(3600),
            storedAt: Date()
        )
    }

    func logout() async -> LogoutOutcome {
        isSignedIn = false
        for hook in cleanupHooks {
            await hook()
        }
        return .revokedRemotely
    }

    func registerSignOutCleanup(_ hook: @escaping @Sendable () async -> Void) async {
        cleanupHooks.append(hook)
    }

    func signedInState() -> Bool {
        isSignedIn
    }
}

/// Mock B1-shaped conversation repository used by `--ember-mock-chat-tasks` UI verification
/// to drive `LiveConversationHost` with `task_reference`, `outcome_reference`, and normal chat.
actor MockB3ConversationRepository: LiveConversationServiceProtocol {
    static let consumerID = UUID(uuidString: "00000000-0000-4000-8000-00000000b303")!
    static let conversationID = ConversationID(
        rawValue: UUID(uuidString: "00000000-0000-4000-8000-00000000b304")!
    )

    private let taskRepository: MockSessionTaskRepository
    private let seedFixtures: Bool
    private let seedWebSources: Bool
    private var messages: [ConversationMessage]
    private var webEvidenceByMessageID: [MessageID: WebEvidence]
    private var pendingTurnID: UUID?

    init(
        taskRepository: MockSessionTaskRepository,
        initialUserMessages: [String] = [],
        seedFixtures: Bool = true,
        seedWebSources: Bool = false
    ) {
        self.taskRepository = taskRepository
        self.seedFixtures = seedFixtures
        self.seedWebSources = seedWebSources
        let seeded = Self.buildTimeline(
            extraUserTexts: initialUserMessages,
            seedFixtures: seedFixtures,
            seedWebSources: seedWebSources
        )
        self.messages = seeded.messages
        self.webEvidenceByMessageID = seeded.webEvidenceByMessageID
    }

    func bootstrap() async throws -> EmberMeDTO {
        let baseDate = Date(timeIntervalSince1970: 1_763_196_800)
        return EmberMeDTO(
            consumerID: Self.consumerID,
            agent: EmberMeDTO.Agent(
                agentID: MockSessionTaskRepository.agentID,
                displayName: "Ember (Mock)"
            ),
            conversation: EmberMeDTO.Conversation(
                conversationID: Self.conversationID.rawValue,
                transcriptEpoch: 0,
                createdAt: baseDate,
                updatedAt: Date()
            )
        )
    }

    func load() async throws -> ConversationSnapshot {
        let persistedMessages = await taskRepository.appendedUserMessages()
        let seeded = Self.buildTimeline(
            extraUserTexts: persistedMessages,
            seedFixtures: seedFixtures,
            seedWebSources: seedWebSources
        )
        messages = seeded.messages
        webEvidenceByMessageID = seeded.webEvidenceByMessageID
        return ConversationSnapshot(
            conversation: Conversation(
                id: Self.conversationID,
                createdAt: Date(timeIntervalSince1970: 1_763_196_800),
                updatedAt: Date()
            ),
            messages: messages,
            assistantTurns: [],
            webEvidenceByMessageID: webEvidenceByMessageID
        )
    }

    func recoverAfterRelaunch() async throws -> ConversationSnapshot {
        try await load()
    }

    func pending() async throws -> LiveConversationJournal.Pending? { nil }

    func activeTurn() async throws -> LiveConversationJournal.Turn? { nil }

    func rejectedDraft() async throws -> LiveConversationJournal.Pending? { nil }

    func uploadAttachment(filename: String, mediaType: String, data: Data) async throws -> StagedUploadReceiptDTO {
        let normalizedType = B3AttachmentLimits.normalizedMediaType(mediaType)
        let safeName = B3AttachmentLimits.safeUploadFilename(filename, mediaType: normalizedType)
        guard B3AttachmentLimits.isSafeMediaType(normalizedType),
              data.count <= B3AttachmentLimits.maxFileBytes else {
            throw LiveB1Failure.rejected
        }
        let now = ISO8601DateFormatter().string(from: Date())
        let expires = ISO8601DateFormatter().string(from: Date().addingTimeInterval(86_400))
        return StagedUploadReceiptDTO(
            uploadID: UUID(),
            filename: safeName,
            mediaType: normalizedType,
            size: data.count,
            sha256: String(repeating: "0", count: 64),
            expiresAt: expires,
            createdAt: now
        )
    }

    func send(text: String, attachmentIDs: [UUID] = []) async throws -> LiveB1Receipt {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, attachmentIDs.count <= B3AttachmentLimits.maxAttachmentsPerMessage else {
            throw LiveB1Failure.rejected
        }
        await taskRepository.recordUserMessage(trimmed)
        let persisted = await taskRepository.appendedUserMessages()
        let seeded = Self.buildTimeline(
            extraUserTexts: persisted,
            seedFixtures: seedFixtures,
            seedWebSources: seedWebSources
        )
        messages = seeded.messages
        webEvidenceByMessageID = seeded.webEvidenceByMessageID

        let turnID = UUID()
        pendingTurnID = turnID
        let userSeq = max(1, messages.count - 1)
        return LiveB1Receipt(
            clientSubmissionID: UUID(),
            conversationID: Self.conversationID.rawValue,
            messageID: UUID(),
            sequence: userSeq,
            text: trimmed,
            turnID: turnID,
            transcriptEpoch: 0
        )
    }

    func sendStreaming(text: String, attachmentIDs: [UUID] = []) async throws -> LiveConversationSendSession {
        let receipt = try await send(text: text, attachmentIDs: attachmentIDs)
        guard seedWebSources else {
            return LiveConversationSendSession(receipt: receipt, events: nil)
        }

        let persisted = await taskRepository.appendedUserMessages()
        let latestIndex = max(0, persisted.count - 1)
        let replySuffix = String(format: "%04x", 0xB401 + latestIndex * 2)
        let responseMessageID = UUID(uuidString: "00000000-0000-4000-8000-00000000\(replySuffix)")!
        let turnID = receipt.turnID
        let conversationID = Self.conversationID.rawValue
        let userMessageID = receipt.messageID
        let evidence = Self.makeStreamedEvidence(turnID: turnID)

        let stream = AsyncThrowingStream<LiveV2StreamEvent, Error> { continuation in
            let task = Task {
                let chunks = [
                    "[SIMULATED] Streaming ",
                    "verified summary for \"\(receipt.text)\" ",
                    "with structured web sources.",
                ]
                for chunk in chunks {
                    try? await Task.sleep(for: .milliseconds(120))
                    if Task.isCancelled {
                        continuation.finish()
                        return
                    }
                    continuation.yield(.delta(turnID: turnID, text: chunk))
                }
                let turn = LiveB1Turn(
                    id: turnID,
                    conversationID: conversationID,
                    status: .completed
                )
                continuation.yield(
                    .committed(
                        turn: turn,
                        responseMessageID: responseMessageID,
                        sequence: receipt.sequence + 1,
                        webEvidence: evidence
                    )
                )
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
        return LiveConversationSendSession(receipt: receipt, events: stream)
    }

    func reconcilePending() async throws -> LiveB1Receipt? { nil }

    func pollActiveTurn() async throws -> LiveB1Turn? {
        guard let turnID = pendingTurnID else { return nil }
        pendingTurnID = nil
        return LiveB1Turn(
            id: turnID,
            conversationID: Self.conversationID.rawValue,
            status: .completed
        )
    }

    func cancelActiveTurn() async throws -> LiveB1Turn? {
        let turnID = pendingTurnID ?? UUID()
        pendingTurnID = nil
        return LiveB1Turn(
            id: turnID,
            conversationID: Self.conversationID.rawValue,
            status: .cancelled
        )
    }

    func clearOnLogout() async {
        pendingTurnID = nil
    }

    private static func buildTimeline(
        extraUserTexts: [String],
        seedFixtures: Bool,
        seedWebSources: Bool
    ) -> (messages: [ConversationMessage], webEvidenceByMessageID: [MessageID: WebEvidence]) {
        let t0 = Date(timeIntervalSince1970: 1_763_196_800)
        var list: [ConversationMessage] = []
        var evidenceMap: [MessageID: WebEvidence] = [:]

        if seedWebSources {
            let partialTurnMessageID = MessageID(rawValue: UUID(uuidString: "00000000-0000-4000-8000-00000000b508")!)
            let singleSourceMessageID = MessageID(rawValue: UUID(uuidString: "00000000-0000-4000-8000-00000000b514")!)

            let turns: [(String, String, UUID)] = [
                (
                    "Compare Cloudflare Workers CPU profiling options for Durable Objects.",
                    "[SIMULATED] Workers and Durable Objects expose CPU time and heap allocation traces via Wrangler tail and observability metrics.",
                    UUID(uuidString: "00000000-0000-4000-8000-00000000b502")!
                ),
                (
                    "How should we structure SwiftUI timeline scroll anchoring for long threads?",
                    "[SIMULATED] Keep scroll following anchored until the user scrolls upward past the settled bottom tolerance, then show Jump to Latest.",
                    UUID(uuidString: "00000000-0000-4000-8000-00000000b504")!
                ),
                (
                    "What checks keep in-app Safari browsing safe for web citations?",
                    "[SIMULATED] Reject non-HTTP(S) schemes, embedded credentials, and private/local IP hosts before opening SFSafariViewController.",
                    UUID(uuidString: "00000000-0000-4000-8000-00000000b506")!
                ),
                (
                    "Summarize recent runtime changelog notes across Cloudflare, Swift, and Apple platforms.",
                    "[SIMULATED] Compiled five web references below covering Workers, Swift concurrency, and Apple UIKit/SwiftUI sheet guidance.",
                    partialTurnMessageID.rawValue
                ),
                (
                    "How does Dynamic Type affect bottom action pills in iOS chat UIs?",
                    "[SIMULATED] Preserving a 44pt minimum tap target while capping icon sizes keeps pills usable at Accessibility Large sizes.",
                    UUID(uuidString: "00000000-0000-4000-8000-00000000b510")!
                ),
                (
                    "Check whether VoiceOver announces source counts and read status cleanly.",
                    "[SIMULATED] Each source row merges title, display domain, read/searched status, and publication date into a single link label. Read [Swift Docs](https://www.swift.org/documentation/) directly in chat.",
                    UUID(uuidString: "00000000-0000-4000-8000-00000000b512")!
                ),
                (
                    "Give me one canonical Swift documentation link for SFSafariViewController.",
                    "[SIMULATED] Here is the single verified Swift/Apple documentation reference for in-app Safari presentation.",
                    singleSourceMessageID.rawValue
                ),
            ]

            var seq = 1
            for (idx, item) in turns.enumerated() {
                let userID = MessageID(rawValue: UUID(uuidString: String(format: "00000000-0000-4000-8000-00000000b5%02x", idx * 2 + 1))!)
                let emberID = MessageID(rawValue: item.2)
                list.append(ConversationMessage(
                    id: userID,
                    conversationID: conversationID,
                    sequence: seq,
                    createdAt: t0.addingTimeInterval(Double(idx * 40)),
                    kind: .user(text: item.0)
                ))
                seq += 1
                list.append(ConversationMessage(
                    id: emberID,
                    conversationID: conversationID,
                    sequence: seq,
                    createdAt: t0.addingTimeInterval(Double(idx * 40 + 5)),
                    kind: .ember(text: item.1)
                ))
                seq += 1
            }

            let multiSources: [WebSource] = [
                WebSource(
                    sourceID: "mock-ws-1",
                    index: 1,
                    title: "Workers Changelog · Cloudflare Workers docs",
                    url: URL(string: "https://developers.cloudflare.com/workers/platform/changelog/")!,
                    domain: "developers.cloudflare.com",
                    snippet: "Workers runtime updates and profiling tools.",
                    publishedAt: "2026-11-20T09:00:00Z",
                    fetched: true
                ),
                WebSource(
                    sourceID: "mock-ws-2",
                    index: 2,
                    title: "Swift Concurrency Documentation",
                    url: URL(string: "https://docs.swift.org/swift-book/documentation/the-swift-programming-language/concurrency/")!,
                    domain: "docs.swift.org",
                    snippet: "Structured concurrency in Swift.",
                    publishedAt: nil,
                    fetched: false
                ),
                WebSource(
                    sourceID: "mock-ws-3",
                    index: 3,
                    title: "Human Interface Guidelines: Sheets",
                    url: URL(string: "https://developer.apple.com/design/human-interface-guidelines/sheets")!,
                    domain: "developer.apple.com",
                    snippet: "Presenting resizable sheets on iOS.",
                    publishedAt: "2026-11-18T00:00:00Z",
                    fetched: true
                ),
                WebSource(
                    sourceID: "mock-ws-4",
                    index: 4,
                    title: "Durable Objects Best Practices",
                    url: URL(string: "https://github.com/cloudflare/workers-sdk")!,
                    domain: "github.com",
                    snippet: "SDK examples and patterns.",
                    publishedAt: nil,
                    fetched: false
                ),
                WebSource(
                    sourceID: "mock-ws-5",
                    index: 5,
                    title: "WebKit Safari View Service Notes",
                    url: URL(string: "https://webkit.org/blog/")!,
                    domain: "webkit.org",
                    snippet: "Web platform release notes.",
                    publishedAt: "2026-11-02T00:00:00Z",
                    fetched: true
                ),
            ].compactMap { $0 }

            if let partialEvidence = WebEvidence(
                turnID: UUID(uuidString: "00000000-0000-4000-8000-00000000c508")!,
                status: .partial,
                sources: multiSources
            ) {
                evidenceMap[partialTurnMessageID] = partialEvidence
            }

            if let singleSource = WebSource(
                sourceID: "mock-ws-single",
                index: 1,
                title: "SFSafariViewController · Apple Developer Documentation",
                url: URL(string: "https://developer.apple.com/documentation/safariservices/sfsafariviewcontroller")!,
                domain: "developer.apple.com",
                snippet: "Presents a web browsing interface.",
                publishedAt: "2026-11-25T00:00:00Z",
                fetched: true
            ),
               let singleEvidence = WebEvidence(
                turnID: UUID(uuidString: "00000000-0000-4000-8000-00000000c514")!,
                status: .completed,
                sources: [singleSource]
               ) {
                evidenceMap[singleSourceMessageID] = singleEvidence
            }
        } else if seedFixtures {
            list = [
                ConversationMessage(
                    id: MessageID(rawValue: UUID(uuidString: "00000000-0000-4000-8000-00000000b321")!),
                    conversationID: conversationID,
                    sequence: 1,
                    createdAt: t0,
                    kind: .user(text: "Please pull out Q4 launch action items from my meeting notes.")
                ),
                ConversationMessage(
                    id: MessageID(rawValue: UUID(uuidString: "00000000-0000-4000-8000-00000000b322")!),
                    conversationID: conversationID,
                    sequence: 2,
                    createdAt: t0.addingTimeInterval(15),
                    kind: .ember(text: "[SIMULATED] I started a Notes action-items task. Track persisted status in the card below:")
                ),
                ConversationMessage(
                    id: MessageID(rawValue: UUID(uuidString: "00000000-0000-4000-8000-00000000b323")!),
                    conversationID: conversationID,
                    sequence: 3,
                    createdAt: t0.addingTimeInterval(20),
                    kind: .taskReference(TaskReference(taskID: MockSessionTaskRepository.notesTaskID))
                ),
                ConversationMessage(
                    id: MessageID(rawValue: UUID(uuidString: "00000000-0000-4000-8000-00000000b324")!),
                    conversationID: conversationID,
                    sequence: 4,
                    createdAt: t0.addingTimeInterval(120),
                    kind: .outcomeReference(.taskResult(taskID: MockSessionTaskRepository.notesTaskID))
                ),
                ConversationMessage(
                    id: MessageID(rawValue: UUID(uuidString: "00000000-0000-4000-8000-00000000b325")!),
                    conversationID: conversationID,
                    sequence: 5,
                    createdAt: t0.addingTimeInterval(240),
                    kind: .user(text: "Also summarize the customer interview transcript when ready.")
                ),
                ConversationMessage(
                    id: MessageID(rawValue: UUID(uuidString: "00000000-0000-4000-8000-00000000b326")!),
                    conversationID: conversationID,
                    sequence: 6,
                    createdAt: t0.addingTimeInterval(250),
                    kind: .taskReference(TaskReference(taskID: MockSessionTaskRepository.runningTaskID))
                ),
            ]
        }

        var nextSeq = (list.map(\.sequence).max() ?? 0) + 1
        for (offset, text) in extraUserTexts.enumerated() {
            let suffix = String(format: "%04x", 0xB400 + offset * 2)
            let replySuffix = String(format: "%04x", 0xB401 + offset * 2)
            let userMsgID = UUID(uuidString: "00000000-0000-4000-8000-00000000\(suffix)")!
            let emberMsgID = UUID(uuidString: "00000000-0000-4000-8000-00000000\(replySuffix)")!

            list.append(ConversationMessage(
                id: MessageID(rawValue: userMsgID),
                conversationID: conversationID,
                sequence: nextSeq,
                createdAt: t0.addingTimeInterval(Double(300 + offset * 20)),
                kind: .user(text: text)
            ))
            nextSeq += 1

            let replyID = MessageID(rawValue: emberMsgID)
            let replyText = seedWebSources
                ? "[SIMULATED] Streaming verified summary for \"\(text)\" with structured web sources."
                : "[SIMULATED] Noted: \"\(text)\" — normal conversation stays in Chat while task work runs separately."
            list.append(ConversationMessage(
                id: replyID,
                conversationID: conversationID,
                sequence: nextSeq,
                createdAt: t0.addingTimeInterval(Double(302 + offset * 20)),
                kind: .ember(text: replyText)
            ))
            if seedWebSources {
                evidenceMap[replyID] = makeStreamedEvidence(turnID: emberMsgID)
            }
            nextSeq += 1
        }
        return (list, evidenceMap)
    }

    private static func makeStreamedEvidence(turnID: UUID) -> WebEvidence? {
        let sources = [
            WebSource(
                sourceID: "stream-ws-1",
                index: 1,
                title: "Cloudflare Workers Documentation",
                url: URL(string: "https://developers.cloudflare.com/workers/")!,
                domain: "developers.cloudflare.com",
                snippet: nil,
                publishedAt: "2026-11-28T00:00:00Z",
                fetched: true
            ),
            WebSource(
                sourceID: "stream-ws-2",
                index: 2,
                title: "Swift Evolution Proposals",
                url: URL(string: "https://www.swift.org/swift-evolution/")!,
                domain: "www.swift.org",
                snippet: nil,
                publishedAt: nil,
                fetched: false
            ),
        ].compactMap { $0 }
        return WebEvidence(turnID: turnID, status: .completed, sources: sources)
    }
}
