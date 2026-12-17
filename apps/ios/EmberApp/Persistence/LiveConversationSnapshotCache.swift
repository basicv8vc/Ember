import Foundation
import os

/// Warm-start projection restored synchronously from the encrypted local snapshot cache
/// when a matching, unfenced Keychain session is present on cold launch.
struct LiveConversationWarmStart: Equatable, Sendable {
    let profile: EmberMeDTO
    let snapshot: ConversationSnapshot
    let transcriptEpoch: Int
    let highestSequence: Int
    let webEvidenceScannedThroughSequence: Int
    let hasConfirmedWebEvidenceEndpoint: Bool
}

/// Encrypted, consumer-bound, read-only local transcript cache for instant cold launch.
///
/// Safety properties:
/// - Never creates synthetic message/conversation identities or modifies outbox semantics.
/// - Strictly bound to `consumerID`, `conversationID`, and server-authoritative `transcriptEpoch`.
/// - Stored at rest with `.completeFileProtectionUnlessOpen` and excluded from iCloud/iTunes backup.
/// - Cleared atomically on sign-out and auth revocation; corrupt cache files fail open as a cache miss.
final class LiveConversationSnapshotCache: Sendable {
    static let schemaVersion = 1
    static let maxCachedMessages = 400
    static let fileName = "transcript-cache-v1.json"

    private let file: URL
    private let lock = OSAllocatedUnfairLock<Void>(initialState: ())

