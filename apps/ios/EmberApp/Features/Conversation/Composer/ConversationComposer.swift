import SwiftUI

/// Preference key reporting the `+` trigger button's bounds so the Hielo-inspired morphing menu
/// can bloom directly out of the `+` circle in screen coordinates using 100% public SwiftUI APIs.
struct ConversationAttachmentButtonAnchorKey: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

/// Preference key reporting each attachment chip remove button's interactive bounds.
struct ConversationAttachmentRemoveBoundsKey: PreferenceKey {
    static let defaultValue: [UUID: Anchor<CGRect>] = [:]

    static func reduce(value: inout [UUID: Anchor<CGRect>], nextValue: () -> [UUID: Anchor<CGRect>]) {
        value.merge(nextValue()) { current, _ in current }
    }
}

enum ConversationComposerMotion {
    static let morphExpand = Animation.spring(response: 0.36, dampingFraction: 0.84)
    static let morphCollapse = Animation.spring(response: 0.30, dampingFraction: 0.86)
    static let pillSpring = Animation.spring(response: 0.24, dampingFraction: 0.84)
}

private enum AttachmentPopoverDragBehavior {
    static let horizontalLimit: CGFloat = 36
    static let upwardLimit: CGFloat = 28
    static let downwardLimit: CGFloat = 80
    static let maxUpwardScale: CGFloat = 1.04
    static let minDownwardScale: CGFloat = 0.90
    static let dismissalTranslation: CGFloat = 60
    static let dismissalPrediction: CGFloat = 110

    static func rubberBandedOffset(for translation: CGSize) -> CGSize {
        CGSize(
            width: rubberBand(translation.width, limit: horizontalLimit),
            height: rubberBand(
                translation.height,
                limit: translation.height < 0 ? upwardLimit : downwardLimit
            )
        )
    }

    static func scale(for offset: CGSize) -> CGFloat {
        if offset.height < 0 {
            let progress = min(abs(offset.height) / upwardLimit, 1)
            return 1 + progress * (maxUpwardScale - 1)
        }
        let progress = min(offset.height / downwardLimit, 1)
        return 1 - progress * (1 - minDownwardScale)
    }

    static func shouldDismiss(translation: CGSize, predictedEndTranslation: CGSize) -> Bool {
        translation.height > dismissalTranslation || predictedEndTranslation.height > dismissalPrediction
    }

    private static func rubberBand(_ value: CGFloat, limit: CGFloat) -> CGFloat {
        let magnitude = abs(value)
        guard magnitude > 0 else { return 0 }
        let resisted = limit * (1 - 1 / (magnitude / limit + 1))
        return value < 0 ? -resisted : resisted
    }
}

