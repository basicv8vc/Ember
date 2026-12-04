import SwiftUI

enum EmberDesignTokens {
    static let cardCornerRadius: CGFloat = 20
    static let noticeCornerRadius: CGFloat = 16
    static let compactSpacing: CGFloat = 8
    static let standardSpacing: CGFloat = 16
    static let generousSpacing: CGFloat = 24

    static let groupedBackground = Color(uiColor: .systemGroupedBackground)
    static let cardBackground = Color(uiColor: .secondarySystemGroupedBackground)
    static let separator = Color.primary.opacity(0.1)

    static let minTapTarget: CGFloat = 44

    // Dot 1:1 visual tokens: pure black OLED dark canvas, crisp white light canvas,
    // borderless soft-gray agent bubbles, and vibrant iOS-blue user bubbles.
    static let surfaceCanvas = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? .black : .white
    })

    static let surfacePaper = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.094, green: 0.094, blue: 0.102, alpha: 1)
            : .white
    })

    static let surfaceSubtle = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.138, green: 0.138, blue: 0.146, alpha: 1)
            : UIColor(red: 0.945, green: 0.949, blue: 0.957, alpha: 1)
    })

    static let surfaceHairline = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.25, green: 0.25, blue: 0.27, alpha: 1.0)
            : UIColor(red: 0.86, green: 0.86, blue: 0.88, alpha: 1.0)
    })

    static let primaryActionFill = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.96, green: 0.96, blue: 0.96, alpha: 1)
            : UIColor(red: 0.09, green: 0.09, blue: 0.09, alpha: 1)
    })

    static let primaryActionForeground = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? .black : .white
    })

    static let chatCanvas = surfaceCanvas
    static let chatPaper = surfacePaper
    static let chatAgentBubble = surfaceSubtle

    static let chatUserBubble = Color(uiColor: UIColor(red: 0.0, green: 0.44, blue: 0.92, alpha: 1.0))
    static let chatUserBubbleForeground = Color.white

    static let dotNeedsAttentionAccent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 1.0, green: 0.62, blue: 0.24, alpha: 1.0)
            : UIColor(red: 0.88, green: 0.45, blue: 0.08, alpha: 1.0)
    })

    static let chatHairline = surfaceHairline
    static let chatActionFill = primaryActionFill
    static let chatActionForeground = primaryActionForeground

    static let chatBrandInk = Color.primary


    static let emberMarkTint = Color(
        uiColor: UIColor { traitCollection in
            traitCollection.userInterfaceStyle == .dark
                ? UIColor(red: 0.91, green: 0.53, blue: 0.29, alpha: 1.0)
                : UIColor(red: 0.78, green: 0.39, blue: 0.16, alpha: 1.0)
        }
    )

    static let emberSoftSurface = Color(
        uiColor: UIColor { traitCollection in
            traitCollection.userInterfaceStyle == .dark
                ? UIColor(red: 0.91, green: 0.53, blue: 0.29, alpha: 0.16)
                : UIColor(red: 0.78, green: 0.39, blue: 0.16, alpha: 0.10)
        }
    )

    static let mockPillForeground = Color(
        uiColor: UIColor { traitCollection in
            traitCollection.userInterfaceStyle == .dark
                ? UIColor(red: 0.99, green: 0.73, blue: 0.45, alpha: 1.0)
                : UIColor(red: 0.60, green: 0.24, blue: 0.04, alpha: 1.0)
        }
    )
}

extension View {
    func emberCardSurface(cornerRadius: CGFloat = EmberDesignTokens.cardCornerRadius) -> some View {
        self
            .background(
                EmberDesignTokens.surfacePaper,
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(EmberDesignTokens.surfaceHairline, lineWidth: 1)
            }
    }
}

extension TaskStatus {
    var designSystemLabel: LocalizedStringKey {
        switch self {
        case .queued: "status.queued"
        case .running: "status.running"
        case .waitingApproval: "status.waiting_approval"
        case .retryableFailed: "status.retryable_failed"
        case .completed: "status.completed"
        case .failed: "status.failed"
        case .cancelled: "status.cancelled"
        }
    }

    var designSystemSymbol: String {
        switch self {
        case .queued: "clock"
        case .running: "gearshape.2"
        case .waitingApproval: "hand.raised"
        case .retryableFailed: "arrow.clockwise"
        case .completed: "checkmark.circle"
        case .failed: "xmark.circle"
        case .cancelled: "minus.circle"
        }
    }

