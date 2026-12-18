import SwiftUI

struct TaskInboxView: View {
    private struct DeviceExecutorWiring {
        let monitor: CloudDeviceAdapterMonitor?
        let isEnabled: Bool
        let errorMessage: String?
        let onSetEnabled: (Bool) -> Void
    }

    private enum Mode {
        case legacyDemo(TaskJourneySession, () -> Void)
        case sessionTasks(SessionTaskStore, ProactiveScheduleStore?, DeviceExecutorWiring, (() -> Void)?, (() -> Void)?, (UUID) -> Void)
    }

    private let mode: Mode

    init(session: TaskJourneySession, onSelectTask: @escaping () -> Void) {
        self.mode = .legacyDemo(session, onSelectTask)
    }

    init(
        store: SessionTaskStore,
        scheduleStore: ProactiveScheduleStore? = nil,
        deviceMonitor: CloudDeviceAdapterMonitor? = nil,
        isDeviceExecutorEnabled: Bool = false,
        deviceExecutorError: String? = nil,
        onSetDeviceExecutorEnabled: @escaping (Bool) -> Void = { _ in },
        onOpenChat: (() -> Void)? = nil,
        onOpenNavigationDirectory: (() -> Void)? = nil,
        onOpenTask: @escaping (UUID) -> Void
    ) {
        self.mode = .sessionTasks(
            store,
            scheduleStore,
            DeviceExecutorWiring(
                monitor: deviceMonitor,
                isEnabled: isDeviceExecutorEnabled,
                errorMessage: deviceExecutorError,
                onSetEnabled: onSetDeviceExecutorEnabled
            ),
            onOpenChat,
            onOpenNavigationDirectory,
            onOpenTask
        )
    }

    var body: some View {
        switch mode {
        case .legacyDemo(let session, let onSelectTask):
            LegacyDemoTaskInboxView(session: session, onSelectTask: onSelectTask)
        case .sessionTasks(let store, let scheduleStore, let deviceWiring, let onOpenChat, let onOpenNavigationDirectory, let onOpenTask):
            SessionTaskInboxContent(
                store: store,
                scheduleStore: scheduleStore,
                deviceMonitor: deviceWiring.monitor,
                isDeviceExecutorEnabled: deviceWiring.isEnabled,
                deviceExecutorError: deviceWiring.errorMessage,
                onSetDeviceExecutorEnabled: deviceWiring.onSetEnabled,
                onOpenChat: onOpenChat,
                onOpenNavigationDirectory: onOpenNavigationDirectory,
                onOpenTask: onOpenTask
            )
        }
    }
}

private struct SessionTaskInboxContent: View {
    @Bindable var store: SessionTaskStore
    let scheduleStore: ProactiveScheduleStore?
    let deviceMonitor: CloudDeviceAdapterMonitor?
    let isDeviceExecutorEnabled: Bool
    let deviceExecutorError: String?
    let onSetDeviceExecutorEnabled: (Bool) -> Void
    let onOpenChat: (() -> Void)?
    let onOpenNavigationDirectory: (() -> Void)?
    let onOpenTask: (UUID) -> Void
    @State private var isShowingSchedulesSheet = false
    @State private var isShowingPythonComposer = false
    @State private var isShowingDeviceExecutorSheet = false
    @State private var isCompanionSettingsPresented = false
    @State private var companionStore = EmberCompanionStore.shared

    private var needsIntervention: [SessionTaskDTO] {
        store.tasks(in: .needsIntervention)
    }

    private var inProgress: [SessionTaskDTO] {
        store.tasks(in: .inProgress)
    }

    private var completed: [SessionTaskDTO] {
        store.tasks(in: .completed)
    }