struct ConversationComposer: View {
    @Binding var draft: String
    var focused: FocusState<Bool>.Binding
    let replyState: ConversationReplyState
    var isLoading: Bool = false
    var isSubmitting: Bool = false
    var isStopping: Bool = false
    var note: LocalizedStringKey = "conversation.composer.local_note"
    var showsNote: Bool = true
    var stopText: LocalizedStringKey = "conversation.reply.stop"
    var attachments: [ComposerAttachment] = []
    var isUploadingAttachment: Bool = false
    var attachmentError: String? = nil
    @Binding var isAttachmentMenuPresented: Bool
    var hidesAttachmentTrigger: Bool = false
    var onPickAttachment: (() -> Void)? = nil
    var onRemoveAttachment: ((UUID) -> Void)? = nil
    var onStopGenerating: (() -> Void)? = nil
    var voiceRecordingState: ConversationVoiceRecordingState = .idle
    var voiceRecordingDuration: TimeInterval = 0
    var voiceRecordingLevels: [CGFloat] = []
    var voiceError: String? = nil
    var onToggleVoiceRecording: (() -> Void)? = nil
    var onStopVoiceRecordingToDraft: (() -> Void)? = nil
    var onCancelVoiceRecording: (() -> Void)? = nil
    var onDismissVoiceError: (() -> Void)? = nil
    let onSend: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        draft: Binding<String>,
        focused: FocusState<Bool>.Binding,
        replyState: ConversationReplyState,
        isLoading: Bool = false,
        isSubmitting: Bool = false,
        isStopping: Bool = false,
        note: LocalizedStringKey = "conversation.composer.local_note",
        showsNote: Bool = true,
        stopText: LocalizedStringKey = "conversation.reply.stop",
        attachments: [ComposerAttachment] = [],
        isUploadingAttachment: Bool = false,
        attachmentError: String? = nil,
        isAttachmentMenuPresented: Binding<Bool> = .constant(false),
        hidesAttachmentTrigger: Bool = false,
        onPickAttachment: (() -> Void)? = nil,
        onRemoveAttachment: ((UUID) -> Void)? = nil,
        onStopGenerating: (() -> Void)? = nil,
        voiceRecordingState: ConversationVoiceRecordingState = .idle,
        voiceRecordingDuration: TimeInterval = 0,
        voiceRecordingLevels: [CGFloat] = [],
        voiceError: String? = nil,
        onToggleVoiceRecording: (() -> Void)? = nil,
        onStopVoiceRecordingToDraft: (() -> Void)? = nil,
        onCancelVoiceRecording: (() -> Void)? = nil,
        onDismissVoiceError: (() -> Void)? = nil,
        onSend: @escaping (String) -> Void
    ) {
        _draft = draft
        self.focused = focused
        self.replyState = replyState
        self.isLoading = isLoading
        self.isSubmitting = isSubmitting
        self.isStopping = isStopping
        self.note = note
        self.showsNote = showsNote
        self.stopText = stopText
        self.attachments = attachments
        self.isUploadingAttachment = isUploadingAttachment
        self.attachmentError = attachmentError
        _isAttachmentMenuPresented = isAttachmentMenuPresented
        self.hidesAttachmentTrigger = hidesAttachmentTrigger
        self.onPickAttachment = onPickAttachment
        self.onRemoveAttachment = onRemoveAttachment
        self.onStopGenerating = onStopGenerating
        self.voiceRecordingState = voiceRecordingState
        self.voiceRecordingDuration = voiceRecordingDuration
        self.voiceRecordingLevels = voiceRecordingLevels
        self.voiceError = voiceError
        self.onToggleVoiceRecording = onToggleVoiceRecording
        self.onStopVoiceRecordingToDraft = onStopVoiceRecordingToDraft
        self.onCancelVoiceRecording = onCancelVoiceRecording
        self.onDismissVoiceError = onDismissVoiceError
        self.onSend = onSend
    }

    private var isSendBlocked: Bool {
        replyState == .generating || isSubmitting || isStopping || isUploadingAttachment
    }

    private var isComposerBusy: Bool {
        replyState == .generating || isSubmitting || isStopping || isLoading
    }

    private var submission: ConversationComposerSubmission? {
        ConversationInteractionRules.submission(
            for: draft,
            isGenerating: isSendBlocked
        )
    }

    private var trailingAction: ConversationComposerTrailingAction {
        ConversationInteractionRules.trailingAction(
            for: draft,
            replyState: replyState,
            isSubmitting: isSubmitting,
            isStopping: isStopping,
            isLoading: isLoading,
            isUploadingAttachment: isUploadingAttachment
        )
    }

    private var canOpenAttachmentMenu: Bool {
        !isComposerBusy && !isUploadingAttachment
    }

    private var canAttachMore: Bool {
        canOpenAttachmentMenu && attachments.count < B3AttachmentLimits.maxAttachmentsPerMessage
    }

    var body: some View {
        VStack(spacing: 7) {
            if let voiceError {
                voiceErrorBanner(voiceError)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }

            if let attachmentError {
                attachmentErrorBanner(attachmentError)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }

            if !attachments.isEmpty || isUploadingAttachment {
                attachmentChipsRow
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }

            floatingComposerBar

            if showsNote {
                Text(note, tableName: "Conversation")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 640)
                    .padding(.horizontal, 8)
                    .accessibilityIdentifier("conversation-composer-note")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .background {
            VStack(spacing: 0) {
                LinearGradient(
                    stops: [
                        .init(color: EmberDesignTokens.chatCanvas.opacity(0), location: 0),
                        .init(color: EmberDesignTokens.chatCanvas.opacity(0.75), location: 0.6),
                        .init(color: EmberDesignTokens.chatCanvas, location: 1.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 52)

                EmberDesignTokens.chatCanvas
                    .ignoresSafeArea(edges: .bottom)
            }
        }
        .animation(reduceMotion ? nil : ConversationComposerMotion.pillSpring, value: attachments.count)
        .animation(reduceMotion ? nil : ConversationComposerMotion.pillSpring, value: isUploadingAttachment)
        .animation(reduceMotion ? nil : ConversationComposerMotion.pillSpring, value: attachmentError)
        .animation(reduceMotion ? nil : ConversationComposerMotion.pillSpring, value: showsNote)
        .sensoryFeedback(.selection, trigger: isAttachmentMenuPresented)
    }

    private var isVoiceCaptureActive: Bool {
        voiceRecordingState != .idle
    }

    private var isExpandedComposer: Bool {
        guard !isVoiceCaptureActive else { return false }
        let hasDraftText = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return focused.wrappedValue || hasDraftText
    }

    private var floatingComposerBar: some View {
        EmberGlassGroup(spacing: 10) {
            HStack(alignment: .bottom, spacing: 10) {
                if onPickAttachment != nil && !isExpandedComposer && !isVoiceCaptureActive {
                    attachmentTriggerButton
                }

                if isVoiceCaptureActive {
                    voiceRecordingPill
                } else {
                    composerInputPill
                }
            }
            .frame(maxWidth: 680)
            .animation(reduceMotion ? nil : ConversationComposerMotion.pillSpring, value: isExpandedComposer)
            .animation(reduceMotion ? nil : ConversationComposerMotion.pillSpring, value: voiceRecordingState)
        }
    }

    private var voiceRecordingPill: some View {
        HStack(spacing: 8) {
            if voiceRecordingState == .recording {
                Button {
                    onCancelVoiceRecording?()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 34, height: 34)
                        .background(Color.primary.opacity(0.06), in: Circle())
                        .frame(minWidth: EmberDesignTokens.minTapTarget, minHeight: EmberDesignTokens.minTapTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("取消录音")
                .accessibilityIdentifier("conversation-voice-cancel")

                voiceWaveformStrip
                    .frame(maxWidth: .infinity)
                    .frame(height: 24)
                    .clipped()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("正在录音，时长 \(Self.formattedRecordingDuration(voiceRecordingDuration))")
                    .accessibilityIdentifier("conversation-voice-waveform")

                HStack(spacing: 6) {
                    if let onStopVoiceRecordingToDraft {
                        Button(action: onStopVoiceRecordingToDraft) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.primary)
                                .frame(width: 34, height: 34)
                                .background(Color.primary.opacity(0.06), in: Circle())
                                .frame(minWidth: 38, minHeight: EmberDesignTokens.minTapTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("停止录音并转为文字")
                        .accessibilityIdentifier("conversation-voice-stop-to-draft")
                    }

                    Button {
                        onToggleVoiceRecording?()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(EmberDesignTokens.chatUserBubble, in: Circle())
                            .frame(minWidth: EmberDesignTokens.minTapTarget, minHeight: EmberDesignTokens.minTapTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("完成录音并发送")
                    .accessibilityIdentifier("conversation-voice-input")
                }
            } else {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)

                    Text("正在识别语音…")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)

                    Spacer(minLength: 8)

                    if let onCancelVoiceRecording {
                        Button(action: onCancelVoiceRecording) {
                            Image(systemName: "xmark")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 30, height: 30)
                                .background(Color.primary.opacity(0.06), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("取消识别")
                        .accessibilityIdentifier("conversation-voice-cancel")
                    }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 46)
                .accessibilityIdentifier("conversation-voice-transcribing")
            }
        }
        .padding(.horizontal, 4)
        .frame(minHeight: 48)
        .emberGlassRoundedSurface(cornerRadius: 24, interactive: true)
    }

    private var voiceWaveformStrip: some View {
        let levels = voiceRecordingLevels.isEmpty
            ? Array(repeating: CGFloat(0.0), count: 44)
            : voiceRecordingLevels
        return HStack(alignment: .center, spacing: 2.5) {
            ForEach(Array(levels.enumerated()), id: \.offset) { _, level in
                let isQuiet = level <= 0.05
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(isQuiet ? 0.35 : 0.62))
                    .frame(
                        width: 2.2,
                        height: isQuiet ? 2.2 : max(5, min(22, level * 22))
                    )
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: levels)
    }

    private static func formattedRecordingDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }

    private var expandedAttachmentTriggerButton: some View {
        Button {
            isAttachmentMenuPresented.toggle()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 36, height: 36)
                .anchorPreference(key: ConversationAttachmentButtonAnchorKey.self, value: .bounds) { $0 }
                .frame(minWidth: EmberDesignTokens.minTapTarget, minHeight: 38)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(hidesAttachmentTrigger ? 0 : (canOpenAttachmentMenu ? 1 : 0.45))
        .allowsHitTesting(!hidesAttachmentTrigger)
        .disabled(!canOpenAttachmentMenu)
        .accessibilityLabel(Text("conversation.composer.attach_file", tableName: "Conversation"))
        .accessibilityHint(Text("conversation.composer.attachment_menu.open_hint", tableName: "Conversation"))
        .accessibilityValue(
            canAttachMore
                ? Text(verbatim: "")
                : Text("conversation.composer.attachment_menu.file_limit_reached", tableName: "Conversation")
        )
        .accessibilityIdentifier("conversation-attach-file")
    }

    private var attachmentTriggerButton: some View {
        Button {
            isAttachmentMenuPresented.toggle()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 46, height: 46)
                .emberGlassCircleSurface(interactive: true)
                .anchorPreference(key: ConversationAttachmentButtonAnchorKey.self, value: .bounds) { $0 }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        // Hide the underlying glass source while the morphed popover owns this spot.
        .opacity(hidesAttachmentTrigger ? 0 : (canOpenAttachmentMenu ? 1 : 0.45))
        .allowsHitTesting(!hidesAttachmentTrigger)
        .disabled(!canOpenAttachmentMenu)
        .accessibilityLabel(Text("conversation.composer.attach_file", tableName: "Conversation"))
        .accessibilityHint(Text("conversation.composer.attachment_menu.open_hint", tableName: "Conversation"))
        .accessibilityValue(
            canAttachMore
                ? Text(verbatim: "")
                : Text("conversation.composer.attachment_menu.file_limit_reached", tableName: "Conversation")
        )
        .accessibilityIdentifier("conversation-attach-file")
    }

    private var composerInputPill: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .bottom, spacing: 2) {
                TextField(
                    String(localized: "conversation.composer.placeholder", table: "Conversation"),
                    text: $draft,
                    axis: .vertical
                )
                .font(.body)
                .lineLimit(1...6)
                .textFieldStyle(.plain)
                .focused(focused)
                .submitLabel(.send)
                .onSubmit(sendIfPossible)
                .padding(.leading, 16)
                .padding(.trailing, isExpandedComposer ? 16 : 0)
                .padding(.top, isExpandedComposer ? 13 : 11)
                .padding(.bottom, isExpandedComposer ? 8 : 11)
                .accessibilityLabel(Text("conversation.composer.accessibility", tableName: "Conversation"))
                .accessibilityIdentifier("conversation-composer-input")

                if !isExpandedComposer {
                    if showsCollapsedVoiceButton {
                        voiceInputButton
                            .padding(.trailing, 2)
                    } else {
                        trailingActionButton
                            .padding(.trailing, 2)
                    }
                }
            }

            if isExpandedComposer {
                HStack(alignment: .center, spacing: 4) {
                    if onPickAttachment != nil {
                        expandedAttachmentTriggerButton
                    }

                    Spacer(minLength: 8)

                    if onToggleVoiceRecording != nil {
                        voiceInputButton
                    }

                    trailingActionButton
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 5)
            }
        }
        .frame(minHeight: 46)
        .emberGlassRoundedSurface(cornerRadius: 23, interactive: true)
        .animation(reduceMotion ? nil : ConversationComposerMotion.pillSpring, value: isExpandedComposer)
        .animation(reduceMotion ? nil : ConversationComposerMotion.pillSpring, value: voiceRecordingState)
    }

    private var showsCollapsedVoiceButton: Bool {
        guard onToggleVoiceRecording != nil else { return false }
        if voiceRecordingState != .idle {
            return true
        }
        if case .send = trailingAction {
            return true
        }
        return false
    }

    @ViewBuilder
    private var trailingActionButton: some View {
        switch trailingAction {
        case .send(let isEnabled):
            Button(action: sendIfPossible) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(isEnabled ? EmberDesignTokens.chatUserBubbleForeground : Color.secondary)
                    .frame(width: 34, height: 34)
                    .background(
                        isEnabled ? EmberDesignTokens.chatUserBubble : Color.clear,
                        in: Circle()
                    )
                    .scaleEffect(isEnabled ? 1.0 : 0.94)
                    .frame(minWidth: EmberDesignTokens.minTapTarget, minHeight: EmberDesignTokens.minTapTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isEnabled)
            .animation(reduceMotion ? nil : ConversationComposerMotion.pillSpring, value: trailingAction)
            .accessibilityLabel(Text("conversation.composer.send", tableName: "Conversation"))
            .accessibilityHint(Text("conversation.composer.send_hint", tableName: "Conversation"))
            .accessibilityIdentifier("conversation-send")

        case .submitting:
            Button {} label: {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 34, height: 34)
                    .background(Color.primary.opacity(0.08), in: Circle())
                    .frame(minWidth: EmberDesignTokens.minTapTarget, minHeight: EmberDesignTokens.minTapTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(true)
            .accessibilityLabel(Text("conversation.composer.sending", tableName: "Conversation"))
            .accessibilityIdentifier("conversation-send")

        case .stop(let isEnabled):
            Button(action: stopGeneratingIfPossible) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(EmberDesignTokens.chatActionForeground)
                    .frame(width: 34, height: 34)
                    .background(
                        EmberDesignTokens.chatActionFill.opacity(isEnabled ? 1.0 : 0.45),
                        in: Circle()
                    )
                    .frame(minWidth: EmberDesignTokens.minTapTarget, minHeight: EmberDesignTokens.minTapTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isEnabled)
            .animation(reduceMotion ? nil : ConversationComposerMotion.pillSpring, value: trailingAction)
            .accessibilityLabel(Text(stopText, tableName: "Conversation"))
            .accessibilityHint(Text("conversation.composer.stop_hint", tableName: "Conversation"))
            .accessibilityIdentifier("conversation-composer-stop")
        }
    }

    private var canUseVoiceInput: Bool {
        !isComposerBusy && !isUploadingAttachment && voiceRecordingState != .transcribing
    }

    @ViewBuilder
    private var voiceInputButton: some View {
        switch voiceRecordingState {
        case .idle:
            Button {
                focused.wrappedValue = false
                onToggleVoiceRecording?()
            } label: {
                Image(systemName: "mic.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(canUseVoiceInput ? Color.primary : Color.secondary)
                    .frame(width: 34, height: 34)
                    .background(Color.primary.opacity(0.06), in: Circle())
                    .frame(minWidth: EmberDesignTokens.minTapTarget, minHeight: EmberDesignTokens.minTapTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canUseVoiceInput)
            .opacity(canUseVoiceInput ? 1 : 0.45)
            .accessibilityLabel("语音输入")
            .accessibilityHint("点击开始录音")
            .accessibilityIdentifier("conversation-voice-input")

        case .recording:
            HStack(spacing: 2) {
                if let onCancelVoiceRecording {
                    Button(action: onCancelVoiceRecording) {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .background(Color.primary.opacity(0.06), in: Circle())
                            .frame(minWidth: 34, minHeight: EmberDesignTokens.minTapTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("取消录音")
                    .accessibilityIdentifier("conversation-voice-cancel")
                }

                Button {
                    onToggleVoiceRecording?()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color(uiColor: .systemRed), in: Circle())
                        .frame(minWidth: EmberDesignTokens.minTapTarget, minHeight: EmberDesignTokens.minTapTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("停止录音并发送")
                .accessibilityIdentifier("conversation-voice-input")
            }

        case .transcribing:
            ProgressView()
                .controlSize(.small)
                .frame(width: 34, height: 34)
                .background(Color.primary.opacity(0.06), in: Circle())
                .frame(minWidth: EmberDesignTokens.minTapTarget, minHeight: EmberDesignTokens.minTapTarget)
                .accessibilityLabel("正在转写语音")
                .accessibilityIdentifier("conversation-voice-input")
        }
    }

    private func voiceErrorBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "waveform.badge.exclamationmark")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color(uiColor: .systemRed))
                .accessibilityHidden(true)

            Text(message)
                .font(.caption)
                .foregroundStyle(Color(uiColor: .systemRed))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let onDismissVoiceError {
                Button(action: onDismissVoiceError) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭提示")
            }
        }
        .frame(maxWidth: 680, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.red.opacity(0.22), lineWidth: 0.75)
        }
        .accessibilityIdentifier("conversation-voice-error")
    }

    private func attachmentErrorBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color(uiColor: .systemRed))
                .accessibilityHidden(true)

            Text(message)
                .font(.caption)
                .foregroundStyle(Color(uiColor: .systemRed))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 680, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.red.opacity(0.22), lineWidth: 0.75)
        }
        .accessibilityIdentifier("conversation-attachment-error")
    }

    private var attachmentChipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments) { attachment in
                    attachmentChip(attachment)
                }

                if isUploadingAttachment {
                    uploadingAttachmentChip
                }
            }
            .padding(.horizontal, 2)
        }
        .frame(maxWidth: 680, alignment: .leading)
    }

    private func attachmentChip(_ attachment: ComposerAttachment) -> some View {
        HStack(spacing: 7) {
            if let thumbnailData = attachment.thumbnailData,
               let uiImage = UIImage(data: thumbnailData) {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 28, height: 28)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .accessibilityHidden(true)
            } else {
                Image(systemName: symbolName(for: attachment))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(EmberDesignTokens.chatBrandInk)
                    .frame(width: 24, height: 24)
                    .background(EmberDesignTokens.chatAgentBubble, in: Circle())
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(attachment.filename)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(ByteCountFormatter.string(fromByteCount: Int64(attachment.sizeBytes), countStyle: .file))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: 148, alignment: .leading)

            if let onRemoveAttachment {
                Button {
                    onRemoveAttachment(attachment.id)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .frame(minWidth: EmberDesignTokens.minTapTarget, minHeight: EmberDesignTokens.minTapTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isComposerBusy || isUploadingAttachment)
                .anchorPreference(key: ConversationAttachmentRemoveBoundsKey.self, value: .bounds) {
                    [attachment.id: $0]
                }
                .accessibilityLabel(Text("conversation.composer.remove_attachment", tableName: "Conversation"))
                .accessibilityIdentifier("conversation-remove-attachment-\(attachment.id.uuidString.lowercased())")
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, onRemoveAttachment == nil ? 10 : 0)
        .padding(.vertical, onRemoveAttachment == nil ? 6 : 0)
        .frame(minHeight: EmberDesignTokens.minTapTarget)
        .emberGlassRoundedSurface(cornerRadius: 16, interactive: false, tintOpacity: 0.42, elevated: false)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation-attachment-chip-\(attachment.filename)")
    }

    private var uploadingAttachmentChip: some View {
        HStack(spacing: 7) {
            ProgressView()
                .controlSize(.small)
            Text("conversation.composer.uploading_attachment", tableName: "Conversation")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .emberGlassRoundedSurface(cornerRadius: 16, interactive: false, tintOpacity: 0.42, elevated: false)
        .accessibilityIdentifier("conversation-attachment-uploading")
    }

    private func symbolName(for attachment: ComposerAttachment) -> String {
        let mime = attachment.mediaType.lowercased()
        if mime.hasPrefix("image/") {
            return "photo"
        }
        if mime == "application/pdf" {
            return "doc.richtext.fill"
        }
        let ext = URL(fileURLWithPath: attachment.filename).pathExtension.lowercased()
        switch ext {
        case "pdf":
            return "doc.richtext.fill"
        case "csv", "tsv", "xlsx", "xls":
            return "tablecells"
        case "md", "markdown":
            return "doc.richtext"
        case "zip":
            return "doc.zipper"
        default:
            return "doc.text"
        }
    }

    private func sendIfPossible() {
        guard let submission else { return }
        if isAttachmentMenuPresented {
            isAttachmentMenuPresented = false
        }
        draft = submission.draftAfterSubmission
        focused.wrappedValue = submission.composerShouldFocusAfterSubmission
        onSend(submission.message)
    }

    private func stopGeneratingIfPossible() {
        guard case .stop(isEnabled: true) = trailingAction else { return }
        if isAttachmentMenuPresented {
            isAttachmentMenuPresented = false
        }
        onStopGenerating?()
    }
}

/// Morphs the `+` Liquid Glass circle directly into a sleek Hielo-style floating menu card
/// and back again on tap outside, action selection, or swipe-down drag.
struct ConversationAttachmentPopoverOverlay: View {
    @Binding var isPresented: Bool
    @Binding var isOverlayVisible: Bool

    let sourceRect: CGRect
    let containerSize: CGSize
    let canAttachFile: Bool
    let attachedCount: Int
    let onTakePhoto: (() -> Void)?
    let onChoosePhoto: (() -> Void)?
    let onChooseFile: () -> Void
    let onSelectStarterPrompt: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var measuredMenuSize: CGSize = .zero
    @State private var expansionProgress: CGFloat = 0
    @State private var dragOffset: CGSize = .zero
    @State private var isDismissing = false

    private var menuWidth: CGFloat {
        ConversationAttachmentPopoverLayout.menuWidth(for: containerSize.width)
    }

    private var destinationRect: CGRect {
        ConversationAttachmentPopoverLayout.destinationRect(
            sourceRect: sourceRect,
            measuredMenuSize: measuredMenuSize,
            containerSize: containerSize
        )
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if isOverlayVisible {
                Color.black.opacity(0.03 * Double(expansionProgress))
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture(perform: dismissPopover)
                    .accessibilityAction(.escape, dismissPopover)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel(Text("conversation.composer.attachment_menu.close", tableName: "Conversation"))
                    .accessibilityIdentifier("conversation-attachment-menu-dismiss")

                HieloMorphingCard(
                    progress: expansionProgress,
                    sourceRect: sourceRect,
                    destinationRect: destinationRect,
                    dragOffset: dragOffset,
                    dragScale: AttachmentPopoverDragBehavior.scale(for: dragOffset)
                ) {
                    ScrollView(.vertical, showsIndicators: false) {
                        ConversationComposerAttachmentMenu(
                            canAttachFile: canAttachFile,
                            attachedCount: attachedCount,
                            onTakePhoto: onTakePhoto.map { handler in
                                {
                                    dismissPopover()
                                    handler()
                                }
                            },
                            onChoosePhoto: onChoosePhoto.map { handler in
                                {
                                    dismissPopover()
                                    handler()
                                }
                            },
                            onChooseFile: {
                                dismissPopover()
                                onChooseFile()
                            },
                            onSelectStarterPrompt: { starter in
                                dismissPopover()
                                onSelectStarterPrompt(starter)
                            }
                        )
                        .frame(width: menuWidth)
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGSize.self) { proxy in
                            proxy.size
                        } action: { newSize in
                            guard !isDismissing,
                                  newSize.width > 0,
                                  newSize.height > 0,
                                  newSize.width.isFinite,
                                  newSize.height.isFinite,
                                  newSize != measuredMenuSize else { return }
                            measuredMenuSize = newSize
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
                .opacity(measuredMenuSize == .zero ? 0 : 1)
                .gesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { value in
                            guard expansionProgress >= 0.95, !isDismissing else { return }
                            dragOffset = AttachmentPopoverDragBehavior.rubberBandedOffset(for: value.translation)
                        }
                        .onEnded { value in
                            guard expansionProgress >= 0.95, !isDismissing else { return }
                            if AttachmentPopoverDragBehavior.shouldDismiss(
                                translation: value.translation,
                                predictedEndTranslation: value.predictedEndTranslation
                            ) {
                                dismissPopover()
                            } else if reduceMotion {
                                dragOffset = .zero
                            } else {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                                    dragOffset = .zero
                                }
                            }
                        }
                )
            }
        }
        .frame(width: containerSize.width, height: containerSize.height, alignment: .topLeading)
        .onChange(of: isPresented, initial: true) { _, presented in
            if presented {
                presentPopover()
            } else if isOverlayVisible && !isDismissing {
                collapsePopover()
            }
        }
        .onChange(of: measuredMenuSize) { _, size in
            guard isPresented, isOverlayVisible, size != .zero, expansionProgress == 0 else { return }
            animateExpansion()
        }
    }

    private func presentPopover() {
        isDismissing = false
        dragOffset = .zero
        expansionProgress = 0
        isOverlayVisible = true
        if measuredMenuSize != .zero {
            animateExpansion()
        }
    }

    private func animateExpansion() {
        if reduceMotion {
            expansionProgress = 1
        } else {
            withAnimation(ConversationComposerMotion.morphExpand) {
                expansionProgress = 1
            }
        }
    }

    private func dismissPopover() {
        if isPresented {
            isPresented = false
        }
        collapsePopover()
    }

    private func collapsePopover() {
        guard isOverlayVisible, !isDismissing else { return }
        isDismissing = true
        if reduceMotion {
            dragOffset = .zero
            expansionProgress = 0
            isOverlayVisible = false
            isDismissing = false
        } else {
            withAnimation(ConversationComposerMotion.morphCollapse) {
                dragOffset = .zero
                expansionProgress = 0
            } completion: {
                isOverlayVisible = false
                isDismissing = false
            }
        }
    }
}