    var designSystemColor: Color {
        switch self {
        case .queued: Color(uiColor: .systemBlue)
        case .running: Color(uiColor: .systemIndigo)
        case .waitingApproval: Color(uiColor: .systemOrange)
        case .retryableFailed: Color(uiColor: .systemBrown)
        case .completed: Color(uiColor: .systemGreen)
        case .failed: Color(uiColor: .systemRed)
        case .cancelled: Color(uiColor: .secondaryLabel)
        }
    }
}

extension TaskEventPhase {
    var designSystemLabel: LocalizedStringKey {
        switch self {
        case .accepted: "activity.accepted"
        case .leased: "activity.leased"
        case .started: "activity.started"
        case .progress: "activity.progress"
        case .waitingApproval: "activity.waiting_approval"
        case .approvalGranted: "activity.approval_granted"
        case .approvalDenied: "activity.approval_denied"
        case .retryScheduled: "activity.retry_scheduled"
        case .completed: "activity.completed"
        case .failed: "activity.failed"
        case .cancelled: "activity.cancelled"
        }
    }

    var designSystemSymbol: String {
        switch self {
        case .accepted: "tray.and.arrow.down"
        case .leased: "person.crop.circle.badge.checkmark"
        case .started: "play.circle"
        case .progress: "text.alignleft"
        case .waitingApproval: "hand.raised"
        case .approvalGranted: "checkmark.seal"
        case .approvalDenied: "xmark.seal"
        case .retryScheduled: "arrow.clockwise.circle"
        case .completed: "checkmark.circle"
        case .failed: "xmark.circle"
        case .cancelled: "minus.circle"
        }
    }

    var designSystemColor: Color {
        switch self {
        case .accepted, .leased: Color(uiColor: .systemBlue)
        case .started, .progress: Color(uiColor: .systemIndigo)
        case .waitingApproval: Color(uiColor: .systemOrange)
        case .approvalGranted, .completed: Color(uiColor: .systemGreen)
        case .approvalDenied, .failed: Color(uiColor: .systemRed)
        case .retryScheduled: Color(uiColor: .systemBrown)
        case .cancelled: Color(uiColor: .secondaryLabel)
        }
    }
}

// MARK: - Dot 1:1 Floating Liquid Glass & Visual Primitives

extension View {
    @ViewBuilder
    func emberDotGlassCircle(interactive: Bool = true) -> some View {
        if #available(iOS 26.0, *) {
            let glass = interactive ? Glass.regular.interactive() : Glass.regular
            self
                .glassEffect(glass, in: Circle())
                .shadow(color: Color.black.opacity(0.10), radius: 8, x: 0, y: 3)
        } else {
            self
                .background(.ultraThinMaterial, in: Circle())
                .background(EmberDesignTokens.surfacePaper.opacity(0.58), in: Circle())
                .overlay {
                    Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                }
                .shadow(color: Color.black.opacity(0.10), radius: 8, x: 0, y: 3)
        }
    }

    @ViewBuilder
    func emberDotGlassCapsule(interactive: Bool = true) -> some View {
        if #available(iOS 26.0, *) {
            let glass = interactive ? Glass.regular.interactive() : Glass.regular
            self
                .glassEffect(glass, in: Capsule())
                .shadow(color: Color.black.opacity(0.10), radius: 10, x: 0, y: 3)
        } else {
            self
                .background(.ultraThinMaterial, in: Capsule())
                .background(EmberDesignTokens.surfacePaper.opacity(0.62), in: Capsule())
                .overlay {
                    Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                }
                .shadow(color: Color.black.opacity(0.10), radius: 10, x: 0, y: 3)
        }
    }
}

/// 1:1 replica of Dot's floating 3D plush cloud mascot with eyes.
struct EmberDotCloudMascot: View {
    var size: CGFloat = 46