    var body: some View {
        ZStack(alignment: .top) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: EmberDesignTokens.standardSpacing) {
                    if store.isMockOnly {
                        MockOnlyBanner()
                    }

                if store.isLoadingList && store.orderedTasks.isEmpty {
                    LoadingPlaceholder(title: "placeholder.loading")
                        .accessibilityIdentifier("tasks-loading")
                } else if let error = store.listErrorMessage, store.orderedTasks.isEmpty {
                    ErrorPlaceholder(
                        title: LocalizedStringKey("tasks.error.title"),
                        message: LocalizedStringKey(error),
                        retryTitle: LocalizedStringKey("placeholder.retry")
                    ) {
                        Task { await store.refreshAll() }
                    }
                    .accessibilityIdentifier("tasks-error-state")
                } else {
                    if let error = store.listErrorMessage {
                        InlineNotice(
                            title: LocalizedStringKey("tasks.error.title"),
                            message: LocalizedStringKey(error),
                            tone: .warning
                        )
                    } else if store.listEndpointUnavailable {
                        InlineNotice(
                            title: LocalizedStringKey("tasks.endpoint_unavailable.title"),
                            message: LocalizedStringKey("tasks.endpoint_unavailable.message"),
                            tone: .neutral
                        )
                        .accessibilityIdentifier("tasks-endpoint-unavailable")
                    }

                    if store.orderedTasks.isEmpty && !store.isLoadingList {
                        EmptyPlaceholder(
                            title: LocalizedStringKey("tasks.empty.title"),
                            message: LocalizedStringKey("tasks.empty.message"),
                            systemImage: "checklist"
                        )
                        .accessibilityIdentifier("tasks-empty-state")
                    } else {
                        if !needsIntervention.isEmpty {
                            taskSection(
                                title: SessionTaskStatusGroup.needsIntervention.localizedSectionTitle,
                                tasks: needsIntervention,
                                sectionIdentifier: "tasks-section-needs-intervention"
                            )
                        }
                        if !inProgress.isEmpty {
                            taskSection(
                                title: SessionTaskStatusGroup.inProgress.localizedSectionTitle,
                                tasks: inProgress,
                                sectionIdentifier: "tasks-section-in-progress"
                            )
                        }
                        if !completed.isEmpty {
                            taskSection(
                                title: SessionTaskStatusGroup.completed.localizedSectionTitle,
                                tasks: completed,
                                sectionIdentifier: "tasks-section-completed"
                            )
                        }

                        if let loadMoreError = store.loadMoreErrorMessage {
                            InlineNotice(
                                title: LocalizedStringKey("tasks.error.title"),
                                message: LocalizedStringKey(loadMoreError),
                                tone: .warning
                            )
                        }

                        if store.hasMoreTasks {
                            if let cursor = store.nextTasksCursor, !cursor.isEmpty {
                                VStack(spacing: 8) {
                                    Button {
                                        Task { await store.loadMoreTasks() }
                                    } label: {
                                        HStack(spacing: 8) {
                                            if store.isLoadingMoreTasks {
                                                ProgressView()
                                            }
                                            Text("tasks.action.load_more", tableName: "Conversation")
                                                .font(.subheadline.weight(.semibold))
                                        }
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 10)
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(.primary)
                                    .disabled(store.isLoadingMoreTasks || store.isLoadingList)
                                    .accessibilityIdentifier("tasks-load-more-button")

                                    Text("tasks.pagination.more_available", tableName: "Conversation")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                }
                                .padding(.top, 4)
                            } else {
                                InlineNotice(
                                    title: LocalizedStringKey(
                                        String(localized: "tasks.pagination.partial_title", table: "Conversation")
                                    ),
                                    message: LocalizedStringKey(
                                        String(localized: "tasks.pagination.partial_message", table: "Conversation")
                                    ),
                                    tone: .neutral
                                )
                                .accessibilityIdentifier("tasks-partial-notice")
                            }
                        }
                    }
                }
            }
                .padding(.horizontal, EmberDesignTokens.standardSpacing)
                .padding(.top, 94)
                .padding(.bottom, EmberDesignTokens.generousSpacing)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .refreshable {
                await store.refreshAll()
            }