private struct HieloMorphingCard<MenuContent: View>: View {
    let progress: CGFloat
    let sourceRect: CGRect
    let destinationRect: CGRect
    let dragOffset: CGSize
    let dragScale: CGFloat
    @ViewBuilder let menuContent: () -> MenuContent

    private var clampedProgress: CGFloat {
        min(max(progress, 0), 1)
    }

    private var currentRect: CGRect {
        CGRect(
            x: lerp(sourceRect.minX, destinationRect.minX),
            y: lerp(sourceRect.minY, destinationRect.minY),
            width: lerp(sourceRect.width, destinationRect.width),
            height: lerp(sourceRect.height, destinationRect.height)
        )
    }

    private var currentCornerRadius: CGFloat {
        let sourceRadius = min(sourceRect.width, sourceRect.height) / 2
        return lerp(sourceRadius, 30)
    }

    private var sourceOpacity: Double {
        max(0, 1 - Double(clampedProgress) * 4.5)
    }

    private var sourceBlur: CGFloat {
        14 * min(1, clampedProgress * 3)
    }

    private var contentOpacity: Double {
        max(0, (Double(clampedProgress) - 0.14) / 0.86)
    }

    private var contentScale: CGFloat {
        lerp(0.86, 1.0)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: currentCornerRadius, style: .continuous)
        let rect = currentRect

