import Foundation
import Observation
import os
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct TurnLatencyMetrics: Equatable, Sendable {
    let mode: String
    let ttftMs: Int?
    let e2eMs: Int
    let deltaCount: Int
}

struct PendingRejectedDraft: Equatable, Sendable {
    let id: UUID
    let text: String
}

/// The Live host observes real Cloud state; it never runs the local Mock reply generator unless explicitly configured for B3 Mock UI tests.
@MainActor @Observable
final class LiveConversationHostModel {
    private static let latencyLogger = Logger(subsystem: "com.basicv8vc.ember", category: "ChatLatency")

    enum RootTab: Hashable, Sendable {
        case chat
        case tasks
    }

    private let repository: any LiveConversationServiceProtocol
    private let auth: any LiveAuthControlling
    private let pollingWindow: Duration
    private let taskPollInterval: Duration
    private let monotonicNow: @Sendable () -> ContinuousClock.Instant
    private var pollTask: Task<Void, Never>?
    private var streamTask: Task<Void, Never>?
    private var taskObserverTask: Task<Void, Never>?
    private var conversationRefreshTask: Task<Void, Never>?
    private var conversationRefreshToken: UUID?
    private var scheduleArrivalTask: Task<Void, Never>?
    private var currentPollSessionID = UUID()
    private var currentStreamSessionID = UUID()
    private var sessionGeneration: UInt64 = 0
    private var isStarting = false
    private var hasAttemptedInitialStartup = false
    private var hasCompletedInitialBootstrap = false
    private var hasCompletedInitialRecovery = false
    private var startupReadinessTask: Task<Void, Never>?
    private var startupHydrationTask: Task<Void, Never>?
    private var pendingDiscardTask: Task<Void, Never>?
    private let onClearLocalCache: (@Sendable () -> Void)?

    let taskStore: SessionTaskStore
    let scheduleStore: ProactiveScheduleStore
    let memoryStore: PersonalMemoryStore
    let voiceController: ConversationVoiceController?
    let cloudDeviceMonitor: CloudDeviceAdapterMonitor?
    let isMockMode: Bool
    let environmentBadge: String

    private let cloudBaseURL: URL?
    private let deviceAuthProvider: (any AuthSessionProvider)?
    private let userDefaults: UserDefaults
    private let isDeviceExecutorLaunchOverride: Bool
    private let deviceExecutorTransport: (any CloudDeviceAPITransporting)?
    private let deviceExecutorCredentialStore: (any CloudDeviceCredentialStoring)?
    private let deviceExecutorJournal: CloudDeviceExecutionJournal?
    private let deviceExecutorWorkspace: DeviceSandboxWorkspace?
    private let deviceExecutorClock: (any CloudDeviceClock)?
    private var deviceExecutorPreferenceKey: String?
    private var deviceExecutorLifecycleTask: Task<Void, Never>?

    var selectedTab: RootTab = .chat
    var chatNavigationPath: [UUID] = []
    var tasksNavigationPath: [UUID] = []
    var copiedOutcomeAlert = false

    private(set) var profile: EmberMeDTO?
    private(set) var snapshot: ConversationSnapshot?
    private(set) var isLoading = false
    private(set) var isSyncingInBackground = false
    private(set) var isSubmitting = false
    private(set) var isStopping = false
    private(set) var isSigningIn = false
    private(set) var isSigningOut = false
    private(set) var isPollingPaused = false
    private(set) var isViewVisible = false
    private(set) var isSceneActive = true
    private(set) var isDeviceExecutorEnabled = false
    private(set) var deviceExecutorError: String?
    private(set) var command: ConversationCommandStatus = .idle
    private(set) var reply: ConversationReplyState = .idle
    private(set) var status: String?
    private(set) var signInErrorMessage: String?
    private(set) var refreshErrorMessage: String?
    private(set) var requiresSignIn = false
    private(set) var rejectedDraftText: String?
    private(set) var pendingRejectedDraftRestoration: PendingRejectedDraft?
    private(set) var pendingOutgoingText: String?
    private(set) var streamingReplyText: String?
    private(set) var streamedWebEvidenceByConversation: [ConversationID: [MessageID: WebEvidence]] = [:]
    private(set) var lastTurnMetrics: TurnLatencyMetrics?
    private(set) var stagedAttachments: [ComposerAttachment] = []
    private(set) var isUploadingAttachment = false
    private(set) var attachmentError: String?

