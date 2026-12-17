import SwiftUI

struct ConversationScreen<TopNotices: View>: View {
    let state: ConversationScreenState
    @Binding var draft: String
    let actions: ConversationScreenActions
    var composerNote: LocalizedStringKey = "conversation.composer.local_note"
    var showsSubmissionAcknowledgement = true
    var replyPreparingText: LocalizedStringKey = "conversation.reply.preparing"
    var replyStopText: LocalizedStringKey = "conversation.reply.stop"
    var emberMessageAuthorText: LocalizedStringKey = "conversation.message.ember_mock"
    var onRefresh: (() async -> Void)? = nil
    var workSummary: ConversationWorkSummary? = nil
    var onOpenTasks: (() -> Void)? = nil
    var onOpenSidebar: (() -> Void)? = nil
    private let topNotices: TopNotices

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @FocusState private var composerIsFocused: Bool
    @State private var isAttachmentMenuPresented = false
    @State private var isAttachmentMenuOverlayVisible = false
    @State private var isCompanionSettingsPresented = false
    @State private var showsSubtleSyncAura = false
    @State private var companionStore = EmberCompanionStore.shared

    init(
        state: ConversationScreenState,
        draft: Binding<String>,
        actions: ConversationScreenActions,
        composerNote: LocalizedStringKey = "conversation.composer.local_note",
        showsSubmissionAcknowledgement: Bool = true,
        replyPreparingText: LocalizedStringKey = "conversation.reply.preparing",
        replyStopText: LocalizedStringKey = "conversation.reply.stop",
        emberMessageAuthorText: LocalizedStringKey = "conversation.message.ember_mock",
        onRefresh: (() async -> Void)? = nil,
        workSummary: ConversationWorkSummary? = nil,
        onOpenTasks: (() -> Void)? = nil,
        onOpenSidebar: (() -> Void)? = nil,
        @ViewBuilder topNotices: () -> TopNotices
    ) {
        self.state = state
        _draft = draft
        self.actions = actions
        self.composerNote = composerNote
        self.showsSubmissionAcknowledgement = showsSubmissionAcknowledgement
        self.replyPreparingText = replyPreparingText
        self.replyStopText = replyStopText
        self.emberMessageAuthorText = emberMessageAuthorText
        self.onRefresh = onRefresh
        self.workSummary = workSummary
        self.onOpenTasks = onOpenTasks
        self.onOpenSidebar = onOpenSidebar
        self.topNotices = topNotices()
    }

    private var isComposerBusy: Bool {
        state.replyState == .generating || state.isSubmitting || state.isStopping || state.isLoading
    }

    private var canAttachMoreFiles: Bool {
        !isComposerBusy
            && !state.isUploadingAttachment
            && state.attachments.count < B3AttachmentLimits.maxAttachmentsPerMessage
    }