        ZStack {
            // Fading/blurring `+` source icon as the circle blooms into the menu.
            Image(systemName: "plus")
                .font(.title3.weight(.medium))
                .foregroundStyle(.primary)
                .frame(width: sourceRect.width, height: sourceRect.height)
                .scaleEffect(1 + 0.35 * clampedProgress)
                .blur(radius: sourceBlur)
                .opacity(sourceOpacity)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            menuContent()
                .frame(width: destinationRect.width, height: destinationRect.height)
                .scaleEffect(contentScale, anchor: .bottomLeading)
                .opacity(contentOpacity)
                .allowsHitTesting(clampedProgress > 0.5)
        }
        .frame(width: rect.width, height: rect.height)
        .clipShape(shape)
        .emberGlassRoundedSurface(cornerRadius: currentCornerRadius, interactive: true, tintOpacity: 0, elevated: true)
        .scaleEffect(dragScale, anchor: .center)
        .offset(x: rect.minX + dragOffset.width, y: rect.minY + dragOffset.height)
    }

    private func lerp(_ start: CGFloat, _ end: CGFloat) -> CGFloat {
        start + (end - start) * clampedProgress
    }
}

/// Clean Hielo-style glass menu rows containing Ember's photo, file-upload & starter-prompt actions.
struct ConversationComposerAttachmentMenu: View {
    let canAttachFile: Bool
    let attachedCount: Int
    var onTakePhoto: (() -> Void)? = nil
    var onChoosePhoto: (() -> Void)? = nil
    let onChooseFile: () -> Void
    let onSelectStarterPrompt: (String) -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let onTakePhoto {
                menuRow(
                    icon: "camera.fill",
                    badgeColor: Color(uiColor: .systemBlue),
                    title: "conversation.composer.attachment_menu.camera_title",
                    trailingBadge: nil,
                    isEnabled: canAttachFile,
                    accessibilityID: "conversation-attachment-menu-camera",
                    action: onTakePhoto
                )
            }