    init(
        repository: any LiveConversationServiceProtocol,
        auth: any LiveAuthControlling,
        taskRepository: (any SessionTaskRepositoryProtocol)? = nil,
        scheduleRepository: (any ProactiveScheduleRepositoryProtocol)? = nil,
        memoryRepository: (any PersonalMemoryRepositoryProtocol)? = nil,
        audioService: (any LiveAudioServiceProtocol)? = nil,
        cloudBaseURL: URL? = nil,
        deviceAuthProvider: (any AuthSessionProvider)? = nil,
        userDefaults: UserDefaults = .standard,
        deviceExecutorTransport: (any CloudDeviceAPITransporting)? = nil,
        deviceExecutorCredentialStore: (any CloudDeviceCredentialStoring)? = nil,
        deviceExecutorJournal: CloudDeviceExecutionJournal? = nil,
        deviceExecutorWorkspace: DeviceSandboxWorkspace? = nil,
        deviceExecutorClock: (any CloudDeviceClock)? = nil,
        initialWarmStart: LiveConversationWarmStart? = nil,
        onClearLocalCache: (@Sendable () -> Void)? = nil,
        isMockMode: Bool = false,
        initialStagedAttachments: [ComposerAttachment] = [],
        environmentBadge: String = "LIVE CLOUD",
        pollingWindow: Duration = .seconds(60),
        taskPollInterval: Duration = .seconds(2),
        monotonicNow: @Sendable @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.repository = repository
        self.auth = auth
        self.taskStore = SessionTaskStore(repository: taskRepository)
        self.scheduleStore = ProactiveScheduleStore(repository: scheduleRepository)
        self.memoryStore = PersonalMemoryStore(repository: memoryRepository)
        self.voiceController = audioService.map {
            let controller = ConversationVoiceController(service: $0, userDefaults: userDefaults)
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--ember-mock-voice-recording") {
                controller.seedMockRecordingPreview()
            }
            #endif
            return controller
        }
        self.cloudBaseURL = cloudBaseURL
        self.deviceAuthProvider = deviceAuthProvider
        self.userDefaults = userDefaults
        self.deviceExecutorTransport = deviceExecutorTransport
        self.deviceExecutorCredentialStore = deviceExecutorCredentialStore
        self.deviceExecutorJournal = deviceExecutorJournal
        self.deviceExecutorWorkspace = deviceExecutorWorkspace
        self.deviceExecutorClock = deviceExecutorClock
        if !isMockMode, cloudBaseURL != nil, deviceAuthProvider != nil {
            self.cloudDeviceMonitor = CloudDeviceAdapterMonitor()
            self.isDeviceExecutorLaunchOverride =
                ProcessInfo.processInfo.arguments.contains("--ember-enable-device-executor")
        } else {
            self.cloudDeviceMonitor = nil
            self.isDeviceExecutorLaunchOverride = false
        }
        self.deviceExecutorPreferenceKey = nil
        self.isDeviceExecutorEnabled = false
        self.isMockMode = isMockMode
        self.stagedAttachments = isMockMode ? initialStagedAttachments : []
        self.environmentBadge = environmentBadge
        self.pollingWindow = pollingWindow
        self.taskPollInterval = taskPollInterval
        self.monotonicNow = monotonicNow
        self.onClearLocalCache = onClearLocalCache
        if let initialWarmStart {
            self.profile = initialWarmStart.profile
            self.snapshot = initialWarmStart.snapshot
        }
    }

    func start() async {
        guard !isStarting else { return }
        isStarting = true
        hasAttemptedInitialStartup = true
        let hasWarmSnapshot = snapshot != nil
        isLoading = !hasWarmSnapshot
        isSyncingInBackground = hasWarmSnapshot
        let expectedGeneration = sessionGeneration
        defer {
            isLoading = false
            isSyncingInBackground = false
            isStarting = false
        }

        var recoveredSnapshot: ConversationSnapshot?
        let readinessTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                // Bootstrap identity first: an unresolved outbox lookup may fail offline, but the
                // signed-in user must still see the Live UI and a recovery action, not an empty Mock.
                let bootstrapProfile = try await self.repository.bootstrap()
                guard self.sessionGeneration == expectedGeneration, !Task.isCancelled else { return }
                let cachedScopeChanged = self.profile.map {
                    $0.consumerID != bootstrapProfile.consumerID
                        || $0.conversation.conversationID != bootstrapProfile.conversation.conversationID
                        || $0.conversation.transcriptEpoch != bootstrapProfile.conversation.transcriptEpoch
                } ?? false
                if cachedScopeChanged {
                    self.snapshot = nil
                    self.streamedWebEvidenceByConversation.removeAll()
                    self.onClearLocalCache?()
                    self.isLoading = true
                    self.isSyncingInBackground = false
                }
                self.profile = bootstrapProfile
                self.hasCompletedInitialBootstrap = true
                self.requiresSignIn = false
                self.signInErrorMessage = nil
                self.applyStoredDeviceExecutorPreference(for: bootstrapProfile)
                do {
                    let recovered = try await self.repository.recoverAfterRelaunch(includeWebEvidence: false)
                    guard self.sessionGeneration == expectedGeneration, !Task.isCancelled else { return }
                    recoveredSnapshot = recovered
                    self.hasCompletedInitialRecovery = true
                    if self.snapshot != recovered {
                        self.snapshot = recovered
                    }
                    let persistedPending = (try? await self.repository.pending())?.text
                    if !self.isSubmitting || persistedPending != nil {
                        self.pendingOutgoingText = persistedPending
                    }
                    if !self.isSubmitting {
                        self.streamingReplyText = nil
                        self.status = nil
                        self.refreshErrorMessage = nil
                        self.reply = .idle
                        if persistedPending == nil {
                            self.command = .idle
                        }
                        if let rejected = try await self.repository.rejectedDraft() {
                            self.applyRejectedSubmission(draftText: rejected.text, reason: .previousDraft)
                        }
                    }
                    if try await self.repository.activeTurn() != nil {
                        self.command = .acknowledged
                        self.reply = .generating
                        if self.isViewVisible && self.isSceneActive {
                            self.beginPolling()
                        }
                    }
                } catch is CancellationError {
                    return
                } catch let error as AuthError where error.requiresNewSignIn || error == .accessDenied {
                    guard self.sessionGeneration == expectedGeneration else { return }
                    await self.applyAuthFailure(error)
                } catch let error as LiveB1Failure where error == .unavailable {
                    guard self.sessionGeneration == expectedGeneration else { return }
                    let persistedPending = (try? await self.repository.pending())?.text
                    self.pendingOutgoingText = persistedPending
                    if persistedPending != nil {
                        self.applyServiceUnavailable()
                    } else if self.snapshot != nil {
                        self.refreshErrorMessage = LiveConversationCopy.loadUnavailableMessage
                    } else {
                        self.command = .unknownAcknowledgement
                        self.reply = .failed(
                            message: LiveConversationCopy.loadUnavailableMessage,
                            retryable: true
                        )
                        self.status = LiveConversationCopy.loadUnavailableStatus
                    }
                } catch {
                    guard self.sessionGeneration == expectedGeneration else { return }
                    let persistedPending = (try? await self.repository.pending())?.text
                    self.pendingOutgoingText = persistedPending
                    if persistedPending != nil {
                        self.command = .unknownAcknowledgement
                        self.reply = .failed(
                            message: LiveConversationCopy.sendUnknownAckMessage,
                            retryable: true
                        )
                        self.status = LiveConversationCopy.sendUnknownAckStatus
                    } else if self.snapshot != nil {
                        self.refreshErrorMessage = LiveConversationCopy.loadUnavailableMessage
                    } else {
                        self.command = .unknownAcknowledgement
                        self.reply = .failed(
                            message: LiveConversationCopy.loadUnavailableMessage,
                            retryable: true
                        )
                        self.status = LiveConversationCopy.loadUnavailableStatus
                    }
                }
            } catch is CancellationError {
                return
            } catch let error as AuthError where error == .accessDenied {
                guard self.sessionGeneration == expectedGeneration else { return }
                await self.clearWarmStartOnAuthFailure()
                self.requiresSignIn = true
                let message = LiveConversationCopy.signInNotAllowlisted
                self.signInErrorMessage = message
                self.status = message
            } catch let error as AuthError where error.requiresNewSignIn {
                guard self.sessionGeneration == expectedGeneration else { return }
                await self.clearWarmStartOnAuthFailure()
                self.requiresSignIn = true
                self.signInErrorMessage = nil
                self.status = LiveConversationCopy.signInPrompt
            } catch {
                guard self.sessionGeneration == expectedGeneration else { return }
                // A failed bootstrap never causes a switch to the Mock conversation.
                if self.snapshot != nil {
                    self.refreshErrorMessage = LiveConversationCopy.connectionUnavailable
                } else {
                    self.reply = .failed(message: LiveConversationCopy.connectionUnavailable, retryable: true)
                    self.status = nil
                }
            }
        }
        startupReadinessTask = readinessTask
        await readinessTask.value
        if sessionGeneration == expectedGeneration {
            startupReadinessTask = nil
        }
        isLoading = false
        isSyncingInBackground = false

        guard sessionGeneration == expectedGeneration,
              !Task.isCancelled,
              let recovered = recoveredSnapshot else { return }

        let hydrationTask = Task { @MainActor [weak self] in
            guard let self,
                  self.sessionGeneration == expectedGeneration,
                  !Task.isCancelled,
                  !self.requiresSignIn else { return }
            async let webEvidenceWork: Void = self.hydrateWebEvidence(
                for: recovered,
                expectedGeneration: expectedGeneration
            )
            async let tasksWork: Void = self.syncTasksFromCloud(snapshot: recovered)
            async let deviceWork: Void = self.syncCloudDeviceExecutorState()
            async let capabilitiesWork: Void = self.refreshSchedulesAndMemoryCapabilities()
            _ = await (webEvidenceWork, tasksWork, deviceWork, capabilitiesWork)
        }
        startupHydrationTask = hydrationTask
        await hydrationTask.value
        if sessionGeneration == expectedGeneration {
            startupHydrationTask = nil
        }
    }

    private func clearWarmStartOnAuthFailure() async {
        hasAttemptedInitialStartup = false
        hasCompletedInitialBootstrap = false
        hasCompletedInitialRecovery = false
        profile = nil
        snapshot = nil
        streamedWebEvidenceByConversation.removeAll()
        refreshErrorMessage = nil
        onClearLocalCache?()
        await repository.clearSnapshotCache()
    }

    private func hydrateWebEvidence(
        for recovered: ConversationSnapshot,
        expectedGeneration: UInt64
    ) async {
        guard !recovered.messages.isEmpty else { return }
        guard let hydrated = try? await repository.hydrateWebEvidence(for: recovered) else { return }
        guard sessionGeneration == expectedGeneration,
              !Task.isCancelled,
              !requiresSignIn else { return }
        guard let current = snapshot, current.conversation.id == hydrated.conversation.id else { return }
        let mergedEvidence = current.webEvidenceByMessageID.merging(hydrated.webEvidenceByMessageID) { _, new in new }
        if mergedEvidence != current.webEvidenceByMessageID {
            snapshot = ConversationSnapshot(
                conversation: current.conversation,
                messages: current.messages,
                assistantTurns: current.assistantTurns,
                webEvidenceByMessageID: mergedEvidence
            )
        }
    }

    func signIn() async {
        guard !isSigningIn else { return }
        isSigningIn = true
        status = nil
        signInErrorMessage = nil
        defer { isSigningIn = false }
        do {
            try await auth.signInWithApple()
            let bootstrapProfile = try await repository.bootstrap()
            profile = bootstrapProfile
            hasAttemptedInitialStartup = true
            hasCompletedInitialBootstrap = true
            let loaded = try await repository.load()
            hasCompletedInitialRecovery = true
            snapshot = loaded
            pendingOutgoingText = nil
            streamingReplyText = nil
            requiresSignIn = false
            signInErrorMessage = nil
            applyStoredDeviceExecutorPreference(for: bootstrapProfile)
            status = nil
            refreshErrorMessage = nil
            async let tasksWork: Void = syncTasksFromCloud(snapshot: loaded)
            async let deviceWork: Void = syncCloudDeviceExecutorState()
            async let capabilitiesWork: Void = refreshSchedulesAndMemoryCapabilities()
            _ = await (tasksWork, deviceWork, capabilitiesWork)
        } catch let error as AuthError where error == .appleCancelled {
            signInErrorMessage = nil
            status = LiveConversationCopy.signInCancelled
        } catch let error as AuthError where error == .accessDenied || error == .unexpectedStatus(403) {
            let message = LiveConversationCopy.signInNotAllowlisted
            signInErrorMessage = message
            status = message
        } catch let error as AuthError {
            let message = LiveAuthEntryModel.message(for: error)
            signInErrorMessage = message
            status = message
        } catch {
            let message = LiveConversationCopy.signInFailed
            signInErrorMessage = message
            status = message
        }
    }

    func signOut() async {
        guard !isSigningOut else { return }
        isSigningOut = true
        defer { isSigningOut = false }

        let previousTask = pollTask
        previousTask?.cancel()
        pollTask = nil
        let previousStreamTask = streamTask
        previousStreamTask?.cancel()
        streamTask = nil
        streamingReplyText = nil
        let previousHydrationTask = startupHydrationTask
        previousHydrationTask?.cancel()
        startupHydrationTask = nil
        taskObserverTask?.cancel()
        taskObserverTask = nil
        conversationRefreshTask?.cancel()
        conversationRefreshTask = nil
        scheduleArrivalTask?.cancel()
        scheduleArrivalTask = nil
        voiceController?.stopAll()
        isPollingPaused = false
        currentPollSessionID = UUID()
        currentStreamSessionID = UUID()
        if let previousTask {
            _ = await previousTask.value
        }
        if let previousStreamTask {
            _ = await previousStreamTask.value
        }
        if let previousHydrationTask {
            _ = await previousHydrationTask.value
        }
        await enqueueDeviceExecutorOperation { [weak self] in
            await self?.cloudDeviceMonitor?.stop()
        }

        switch await auth.logout() {
        case .revokedRemotely, .alreadyInvalidated:
            clearLiveState()
            await repository.clearSnapshotCache()
            status = String(localized: "conversation.live.signed_out", table: "Conversation")
        case .remoteUnconfirmed:
            clearLiveState()
            await repository.clearSnapshotCache()
            status = String(localized: "conversation.live.sign_out_unconfirmed", table: "Conversation")
        case .localCleanupFailed:
            status = String(localized: "conversation.live.sign_out_local_error", table: "Conversation")
        }
    }

    func setDeviceExecutorEnabled(_ enabled: Bool) async {
        isDeviceExecutorEnabled = enabled
        deviceExecutorError = nil
        if let profile, let cloudBaseURL, cloudDeviceMonitor != nil {
            let key = Self.makeDeviceExecutorPreferenceKey(host: cloudBaseURL, consumerID: profile.consumerID)
            deviceExecutorPreferenceKey = key
            userDefaults.set(enabled, forKey: key)
        }
        await syncCloudDeviceExecutorState()
    }

    private func syncCloudDeviceExecutorState() async {
        await enqueueDeviceExecutorOperation { [weak self] in
            await self?.performSyncCloudDeviceExecutorState()
        }
    }

    private func performSyncCloudDeviceExecutorState() async {
        guard let cloudDeviceMonitor else { return }
        guard !isSigningOut,
              isDeviceExecutorEnabled,
              !requiresSignIn,
              let profile,
              let cloudBaseURL,
              let deviceAuthProvider else {
            await cloudDeviceMonitor.stop()
            return
        }
        let targetConsumerID = profile.consumerID
        do {
            let configuration = try CloudDeviceEndpointConfiguration(
                origin: cloudBaseURL,
                accountID: targetConsumerID
            )
            try await cloudDeviceMonitor.connect(
                configuration: configuration,
                authProvider: deviceAuthProvider,
                credentialStore: deviceExecutorCredentialStore ?? KeychainCloudDeviceCredentialStore(),
                transport: deviceExecutorTransport,
                journal: deviceExecutorJournal,
                workspace: deviceExecutorWorkspace,
                clock: deviceExecutorClock ?? SystemCloudDeviceClock(),
                autoStart: false
            )
            guard !isSigningOut,
                  isDeviceExecutorEnabled,
                  !requiresSignIn,
                  self.profile?.consumerID == targetConsumerID else {
                await cloudDeviceMonitor.stop()
                return
            }
            await cloudDeviceMonitor.start()
            guard !isSigningOut,
                  isDeviceExecutorEnabled,
                  !requiresSignIn,
                  self.profile?.consumerID == targetConsumerID else {
                await cloudDeviceMonitor.stop()
                return
            }
            deviceExecutorError = nil
        } catch {
            guard !isSigningOut,
                  isDeviceExecutorEnabled,
                  !requiresSignIn,
                  self.profile?.consumerID == targetConsumerID else {
                await cloudDeviceMonitor.stop()
                return
            }
            deviceExecutorError = String(localized: "device.executor.error.connect_failed", table: "Conversation")
        }
    }

    private func enqueueDeviceExecutorOperation(
        _ operation: @escaping @MainActor () async -> Void
    ) async {
        let previous = deviceExecutorLifecycleTask
        let next = Task { @MainActor in
            _ = await previous?.value
            await operation()
        }
        deviceExecutorLifecycleTask = next
        await next.value
    }

    private func applyStoredDeviceExecutorPreference(for profile: EmberMeDTO) {
        guard cloudDeviceMonitor != nil, let cloudBaseURL else {
            deviceExecutorPreferenceKey = nil
            isDeviceExecutorEnabled = false
            return
        }
        let key = Self.makeDeviceExecutorPreferenceKey(host: cloudBaseURL, consumerID: profile.consumerID)
        deviceExecutorPreferenceKey = key
        isDeviceExecutorEnabled = isDeviceExecutorLaunchOverride || userDefaults.bool(forKey: key)
    }

    private static func makeDeviceExecutorPreferenceKey(host: URL, consumerID: UUID) -> String {
        let hostKey = host.host?.lowercased() ?? "default"
        return "ember.v2.deviceExecutor.enabled.\(hostKey).\(consumerID.uuidString.lowercased())"
    }

    private func clearLiveState() {
        sessionGeneration &+= 1
        startupReadinessTask?.cancel()
        startupReadinessTask = nil
        startupHydrationTask?.cancel()
        startupHydrationTask = nil
        pendingDiscardTask?.cancel()
        pendingDiscardTask = nil
        currentPollSessionID = UUID()
        currentStreamSessionID = UUID()
        pollTask?.cancel()
        pollTask = nil
        streamTask?.cancel()
        streamTask = nil
        conversationRefreshTask?.cancel()
        conversationRefreshTask = nil
        scheduleArrivalTask?.cancel()
        scheduleArrivalTask = nil
        taskObserverTask?.cancel()
        taskObserverTask = nil
        deviceExecutorPreferenceKey = nil
        isDeviceExecutorEnabled = false
        if let monitor = cloudDeviceMonitor {
            Task { @MainActor [weak self] in
                await self?.enqueueDeviceExecutorOperation {
                    await monitor.stop()
                }
            }
        }
        deviceExecutorError = nil
        hasAttemptedInitialStartup = false
        hasCompletedInitialBootstrap = false
        hasCompletedInitialRecovery = false
        isSyncingInBackground = false
        onClearLocalCache?()
        profile = nil
        snapshot = nil
        requiresSignIn = true
        signInErrorMessage = nil
        rejectedDraftText = nil
        pendingRejectedDraftRestoration = nil
        pendingOutgoingText = nil
        streamingReplyText = nil
        streamedWebEvidenceByConversation.removeAll()
        lastTurnMetrics = nil
        stagedAttachments.removeAll()
        isUploadingAttachment = false
        attachmentError = nil
        refreshErrorMessage = nil
        command = .idle
        reply = .idle
        isStopping = false
        isPollingPaused = false
        selectedTab = .chat
        chatNavigationPath.removeAll()
        tasksNavigationPath.removeAll()
        taskStore.clear()
        scheduleStore.clear()
        memoryStore.clear()
        ConversationCardFormatting.clearCaches()
    }

    func removeAttachment(_ attachmentID: UUID) {
        stagedAttachments.removeAll { $0.id == attachmentID }
        attachmentError = nil
    }

    func reportAttachmentPickerFailure() {
        attachmentError = String(localized: "conversation.composer.attachment_read_failed", table: "Conversation")
    }

    func reportCameraUnavailable() {
        attachmentError = String(localized: "conversation.composer.camera_unavailable", table: "Conversation")
    }

    func attachImageData(_ rawData: Data, suggestedFilename: String = "photo.jpg") async {
        guard let image = UIImage(data: rawData) else {
            attachmentError = String(localized: "conversation.composer.attachment_read_failed", table: "Conversation")
            return
        }
        await attachUIImage(image, suggestedFilename: suggestedFilename)
    }

    func attachUIImage(_ image: UIImage, suggestedFilename: String = "photo.jpg") async {
        guard !isUploadingAttachment, !isSubmitting else { return }
        guard stagedAttachments.count < B3AttachmentLimits.maxAttachmentsPerMessage else {
            attachmentError = String(localized: "conversation.composer.attachment_limit", table: "Conversation")
            return
        }

        guard let prepared = Self.encodeUploadImage(image) else {
            attachmentError = String(localized: "conversation.composer.attachment_read_failed", table: "Conversation")
            return
        }

        let startGeneration = sessionGeneration
        isUploadingAttachment = true
        attachmentError = nil
        defer {
            if sessionGeneration == startGeneration {
                isUploadingAttachment = false
            }
        }

        guard prepared.uploadData.count <= B3AttachmentLimits.maxFileBytes else {
            attachmentError = String(localized: "conversation.composer.attachment_too_large", table: "Conversation")
            return
        }

        do {
            let jpegName = Self.jpegFilename(for: suggestedFilename)
            let filename = B3AttachmentLimits.safeUploadFilename(jpegName, mediaType: "image/jpeg")
            let receipt = try await repository.uploadAttachment(
                filename: filename,
                mediaType: "image/jpeg",
                data: prepared.uploadData
            )
            guard sessionGeneration == startGeneration, !Task.isCancelled else { return }
            if !stagedAttachments.contains(where: { $0.id == receipt.uploadID }) {
                stagedAttachments.append(
                    ComposerAttachment(
                        id: receipt.uploadID,
                        filename: receipt.filename,
                        mediaType: receipt.mediaType,
                        sizeBytes: receipt.size,
                        thumbnailData: prepared.thumbnailData
                    )
                )
            }
        } catch {
            guard sessionGeneration == startGeneration else { return }
            attachmentError = String(localized: "conversation.composer.attachment_upload_failed", table: "Conversation")
        }
    }

    func attachFile(from url: URL) async {
        guard !isUploadingAttachment, !isSubmitting else { return }
        guard stagedAttachments.count < B3AttachmentLimits.maxAttachmentsPerMessage else {
            attachmentError = String(localized: "conversation.composer.attachment_limit", table: "Conversation")
            return
        }

        let startGeneration = sessionGeneration
        isUploadingAttachment = true
        attachmentError = nil
        defer {
            if sessionGeneration == startGeneration {
                isUploadingAttachment = false
            }
        }

        let didStartScope = url.startAccessingSecurityScopedResource()
        defer {
            if didStartScope {
                url.stopAccessingSecurityScopedResource()
            }
        }

        var resolvedMediaType: String
        if let byExtension = B3AttachmentLimits.mediaType(forFileExtension: url.pathExtension) {
            resolvedMediaType = byExtension
        } else if let contentType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType,
                  let preferred = contentType.preferredMIMEType {
            resolvedMediaType = B3AttachmentLimits.normalizedMediaType(preferred)
        } else {
            resolvedMediaType = "application/octet-stream"
        }

        guard B3AttachmentLimits.isSafeMediaType(resolvedMediaType) else {
            attachmentError = String(localized: "conversation.composer.attachment_unsupported", table: "Conversation")
            return
        }

        do {
            if let fileSize = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               fileSize > B3AttachmentLimits.maxFileBytes {
                attachmentError = String(localized: "conversation.composer.attachment_too_large", table: "Conversation")
                return
            }

            var data = try Data(contentsOf: url)
            var rawFilename = url.lastPathComponent
            var thumbnailData: Data?

            let shouldTranscodeToJpeg = resolvedMediaType == "image/heic"
                || resolvedMediaType == "image/heif"
                || (B3AttachmentLimits.isVisionImageMediaType(resolvedMediaType)
                    && resolvedMediaType != "image/gif"
                    && data.count > B3AttachmentLimits.maxVisionImageBytes)

            if shouldTranscodeToJpeg,
               let image = UIImage(data: data),
               let converted = Self.encodeUploadImage(image) {
                data = converted.uploadData
                resolvedMediaType = "image/jpeg"
                rawFilename = Self.jpegFilename(for: rawFilename)
                thumbnailData = converted.thumbnailData
            } else if B3AttachmentLimits.isVisionImageMediaType(resolvedMediaType),
                      let image = UIImage(data: data) {
                thumbnailData = Self.makeThumbnailData(from: image)
            }

            guard data.count <= B3AttachmentLimits.maxFileBytes else {
                attachmentError = String(localized: "conversation.composer.attachment_too_large", table: "Conversation")
                return
            }

            let filename = B3AttachmentLimits.safeUploadFilename(rawFilename, mediaType: resolvedMediaType)
            let receipt = try await repository.uploadAttachment(
                filename: filename,
                mediaType: resolvedMediaType,
                data: data
            )
            guard sessionGeneration == startGeneration, !Task.isCancelled else { return }
            if !stagedAttachments.contains(where: { $0.id == receipt.uploadID }) {
                stagedAttachments.append(
                    ComposerAttachment(
                        id: receipt.uploadID,
                        filename: receipt.filename,
                        mediaType: receipt.mediaType,
                        sizeBytes: receipt.size,
                        thumbnailData: thumbnailData
                    )
                )
            }
        } catch {
            guard sessionGeneration == startGeneration else { return }
            attachmentError = String(localized: "conversation.composer.attachment_upload_failed", table: "Conversation")
        }
    }

    private static func jpegFilename(for rawFilename: String) -> String {
        let baseStem = (rawFilename as NSString).deletingPathExtension
        return baseStem.isEmpty ? "photo.jpg" : "\(baseStem).jpg"
    }

    private static func encodeUploadImage(_ image: UIImage) -> (uploadData: Data, thumbnailData: Data?)? {
        let maxDimension: CGFloat = 2048
        let originalSize = image.size
        guard originalSize.width > 0, originalSize.height > 0 else { return nil }
        let longest = max(originalSize.width, originalSize.height)
        let scale = longest > maxDimension ? (maxDimension / longest) : 1.0
        let targetSize = CGSize(
            width: max(1, (originalSize.width * scale).rounded()),
            height: max(1, (originalSize.height * scale).rounded())
        )
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1.0
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let rendered = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        var uploadData: Data?
        for quality: CGFloat in [0.82, 0.65, 0.5] {
            guard let candidate = rendered.jpegData(compressionQuality: quality) else { continue }
            uploadData = candidate
            if candidate.count <= B3AttachmentLimits.maxVisionImageBytes {
                break
            }
        }
        guard let uploadData else { return nil }
        let thumbData = makeThumbnailData(from: rendered)
        return (uploadData, thumbData)
    }

    private static func makeThumbnailData(from image: UIImage) -> Data? {
        let maxThumb: CGFloat = 112
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let longest = max(size.width, size.height)
        let scale = min(1.0, maxThumb / longest)
        let targetSize = CGSize(
            width: max(1, (size.width * scale).rounded()),
            height: max(1, (size.height * scale).rounded())
        )
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1.0
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let thumb = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return thumb.jpegData(compressionQuality: 0.7)
    }

    func send(_ text: String) async {
        guard !isSubmitting, !isUploadingAttachment else { return }
        let attachmentIDs = stagedAttachments.map(\.id)
        let trimmedOutgoing = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let switchedVoice = FishAudioSettingsStore.shared.applyVoiceSwitchCommandIfMatched(trimmedOutgoing)
        let sendStart = monotonicNow()
        let startGeneration = sessionGeneration
        isSubmitting = true
        command = .submitting
        rejectedDraftText = nil
        pendingRejectedDraftRestoration = nil
        pendingOutgoingText = trimmedOutgoing.isEmpty ? nil : trimmedOutgoing
        streamingReplyText = nil
        attachmentError = nil
        status = nil
        defer { isSubmitting = false }

        if let pendingDiscardTask {
            await pendingDiscardTask.value
            guard sessionGeneration == startGeneration, !Task.isCancelled else { return }
        }

        var waitedForStartup = false
        if let startupReadinessTask {
            waitedForStartup = true
            await startupReadinessTask.value
            guard sessionGeneration == startGeneration, !Task.isCancelled else { return }
        } else if hasAttemptedInitialStartup && (!hasCompletedInitialBootstrap || !hasCompletedInitialRecovery) {
            waitedForStartup = true
            await start()
            guard sessionGeneration == startGeneration, !Task.isCancelled else { return }
        }

        if waitedForStartup {
            if requiresSignIn {
                pendingOutgoingText = nil
                command = .idle
                return
            }
            if command == .unknownAcknowledgement || reply == .generating {
                // Startup recovered an unresolved prior send or an active turn; restore the
                // newly composed text so the user never loses it.
                if !trimmedOutgoing.isEmpty {
                    rejectedDraftText = text
                    pendingRejectedDraftRestoration = PendingRejectedDraft(id: UUID(), text: text)
                }
                pendingOutgoingText = (try? await repository.pending())?.text
                return
            }
            if !hasCompletedInitialBootstrap || !hasCompletedInitialRecovery {
                if !trimmedOutgoing.isEmpty {
                    rejectedDraftText = text
                    pendingRejectedDraftRestoration = PendingRejectedDraft(id: UUID(), text: text)
                }
                pendingOutgoingText = nil
                command = .idle
                return
            }
        }

        do {
            let sendSession = try await repository.sendStreaming(text: text, attachmentIDs: attachmentIDs)
            if !hasCompletedInitialBootstrap, let hydrated = try? await repository.bootstrap() {
                profile = hydrated
                hasCompletedInitialBootstrap = true
                hasCompletedInitialRecovery = true
                requiresSignIn = false
                applyStoredDeviceExecutorPreference(for: hydrated)
            }
            stagedAttachments.removeAll()
            pendingOutgoingText = nil
            refreshErrorMessage = nil
            command = .acknowledged
            reply = .generating
            if let switchedVoice {
                status = "已切换为「\(switchedVoice.displayName)」"
            } else {
                status = isMockMode ? nil : LiveConversationCopy.messageAccepted
            }
            if let eventStream = sendSession.events {
                appendAcceptedUserMessageIfNeeded(from: sendSession.receipt)
                beginStreamingObservation(eventStream, receipt: sendSession.receipt, startedAt: sendStart)
            } else {
                let loaded = try await repository.load()
                snapshot = loaded
                beginPolling(startedAt: sendStart)
                await syncTasksFromCloud(snapshot: loaded)
            }
        } catch let error as AuthError where error.requiresNewSignIn || error == .accessDenied {
            await applyAuthFailure(error)
        } catch let error as LiveB1Failure where error == .unavailable {
            applyServiceUnavailable()
        } catch let error as LiveB1Failure where error == .unknownAcknowledgement {
            applyUnknownAcknowledgement()
        } catch let error as LiveB1Failure where error == .staleEpoch || error == .conflict {
            applyRejectedSubmission(draftText: text, reason: .conflict)
        } catch let error as LiveB1Failure where error == .rejected {
            applyRejectedSubmission(
                draftText: trimmedOutgoing.isEmpty ? nil : text,
                reason: .rejected
            )
        } catch {
            applyUnknownAcknowledgement()
        }
    }

    func dismissReplyError() {
        switch reply {
        case .failed(_, retryable: false):
            reply = .idle
            if command == .rejected {
                command = .idle
                status = nil
            }
        case .failed(_, retryable: true):
            let draftToRestore = pendingOutgoingText
            if let draftToRestore, !draftToRestore.isEmpty {
                rejectedDraftText = draftToRestore
                pendingRejectedDraftRestoration = PendingRejectedDraft(id: UUID(), text: draftToRestore)
            }
            pendingOutgoingText = nil
            reply = .idle
            if command == .unknownAcknowledgement {
                command = .idle
            }
            status = nil
            if draftToRestore != nil {
                pendingDiscardTask?.cancel()
                let expectedGeneration = sessionGeneration
                pendingDiscardTask = Task { [weak self] in
                    guard let self, self.sessionGeneration == expectedGeneration else { return }
                    try? await self.repository.discardPending()
                }
            }
        default:
            break
        }
    }

    func retry() async {
        if !hasCompletedInitialBootstrap || !hasCompletedInitialRecovery {
            await start()
            return
        }
        do {
            if try await repository.pending() != nil {
                if try await repository.reconcilePending() != nil {
                    command = .acknowledged
                    reply = .generating
                    let loaded = try await repository.load()
                    snapshot = loaded
                    pendingOutgoingText = nil
                    refreshErrorMessage = nil
                    status = nil
                    beginPolling()
                    await syncTasksFromCloud(snapshot: loaded)
                }
            } else {
                let loaded = try await repository.load()
                snapshot = loaded
                pendingOutgoingText = nil
                refreshErrorMessage = nil
                if let rejected = try await repository.rejectedDraft() {
                    applyRejectedSubmission(draftText: rejected.text, reason: .previousDraft)
                } else if try await repository.activeTurn() != nil {
                    command = .acknowledged
                    reply = .generating
                    status = nil
                    if isViewVisible && isSceneActive {
                        beginPolling()
                    }
                } else {
                    command = .idle
                    reply = .idle
                    status = nil
                }
                await syncTasksFromCloud(snapshot: loaded)
            }
        } catch let error as AuthError where error.requiresNewSignIn || error == .accessDenied {
            await applyAuthFailure(error)
        } catch let error as LiveB1Failure where error == .staleEpoch || error == .conflict {
            let storedDraft = (try? await repository.rejectedDraft())?.text
            applyRejectedSubmission(draftText: storedDraft ?? pendingOutgoingText, reason: .conflict)
        } catch let error as LiveB1Failure where error == .rejected {
            applyRejectedSubmission(draftText: pendingOutgoingText, reason: .rejected)
        } catch let error as LiveB1Failure where error == .unavailable {
            if pendingOutgoingText != nil {
                applyServiceUnavailable()
            } else if command == .acknowledged {
                reply = .failed(
                    message: LiveConversationCopy.replyInterruptedMessage,
                    retryable: true
                )
                status = LiveConversationCopy.replyInterruptedStatus
            } else {
                command = .unknownAcknowledgement
                reply = .failed(
                    message: LiveConversationCopy.retrySyncUnavailable,
                    retryable: true
                )
                status = nil
            }
        } catch {
            if pendingOutgoingText != nil {
                command = .unknownAcknowledgement
                reply = .failed(
                    message: LiveConversationCopy.retryUnknownAckMessage,
                    retryable: true
                )
                status = LiveConversationCopy.sendUnknownAckStatus
            } else if command == .acknowledged {
                reply = .failed(
                    message: LiveConversationCopy.replyInterruptedMessage,
                    retryable: true
                )
                status = LiveConversationCopy.replyInterruptedStatus
            } else {
                command = .unknownAcknowledgement
                reply = .failed(
                    message: LiveConversationCopy.retrySyncUnavailable,
                    retryable: true
                )
                status = nil
            }
        }
    }

    func triggerStop() {
        guard !isSubmitting, !isStopping, reply == .generating else { return }
        isStopping = true
        Task { await performStop() }
    }

    func stop() async {
        guard !isSubmitting, !isStopping else { return }
        isStopping = true
        await performStop()
    }

    private func performStop() async {
        let stopGeneration = sessionGeneration
        defer {
            if sessionGeneration == stopGeneration {
                isStopping = false
            }
        }
        let previousTask = pollTask
        previousTask?.cancel()
        pollTask = nil
        let previousStreamTask = streamTask
        previousStreamTask?.cancel()
        streamTask = nil
        streamingReplyText = nil
        taskObserverTask?.cancel()
        taskObserverTask = nil
        conversationRefreshTask?.cancel()
        conversationRefreshTask = nil
        scheduleArrivalTask?.cancel()
        scheduleArrivalTask = nil
        voiceController?.stopAll()
        isPollingPaused = false
        currentPollSessionID = UUID()
        currentStreamSessionID = UUID()
        if let previousTask {
            _ = await previousTask.value
        }
        if let previousStreamTask {
            _ = await previousStreamTask.value
        }

        let cancelResult: LiveB1Turn?
        do {
            cancelResult = try await repository.cancelActiveTurn()
        } catch let error as AuthError where error.requiresNewSignIn || error == .accessDenied {
            await applyAuthFailure(error)
            return
        } catch {
            status = LiveConversationCopy.cancelStatusUnknown
            beginPolling()
            return
        }

        switch cancelResult?.status {
        case .cancelled:
            reply = .idle
            status = LiveConversationCopy.turnCancelled
        case .completed:
            reply = .idle
            status = nil
        case .failed:
            reply = .failed(message: LiveConversationCopy.turnFailed, retryable: false)
            status = nil
        case .running:
            status = LiveConversationCopy.cancelRequested
            beginPolling()
        case nil:
            reply = .idle
            status = nil
        }

        do {
            let loaded = try await repository.load()
            if snapshot != loaded {
                snapshot = loaded
            }
            refreshErrorMessage = nil
            await syncTasksFromCloud(snapshot: loaded)
        } catch let error as AuthError where error.requiresNewSignIn || error == .accessDenied {
            await applyAuthFailure(error)
        } catch {
            refreshErrorMessage = LiveConversationCopy.refreshUnavailable
        }
    }

    func refreshTasks() async {
        guard !Task.isCancelled, !requiresSignIn, taskStore.hasRepository else { return }
        await taskStore.syncReferences(from: snapshot)
    }

    func handleTabSelection(_ tab: RootTab) async {
        guard !Task.isCancelled else { return }
        switch tab {
        case .chat:
            if canPerformBackgroundRefresh {
                if let inFlight = conversationRefreshTask {
                    _ = await inFlight.value
                    return
                }
                await refreshConversationAndTasks()
            } else {
                await refreshTasks()
            }
        case .tasks:
            if !hasCompletedInitialBootstrap || !hasCompletedInitialRecovery,
               !requiresSignIn,
               !isLoading,
               !isSigningIn,
               !isSigningOut,
               command != .unknownAcknowledgement,
               rejectedDraftText == nil {
                await start()
            } else {
                await refreshTasks()
            }
        }
    }

    func refreshConversationAndTasks() async {
        if let inFlight = conversationRefreshTask {
            _ = await inFlight.value
            guard !Task.isCancelled else { return }
        }
        if !hasCompletedInitialBootstrap || !hasCompletedInitialRecovery,
           !requiresSignIn,
           !isLoading,
           !isSubmitting,
           !isSigningIn,
           !isSigningOut,
           command != .unknownAcknowledgement,
           rejectedDraftText == nil {
            await start()
            return
        }
        guard canPerformBackgroundRefresh else {
            await refreshTasks()
            return
        }
        let expectedGeneration = sessionGeneration
        let token = UUID()
        conversationRefreshToken = token
        let task = Task { [weak self] in
            guard let self else { return }
            await performControlledConversationRefresh(expectedGeneration: expectedGeneration)
        }
        conversationRefreshTask = task
        _ = await task.value
        if sessionGeneration == expectedGeneration, conversationRefreshToken == token {
            conversationRefreshTask = nil
            conversationRefreshToken = nil
        }
    }

    private var canPerformBackgroundRefresh: Bool {
        hasCompletedInitialBootstrap && hasCompletedInitialRecovery && !isStarting && !isLoading && !isSyncingInBackground && !isSigningIn && canArmScheduleArrival
    }

    private var canArmScheduleArrival: Bool {
        hasCompletedInitialBootstrap
            && hasCompletedInitialRecovery
            && profile != nil
            && !requiresSignIn
            && !isSubmitting
            && !isSigningOut
            && pollTask == nil
            && streamTask == nil
            && !isPollingPaused
            && reply != .generating
            && command != .unknownAcknowledgement
            && rejectedDraftText == nil
    }

    private func scheduleForegroundRefresh() {
        guard conversationRefreshTask == nil, canPerformBackgroundRefresh else { return }
        let expectedGeneration = sessionGeneration
        let token = UUID()
        conversationRefreshToken = token
        conversationRefreshTask = Task { [weak self] in
            guard let self else { return }
            await performControlledConversationRefresh(expectedGeneration: expectedGeneration)
            if sessionGeneration == expectedGeneration, conversationRefreshToken == token {
                conversationRefreshTask = nil
                conversationRefreshToken = nil
            }
        }
    }

    private func performControlledConversationRefresh(
        expectedGeneration: UInt64,
        rearmSchedules: Bool = true
    ) async {
        guard sessionGeneration == expectedGeneration,
              !Task.isCancelled,
              canPerformBackgroundRefresh else { return }
        do {
            let loaded = try await repository.load()
            guard sessionGeneration == expectedGeneration,
                  !Task.isCancelled,
                  canPerformBackgroundRefresh
            else { return }
            if snapshot != loaded {
                snapshot = loaded
            }
            refreshErrorMessage = nil
            if command == .idle, case .failed(_, retryable: true) = reply {
                reply = .idle
            }
            await syncTasksFromCloud(snapshot: loaded)
            guard sessionGeneration == expectedGeneration, !Task.isCancelled else { return }
            if rearmSchedules {
                await refreshSchedulesAndArmArrival()
            }
        } catch is CancellationError {
            return
        } catch let error as AuthError where error.requiresNewSignIn || error == .accessDenied {
            guard sessionGeneration == expectedGeneration else { return }
            await applyAuthFailure(error)
        } catch {
            guard sessionGeneration == expectedGeneration, !Task.isCancelled else { return }
            refreshErrorMessage = LiveConversationCopy.refreshUnavailable
            await syncTasksFromCloud(snapshot: snapshot)
        }
    }

    func handleSchedulesSheetDismissed() async {
        if canPerformBackgroundRefresh {
            await refreshConversationAndTasks()
        } else {
            await refreshSchedulesAndArmArrival()
        }
    }

    private func refreshSchedulesAndMemoryCapabilities() async {
        guard !requiresSignIn, !isMockMode else { return }
        async let schedulesWork: Void = refreshSchedulesAndArmArrival()
        async let memoryWork: Void = refreshMemoryAvailabilityIfNeeded()
        _ = await (schedulesWork, memoryWork)
    }

    private func refreshMemoryAvailabilityIfNeeded() async {
        guard !requiresSignIn, !isMockMode, memoryStore.hasRepository else { return }
        await memoryStore.refresh()
    }

    private func refreshSchedulesAndArmArrival() async {
        guard !requiresSignIn, !isMockMode, scheduleStore.hasRepository else { return }
        await scheduleStore.refresh()
        armScheduleArrivalRefreshIfNeeded()
    }

    private func armScheduleArrivalRefreshIfNeeded(allowImmediatePastDue: Bool = true) {
        scheduleArrivalTask?.cancel()
        scheduleArrivalTask = nil
        guard isViewVisible,
              isSceneActive,
              !isMockMode,
              scheduleStore.hasRepository,
              canArmScheduleArrival else { return }

        let now = Date()
        let initialDelaySeconds: TimeInterval
        if scheduleStore.hasInFlightRun {
            initialDelaySeconds = 2.0
        } else if let nextFire = scheduleStore.nextActiveFireDate {
            if nextFire <= now && !allowImmediatePastDue {
                return
            }
            let delta = nextFire.timeIntervalSince(now) + 2.0
            guard delta <= 300 else { return }
            initialDelaySeconds = max(1.0, delta)
        } else {
            return
        }

        let expectedGeneration = sessionGeneration
        scheduleArrivalTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(initialDelaySeconds))
            } catch {
                return
            }
            guard let self else { return }
            for attempt in 0..<4 {
                guard !Task.isCancelled,
                      self.sessionGeneration == expectedGeneration,
                      self.isViewVisible,
                      self.isSceneActive,
                      self.canPerformBackgroundRefresh else { return }

                await self.scheduleStore.refresh()
                await self.performControlledConversationRefresh(
                    expectedGeneration: expectedGeneration,
                    rearmSchedules: false
                )

                guard !Task.isCancelled,
                      self.sessionGeneration == expectedGeneration,
                      self.isViewVisible,
                      self.isSceneActive,
                      self.canPerformBackgroundRefresh else { return }

                let stillExpectingArrival =
                    self.scheduleStore.hasInFlightRun
                    || (self.scheduleStore.nextActiveFireDate.map { $0 <= Date() } ?? false)
                guard stillExpectingArrival, attempt < 3 else { break }

                do {
                    try await Task.sleep(for: .seconds(2.5))
                } catch {
                    return
                }
            }
            if self.sessionGeneration == expectedGeneration {
                self.scheduleArrivalTask = nil
                self.armScheduleArrivalRefreshIfNeeded(allowImmediatePastDue: false)
            }
        }
    }

    func openTaskFromChat(_ taskID: UUID) {
        selectedTab = .chat
        if chatNavigationPath.last != taskID {
            chatNavigationPath.append(taskID)
        }
    }

    func openTaskFromInbox(_ taskID: UUID) {
        selectedTab = .tasks
        if tasksNavigationPath.last != taskID {
            tasksNavigationPath.append(taskID)
        }
    }

    func resumePolling() {
        guard !requiresSignIn else { return }
        guard reply == .generating || isPollingPaused else { return }
        isPollingPaused = false
        status = String(localized: "conversation.live.checking_status", table: "Conversation")
        beginPolling()
    }

    func handleViewAppeared() {
        isViewVisible = true
        guard isSceneActive && !requiresSignIn else { return }
        if (reply == .generating || isPollingPaused) && pollTask == nil && streamTask == nil {
            isPollingPaused = false
            beginPolling()
        } else if canPerformBackgroundRefresh {
            scheduleForegroundRefresh()
        }
    }

    func handleViewDisappeared() {
        isViewVisible = false
        suspendForDisappearance()
    }

    func handleSceneActive() {
        isSceneActive = true
        guard isViewVisible && !requiresSignIn else { return }
        if (reply == .generating || isPollingPaused) && pollTask == nil && streamTask == nil {
            isPollingPaused = false
            beginPolling()
        } else if canPerformBackgroundRefresh {
            scheduleForegroundRefresh()
        }
    }

    func handleSceneInactive() {
        isSceneActive = false
        suspendForDisappearance()
    }

    func handleScenePhase(_ phase: ScenePhase) {
        if let cloudDeviceMonitor {
            Task { @MainActor [weak self] in
                await self?.enqueueDeviceExecutorOperation { [weak self] in
                    guard let self else { return }
                    guard !self.isSigningOut, !self.requiresSignIn, self.isDeviceExecutorEnabled else {
                        await cloudDeviceMonitor.stop()
                        return
                    }
                    await cloudDeviceMonitor.handleScenePhase(phase)
                }
            }
        }
        switch phase {
        case .active:
            handleSceneActive()
        case .inactive, .background:
            handleSceneInactive()
        @unknown default:
            break
        }
    }

    func suspendForDisappearance() {
        // Disappearance or inactive state stops only observation. It must not cancel the durable server Turn.
        pollTask?.cancel()
        pollTask = nil
        streamTask?.cancel()
        streamTask = nil
        streamingReplyText = nil
        taskObserverTask?.cancel()
        taskObserverTask = nil
        conversationRefreshTask?.cancel()
        conversationRefreshTask = nil
        scheduleArrivalTask?.cancel()
        scheduleArrivalTask = nil
    }

    var screen: ConversationScreenState {
        let id = profile?.conversation.conversationID
        var timeline: [ConversationTimelineEntry] = []
        for message in snapshot?.messages ?? [] {
            let stableID = "conversation-message-\(message.id.rawValue.uuidString.lowercased())"
            switch message.kind {
            case .user(let text):
                timeline.append(.message(ConversationMessagePresentation(
                    id: stableID,
                    author: .user,
                    text: text,
                    timestamp: message.createdAt
                )))
            case .ember(let text):
                timeline.append(.message(ConversationMessagePresentation(
                    id: stableID,
                    author: .ember,
                    text: text,
                    timestamp: message.createdAt
                )))
                if let evidence = resolvedWebEvidence(for: message.id, conversationID: message.conversationID),
                   evidence.hasDisplayableSources {
                    let cardID = "conversation-web-sources-\(message.id.rawValue.uuidString.lowercased())"
                    let cardLabel = String(
                        localized: "conversation.web_sources.card_accessibility",
                        table: "Conversation"
                    )
                    timeline.append(.inlineCard(id: cardID, accessibilityLabel: cardLabel) {
                        ConversationWebSourcesCard(evidence: evidence)
                    })
                }
            case .activity(let activity):
                timeline.append(.activity(ConversationActivityPresentation(
                    id: stableID,
                    title: String(localized: "conversation.activity.cloud", table: "Conversation"),
                    detail: activity.text,
                    timestamp: message.createdAt
                )))
            case .taskReference(let ref):
                timeline.append(makeTaskReferenceEntry(stableID: stableID, taskID: ref.taskID))
            case .commitmentReference(let ref):
                timeline.append(.activity(ConversationActivityPresentation(
                    id: stableID,
                    title: "Commitment reference",
                    detail: ref.commitmentID.uuidString,
                    timestamp: message.createdAt
                )))
            case .outcomeReference(let outcome):
                timeline.append(makeOutcomeReferenceEntry(stableID: stableID, outcome: outcome))
            }
        }
        if let pendingOutgoingText, !pendingOutgoingText.isEmpty {
            let note = String(
                localized: isSubmitting
                    ? "conversation.message.sending_note"
                    : "conversation.message.pending_ack_note",
                table: "Conversation"
            )
            timeline.append(
                .message(ConversationMessagePresentation(
                    id: "conversation-message-user-pending",
                    author: .user,
                    text: pendingOutgoingText,
                    timestamp: nil,
                    deliveryNote: note,
                    accessibilityIdentifierOverride: "conversation-message-user-pending"
                ))
            )
        }
        if reply == .generating, let streamingReplyText, !streamingReplyText.isEmpty {
            timeline.append(
                .message(ConversationMessagePresentation(
                    id: "conversation-streaming-reply",
                    author: .ember,
                    text: streamingReplyText,
                    timestamp: nil,
                    accessibilityIdentifierOverride: "conversation-streaming-reply",
                    isStreaming: true
                ))
            )
        }
        let emptyPrompts: [ConversationStarterPrompt] = if !isLoading, id != nil, timeline.isEmpty {
            buildEmptyStatePrompts()
        } else {
            []
        }
        let emptyState: ConversationEmptyStateConfiguration? = if !isLoading, id != nil, timeline.isEmpty {
            ConversationEmptyStateConfiguration(
                title: String(localized: "conversation.empty.headline", table: "Conversation"),
                subtitle: emptyStateSubtitle(),
                capabilityNote: emptyStateCapabilityNote(),
                prompts: emptyPrompts
            )
        } else {
            nil
        }
        return ConversationScreenState(
            partnerName: profile?.agent.displayName ?? "Kairo Cloud",
            headerSubtitle: headerStatusForSubtitle,
            headerSubtitleAccessibilityIdentifier: headerStatusForSubtitle != nil ? "live-conversation-status" : nil,
            environmentPill: environmentPill,
            timeline: timeline,
            replyState: reply,
            suggestedPrompts: emptyPrompts.map(\.prompt),
            emptyState: emptyState,
            showsEmptyState: timeline.isEmpty && id != nil,
            isLoading: isLoading,
            isSyncingInBackground: isSyncingInBackground,
            isSubmitting: isSubmitting,
            isStopping: isStopping,
            streamingReplyText: streamingReplyText,
            commandStatus: command,
            attachments: stagedAttachments,
            isUploadingAttachment: isUploadingAttachment,
            attachmentError: attachmentError,
            voiceRecordingState: voiceController?.recordingState ?? .idle,
            voiceRecordingDuration: voiceController?.recordingDuration ?? 0,
            voiceRecordingLevels: voiceController?.recordingAudioLevels ?? [],
            voicePlaybackState: voiceController?.playbackState ?? .idle,
            voiceError: voiceController?.voiceError
        )
    }

    func toggleVoiceRecording(onDraftReady: @escaping @MainActor (String) -> Void) {
        voiceController?.toggleRecording(onTranscriptReady: onDraftReady)
    }

    func cancelVoiceRecording() {
        voiceController?.cancelRecording()
    }

    func dismissVoiceError() {
        voiceController?.dismissVoiceError()
    }

    func toggleSpeakMessage(id: String, text: String) {
        voiceController?.togglePlayback(messageID: id, text: text)
    }

    func toggleAutoSpeakVoiceReplies() {
        guard let voiceController else { return }
        voiceController.autoSpeakVoiceReplies.toggle()
    }

    private func maybeAutoSpeakLatestEmberMessage() {
        guard let voiceController,
              voiceController.autoReadMode == .always || voiceController.pendingAutoSpeakNextReply,
              let messages = snapshot?.messages
        else { return }
        for message in messages.reversed() {
            if case .ember(let text) = message.kind {
                voiceController.maybeAutoSpeakLatestReply(
                    messageID: message.id.rawValue.uuidString,
                    text: text
                )
                return
            }
        }
    }

    var supportsMemoryCapability: Bool {
        guard memoryStore.hasRepository else { return false }
        return isMockMode || memoryStore.endpointAvailability == .available
    }

    var supportsScheduleCapability: Bool {
        guard scheduleStore.hasRepository else { return false }
        return isMockMode || scheduleStore.endpointAvailability == .available
    }

    var headerStatusForSubtitle: String? {
        guard let status, Self.isShortHeaderStatus(status) else { return nil }
        return status
    }

    var bannerStatus: String? {
        guard let status, !Self.isShortHeaderStatus(status) else { return nil }
        return status
    }

    var environmentPill: ConversationEnvironmentPill {
        if isMockMode {
            return ConversationEnvironmentPill(
                title: "MOCK ONLY",
                tone: .mock,
                accessibilityIdentifier: "mock-only-banner",
                accessibilityLabel: String(localized: "conversation.header.mock_accessibility", table: "Conversation")
            )
        }
        let tone: ConversationEnvironmentPill.Tone = switch environmentBadge {
        case "V2 STAGING":
            .staging
        case "CUSTOM CLOUD":
            .custom
        default:
            .cloud
        }
        return ConversationEnvironmentPill(
            title: environmentBadge,
            tone: tone,
            accessibilityIdentifier: "live-cloud-mode",
            accessibilityLabel: String(
                format: String(localized: "conversation.header.env_accessibility_format", table: "Conversation"),
                environmentBadge
            )
        )
    }

    private static func isShortHeaderStatus(_ value: String) -> Bool {
        value == LiveConversationCopy.messageAccepted
            || value == LiveConversationCopy.checkingStatus
            || value == LiveConversationCopy.turnCancelled
    }

    private func buildEmptyStatePrompts() -> [ConversationStarterPrompt] {
        var prompts: [ConversationStarterPrompt] = []
        if supportsMemoryCapability {
            prompts.append(
                ConversationStarterPrompt(
                    id: "memory",
                    iconName: "brain.head.profile",
                    title: String(localized: "conversation.prompt.card.memory_title", table: "Conversation"),
                    prompt: String(localized: "conversation.live.prompt.memory", table: "Conversation")
                )
            )
        }
        if supportsScheduleCapability {
            prompts.append(
                ConversationStarterPrompt(
                    id: "brief",
                    iconName: "sun.horizon",
                    title: String(localized: "conversation.prompt.card.brief_title", table: "Conversation"),
                    prompt: String(localized: "conversation.live.prompt.brief", table: "Conversation")
                )
            )
        }
        prompts.append(
            ConversationStarterPrompt(
                id: "notes",
                iconName: "checklist",
                title: String(localized: "conversation.prompt.card.notes_title", table: "Conversation"),
                prompt: String(localized: "conversation.empty.prompt.notes_action", table: "Conversation")
            )
        )
        if prompts.count < 3 {
            prompts.append(
                ConversationStarterPrompt(
                    id: "priorities",
                    iconName: "calendar.day.timeline.left",
                    title: String(localized: "conversation.prompt.card.priorities_title", table: "Conversation"),
                    prompt: String(localized: "conversation.empty.prompt.priorities", table: "Conversation")
                )
            )
        }
        if prompts.count < 3 {
            prompts.append(
                ConversationStarterPrompt(
                    id: "analyze_file",
                    iconName: "doc.text.magnifyingglass",
                    title: String(localized: "conversation.prompt.card.file_title", table: "Conversation"),
                    prompt: String(localized: "conversation.empty.prompt.analyze_file", table: "Conversation")
                )
            )
        }
        return Array(prompts.prefix(3))
    }

    private func emptyStateSubtitle() -> String {
        switch (supportsMemoryCapability, supportsScheduleCapability) {
        case (true, true):
            String(localized: "conversation.empty.subtitle.full", table: "Conversation")
        case (true, false):
            String(localized: "conversation.empty.subtitle.memory_only", table: "Conversation")
        case (false, true):
            String(localized: "conversation.empty.subtitle.schedules_only", table: "Conversation")
        case (false, false):
            String(localized: "conversation.empty.subtitle.core", table: "Conversation")
        }
    }

    private func emptyStateCapabilityNote() -> String? {
        guard !isMockMode else { return nil }
        switch (memoryStore.isEndpointUnavailable, scheduleStore.isEndpointUnavailable) {
        case (true, true):
            return String(localized: "conversation.empty.capability.memory_and_schedules_unavailable", table: "Conversation")
        case (true, false):
            return String(localized: "conversation.empty.capability.memory_unavailable", table: "Conversation")
        case (false, true):
            return String(localized: "conversation.empty.capability.schedules_unavailable", table: "Conversation")
        case (false, false):
            return nil
        }
    }

    private func makeTaskReferenceEntry(stableID: String, taskID: UUID) -> ConversationTimelineEntry {
        if let task = taskStore.tasksByID[taskID] {
            let presentation = TaskPresentationState(
                taskStatus: task.status,
                connectionPhase: taskStore.detailErrorByTaskID[taskID] != nil ? .disconnected : .connected,
                commandInFlight: taskStore.cancellingTaskIDs.contains(taskID) ? .cancellingTask : nil,
                capability: taskStore.isMock(task) ? .mockOnly : .real
            )
            let cancelResponse = taskStore.cancelResponseByTaskID[taskID]
            let generatedArtifactCount = (taskStore.artifactsByTaskID[taskID] ?? [])
                .filter { $0.createdBy == .run }
                .count
            let progressDetail = Self.taskCardProgressDetail(
                task: task,
                latestEvent: taskStore.eventsByTaskID[taskID]?.last,
                result: taskStore.resultsByTaskID[taskID]
            )
            return .inlineCard(id: stableID, accessibilityLabel: task.displayTitle) {
                TaskActivityCard(
                    title: task.displayTitle,
                    taskID: task.taskID,
                    status: task.status,
                    updatedAt: task.updatedAt,
                    presentation: presentation,
                    cancelResponse: cancelResponse,
                    progressDetail: progressDetail,
                    artifactCount: generatedArtifactCount,
                    onOpenDetail: { [weak self] in
                        self?.openTaskFromChat(taskID)
                    }
                )
            }
        }

        let title = String(localized: "conversation.task.unavailable", table: "Conversation")
        let isLoadingTask = taskStore.isLoadingList || taskStore.loadingDetailTaskIDs.contains(taskID)
        let isMissing = taskStore.missingTaskIDs.contains(taskID)
        let isMock = isMockMode || taskStore.isMockOnly
        return .inlineCard(id: stableID, accessibilityLabel: title) {
            SessionTaskPendingReferenceCard(
                taskID: taskID,
                isLoading: isLoadingTask,
                isMissing: isMissing,
                isMockOnly: isMock,
                onOpenDetail: { [weak self] in
                    self?.openTaskFromChat(taskID)
                }
            )
        }
    }

    static func taskCardProgressDetail(
        task: SessionTaskDTO,
        latestEvent: SessionTaskEventDTO?,
        result: SessionTaskResultDTO?
    ) -> String? {
        if task.status == .completed,
           let summary = result?.result?.summaryText.trimmingCharacters(in: .whitespacesAndNewlines),
           !summary.isEmpty {
            return summary
        }

        if let latestEvent {
            let facts = ActivityEventRow.facts(for: latestEvent.asTaskEventDTO())
            let localizedTitle = Bundle.main.localizedString(
                forKey: facts.titleKey,
                value: nil,
                table: "ConversationCards"
            )
            if let errorCode = facts.errorCode {
                return "\(localizedTitle) (\(errorCode.rawValue))"
            }
            return localizedTitle
        }

        return nil
    }

    private func makeOutcomeReferenceEntry(stableID: String, outcome: OutcomeReference) -> ConversationTimelineEntry {
        let taskID: UUID? = switch outcome {
        case .taskResult(let id): id
        case .artifact(_, let taskID): taskID
        case .commitmentOutcome: nil
        }

        let task = taskID.flatMap { taskStore.tasksByID[$0] }
        let result = taskID.flatMap { taskStore.resultsByTaskID[$0] }
        let title = task?.displayTitle ?? String(localized: "card.result", table: "ConversationCards")

        let summaryText: String?
        let readableContent: String?
        if let result, result.resultState == .available, let payload = result.result {
            if let detail = payload.detailText, OutcomeCard.hasReadableContent(detail) {
                summaryText = payload.summaryText
                readableContent = detail
            } else {
                summaryText = nil
                readableContent = payload.summaryText
            }
        } else {
            summaryText = nil
            readableContent = nil
        }

        let isSimulated = taskStore.isMock(task, result: result) || isMockMode
        let generatedArtifacts = taskID.flatMap { taskStore.artifactsByTaskID[$0] }?.filter { $0.createdBy == .run } ?? []
        return .inlineCard(id: stableID, accessibilityLabel: title) {
            VStack(alignment: .leading, spacing: 8) {
                OutcomeCard(
                    title: title,
                    summary: summaryText,
                    readableContent: readableContent,
                    isMockOnly: isSimulated,
                    onCopy: readableContent.map { content in
                        { [weak self] in
                            UIPasteboard.general.string = content
                            self?.copiedOutcomeAlert = true
                        }
                    }
                )

                if let taskID, !generatedArtifacts.isEmpty {
                    Button { [weak self] in
                        self?.openTaskFromChat(taskID)
                    } label: {
                        Label {
                            Text("tasks.artifacts.open_files_count \(generatedArtifacts.count)", tableName: "Conversation")
                        } icon: {
                            Image(systemName: "doc.badge.arrow.up")
                        }
                        .font(.footnote.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("outcome-open-artifacts-\(taskID.uuidString.lowercased())")
                }
            }
        }
    }

    private func syncTasksFromCloud(snapshot: ConversationSnapshot?) async {
        guard taskStore.hasRepository else { return }
        await taskStore.syncReferences(from: snapshot)
        beginTaskObservationIfNeeded()
    }

    private func beginTaskObservationIfNeeded() {
        guard !isMockMode,
              isViewVisible,
              isSceneActive,
              !requiresSignIn,
              pollTask == nil,
              streamTask == nil,
              !isPollingPaused,
              command != .unknownAcknowledgement,
              rejectedDraftText == nil,
              taskStore.hasObservableInProgressTask(in: snapshot)
        else {
            taskObserverTask?.cancel()
            taskObserverTask = nil
            return
        }
        guard taskObserverTask == nil else { return }

        let expectedGeneration = sessionGeneration
        let startTime = monotonicNow()
        taskObserverTask = Task { [weak self] in
            defer {
                if let self, self.sessionGeneration == expectedGeneration {
                    self.taskObserverTask = nil
                }
            }
            while let self,
                  !Task.isCancelled,
                  self.sessionGeneration == expectedGeneration,
                  self.isViewVisible,
                  self.isSceneActive,
                  !self.requiresSignIn,
                  self.pollTask == nil,
                  !self.isPollingPaused,
                  self.monotonicNow() - startTime < self.pollingWindow,
                  self.taskStore.hasObservableInProgressTask(in: self.snapshot) {
                do {
                    try await Task.sleep(for: self.taskPollInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      self.sessionGeneration == expectedGeneration,
                      self.isViewVisible,
                      self.isSceneActive,
                      !self.requiresSignIn,
                      self.pollTask == nil,
                      self.streamTask == nil,
                      !self.isPollingPaused
                else { return }

                let previouslyInProgress = Set(
                    self.taskStore.tasksByID.values
                        .filter { !$0.status.isTerminal && $0.status != .waitingApproval }
                        .map(\.taskID)
                )
                let previouslyUnresolved = SessionTaskStore.referencedIDs(in: self.snapshot).taskIDs.filter {
                    self.taskStore.tasksByID[$0] == nil
                }
                let trackedIDs = previouslyInProgress.union(previouslyUnresolved)

                await self.taskStore.syncReferences(from: self.snapshot)
                guard !Task.isCancelled, self.sessionGeneration == expectedGeneration else { return }

                let shouldRefreshConversation = trackedIDs.contains { taskID in
                    guard let updated = self.taskStore.tasksByID[taskID] else { return false }
                    return updated.status.isTerminal || updated.status == .waitingApproval
                }
                if shouldRefreshConversation, self.canPerformBackgroundRefresh {
                    await self.performControlledConversationRefresh(expectedGeneration: expectedGeneration)
                }
            }
        }
    }

    private func appendAcceptedUserMessageIfNeeded(from receipt: LiveB1Receipt) {
        let convID = ConversationID(rawValue: receipt.conversationID)
        let messageID = MessageID(rawValue: receipt.messageID)
        let userMessage = ConversationMessage(
            id: messageID,
            conversationID: convID,
            sequence: receipt.sequence,
            createdAt: receipt.createdAt,
            kind: .user(text: receipt.text)
        )
        if let current = snapshot {
            if !current.messages.contains(where: { $0.id == messageID || $0.sequence == receipt.sequence }) {
                var messages = current.messages
                messages.append(userMessage)
                messages.sort { $0.sequence < $1.sequence }
                snapshot = ConversationSnapshot(
                    conversation: current.conversation,
                    messages: messages,
                    assistantTurns: current.assistantTurns,
                    webEvidenceByMessageID: current.webEvidenceByMessageID
                )
            }
        } else {
            snapshot = ConversationSnapshot(
                conversation: Conversation(id: convID, createdAt: receipt.createdAt, updatedAt: receipt.createdAt),
                messages: [userMessage],
                assistantTurns: []
            )
        }
    }

    private func resolvedWebEvidence(
        for messageID: MessageID,
        conversationID: ConversationID
    ) -> WebEvidence? {
        if let hydrated = snapshot?.webEvidenceByMessageID[messageID], hydrated.hasDisplayableSources {
            return hydrated
        }
        return streamedWebEvidenceByConversation[conversationID]?[messageID]
    }

    private func beginStreamingObservation(
        _ stream: AsyncThrowingStream<LiveV2StreamEvent, Error>,
        receipt: LiveB1Receipt,
        startedAt: ContinuousClock.Instant
    ) {
        let previousStreamTask = streamTask
        previousStreamTask?.cancel()
        streamTask = nil
        let previousPollTask = pollTask
        previousPollTask?.cancel()
        pollTask = nil
        taskObserverTask?.cancel()
        taskObserverTask = nil
        conversationRefreshTask?.cancel()
        conversationRefreshTask = nil
        scheduleArrivalTask?.cancel()
        scheduleArrivalTask = nil
        isPollingPaused = false
        currentPollSessionID = UUID()

        let streamSessionID = UUID()
        currentStreamSessionID = streamSessionID
        let expectedGeneration = sessionGeneration

        streamTask = Task { [weak self] in
            if let previousStreamTask { _ = await previousStreamTask.value }
            if let previousPollTask { _ = await previousPollTask.value }
            guard let self,
                  self.sessionGeneration == expectedGeneration,
                  self.currentStreamSessionID == streamSessionID,
                  !Task.isCancelled,
                  !self.requiresSignIn else { return }

            var firstDeltaAt: ContinuousClock.Instant?
            var deltaCount = 0
            var committedTurn: LiveB1Turn?
            var committedResponseMessageID: String?
            var handedOff = false
            var streamInterrupted = false
            let liveVoiceStreamID = streamSessionID.uuidString
            self.voiceController?.beginLiveReplySpeech(streamID: liveVoiceStreamID)

            do {
                for try await event in stream {
                    guard self.sessionGeneration == expectedGeneration,
                          self.currentStreamSessionID == streamSessionID,
                          !Task.isCancelled,
                          !self.requiresSignIn else {
                        self.voiceController?.cancelLiveReplySpeech(streamID: liveVoiceStreamID)
                        return
                    }

                    switch event {
                    case .delta(_, let chunk):
                        if !chunk.isEmpty {
                            deltaCount += 1
                            if firstDeltaAt == nil {
                                firstDeltaAt = self.monotonicNow()
                            }
                            self.streamingReplyText = (self.streamingReplyText ?? "") + chunk
                            self.voiceController?.appendLiveReplyDelta(chunk, streamID: liveVoiceStreamID)
                        }
                    case .committed(let turn, let responseMessageID, _, let webEvidence):
                        committedTurn = turn
                        committedResponseMessageID = responseMessageID.uuidString
                        if let webEvidence, webEvidence.hasDisplayableSources {
                            let convID = ConversationID(rawValue: turn.conversationID)
                            let msgID = MessageID(rawValue: responseMessageID)
                            var conversationMap = self.streamedWebEvidenceByConversation[convID] ?? [:]
                            conversationMap[msgID] = webEvidence
                            self.streamedWebEvidenceByConversation[convID] = conversationMap
                        }
                    case .handedOff:
                        handedOff = true
                        self.voiceController?.cancelLiveReplySpeech(streamID: liveVoiceStreamID)
                    }
                    if committedTurn != nil || handedOff {
                        break
                    }
                }
            } catch is CancellationError {
                self.voiceController?.cancelLiveReplySpeech(streamID: liveVoiceStreamID)
                return
            } catch {
                // Post-acceptance stream interruption falls back to durable B1 polling/reconciliation.
                streamInterrupted = true
                self.voiceController?.cancelLiveReplySpeech(streamID: liveVoiceStreamID)
            }

            guard self.sessionGeneration == expectedGeneration,
                  self.currentStreamSessionID == streamSessionID,
                  !Task.isCancelled,
                  !self.requiresSignIn else {
                self.voiceController?.cancelLiveReplySpeech(streamID: liveVoiceStreamID)
                return
            }

            self.streamTask = nil

            if let turn = committedTurn {
                let finalStreamedText = self.streamingReplyText ?? ""
                if let committedResponseMessageID {
                    self.voiceController?.finishLiveReplySpeech(
                        streamID: liveVoiceStreamID,
                        committedMessageID: committedResponseMessageID,
                        finalText: finalStreamedText
                    )
                }
                await self.repository.finishTurnFromStream(turn)
                let e2eMs = Self.elapsedMilliseconds(from: startedAt, to: self.monotonicNow())
                let ttftMs = firstDeltaAt.map { Self.elapsedMilliseconds(from: startedAt, to: $0) }
                self.lastTurnMetrics = TurnLatencyMetrics(
                    mode: "sse",
                    ttftMs: ttftMs,
                    e2eMs: e2eMs,
                    deltaCount: deltaCount
                )
                Self.latencyLogger.info(
                    "turn_completed mode=sse ttft_ms=\(ttftMs ?? -1, privacy: .public) e2e_ms=\(e2eMs, privacy: .public) deltas=\(deltaCount, privacy: .public)"
                )
                self.streamingReplyText = nil
                do {
                    let loaded = try await self.repository.load()
                    guard self.sessionGeneration == expectedGeneration,
                          self.currentStreamSessionID == streamSessionID,
                          !Task.isCancelled,
                          !self.requiresSignIn else { return }
                    if self.snapshot != loaded {
                        self.snapshot = loaded
                    }
                    await self.syncTasksFromCloud(snapshot: loaded)
                } catch is CancellationError {
                    return
                } catch let error as AuthError where error.requiresNewSignIn || error == .accessDenied {
                    await self.applyAuthFailure(error)
                    return
                } catch {
                    self.refreshErrorMessage = LiveConversationCopy.refreshUnavailable
                }

                switch turn.status {
                case .completed:
                    self.reply = .idle
                    self.status = nil
                    self.maybeAutoSpeakLatestEmberMessage()
                case .failed:
                    self.reply = .failed(message: LiveConversationCopy.turnFailed, retryable: false)
                    self.status = nil
                case .cancelled:
                    self.reply = .idle
                    self.status = LiveConversationCopy.turnCancelled
                case .running:
                    self.reply = .generating
                    self.beginPolling(startedAt: startedAt)
                    return
                }
                await self.refreshSchedulesAndArmArrival()
                return
            }

            self.streamingReplyText = nil
            if streamInterrupted && !self.isMockMode {
                self.status = LiveConversationCopy.streamInterruptedChecking
            }
            self.beginPolling(startedAt: startedAt)
        }
    }

    private static func elapsedMilliseconds(
        from start: ContinuousClock.Instant,
        to end: ContinuousClock.Instant
    ) -> Int {
        let components = start.duration(to: end).components
        let ms = Int(components.seconds) * 1000 + Int(components.attoseconds / 1_000_000_000_000_000)
        return max(0, ms)
    }

    private func beginPolling(startedAt: ContinuousClock.Instant? = nil) {
        guard isViewVisible && isSceneActive && !requiresSignIn else { return }
        let previousTask = pollTask
        previousTask?.cancel()
        pollTask = nil
        streamTask?.cancel()
        streamTask = nil
        streamingReplyText = nil
        taskObserverTask?.cancel()
        taskObserverTask = nil
        conversationRefreshTask?.cancel()
        conversationRefreshTask = nil
        scheduleArrivalTask?.cancel()
        scheduleArrivalTask = nil
        isPollingPaused = false

        let sessionID = UUID()
        currentPollSessionID = sessionID
        let startTime = monotonicNow()
        let turnStartTime = startedAt ?? startTime

        pollTask = Task { [weak self] in
            if let previousTask {
                _ = await previousTask.value
            }
            guard let self, currentPollSessionID == sessionID, !Task.isCancelled, !requiresSignIn else { return }
            while !Task.isCancelled && !requiresSignIn {
                if monotonicNow() - startTime >= pollingWindow {
                    guard currentPollSessionID == sessionID, !Task.isCancelled, !requiresSignIn else { return }
                    pollTask = nil
                    isPollingPaused = true
                    status = LiveConversationCopy.waitingForCloud
                    return
                }

                do {
                    guard let turn = try await repository.pollActiveTurn() else {
                        guard currentPollSessionID == sessionID, !Task.isCancelled, !requiresSignIn else { return }
                        reply = .idle
                        pollTask = nil
                        isPollingPaused = false
                        await refreshSchedulesAndArmArrival()
                        return
                    }
                    guard currentPollSessionID == sessionID, !Task.isCancelled, !requiresSignIn else { return }
                    switch turn.status {
                    case .running:
                        reply = .generating
                        if monotonicNow() - startTime >= pollingWindow {
                            pollTask = nil
                            isPollingPaused = true
                            status = LiveConversationCopy.waitingForCloud
                            return
                        }
                    case .completed:
                        let loaded = try await repository.load()
                        guard currentPollSessionID == sessionID, !Task.isCancelled, !requiresSignIn else { return }
                        let e2eMs = Self.elapsedMilliseconds(from: turnStartTime, to: monotonicNow())
                        lastTurnMetrics = TurnLatencyMetrics(
                            mode: "poll",
                            ttftMs: nil,
                            e2eMs: e2eMs,
                            deltaCount: 0
                        )
                        Self.latencyLogger.info("turn_completed mode=poll e2e_ms=\(e2eMs, privacy: .public)")
                        if snapshot != loaded {
                            snapshot = loaded
                        }
                        reply = .idle
                        status = nil
                        pollTask = nil
                        isPollingPaused = false
                        maybeAutoSpeakLatestEmberMessage()
                        await syncTasksFromCloud(snapshot: loaded)
                        await refreshSchedulesAndArmArrival()
                        return
                    case .failed:
                        let loaded = try await repository.load()
                        guard currentPollSessionID == sessionID, !Task.isCancelled, !requiresSignIn else { return }
                        snapshot = loaded
                        reply = .failed(message: LiveConversationCopy.turnFailed, retryable: false)
                        status = nil
                        pollTask = nil
                        isPollingPaused = false
                        await syncTasksFromCloud(snapshot: loaded)
                        await refreshSchedulesAndArmArrival()
                        return
                    case .cancelled:
                        let loaded = try await repository.load()
                        guard currentPollSessionID == sessionID, !Task.isCancelled, !requiresSignIn else { return }
                        snapshot = loaded
                        reply = .idle
                        status = LiveConversationCopy.turnCancelled
                        pollTask = nil
                        isPollingPaused = false
                        await syncTasksFromCloud(snapshot: loaded)
                        await refreshSchedulesAndArmArrival()
                        return
                    }
                } catch is CancellationError {
                    return
                } catch let error as AuthError where error.requiresNewSignIn || error == .accessDenied {
                    guard currentPollSessionID == sessionID, !Task.isCancelled else { return }
                    await applyAuthFailure(error)
                    pollTask = nil
                    return
                } catch {
                    guard currentPollSessionID == sessionID, !Task.isCancelled, !requiresSignIn else { return }
                    reply = .failed(
                        message: LiveConversationCopy.replyInterruptedMessage,
                        retryable: true
                    )
                    status = LiveConversationCopy.replyInterruptedStatus
                    pollTask = nil
                    isPollingPaused = false
                    return
                }
            }
        }
    }

    private enum RejectionReason {
        case conflict
        case rejected
        case previousDraft
    }

    private func applyAuthFailure(_ error: AuthError) async {
        clearLiveState()
        await repository.clearSnapshotCache()
        let message = error == .accessDenied
            ? LiveConversationCopy.signInNotAllowlisted
            : LiveAuthEntryModel.message(for: error)
        signInErrorMessage = message
        status = message
    }

    private func applyUnknownAcknowledgement() {
        command = .unknownAcknowledgement
        reply = .failed(
            message: LiveConversationCopy.sendUnknownAckMessage,
            retryable: true
        )
        status = LiveConversationCopy.sendUnknownAckStatus
    }

    private func applyServiceUnavailable() {
        command = .unknownAcknowledgement
        reply = .failed(
            message: LiveConversationCopy.sendServiceUnavailableMessage,
            retryable: true
        )
        status = LiveConversationCopy.sendServiceUnavailableStatus
    }

    func consumePendingRejectedDraftRestoration(id: UUID) {
        if pendingRejectedDraftRestoration?.id == id {
            pendingRejectedDraftRestoration = nil
        }
    }

    private func applyRejectedSubmission(draftText: String?, reason: RejectionReason) {
        if let draftText {
            rejectedDraftText = draftText
            pendingRejectedDraftRestoration = PendingRejectedDraft(id: UUID(), text: draftText)
        }
        pendingOutgoingText = nil
        command = .rejected
        let message: String = switch reason {
        case .conflict: LiveConversationCopy.sendConflictMessage
        case .rejected: LiveConversationCopy.sendRejectedMessage
        case .previousDraft: LiveConversationCopy.previousRejectedMessage
        }
        reply = .failed(message: message, retryable: false)
        status = LiveConversationCopy.sendRejectedStatus
    }
}

private struct SessionTaskPendingReferenceCard: View {
    let taskID: UUID
    let isLoading: Bool
    let isMissing: Bool
    let isMockOnly: Bool
    let onOpenDetail: () -> Void

    var body: some View {
        Button(action: onOpenDetail) {
            ConversationCardSurface {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: isMissing ? "questionmark.circle" : "clock.arrow.circlepath")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 7) {
                            Text(
                                isLoading
                                    ? String(localized: "conversation.task.loading", table: "Conversation")
                                    : String(localized: "conversation.task.unavailable", table: "Conversation")
                            )
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)

                            if isMockOnly {
                                ConversationMockTag()
                            }
                        }

                        Text(taskID.uuidString.lowercased())
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .padding(.top, 4)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("task-reference-unavailable-\(taskID.uuidString.lowercased())")
    }
}

@MainActor @Observable
private final class LiveHostPresentationState {
    var isShowingSidebar = false
    var isSidebarAnimating = false
    var isConfirmingSignOut = false
    var isShowingMemorySheet = false
    var isShowingSchedulesSheet = false
    var isShowingFileImporter = false
    var isShowingPhotoPicker = false
    var isShowingCamera = false

    func setSidebarAnimating(_ animating: Bool) {
        if isSidebarAnimating != animating {
            isSidebarAnimating = animating
        }
    }

    func waitUntilSidebarSettles() async {
        guard isSidebarAnimating else { return }
        let deadline = ContinuousClock.now + .milliseconds(600)
        while isSidebarAnimating, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(30))
        }
    }
}