            tasksFloatingHeader
        }
        .background(EmberDesignTokens.surfaceCanvas.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tasks-inbox-screen")
        .fullScreenCover(isPresented: $isCompanionSettingsPresented) {
            EmberCompanionSettingsSheet(
                store: companionStore,
                fallbackName: "Kairo"
            )
        }
        .sheet(isPresented: $isShowingSchedulesSheet) {
            if let scheduleStore {
                ProactiveSchedulesSheetView(
                    store: scheduleStore,
                    onOpenChat: onOpenChat.map { openChat in
                        {
                            isShowingSchedulesSheet = false
                            openChat()
                        }
                    }
                )
            }
        }
        .sheet(isPresented: $isShowingPythonComposer) {
            PythonTaskComposerSheet(store: store) { submittedTaskID in
                onOpenTask(submittedTaskID)
            }
        }
        .sheet(isPresented: $isShowingDeviceExecutorSheet) {
            if let deviceMonitor {
                DeviceExecutorStatusSheet(
                    monitor: deviceMonitor,
                    isEnabled: isDeviceExecutorEnabled,
                    errorMessage: deviceExecutorError,
                    onSetEnabled: onSetDeviceExecutorEnabled
                )
            }
        }
    }

    private var tasksFloatingHeader: some View {
        ZStack(alignment: .top) {
            HStack(alignment: .top) {
                if let onOpenChat {
                    Button(action: onOpenChat) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 44, height: 44)
                            .emberDotGlassCircle(interactive: true)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("tab.chat", tableName: "Conversation"))
                    .accessibilityIdentifier("tasks-back-to-chat")
                } else {
                    Color.clear.frame(width: 44, height: 44)
                }

                Spacer()

                Menu {
                    if let scheduleStore, scheduleStore.hasRepository {
                        Button {
                            isShowingSchedulesSheet = true
                        } label: {
                            Label {
                                Text("schedules.nav_title", tableName: "Conversation")
                            } icon: {
                                Image(systemName: "calendar.badge.clock")
                            }
                        }
                        .accessibilityIdentifier("tasks-open-schedules")
                    }

                    if let deviceMonitor {
                        Button {
                            isShowingDeviceExecutorSheet = true
                        } label: {
                            Label {
                                Text("device.executor.nav_title", tableName: "Conversation")
                            } icon: {
                                Image(systemName: deviceMonitor.isRunning ? "iphone.radiowaves.left.and.right" : "iphone")
                            }
                        }
                        .accessibilityIdentifier("tasks-open-device-executor")
                    }

                    if store.hasRepository && store.supportsPythonTaskSubmission && !store.listEndpointUnavailable {
                        Button {
                            isShowingPythonComposer = true
                        } label: {
                            Label {
                                Text("tasks.python.nav_title", tableName: "Conversation")
                            } icon: {
                                Image(systemName: "plus")
                            }
                        }
                        .accessibilityIdentifier("tasks-new-python-task")
                    }

                    Divider()

                    Button {
                        Task { await store.refreshAll() }
                    } label: {
                        Label {
                            Text("tasks.action.refresh", tableName: "Conversation")
                        } icon: {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(store.isLoadingList)
                    .accessibilityIdentifier("tasks-refresh-button")

                    if let onOpenNavigationDirectory {
                        Divider()

                        Button(action: onOpenNavigationDirectory) {
                            Label {
                                Text(String(localized: "sidebar.open", table: "Conversation"))
                            } icon: {
                                Image(systemName: "sidebar.leading")
                            }
                        }
                        .accessibilityIdentifier("tasks-open-sidebar")
                    }
                } label: {
                    Group {
                        if store.isLoadingList {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(.primary)
                        }
                    }
                    .frame(width: 44, height: 44)
                    .emberDotGlassCircle(interactive: true)
                    .contentShape(Circle())
                }
                .accessibilityLabel(Text("conversation.header.menu.label", tableName: "Conversation"))
                .accessibilityIdentifier("tasks-navigation-menu")
            }
            .padding(.top, 4)

            // Centered floating mascot + nameplate matching Dot.
            Button {
                isCompanionSettingsPresented = true
            } label: {
                VStack(spacing: -8) {
                    EmberCompanionAvatarView(
                        character: companionStore.character,
                        colorTone: companionStore.colorTone,
                        size: 48
                    )
                    .zIndex(1)

                    Text(companionStore.displayName(fallback: "Kairo"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .emberDotGlassCapsule(interactive: true)
                }
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text("tab.tasks", tableName: "Conversation"))
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 4)
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
        .background(alignment: .top) {
            EmberDotTopProgressiveFade(height: 86)
        }
    }

    private func taskSection(
        title: String,
        tasks: [SessionTaskDTO],
        sectionIdentifier: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(tasks.count, format: .number)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 2)
            .padding(.bottom, 4)

            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(tasks.enumerated()), id: \.element.id) { index, task in
                    SessionTaskInboxRow(
                        task: task,
                        resultSummary: store.resultsByTaskID[task.taskID]?.result?.summaryText,
                        hasResult: store.resultsByTaskID[task.taskID]?.resultState == .available
                            || task.resultState == .available,
                        isMockOnly: store.isMock(task, result: store.resultsByTaskID[task.taskID]),
                        onTap: { onOpenTask(task.taskID) }
                    )

                    if index < tasks.count - 1 {
                        Divider()
                            .overlay(EmberDesignTokens.surfaceHairline)
                            .padding(.vertical, 2)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(sectionIdentifier)
    }
}

private struct SessionTaskInboxRow: View {
    let task: SessionTaskDTO
    let resultSummary: String?
    let hasResult: Bool
    let isMockOnly: Bool
    let onTap: () -> Void

    private var glyph: (symbol: String, tint: Color) {
        EmberDotTaskGlyphBadge.descriptor(for: task.displayTitle, status: task.status)
    }

    private var summaryLine: String {
        if let resultSummary, !resultSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return resultSummary
        }
        if task.cancelRequested && !task.status.isTerminal {
            return String(localized: "card.cancel_pending", table: "ConversationCards")
        }
        if let updatedAt = ConversationCardFormatting.date(from: task.updatedAt) {
            let formatted = updatedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute())
            return "\(task.kind.localizedDisplayTitle) · \(formatted)"
        }
        return task.kind.localizedDisplayTitle
    }

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .center, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(task.displayTitle)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)

                        if isMockOnly {
                            ConversationMockTag()
                        }
                    }

                    summaryText
                        .font(.subheadline)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                EmberDotTaskGlyphBadge(symbolName: glyph.symbol, tint: glyph.tint, size: 46)
            }
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("tasks-row-\(task.taskID.uuidString.lowercased())")
    }

    private var statusDotColor: Color {
        switch task.status {
        case .waitingApproval:
            return EmberDesignTokens.dotNeedsAttentionAccent
        case .queued, .running:
            return EmberDesignTokens.chatUserBubble
        case .completed:
            return Color(uiColor: .systemGreen)
        case .failed, .retryableFailed:
            return Color(uiColor: .systemRed)
        case .cancelled:
            return Color.secondary.opacity(0.5)
        }
    }

    @ViewBuilder
    private var summaryText: some View {
        if task.status == .waitingApproval {
            Text("\(Text("Needs attention · ").foregroundStyle(EmberDesignTokens.dotNeedsAttentionAccent).fontWeight(.medium))\(Text(summaryLine).foregroundStyle(.secondary))")
        } else if hasResult {
            Text("\(Text(String(localized: "tasks.row.result_ready", table: "Conversation") + " · ").foregroundStyle(Color(uiColor: .systemGreen)).fontWeight(.medium))\(Text(summaryLine).foregroundStyle(.secondary))")
        } else {
            Text(summaryLine)
                .foregroundStyle(.secondary)
        }
    }
}