            if let onChoosePhoto {
                menuRow(
                    icon: "photo.on.rectangle.angled",
                    badgeColor: Color(uiColor: .systemGreen),
                    title: "conversation.composer.attachment_menu.photo_title",
                    trailingBadge: nil,
                    isEnabled: canAttachFile,
                    accessibilityID: "conversation-attachment-menu-photo",
                    action: onChoosePhoto
                )
            }

            menuRow(
                icon: "doc.badge.plus",
                badgeColor: .accentColor,
                title: "conversation.composer.attachment_menu.file_title",
                trailingBadge: attachedCount > 0
                    ? "\(attachedCount)/\(B3AttachmentLimits.maxAttachmentsPerMessage)"
                    : String(localized: "conversation.composer.attachment_menu.file_badge", table: "Conversation"),
                isEnabled: canAttachFile,
                accessibilityID: "conversation-attachment-menu-file",
                action: onChooseFile
            )

            Divider()
                .padding(.horizontal, 14)
                .padding(.vertical, 3)

            menuRow(
                icon: "checklist",
                badgeColor: Color(uiColor: .systemIndigo),
                title: "conversation.composer.attachment_menu.notes_title",
                trailingBadge: nil,
                isEnabled: true,
                accessibilityID: "conversation-attachment-menu-notes"
            ) {
                onSelectStarterPrompt(
                    String(localized: "conversation.composer.attachment_menu.notes_prompt", table: "Conversation")
                )
            }