/// Reuses ConversationScreen, TaskInboxView, TaskActivityCard, OutcomeCard, and DesignSystem
/// in a Chat + Tasks dual-tab shell behind Live authentication (and in `--ember-mock-chat-tasks`).
struct LiveConversationHost: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: LiveConversationHostModel
    @State private var presentation = LiveHostPresentationState()
    @State private var tabSelectionTask: Task<Void, Never>?

    init(model: LiveConversationHostModel) {
        _model = State(initialValue: model)
    }

    var body: some View {
        @Bindable var bindablePresentation = presentation
        Group {
            if model.requiresSignIn {
                signInView
            } else {
                EmberSidebarContainer(
                    isShowingSidebar: $bindablePresentation.isShowingSidebar,
                    canSwipeOpenFromEdge: canSwipeOpenSidebarFromEdge,
                    selectedTab: model.selectedTab,
                    needsInterventionCount: model.taskStore.needsInterventionCount,
                    hasMemoryRepository: model.memoryStore.hasRepository,
                    memoryUnavailable: model.memoryStore.isEndpointUnavailable,
                    hasSchedulesRepository: model.scheduleStore.hasRepository,
                    schedulesUnavailable: model.scheduleStore.isEndpointUnavailable,
                    isMockMode: model.isMockMode,
                    environmentBadge: model.environmentBadge,
                    canSignOut: !model.isSigningOut && !model.isSubmitting && !model.isLoading,
                    onOpenChat: {
                        if model.selectedTab != .chat {
                            model.selectedTab = .chat
                        }
                    },
                    onOpenTasks: {
                        if model.selectedTab != .tasks {
                            model.selectedTab = .tasks
                        }
                    },
                    onOpenMemory: {
                        presentation.isShowingMemorySheet = true
                    },
                    onOpenSchedules: {
                        presentation.isShowingSchedulesSheet = true
                    },
                    onSignOut: {
                        presentation.isConfirmingSignOut = true
                    },
                    onSidebarAnimationChanged: { isAnimating in
                        presentation.setSidebarAnimating(isAnimating)
                    }
                ) {
                    ZStack {
                        LiveChatTabView(model: model, presentation: presentation)
                            .opacity(model.selectedTab == .chat ? 1 : 0)
                            .allowsHitTesting(model.selectedTab == .chat)
                            .accessibilityHidden(model.selectedTab != .chat)
                            .zIndex(model.selectedTab == .chat ? 1 : 0)

                        LiveTasksTabView(model: model, presentation: presentation)
                            .opacity(model.selectedTab == .tasks ? 1 : 0)
                            .allowsHitTesting(model.selectedTab == .tasks)
                            .accessibilityHidden(model.selectedTab != .tasks)
                            .zIndex(model.selectedTab == .tasks ? 1 : 0)
                    }
                    .animation(.easeInOut(duration: 0.2), value: model.selectedTab)
                }
            }
        }
        .background(EmberDesignTokens.surfaceCanvas.ignoresSafeArea())
        .sheet(isPresented: $bindablePresentation.isShowingMemorySheet) {
            PersonalMemorySheetView(store: model.memoryStore)
        }
        .sheet(isPresented: $bindablePresentation.isShowingSchedulesSheet) {
            ProactiveSchedulesSheetView(
                store: model.scheduleStore,
                onOpenChat: {
                    presentation.isShowingSchedulesSheet = false
                    if model.selectedTab != .chat {
                        model.selectedTab = .chat
                    }
                }
            )
        }
        .onChange(of: presentation.isShowingSchedulesSheet) { _, isShowing in
            if !isShowing {
                Task { await model.handleSchedulesSheetDismissed() }
            }
        }
        .alert(
            Text("conversation.live.sign_out_confirm_title", tableName: "Conversation"),
            isPresented: $bindablePresentation.isConfirmingSignOut
        ) {
            Button(role: .cancel) {} label: {
                Text("conversation.live.cancel", tableName: "Conversation")
            }
            Button(role: .destructive) {
                Task {
                    await model.signOut()
                }
            } label: {
                Text("conversation.live.sign_out", tableName: "Conversation")
            }
        } message: {
            Text("conversation.live.sign_out_confirm_message", tableName: "Conversation")
        }
        .alert(
            Text("tasks.detail.copied_title", tableName: "Conversation"),
            isPresented: $model.copiedOutcomeAlert
        ) {
            Button(role: .cancel) {} label: {
                Text("tasks.detail.ok", tableName: "Conversation")
            }
        }
        .task { await model.start() }
        .onAppear {
            model.handleScenePhase(scenePhase)
            model.handleViewAppeared()
        }
        .onDisappear {
            tabSelectionTask?.cancel()
            tabSelectionTask = nil
            model.handleViewDisappeared()
        }
        .onChange(of: model.selectedTab) { _, newTab in
            tabSelectionTask?.cancel()
            let shouldWaitForSidebar = presentation.isShowingSidebar || presentation.isSidebarAnimating
            tabSelectionTask = Task { @MainActor in
                if shouldWaitForSidebar {
                    await presentation.waitUntilSidebarSettles()
                } else {
                    await Task.yield()
                }
                guard !Task.isCancelled else { return }
                await model.handleTabSelection(newTab)
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            model.handleScenePhase(newPhase)
        }
        .onChange(of: model.requiresSignIn) { _, needsSignIn in
            if needsSignIn { presentation.isShowingSidebar = false }
        }
    }

    private var canSwipeOpenSidebarFromEdge: Bool {
        guard !model.requiresSignIn,
              !presentation.isShowingMemorySheet,
              !presentation.isShowingSchedulesSheet,
              !presentation.isConfirmingSignOut,
              !presentation.isShowingFileImporter,
              !presentation.isShowingPhotoPicker,
              !presentation.isShowingCamera
        else {
            return false
        }
        switch model.selectedTab {
        case .chat:
            return model.chatNavigationPath.isEmpty
        case .tasks:
            return model.tasksNavigationPath.isEmpty
        }
    }

    private var signInView: some View {
        VStack(spacing: 16) {
            Text(model.environmentBadge)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(EmberDesignTokens.cardBackground, in: Capsule())
                .accessibilityIdentifier("live-sign-in-environment-badge")
            Text("Kairo Cloud").font(.title2.bold())
            Text("conversation.live.sign_in_subtitle", tableName: "Conversation")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            AppleSignInControl(isEnabled: !model.isSigningIn) {
                Task { await model.signIn() }
            }
            .frame(height: 50)
            .frame(maxWidth: 360)
            .accessibilityIdentifier("live-conversation-sign-in")
            if model.isSigningIn {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("conversation.live.signing_in", tableName: "Conversation")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("live-conversation-signing-in")
            } else if let signInError = model.signInErrorMessage {
                InlineNotice(
                    title: LocalizedStringKey(
                        String(localized: "conversation.live.sign_in_error_title", table: "Conversation")
                    ),
                    message: LocalizedStringKey(signInError),
                    tone: .error
                )
                .frame(maxWidth: 360)
                .accessibilityIdentifier("live-conversation-sign-in-error")
            } else if let status = model.status {
                Text(status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding()
    }
}

private struct LiveChatTabView: View {
    @Bindable var model: LiveConversationHostModel
    @Bindable var presentation: LiveHostPresentationState
    @State private var selectedPhotoItems: [PhotosPickerItem] = []

    private static var allowedAttachmentTypes: [UTType] {
        [.item]
    }

    // Only surface task counts actually known from the existing repository.
    // Never imply that a failed/unavailable task list is live.
    private var workSummary: ConversationWorkSummary? {
        let store = model.taskStore
        guard store.hasRepository,
              !store.listEndpointUnavailable,
              store.listErrorMessage == nil else { return nil }
        return ConversationWorkSummary(
            needsAttentionCount: store.needsInterventionCount,
            activeCount: store.inProgressCount
        )
    }

    var body: some View {
        NavigationStack(path: $model.chatNavigationPath) {
            LiveChatDraftHost(
                state: model.screen,
                pendingRejectedDraft: model.pendingRejectedDraftRestoration,
                requiresSignIn: model.requiresSignIn,
                isMockMode: model.isMockMode,
                workSummary: workSummary,
                onOpenTasks: {
                    if model.selectedTab != .tasks {
                        model.selectedTab = .tasks
                    }
                },
                onOpenSidebar: {
                    Task { @MainActor in
                        await Task.yield()
                        presentation.isShowingSidebar = true
                    }
                },
                onConsumeRejectedDraft: { model.consumePendingRejectedDraftRestoration(id: $0) },
                onSend: { text in Task { await model.send(text) } },
                onRetry: { Task { await model.retry() } },
                onStopGenerating: { model.triggerStop() },
                onDismissError: { model.dismissReplyError() },
                onTakePhoto: {
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        presentation.isShowingCamera = true
                    } else {
                        model.reportCameraUnavailable()
                    }
                },
                onChoosePhoto: { presentation.isShowingPhotoPicker = true },
                onPickAttachment: { presentation.isShowingFileImporter = true },
                onRemoveAttachment: { model.removeAttachment($0) },
                onToggleVoiceRecording: model.voiceController != nil
                    ? { completion in model.toggleVoiceRecording(onDraftReady: completion) }
                    : nil,
                onCancelVoiceRecording: model.voiceController != nil ? { model.cancelVoiceRecording() } : nil,
                onDismissVoiceError: model.voiceController != nil ? { model.dismissVoiceError() } : nil,
                onToggleSpeakMessage: model.voiceController != nil ? { model.toggleSpeakMessage(id: $0, text: $1) } : nil,
                onRefresh: {
                    await model.refreshConversationAndTasks()
                },
                topNotices: {
                    chatTopNotices
                }
            )
            .photosPicker(
                isPresented: $presentation.isShowingPhotoPicker,
                selection: $selectedPhotoItems,
                maxSelectionCount: max(1, B3AttachmentLimits.maxAttachmentsPerMessage - model.stagedAttachments.count),
                matching: .images
            )
            .onChange(of: selectedPhotoItems) { _, items in
                guard !items.isEmpty else { return }
                let picked = items
                selectedPhotoItems = []
                Task {
                    for (index, item) in picked.enumerated() {
                        if model.stagedAttachments.count >= B3AttachmentLimits.maxAttachmentsPerMessage {
                            break
                        }
                        if let data = try? await item.loadTransferable(type: Data.self) {
                            await model.attachImageData(data, suggestedFilename: "photo_\(index + 1).jpg")
                        } else {
                            model.reportAttachmentPickerFailure()
                        }
                    }
                }
            }
            .fullScreenCover(isPresented: $presentation.isShowingCamera) {
                CameraCaptureSheet(
                    onCapture: { image in
                        presentation.isShowingCamera = false
                        Task {
                            await model.attachUIImage(image, suggestedFilename: "camera_photo.jpg")
                        }
                    },
                    onCancel: {
                        presentation.isShowingCamera = false
                    }
                )
                .ignoresSafeArea()
            }
            .fileImporter(
                isPresented: $presentation.isShowingFileImporter,
                allowedContentTypes: Self.allowedAttachmentTypes,
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first {
                        Task { await model.attachFile(from: url) }
                    }
                case .failure:
                    model.reportAttachmentPickerFailure()
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: UUID.self) { taskID in
                TaskDetailView(taskID: taskID, store: model.taskStore)
                    .toolbar(.hidden, for: .tabBar)
            }
        }
    }

    @ViewBuilder
    private var chatTopNotices: some View {
        if model.bannerStatus != nil || model.isPollingPaused {
            let noticeMessage = model.bannerStatus ?? LiveConversationCopy.waitingForCloud
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "info.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemOrange))
                        .accessibilityHidden(true)

                    Text(noticeMessage)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("live-conversation-status")

                    if model.isPollingPaused {
                        resumePollingButton
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color(uiColor: .systemOrange))
                            .padding(.top, 2)
                            .accessibilityHidden(true)

                        Text(noticeMessage)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("live-conversation-status")
                    }

                    if model.isPollingPaused {
                        resumePollingButton
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(uiColor: .systemOrange).opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 16)
            .padding(.top, 6)
        }

        if let refreshError = model.refreshErrorMessage {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 10) {
                    refreshErrorContent(refreshError)
                    refreshRetryButton
                }

                VStack(alignment: .leading, spacing: 8) {
                    refreshErrorContent(refreshError)
                    refreshRetryButton
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(uiColor: .systemOrange).opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("live-conversation-refresh-error")
        }
    }

    private func refreshErrorContent(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "wifi.slash")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color(uiColor: .systemOrange))
                .padding(.top, 2)
                .accessibilityHidden(true)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var refreshRetryButton: some View {
        Button {
            Task { await model.refreshConversationAndTasks() }
        } label: {
            Text(String(localized: "conversation.live.refresh_retry", table: "Conversation"))
                .font(.caption.weight(.semibold))
                .frame(minWidth: EmberDesignTokens.minTapTarget, minHeight: EmberDesignTokens.minTapTarget)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .accessibilityIdentifier("live-conversation-refresh-retry")
    }

    private var resumePollingButton: some View {
        Button {
            model.resumePolling()
        } label: {
            Label(
                String(localized: "conversation.live.check_again", table: "Conversation"),
                systemImage: "arrow.clockwise"
            )
            .font(.caption.weight(.semibold))
            .frame(minWidth: EmberDesignTokens.minTapTarget, minHeight: EmberDesignTokens.minTapTarget)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .accessibilityIdentifier("live-conversation-resume-polling")
    }
}

private struct LiveTasksTabView: View {
    @Bindable var model: LiveConversationHostModel
    @Bindable var presentation: LiveHostPresentationState

    var body: some View {
        NavigationStack(path: $model.tasksNavigationPath) {
            TaskInboxView(
                store: model.taskStore,
                scheduleStore: model.scheduleStore,
                deviceMonitor: model.cloudDeviceMonitor,
                isDeviceExecutorEnabled: model.isDeviceExecutorEnabled,
                deviceExecutorError: model.deviceExecutorError,
                onSetDeviceExecutorEnabled: { enabled in
                    Task { await model.setDeviceExecutorEnabled(enabled) }
                },
                onOpenChat: {
                    if model.selectedTab != .chat {
                        model.selectedTab = .chat
                    }
                },
                onOpenNavigationDirectory: {
                    Task { @MainActor in
                        await Task.yield()
                        presentation.isShowingSidebar = true
                    }
                },
                onOpenTask: { taskID in
                    model.openTaskFromInbox(taskID)
                }
            )
            .navigationDestination(for: UUID.self) { taskID in
                TaskDetailView(taskID: taskID, store: model.taskStore)
                    .toolbar(.hidden, for: .tabBar)
            }
        }
    }
}

struct LiveChatDraftHost<TopNotices: View>: View {
    let state: ConversationScreenState
    let pendingRejectedDraft: PendingRejectedDraft?
    let requiresSignIn: Bool
    let isMockMode: Bool
    let workSummary: ConversationWorkSummary?
    let onOpenTasks: (() -> Void)?
    let onOpenSidebar: (() -> Void)?
    let onConsumeRejectedDraft: (UUID) -> Void
    let onSend: (String) -> Void
    let onRetry: () -> Void
    let onStopGenerating: () -> Void
    let onDismissError: () -> Void
    let onTakePhoto: () -> Void
    let onChoosePhoto: () -> Void
    let onPickAttachment: () -> Void
    let onRemoveAttachment: (UUID) -> Void
    let onToggleVoiceRecording: ((@escaping @MainActor (String) -> Void) -> Void)?
    let onCancelVoiceRecording: (() -> Void)?
    let onDismissVoiceError: (() -> Void)?
    let onToggleSpeakMessage: ((String, String) -> Void)?
    let onRefresh: () async -> Void
    let topNotices: TopNotices

    @State private var draft = ""

    init(
        state: ConversationScreenState,
        pendingRejectedDraft: PendingRejectedDraft?,
        requiresSignIn: Bool,
        isMockMode: Bool,
        workSummary: ConversationWorkSummary? = nil,
        onOpenTasks: (() -> Void)? = nil,
        onOpenSidebar: (() -> Void)? = nil,
        onConsumeRejectedDraft: @escaping (UUID) -> Void,
        onSend: @escaping (String) -> Void,
        onRetry: @escaping () -> Void,
        onStopGenerating: @escaping () -> Void,
        onDismissError: @escaping () -> Void,
        onTakePhoto: @escaping () -> Void,
        onChoosePhoto: @escaping () -> Void,
        onPickAttachment: @escaping () -> Void,
        onRemoveAttachment: @escaping (UUID) -> Void,
        onToggleVoiceRecording: ((@escaping @MainActor (String) -> Void) -> Void)? = nil,
        onCancelVoiceRecording: (() -> Void)? = nil,
        onDismissVoiceError: (() -> Void)? = nil,
        onToggleSpeakMessage: ((String, String) -> Void)? = nil,
        onRefresh: @escaping () async -> Void,
        @ViewBuilder topNotices: () -> TopNotices
    ) {
        self.state = state
        self.pendingRejectedDraft = pendingRejectedDraft
        self.requiresSignIn = requiresSignIn
        self.isMockMode = isMockMode
        self.workSummary = workSummary
        self.onOpenTasks = onOpenTasks
        self.onOpenSidebar = onOpenSidebar
        self.onConsumeRejectedDraft = onConsumeRejectedDraft
        self.onSend = onSend
        self.onRetry = onRetry
        self.onStopGenerating = onStopGenerating
        self.onDismissError = onDismissError
        self.onTakePhoto = onTakePhoto
        self.onChoosePhoto = onChoosePhoto
        self.onPickAttachment = onPickAttachment
        self.onRemoveAttachment = onRemoveAttachment
        self.onToggleVoiceRecording = onToggleVoiceRecording
        self.onCancelVoiceRecording = onCancelVoiceRecording
        self.onDismissVoiceError = onDismissVoiceError
        self.onToggleSpeakMessage = onToggleSpeakMessage
        self.onRefresh = onRefresh
        self.topNotices = topNotices()
    }

    var body: some View {
        ConversationScreen(
            state: state,
            draft: $draft,
            actions: ConversationScreenActions(
                send: { text in
                    draft = ""
                    onSend(text)
                },
                retry: onRetry,
                stopGenerating: onStopGenerating,
                selectPrompt: { draft = $0 },
                onDismissError: onDismissError,
                onTakePhoto: onTakePhoto,
                onChoosePhoto: onChoosePhoto,
                onPickAttachment: onPickAttachment,
                onRemoveAttachment: onRemoveAttachment,
                onToggleVoiceRecording: onToggleVoiceRecording.map { handler in
                    {
                        handler { transcript in
                            draft = ConversationInteractionRules.insertingStarterPrompt(transcript, into: draft)
                        }
                    }
                },
                onCancelVoiceRecording: onCancelVoiceRecording,
                onDismissVoiceError: onDismissVoiceError,
                onToggleSpeakMessage: onToggleSpeakMessage
            ),
            composerNote: isMockMode
                ? "conversation.composer.local_note"
                : "conversation.composer.cloud_note",
            showsSubmissionAcknowledgement: isMockMode,
            replyPreparingText: isMockMode
                ? "conversation.reply.preparing"
                : "conversation.reply.waiting_for_cloud",
            replyStopText: isMockMode
                ? "conversation.reply.stop"
                : "conversation.reply.cancel_cloud_turn",
            emberMessageAuthorText: isMockMode
                ? "conversation.message.ember_mock"
                : "conversation.message.ember_cloud",
            onRefresh: onRefresh,
            workSummary: workSummary,
            onOpenTasks: onOpenTasks,
            onOpenSidebar: onOpenSidebar,
            topNotices: { topNotices }
        )
        .onChange(of: pendingRejectedDraft, initial: true) { _, pending in
            guard let pending else { return }
            // Do not overwrite user edits. Only an explicit Send may create a fresh ID.
            draft = Self.applyPendingRejectedDraft(currentDraft: draft, pending: pending)
            onConsumeRejectedDraft(pending.id)
        }
        .onChange(of: requiresSignIn, initial: true) { _, needsSignIn in
            if needsSignIn { draft = "" }
        }
    }

    static func applyPendingRejectedDraft(
        currentDraft: String,
        pending: PendingRejectedDraft
    ) -> String {
        currentDraft.isEmpty ? pending.text : currentDraft
    }
}

private struct CameraCaptureSheet: UIViewControllerRepresentable {
    let onCapture: (UIImage) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCapture: onCapture, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        picker.allowsEditing = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onCapture: (UIImage) -> Void
        let onCancel: () -> Void

        init(onCapture: @escaping (UIImage) -> Void, onCancel: @escaping () -> Void) {
            self.onCapture = onCapture
            self.onCancel = onCancel
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let image = info[.originalImage] as? UIImage {
                onCapture(image)
            } else {
                onCancel()
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onCancel()
        }
    }
}