    var body: some View {
        ZStack {
            // Soft 3D multi-lobe cloud silhouette
            ZStack {
                Circle()
                    .frame(width: size * 0.56, height: size * 0.56)
                    .offset(x: -size * 0.16, y: -size * 0.12)
                Circle()
                    .frame(width: size * 0.54, height: size * 0.54)
                    .offset(x: size * 0.16, y: -size * 0.10)
                Circle()
                    .frame(width: size * 0.54, height: size * 0.54)
                    .offset(x: -size * 0.18, y: size * 0.10)
                Circle()
                    .frame(width: size * 0.56, height: size * 0.56)
                    .offset(x: size * 0.16, y: size * 0.12)
                Circle()
                    .frame(width: size * 0.64, height: size * 0.64)
                    .offset(y: -size * 0.02)
            }
            .foregroundStyle(
                RadialGradient(
                    colors: [
                        Color.white,
                        Color(red: 0.94, green: 0.95, blue: 0.99),
                        Color(red: 0.84, green: 0.86, blue: 0.94),
                    ],
                    center: UnitPoint(x: 0.35, y: 0.25),
                    startRadius: size * 0.05,
                    endRadius: size * 0.65
                )
            )
            .shadow(color: Color.black.opacity(0.18), radius: 6, x: 0, y: 3)

            // Cute dark oval eyes
            HStack(spacing: size * 0.15) {
                Capsule()
                    .fill(Color(red: 0.08, green: 0.08, blue: 0.10))
                    .frame(width: size * 0.085, height: size * 0.14)
                Capsule()
                    .fill(Color(red: 0.08, green: 0.08, blue: 0.10))
                    .frame(width: size * 0.085, height: size * 0.14)
            }
            .offset(y: -size * 0.02)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Compact 3D-styled rounded icon badge used in Dot's task inbox, inline task indicator, and detail header.
struct EmberDotTaskGlyphBadge: View {
    let symbolName: String
    let tint: Color
    var size: CGFloat = 44

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            tint.opacity(0.22),
                            tint.opacity(0.08),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay {
                    RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                        .strokeBorder(tint.opacity(0.22), lineWidth: 0.75)
                }

            Image(systemName: symbolName)
                .font(.system(size: size * 0.44, weight: .semibold))
                .foregroundStyle(tint.gradient)
                .shadow(color: tint.opacity(0.22), radius: 2, x: 0, y: 1)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    static func descriptor(for title: String, status: TaskStatus) -> (symbol: String, tint: Color) {
        let lower = title.lowercased()
        if lower.contains("csv") || lower.contains("budget") || lower.contains("expense") || lower.contains("data") || lower.contains("python") {
            return ("tablecells.fill", Color(red: 0.22, green: 0.56, blue: 0.96))
        }
        if lower.contains("delivery") || lower.contains("package") || lower.contains("cabinet") || lower.contains("ship") {
            return ("shippingbox.fill", Color(red: 0.76, green: 0.52, blue: 0.30))
        }
        if lower.contains("note") || lower.contains("summary") || lower.contains("summarize") || lower.contains("transcript") || lower.contains("meeting") || lower.contains("action") {
            return ("doc.text.fill", Color(red: 0.94, green: 0.62, blue: 0.16))
        }
        if lower.contains("flight") || lower.contains("trip") || lower.contains("travel") {
            return ("airplane", Color(red: 0.20, green: 0.64, blue: 0.92))
        }
        if lower.contains("schedule") || lower.contains("brief") || lower.contains("remind") || lower.contains("calendar") {
            return ("calendar", Color(red: 0.92, green: 0.36, blue: 0.32))
        }
        if status == .waitingApproval {
            return ("hand.raised.fill", Color(uiColor: .systemOrange))
        }
        if status == .completed {
            return ("checkmark.seal.fill", Color(uiColor: .systemGreen))
        }
        return ("shippingbox.fill", Color(red: 0.76, green: 0.52, blue: 0.30))
    }
}

/// Three pulsing dots matching Dot's minimal typing/working indicator.
struct EmberDotTypingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase = 0

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(Color.secondary.opacity(dotOpacity(for: index)))
                    .frame(width: 6, height: 6)
            }
        }
        .task {
            guard !reduceMotion else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(340))
                phase = (phase + 1) % 3
            }
        }
        .accessibilityHidden(true)
    }

    private func dotOpacity(for index: Int) -> Double {
        if reduceMotion { return 0.55 }
        return phase == index ? 0.9 : 0.32
    }
}

/// Top progressive blur + canvas fade backdrop matching Dot's floating header depth.
struct EmberDotTopProgressiveFade: View {
    var height: CGFloat = 86

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0.0),
                            .init(color: .black.opacity(0.72), location: 0.40),
                            .init(color: .black.opacity(0.0), location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }

            LinearGradient(
                stops: [
                    .init(color: EmberDesignTokens.chatCanvas, location: 0.0),
                    .init(color: EmberDesignTokens.chatCanvas.opacity(0.78), location: 0.36),
                    .init(color: EmberDesignTokens.chatCanvas.opacity(0.24), location: 0.70),
                    .init(color: EmberDesignTokens.chatCanvas.opacity(0.0), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .frame(height: height)
        .ignoresSafeArea(edges: .top)
        .allowsHitTesting(false)
    }
}