    var body: some View {
        ZStack(alignment: .top) {
            ConversationTimelineView(
                state: state,
                showsSuggestions: state.showsEmptyState && state.timeline.isEmpty,
                onPromptSelected: selectPrompt,
                onRetry: actions.retry,
                onStopGenerating: actions.stopGenerating,
                onDismissError: actions.onDismissError,
                replyPreparingText: replyPreparingText,
                replyStopText: replyStopText,
                emberMessageAuthorText: emberMessageAuthorText,
                onBackgroundTap: { composerIsFocused = false },
                onRefresh: onRefresh,
                onToggleSpeakMessage: actions.onToggleSpeakMessage,
                topContentPadding: 94
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(spacing: 6) {
                header

                topNotices

                if state.commandStatus == .acknowledged && showsSubmissionAcknowledgement {
                    Text("conversation.submission.acknowledged", tableName: "Conversation")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .emberDotGlassCapsule(interactive: false)
                        .accessibilityIdentifier("conversation-submission-status")
                }
            }
            .background(alignment: .top) {
                EmberDotTopProgressiveFade(height: 86)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ConversationComposer(
                draft: $draft,
                focused: $composerIsFocused,
                replyState: state.replyState,
                isLoading: state.isLoading,
                isSubmitting: state.isSubmitting,
                isStopping: state.isStopping,
                note: composerNote,
                showsNote: ConversationInteractionRules.shouldShowComposerNote(
                    timelineIsEmpty: state.timeline.isEmpty,
                    isLoading: state.isLoading
                ),
                stopText: replyStopText,
                attachments: state.attachments,
                isUploadingAttachment: state.isUploadingAttachment,
                attachmentError: state.attachmentError,
                isAttachmentMenuPresented: $isAttachmentMenuPresented,
                hidesAttachmentTrigger: isAttachmentMenuOverlayVisible,
                onPickAttachment: actions.onPickAttachment,
                onRemoveAttachment: actions.onRemoveAttachment,
                onStopGenerating: actions.stopGenerating,
                voiceRecordingState: state.voiceRecordingState,
                voiceRecordingDuration: state.voiceRecordingDuration,
                voiceRecordingLevels: state.voiceRecordingLevels,
                voiceError: state.voiceError,
                onToggleVoiceRecording: actions.onToggleVoiceRecording,
                onCancelVoiceRecording: actions.onCancelVoiceRecording,
                onDismissVoiceError: actions.onDismissVoiceError,
                onSend: actions.send
            )
        }
        .overlayPreferenceValue(ConversationAttachmentButtonAnchorKey.self) { anchor in
            GeometryReader { proxy in
                if let onPickAttachment = actions.onPickAttachment,
                   let anchor,
                   isAttachmentMenuPresented || isAttachmentMenuOverlayVisible {
                    ConversationAttachmentPopoverOverlay(
                        isPresented: $isAttachmentMenuPresented,
                        isOverlayVisible: $isAttachmentMenuOverlayVisible,
                        sourceRect: proxy[anchor],
                        containerSize: proxy.size,
                        canAttachFile: canAttachMoreFiles,
                        attachedCount: state.attachments.count,
                        onTakePhoto: actions.onTakePhoto,
                        onChoosePhoto: actions.onChoosePhoto,
                        onChooseFile: onPickAttachment,
                        onSelectStarterPrompt: { starter in
                            draft = ConversationInteractionRules.insertingStarterPrompt(starter, into: draft)
                            composerIsFocused = true
                        }
                    )
                }
            }
        }
        .onChange(of: isComposerBusy) { _, busy in
            if busy && isAttachmentMenuPresented {
                isAttachmentMenuPresented = false
            }
        }
        .onChange(of: state.isUploadingAttachment) { _, uploading in
            if uploading && isAttachmentMenuPresented {
                isAttachmentMenuPresented = false
            }
        }
        .task(id: state.isSyncingInBackground) {
            if state.isSyncingInBackground {
                // Apple HIG anti-flash threshold: never show sync breathing if cloud revalidation
                // finishes within 300ms.
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, state.isSyncingInBackground else { return }
                withAnimation(.easeInOut(duration: 0.35)) {
                    showsSubtleSyncAura = true
                }
            } else if showsSubtleSyncAura {
                withAnimation(.easeOut(duration: 0.25)) {
                    showsSubtleSyncAura = false
                }
            }
        }
        .background(EmberDesignTokens.chatCanvas.ignoresSafeArea())
        .tint(EmberDesignTokens.chatBrandInk)
        .fullScreenCover(isPresented: $isCompanionSettingsPresented) {
            EmberCompanionSettingsSheet(
                store: companionStore,
                fallbackName: state.partnerName
            )
        }
        .onAppear {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--ember-open-companion-settings") {
                isCompanionSettingsPresented = true
            }
            #endif
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation-home")
    }

    private var header: some View {
        ZStack(alignment: .top) {
            HStack(alignment: .top) {
                if let onOpenSidebar {
                    Button(action: onOpenSidebar) {
                        DotMenuGlyph()
                            .frame(width: 44, height: 44)
                            .emberDotGlassCircle(interactive: true)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(String(localized: "sidebar.open", table: "Conversation")))
                    .accessibilityIdentifier("conversation-open-sidebar")
                } else {
                    Color.clear.frame(width: 44, height: 44)
                }

                Spacer()
            }
            .padding(.top, 4)

            // Centered floating 3D mascot + liquid glass nameplate capsule (Dot 1:1).
            // Tapping the avatar/nameplate opens the companion customization sheet (name, color, character).
            Button {
                isCompanionSettingsPresented = true
            } label: {
                VStack(spacing: -8) {
                    EmberCompanionAvatarView(
                        character: companionStore.character,
                        colorTone: companionStore.colorTone,
                        size: 52,
                        isAnimated: true,
                        isThinking: state.replyState == .generating
                            || state.isSubmitting
                            || (workSummary?.activeCount ?? 0) > 0,
                        isSyncing: showsSubtleSyncAura,
                        isUserTyping: composerIsFocused || !draft.isEmpty,
                        typingProgress: min(1.0, Double(draft.count) / 28.0)
                    )
                    .zIndex(1)

                    HStack(spacing: 5) {
                        Text(companionStore.displayName(fallback: state.partnerName))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if let workSummary, workSummary.needsAttentionCount > 0 {
                            Circle()
                                .fill(EmberDesignTokens.dotNeedsAttentionAccent)
                                .frame(width: 7, height: 7)
                                .accessibilityHidden(true)
                        } else if let workSummary, workSummary.activeCount > 0 {
                            Circle()
                                .fill(EmberDesignTokens.chatUserBubble)
                                .frame(width: 7, height: 7)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .emberDotGlassCapsule(interactive: true)
                }
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("conversation-header-avatar")
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 4)
        .frame(maxWidth: 680)
        .frame(maxWidth: .infinity)
    }

    private struct DotMenuGlyph: View {
        var body: some View {
            VStack(alignment: .leading, spacing: 5) {
                Capsule()
                    .fill(Color.primary)
                    .frame(width: 17, height: 2)
                Capsule()
                    .fill(Color.primary)
                    .frame(width: 11, height: 2)
            }
            .accessibilityHidden(true)
        }
    }

    private func selectPrompt(_ prompt: String) {
        guard case .populateDraft(let draft) = ConversationInteractionRules.promptSelection(prompt) else { return }
        actions.selectPrompt(draft)
        composerIsFocused = true
    }
}

extension ConversationScreen where TopNotices == EmptyView {
    init(
        state: ConversationScreenState,
        draft: Binding<String>,
        actions: ConversationScreenActions,
        composerNote: LocalizedStringKey = "conversation.composer.local_note",
        showsSubmissionAcknowledgement: Bool = true,
        replyPreparingText: LocalizedStringKey = "conversation.reply.preparing",
        replyStopText: LocalizedStringKey = "conversation.reply.stop",
        emberMessageAuthorText: LocalizedStringKey = "conversation.message.ember_mock",
        onRefresh: (() async -> Void)? = nil
    ) {
        self.init(
            state: state,
            draft: draft,
            actions: actions,
            composerNote: composerNote,
            showsSubmissionAcknowledgement: showsSubmissionAcknowledgement,
            replyPreparingText: replyPreparingText,
            replyStopText: replyStopText,
            emberMessageAuthorText: emberMessageAuthorText,
            onRefresh: onRefresh,
            topNotices: { EmptyView() }
        )
    }
}

/// The Lead injects the existing Task session and its navigation callback. This host owns only
/// the local Conversation repository and the cancellable mock-reply work.
struct ConversationDemoHost: View {
    let taskJourneySession: TaskJourneySession
    private let onOpenTaskDetail: (UUID) -> Void
    private let onOpenCommitmentDetail: (UUID) -> Void

    @State private var model: ConversationHostModel
    @State private var draft = ""

    init(
        taskJourneySession: TaskJourneySession,
        onOpenTaskDetail: @escaping (UUID) -> Void,
        onOpenCommitmentDetail: @escaping (UUID) -> Void = { _ in }
    ) {
        self.taskJourneySession = taskJourneySession
        self.onOpenTaskDetail = onOpenTaskDetail
        self.onOpenCommitmentDetail = onOpenCommitmentDetail
        let arguments = Set(ProcessInfo.processInfo.arguments)
        let slowReply = arguments.contains("--ember-mock-slow-reply")
        let emptyChat = arguments.contains("--ember-mock-empty-chat")
        _model = State(
            initialValue: ConversationHostModel(
                conversationID: emptyChat
                    ? ConversationFixtures.emptyConversation.conversation.id
                    : ConversationFixtures.mainConversationID,
                replyDelayNanoseconds: slowReply ? 25_000_000_000 : 900_000_000
            )
        )
    }

    private var screenState: ConversationScreenState {
        let timeline = model.snapshot.map {
            ConversationTimelineAdapter.entries(
                from: $0,
                taskJourneySession: taskJourneySession,
                onOpenTaskDetail: onOpenTaskDetail,
                onOpenCommitmentDetail: onOpenCommitmentDetail
            )
        } ?? []

        return ConversationScreenState(
            timeline: timeline,
            replyState: model.screenReplyState,
            suggestedPrompts: [
                String(localized: "conversation.prompt.reflect", table: "Conversation"),
                String(localized: "conversation.prompt.plan", table: "Conversation"),
                String(localized: "conversation.prompt.notes", table: "Conversation")
            ],
            showsEmptyState: model.showsEmptyState,
            isLoading: model.isLoading,
            isSubmitting: model.isSubmitting || model.isStoppingReply,
            isStopping: model.isStoppingReply,
            commandStatus: model.commandStatus
        )
    }

    var body: some View {
        ConversationScreen(
            state: screenState,
            draft: $draft,
            actions: ConversationScreenActions(
                send: { text in
                    Task { await model.send(text) }
                },
                retry: model.retry,
                stopGenerating: {
                    model.triggerStopReply()
                },
                selectPrompt: { draft = $0 }
            )
        )
        .task { await model.load() }
        .onDisappear(perform: model.cancelReplyForDisappearance)
    }
}

private struct ConversationScreenPreviewHarness: View {
    @State private var draft = ""
    @State private var state: ConversationScreenState

    init(state: ConversationScreenState) {
        _state = State(initialValue: state)
    }

    var body: some View {
        ConversationScreen(
            state: state,
            draft: $draft,
            actions: ConversationScreenActions(
                send: { _ in },
                retry: { state.replyState = .generating },
                stopGenerating: { state.replyState = .idle },
                selectPrompt: { draft = $0 }
            )
        )
    }
}

#Preview("Conversation · repository fixture") {
    ConversationDemoHost(
        taskJourneySession: TaskJourneySession(),
        onOpenTaskDetail: { _ in }
    )
}

#Preview("Conversation · inline content") {
    ConversationScreenPreviewHarness(
        state: ConversationScreenState(
            timeline: [
                .message(
                    ConversationMessagePresentation(
                        id: "preview-user-1",
                        author: .user,
                        text: "Can you help me turn these notes into one manageable next step?",
                        timestamp: Date()
                    )
                ),
                .message(
                    ConversationMessagePresentation(
                        id: "preview-ember-1",
                        author: .ember,
                        text: "MOCK reply: Start with the action that removes the most uncertainty.",
                        timestamp: Date()
                    )
                ),
                .activity(
                    ConversationActivityPresentation(
                        id: "preview-activity-1",
                        title: "MOCK activity update",
                        detail: "This typed slot can host Agent C's task or outcome card.",
                        timestamp: Date()
                    )
                ),
                .inlineCard(id: "preview-inline-card", accessibilityLabel: "Example inline task card") {
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Example linked task")
                                .font(.subheadline.weight(.semibold))
                            Text("A card view can be injected here by the Lead adapter.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "checklist")
                            .foregroundStyle(Color.accentColor)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(EmberDesignTokens.cardBackground, in: RoundedRectangle(cornerRadius: 18))
                }
            ],
            suggestedPrompts: []
        )
    )
}

#Preview("Conversation · recoverable error") {
    ConversationScreenPreviewHarness(
        state: ConversationScreenState(
            timeline: [
                .message(
                    ConversationMessagePresentation(
                        id: "preview-user-error",
                        author: .user,
                        text: "Help me make a plan for the afternoon.",
                        timestamp: Date()
                    )
                )
            ],
            replyState: .failed(
                message: String(localized: "conversation.error.recoverable", table: "Conversation"),
                retryable: true
            ),
            suggestedPrompts: []
        )
    )
}