            menuRow(
                icon: "tablecells",
                badgeColor: Color(uiColor: .systemTeal),
                title: "conversation.composer.attachment_menu.data_title",
                trailingBadge: nil,
                isEnabled: true,
                accessibilityID: "conversation-attachment-menu-data"
            ) {
                onSelectStarterPrompt(
                    String(localized: "conversation.composer.attachment_menu.data_prompt", table: "Conversation")
                )
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation-attachment-menu")
    }

    private func menuRow(
        icon: String,
        badgeColor: Color,
        title: LocalizedStringKey,
        trailingBadge: String?,
        isEnabled: Bool,
        accessibilityID: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(badgeColor.gradient, in: Circle())
                    .accessibilityHidden(true)

                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(title, tableName: "Conversation")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)

                        if let trailingBadge {
                            Text(trailingBadge)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.primary.opacity(0.07), in: Capsule())
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(title, tableName: "Conversation")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let trailingBadge {
                        Text(trailingBadge)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.07), in: Capsule())
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(ComposerMenuRowButtonStyle())
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.42)
        .accessibilityIdentifier(accessibilityID)
    }
}

private struct ComposerMenuRowButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                configuration.isPressed ? Color.primary.opacity(0.08) : Color.clear,
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

private struct EmberGlassGroup<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