private struct LegacyDemoTaskInboxView: View {
    @Bindable var session: TaskJourneySession
    let onSelectTask: () -> Void

    private var sessionRecords: [TaskJourneyRecord] {
        session.records.filter { $0.origin == .createdInThisSession }
    }

    private var fixtureRecords: [TaskJourneyRecord] {
        session.records.filter {
            if case .fixture = $0.origin { return true }
            return false
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header

                if let startupError = session.startupError {
                    contentNotice(title: "演示未就绪", message: startupError, symbol: "exclamationmark.triangle")
                } else {
                    inboxState
                }

                fixtureSection
                demoStateControls
            }
            .padding(20)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("我的承诺")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("显示空历史", systemImage: "tray") { session.showInboxMode(.noHistory) }
                    Button("显示需要登录状态", systemImage: "person.crop.circle.badge.exclamationmark") {
                        session.showInboxMode(.unauthorized)
                    }
                    Button("显示任务不可见状态", systemImage: "questionmark.folder") {
                        session.showInboxMode(.notFound)
                    }
                    Button("显示离线状态", systemImage: "wifi.slash") { session.showInboxMode(.offline) }
                    Button("返回演示列表", systemImage: "arrow.uturn.backward") {
                        session.showInboxMode(.localSession)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .accessibilityLabel("更多演示状态")
                }
                .accessibilityIdentifier("inbox-demo-states-menu")
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("本次演示会话")
                .font(.title2.weight(.semibold))
            Text("任务只保存在本机内存中，不会同步到云端或其他设备。下方是互不关联的固定演示样例。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var inboxState: some View {
        switch session.inboxMode {
        case .localSession:
            if sessionRecords.isEmpty {
                contentNotice(
                    title: "本次会话还没有新任务",
                    message: "可以从“新任务”提交笔记，或查看下方独立的演示样例。",
                    symbol: "tray"
                )
                .accessibilityIdentifier("inbox-empty-state")
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text("本机会话任务")
                        .font(.headline)
                    ForEach(sessionRecords) { record in
                        taskRow(record, sourceLabel: "本机模拟 · 本次会话")
                    }
                }
            }
        case .noHistory:
            contentNotice(
                title: "没有可恢复的历史任务",
                message: "本机演示没有云端历史记录或持久化记录。返回后可查看固定样例。",
                symbol: "tray"
            )
            .accessibilityIdentifier("inbox-empty-state")
        case .unauthorized:
            contentNotice(
                title: "此状态需要登录",
                message: "这里只展示提示样式，没有发出登录或认证请求。",
                symbol: "person.crop.circle.badge.exclamationmark"
            )
            .accessibilityIdentifier("inbox-401-state")
        case .notFound:
            contentNotice(
                title: "任务不可见或不存在",
                message: "没有权限查看或无此任务时，只会说明不可见，不提供可猜测的信息。",
                symbol: "questionmark.folder"
            )
            .accessibilityIdentifier("inbox-404-state")
        case .offline:
            contentNotice(
                title: "网络不可用",
                message: "演示的离线提示，没有发起真实网络请求。当前只能查看内存里的固定样例。",
                symbol: "wifi.slash"
            )
            .accessibilityIdentifier("inbox-offline-state")
        }
    }