    init(directory: URL? = nil) {
        let base = directory ?? FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0].appendingPathComponent("EmberConversation", isDirectory: true)
        self.file = base.appendingPathComponent(Self.fileName)
    }

    var fileURL: URL { file }

    /// Reads the cached warm-start snapshot synchronously for `consumerID`.
    /// Returns `nil` if no cache exists, the consumer does not match, or the file is corrupt.
    func loadWarmStartSynchronously(for consumerID: UUID) -> LiveConversationWarmStart? {
        lock.withLock { _ in
            guard FileManager.default.fileExists(atPath: file.path),
                  let data = try? Data(contentsOf: file),
                  let envelope = try? Self.makeDecoder().decode(CachedEnvelope.self, from: data),
                  envelope.schemaVersion == Self.schemaVersion,
                  envelope.consumerID == consumerID
            else {
                return nil
            }
            return envelope.toWarmStart()
        }
    }

    /// Persists the latest bounded conversation projection atomically to disk.
    /// Failures are non-fatal because cloud history remains the sole source of truth.
    func save(
        profile: EmberMeDTO,
        snapshot: ConversationSnapshot,
        highestSequence: Int,
        webEvidenceScannedThroughSequence: Int,
        hasConfirmedWebEvidenceEndpoint: Bool
    ) {
        let envelope = CachedEnvelope.from(
            profile: profile,
            snapshot: snapshot,
            highestSequence: highestSequence,
            webEvidenceScannedThroughSequence: webEvidenceScannedThroughSequence,
            hasConfirmedWebEvidenceEndpoint: hasConfirmedWebEvidenceEndpoint
        )
        lock.withLock { _ in
            do {
                let directory = file.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var metadata = URLResourceValues()
                metadata.isExcludedFromBackup = true
                var mutableDirectory = directory
                try? mutableDirectory.setResourceValues(metadata)

                let data = try Self.makeEncoder().encode(envelope)
                try data.write(to: file, options: [.atomic, .completeFileProtectionUnlessOpen])
            } catch {
                // Non-fatal: cache write errors must never block live messaging.
            }
        }
    }

    /// Removes any cached transcript from disk. Called on sign-out, auth revocation, and account switch.
    func clear() {
        lock.withLock { _ in
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

// MARK: - Private Codable Envelope

private extension LiveConversationSnapshotCache {
    struct CachedEnvelope: Codable {
        let schemaVersion: Int
        let consumerID: UUID
        let agentID: UUID
        let agentDisplayName: String
        let conversationID: UUID
        let transcriptEpoch: Int
        let conversationCreatedAt: Date
        let conversationUpdatedAt: Date
        let highestSequence: Int
        let messages: [CachedMessage]
        let webEvidenceByMessageID: [String: CachedWebEvidence]
        let webEvidenceScannedThroughSequence: Int
        let hasConfirmedWebEvidenceEndpoint: Bool

        static func from(
            profile: EmberMeDTO,
            snapshot: ConversationSnapshot,
            highestSequence: Int,
            webEvidenceScannedThroughSequence: Int,
            hasConfirmedWebEvidenceEndpoint: Bool
        ) -> CachedEnvelope {
            let sortedMessages = snapshot.messages.sorted { lhs, rhs in
                if lhs.sequence != rhs.sequence {
                    return lhs.sequence < rhs.sequence
                }
                return lhs.id.rawValue.uuidString < rhs.id.rawValue.uuidString
            }
            let boundedMessages = sortedMessages.count > LiveConversationSnapshotCache.maxCachedMessages
                ? Array(sortedMessages.suffix(LiveConversationSnapshotCache.maxCachedMessages))
                : sortedMessages
            let keptIDs = Set(boundedMessages.map(\.id))

            var cachedEvidence: [String: CachedWebEvidence] = [:]
            cachedEvidence.reserveCapacity(snapshot.webEvidenceByMessageID.count)
            for (messageID, evidence) in snapshot.webEvidenceByMessageID
            where keptIDs.contains(messageID) && evidence.hasDisplayableSources {
                cachedEvidence[messageID.rawValue.uuidString.lowercased()] = CachedWebEvidence(from: evidence)
            }

            let resolvedHighestSequence = max(highestSequence, boundedMessages.last?.sequence ?? 0)
            return CachedEnvelope(
                schemaVersion: LiveConversationSnapshotCache.schemaVersion,
                consumerID: profile.consumerID,
                agentID: profile.agent.agentID,
                agentDisplayName: profile.agent.displayName,
                conversationID: profile.conversation.conversationID,
                transcriptEpoch: profile.conversation.transcriptEpoch,
                conversationCreatedAt: profile.conversation.createdAt,
                conversationUpdatedAt: profile.conversation.updatedAt,
                highestSequence: resolvedHighestSequence,
                messages: boundedMessages.map(CachedMessage.init(from:)),
                webEvidenceByMessageID: cachedEvidence,
                webEvidenceScannedThroughSequence: max(0, webEvidenceScannedThroughSequence),
                hasConfirmedWebEvidenceEndpoint: hasConfirmedWebEvidenceEndpoint
            )
        }

        func toWarmStart() -> LiveConversationWarmStart? {
            guard transcriptEpoch >= 0, highestSequence >= 0 else { return nil }
            let convID = ConversationID(rawValue: conversationID)
            let profile = EmberMeDTO(
                consumerID: consumerID,
                agent: EmberMeDTO.Agent(agentID: agentID, displayName: agentDisplayName),
                conversation: EmberMeDTO.Conversation(
                    conversationID: conversationID,
                    transcriptEpoch: transcriptEpoch,
                    createdAt: conversationCreatedAt,
                    updatedAt: conversationUpdatedAt
                )
            )
            let domainMessages = messages.compactMap { $0.toDomain(conversationID: convID) }
            // Fail open rather than silently dropping a malformed message while keeping highestSequence.
            guard domainMessages.count == messages.count else { return nil }
            var domainEvidence: [MessageID: WebEvidence] = [:]
            domainEvidence.reserveCapacity(webEvidenceByMessageID.count)
            for (rawID, cached) in webEvidenceByMessageID {
                guard let uuid = UUID(uuidString: rawID),
                      let evidence = cached.toDomain(),
                      evidence.hasDisplayableSources else { continue }
                domainEvidence[MessageID(rawValue: uuid)] = evidence
            }
            let snapshot = ConversationSnapshot(
                conversation: Conversation(
                    id: convID,
                    createdAt: conversationCreatedAt,
                    updatedAt: conversationUpdatedAt
                ),
                messages: domainMessages,
                assistantTurns: [],
                webEvidenceByMessageID: domainEvidence
            )
            let effectiveHighest = max(highestSequence, domainMessages.map(\.sequence).max() ?? 0)
            return LiveConversationWarmStart(
                profile: profile,
                snapshot: snapshot,
                transcriptEpoch: transcriptEpoch,
                highestSequence: effectiveHighest,
                webEvidenceScannedThroughSequence: max(0, webEvidenceScannedThroughSequence),
                hasConfirmedWebEvidenceEndpoint: hasConfirmedWebEvidenceEndpoint
            )
        }
    }

    struct CachedMessage: Codable {
        enum KindTag: String, Codable {
            case user
            case ember
            case activity
            case taskReference
            case commitmentReference
            case outcomeTaskResult
            case outcomeArtifact
            case outcomeCommitment
        }

        let id: UUID
        let sequence: Int
        let turnID: UUID?
        let createdAt: Date
        let kind: KindTag
        let text: String?
        let activitySource: String?
        let primaryID: UUID?
        let secondaryID: UUID?

        init(from message: ConversationMessage) {
            self.id = message.id.rawValue
            self.sequence = message.sequence
            self.turnID = message.turnID?.rawValue
            self.createdAt = message.createdAt

            switch message.kind {
            case .user(let text):
                self.kind = .user
                self.text = text
                self.activitySource = nil
                self.primaryID = nil
                self.secondaryID = nil
            case .ember(let text):
                self.kind = .ember
                self.text = text
                self.activitySource = nil
                self.primaryID = nil
                self.secondaryID = nil
            case .activity(let activity):
                self.kind = .activity
                self.text = activity.text
                self.activitySource = activity.source.rawValue
                self.primaryID = nil
                self.secondaryID = nil
            case .taskReference(let ref):
                self.kind = .taskReference
                self.text = nil
                self.activitySource = nil
                self.primaryID = ref.taskID
                self.secondaryID = nil
            case .commitmentReference(let ref):
                self.kind = .commitmentReference
                self.text = nil
                self.activitySource = nil
                self.primaryID = ref.commitmentID
                self.secondaryID = nil
            case .outcomeReference(let outcome):
                self.text = nil
                self.activitySource = nil
                switch outcome {
                case .taskResult(let taskID):
                    self.kind = .outcomeTaskResult
                    self.primaryID = taskID
                    self.secondaryID = nil
                case .artifact(let artifactID, let taskID):
                    self.kind = .outcomeArtifact
                    self.primaryID = artifactID
                    self.secondaryID = taskID
                case .commitmentOutcome(let outcomeID, let commitmentID):
                    self.kind = .outcomeCommitment
                    self.primaryID = outcomeID
                    self.secondaryID = commitmentID
                }
            }
        }

        func toDomain(conversationID: ConversationID) -> ConversationMessage? {
            guard sequence >= 1 else { return nil }
            let messageKind: ConversationMessageKind
            switch kind {
            case .user:
                guard let text else { return nil }
                messageKind = .user(text: text)
            case .ember:
                guard let text else { return nil }
                messageKind = .ember(text: text)
            case .activity:
                guard let text,
                      let rawSource = activitySource,
                      let source = ActivitySource(rawValue: rawSource) else { return nil }
                messageKind = .activity(ActivityMessage(text: text, source: source))
            case .taskReference:
                guard let primaryID else { return nil }
                messageKind = .taskReference(TaskReference(taskID: primaryID))
            case .commitmentReference:
                guard let primaryID else { return nil }
                messageKind = .commitmentReference(CommitmentReference(commitmentID: primaryID))
            case .outcomeTaskResult:
                guard let primaryID else { return nil }
                messageKind = .outcomeReference(.taskResult(taskID: primaryID))
            case .outcomeArtifact:
                guard let primaryID else { return nil }
                messageKind = .outcomeReference(.artifact(artifactID: primaryID, taskID: secondaryID))
            case .outcomeCommitment:
                guard let primaryID, let secondaryID else { return nil }
                messageKind = .outcomeReference(.commitmentOutcome(outcomeID: primaryID, commitmentID: secondaryID))
            }

            return ConversationMessage(
                id: MessageID(rawValue: id),
                conversationID: conversationID,
                sequence: sequence,
                turnID: turnID.map(AssistantTurnID.init(rawValue:)),
                createdAt: createdAt,
                kind: messageKind
            )
        }
    }

    struct CachedWebSource: Codable {
        let sourceID: String
        let index: Int
        let title: String
        let urlString: String
        let domain: String
        let snippet: String?
        let publishedAt: String?
        let fetched: Bool

        init(from source: WebSource) {
            self.sourceID = source.sourceID
            self.index = source.index
            self.title = source.title
            self.urlString = source.url.absoluteString
            self.domain = source.domain
            self.snippet = source.snippet
            self.publishedAt = source.publishedAt
            self.fetched = source.fetched
        }

        func toDomain() -> WebSource? {
            guard let url = URL(string: urlString) else { return nil }
            return WebSource(
                sourceID: sourceID,
                index: index,
                title: title,
                url: url,
                domain: domain,
                snippet: snippet,
                publishedAt: publishedAt,
                fetched: fetched
            )
        }
    }

    struct CachedWebEvidence: Codable {
        let schemaVersion: Int
        let turnID: UUID
        let status: WebEvidenceStatus
        let sources: [CachedWebSource]

        init(from evidence: WebEvidence) {
            self.schemaVersion = evidence.schemaVersion
            self.turnID = evidence.turnID
            self.status = evidence.status
            self.sources = evidence.sources.map(CachedWebSource.init(from:))
        }

        func toDomain() -> WebEvidence? {
            let domainSources = sources.compactMap { $0.toDomain() }
            return WebEvidence(
                schemaVersion: schemaVersion,
                turnID: turnID,
                status: status,
                sources: domainSources
            )
        }
    }
}