private extension View {
    @ViewBuilder
    func emberGlassCircleSurface(interactive: Bool = true) -> some View {
        if #available(iOS 26.0, *) {
            let glass = interactive ? Glass.regular.interactive() : Glass.regular
            self
                .glassEffect(glass, in: Circle())
                .shadow(color: Color.black.opacity(0.08), radius: 8, x: 0, y: 3)
        } else {
            self
                .background(.ultraThinMaterial, in: Circle())
                .background(EmberDesignTokens.cardBackground.opacity(0.48), in: Circle())
                .overlay {
                    Circle().strokeBorder(Color.primary.opacity(0.11), lineWidth: 0.75)
                }
                .shadow(color: Color.black.opacity(0.09), radius: 8, x: 0, y: 3)
        }
    }

    @ViewBuilder
    func emberGlassRoundedSurface(
        cornerRadius: CGFloat,
        interactive: Bool = false,
        tintOpacity: Double = 0,
        elevated: Bool = false
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            let baseGlass = tintOpacity > 0
                ? Glass.regular.tint(EmberDesignTokens.cardBackground.opacity(tintOpacity))
                : Glass.regular
            let glass = interactive ? baseGlass.interactive() : baseGlass
            self
                .glassEffect(glass, in: shape)
                .shadow(
                    color: Color.black.opacity(elevated ? 0.14 : 0.06),
                    radius: elevated ? 22 : 10,
                    x: 0,
                    y: elevated ? 8 : 3
                )
        } else {
            self
                .background(.ultraThinMaterial, in: shape)
                .background(
                    EmberDesignTokens.cardBackground.opacity(elevated ? 0.78 : 0.56),
                    in: shape
                )
                .overlay {
                    shape.strokeBorder(Color.primary.opacity(elevated ? 0.14 : 0.10), lineWidth: 0.75)
                }
                .shadow(
                    color: Color.black.opacity(elevated ? 0.16 : 0.08),
                    radius: elevated ? 18 : 10,
                    x: 0,
                    y: elevated ? 8 : 3
                )
        }
    }
}