    private var fixtureSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("固定演示样例")
                .font(.headline)
            ForEach(fixtureRecords) { record in
                taskRow(record, sourceLabel: "固定样例 · 不代表真实处理结果")
            }
        }
    }

    private var demoStateControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("其他状态示例")
                .font(.headline)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { stateButtons }
                VStack(alignment: .leading, spacing: 8) { stateButtons }
            }
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }

    @ViewBuilder
    private var stateButtons: some View {
        Button("空历史") { session.showInboxMode(.noHistory) }
            .buttonStyle(.bordered)
        Button("需要登录") { session.showInboxMode(.unauthorized) }
            .buttonStyle(.bordered)
        Button("任务不可见") { session.showInboxMode(.notFound) }
            .buttonStyle(.bordered)
        Button("离线") { session.showInboxMode(.offline) }
            .buttonStyle(.bordered)
    }

    private func taskRow(_ record: TaskJourneyRecord, sourceLabel: String) -> some View {
        Button {
            session.select(taskID: record.id)
            onSelectTask()
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: symbol(for: record.task.status))
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(color(for: record.task.status))
                    .frame(width: 30, height: 32)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 5) {
                    Text(record.title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                    Text(TaskJourneySession.statusTitle(record.task.status))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(sourceLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 5)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 15))
            .contentShape(RoundedRectangle(cornerRadius: 15))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("inbox-task-\(record.id.uuidString)")
        .accessibilityHint("查看任务详情")
    }

    private func contentNotice(title: String, message: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: symbol)
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if session.inboxMode != .localSession {
                Button("返回演示列表") { session.showInboxMode(.localSession) }
                    .font(.subheadline.weight(.semibold))
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }

    private func symbol(for status: TaskStatus) -> String {
        switch status {
        case .queued: "tray.and.arrow.down"
        case .running: "arrow.trianglehead.2.clockwise.rotate.90"
        case .waitingApproval: "hand.raised"
        case .retryableFailed: "clock.badge.exclamationmark"
        case .completed: "checkmark.circle"
        case .failed: "xmark.circle"
        case .cancelled: "stop.circle"
        }
    }

    private func color(for status: TaskStatus) -> Color {
        switch status {
        case .queued, .running: .blue
        case .waitingApproval: .orange
        case .retryableFailed: .orange
        case .completed: .green
        case .failed, .cancelled: .secondary
        }
    }
}
