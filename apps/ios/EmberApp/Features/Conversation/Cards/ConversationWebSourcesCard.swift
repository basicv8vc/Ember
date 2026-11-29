import SwiftUI

enum ConversationWebSourcesPresentation {
    private static let domainPaletteCount = 6

    static func previewDomains(from sources: [WebSource], maxCount: Int = 3) -> [String] {
        guard maxCount > 0 else { return [] }
        var seen: Set<String> = []
        var domains: [String] = []
        for source in sources {
            let domain = source.displayDomain
            if seen.insert(domain).inserted {
                domains.append(domain)
                if domains.count >= maxCount {
                    break
                }
            }
        }
        return domains
    }

    static func triggerTitle(count: Int) -> String {
        if count == 1 {
            return String(
                localized: "conversation.web_sources.trigger_single",
                table: "Conversation"
            )
        }
        return String(
            localized: "conversation.web_sources.trigger_plural \(count)",
            table: "Conversation"
        )
    }

    static func triggerAccessibilityLabel(count: Int, isPartial: Bool) -> String {
        let base = triggerTitle(count: count)
        guard isPartial else { return base }
        let partialText = String(localized: "conversation.web_sources.partial", table: "Conversation")
        return "\(base), \(partialText)"
    }

    static func statusText(fetched: Bool) -> String {
        String(
            localized: fetched
                ? "conversation.web_sources.status.fetched"
                : "conversation.web_sources.status.searched",
            table: "Conversation"
        )
    }

    static func rowAccessibilityLabel(for source: WebSource) -> String {
        var parts = [
            source.title,
            source.displayDomain,
            statusText(fetched: source.fetched),
        ]
        if let date = source.formattedPublishedDate {
            parts.append(date)
        }
        return parts.joined(separator: ", ")
    }

    static func domainInitial(for domain: String) -> String? {
        let lowercased = domain.lowercased()
        let stripped = if lowercased.hasPrefix("www."), lowercased.count > 4 {
            String(lowercased.dropFirst(4))
        } else {
            lowercased
        }
        guard let first = stripped.first, first.isLetter || first.isNumber else {
            return nil
        }
        return String(first).uppercased()
    }

    /// Deterministic FNV-1a index into the domain badge palette so colors stay stable across launches.
    static func domainColorIndex(for domain: String, paletteCount: Int = domainPaletteCount) -> Int {
        guard paletteCount > 0 else { return 0 }
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in domain.lowercased().utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return Int(hash % UInt64(paletteCount))
    }
}

private struct WebSourcesSheetPresenterKey: EnvironmentKey {
    static let defaultValue: ((WebEvidence) -> Void)? = nil
}

extension EnvironmentValues {
    var presentWebSourcesSheet: ((WebEvidence) -> Void)? {
        get { self[WebSourcesSheetPresenterKey.self] }
        set { self[WebSourcesSheetPresenterKey.self] = newValue }
    }
}

struct PresentedWebSourcesSheetItem: Identifiable, Equatable {
    let id = UUID()
    let evidence: WebEvidence
}

/// Renders a compact source-count trigger beneath an assistant reply and opens full sources in a sheet.
struct ConversationWebSourcesCard: View {
    let evidence: WebEvidence
    var onOpenURL: ((URL) -> Void)?

    @Environment(\.presentWebSourcesSheet) private var presentWebSourcesSheet
    @State private var fallbackPresentedSheet: PresentedWebSourcesSheetItem?

    var body: some View {
        if evidence.hasDisplayableSources {
            let sources = evidence.sources
            let previewDomains = ConversationWebSourcesPresentation.previewDomains(from: sources)
            let isPartial = evidence.status == .partial

            Button {
                if let presentWebSourcesSheet {
                    presentWebSourcesSheet(evidence)
                } else {
                    fallbackPresentedSheet = PresentedWebSourcesSheetItem(evidence: evidence)
                }
            } label: {
                HStack(spacing: 7) {
                    overlappingDomainBadges(for: previewDomains)

                    Text(verbatim: ConversationWebSourcesPresentation.triggerTitle(count: sources.count))
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if isPartial {
                        Text("conversation.web_sources.partial", tableName: "Conversation")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(EmberDesignTokens.surfaceSubtle, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(EmberDesignTokens.chatHairline.opacity(0.65), lineWidth: 0.75)
                }
                .frame(minHeight: EmberDesignTokens.minTapTarget, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                Text(
                    verbatim: ConversationWebSourcesPresentation.triggerAccessibilityLabel(
                        count: sources.count,
                        isPartial: isPartial
                    )
                )
            )
            .accessibilityHint(Text("conversation.web_sources.trigger_hint", tableName: "Conversation"))
            .accessibilityIdentifier("conversation-web-sources-card")
            .sheet(item: $fallbackPresentedSheet) { item in
                ConversationWebSourcesSheet(evidence: item.evidence, onOpenURL: onOpenURL)
                    .emberInAppBrowser()
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
    }

    private func overlappingDomainBadges(for domains: [String]) -> some View {
        HStack(spacing: -6) {
            ForEach(Array(domains.enumerated()), id: \.offset) { index, domain in
                WebSourceDomainBadge(domain: domain, size: 18)
                    .overlay {
                        Circle()
                            .strokeBorder(EmberDesignTokens.chatCanvas, lineWidth: 1.5)
                    }
                    .zIndex(Double(domains.count - index))
            }
        }
        .accessibilityHidden(true)
    }
}

struct ConversationWebSourcesSheet: View {
    let evidence: WebEvidence
    var onOpenURL: ((URL) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar

            Divider()
                .overlay(EmberDesignTokens.chatHairline.opacity(0.7))

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(evidence.sources.enumerated()), id: \.element.id) { offset, source in
                        if offset > 0 {
                            Divider()
                                .overlay(EmberDesignTokens.chatHairline.opacity(0.55))
                                .padding(.leading, 52)
                        }
                        sourceRow(source)
                    }
                }
                .padding(.bottom, 16)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation-web-sources-sheet")
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Text("conversation.web_sources.header \(evidence.sources.count)", tableName: "Conversation")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)

            if evidence.status == .partial {
                Text("conversation.web_sources.partial", tableName: "Conversation")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(EmberDesignTokens.surfaceSubtle, in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(EmberDesignTokens.chatHairline, lineWidth: 1)
                    }
            }

            Spacer(minLength: 0)

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .background(EmberDesignTokens.surfaceSubtle, in: Circle())
                    .frame(
                        minWidth: EmberDesignTokens.minTapTarget,
                        minHeight: EmberDesignTokens.minTapTarget,
                        alignment: .trailing
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("tasks.detail.close", tableName: "Conversation"))
            .accessibilityIdentifier("conversation-web-sources-close")
        }
        .padding(.leading, 18)
        .padding(.trailing, 10)
        .padding(.top, 12)
        .padding(.bottom, 6)
    }

    private func sourceRow(_ source: WebSource) -> some View {
        Button {
            guard let safeURL = EmberInAppBrowserPolicy.publicWebURL(from: source.url) else { return }
            if let onOpenURL {
                onOpenURL(safeURL)
            } else {
                openURL(safeURL)
            }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                WebSourceDomainBadge(domain: source.displayDomain, size: 22)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 3) {
                    metadataLine(for: source)

                    Text(verbatim: source.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    if let date = source.formattedPublishedDate {
                        Text(verbatim: date)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: EmberDesignTokens.minTapTarget, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: ConversationWebSourcesPresentation.rowAccessibilityLabel(for: source)))
        .accessibilityHint(Text("conversation.web_sources.open_hint", tableName: "Conversation"))
        .accessibilityAddTraits(.isLink)
        .accessibilityIdentifier("conversation-web-source-row-\(source.index)")
    }

    @ViewBuilder
    private func metadataLine(for source: WebSource) -> some View {
        let status = ConversationWebSourcesPresentation.statusText(fetched: source.fetched)

        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: source.displayDomain)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)

                Text(verbatim: status)
                    .font(.caption)
                    .foregroundStyle(source.fetched ? .secondary : .tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            HStack(spacing: 5) {
                Text(verbatim: source.displayDomain)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(0)

                Text(verbatim: "·")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)

                Text(verbatim: status)
                    .font(.caption)
                    .foregroundStyle(source.fetched ? .secondary : .tertiary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
            }
        }
    }
}

private struct WebSourceDomainBadge: View {
    let domain: String
    let size: CGFloat

    private static let palette: [(background: Color, foreground: Color)] = [
        (
            Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.17, green: 0.25, blue: 0.35, alpha: 1) : UIColor(red: 0.89, green: 0.93, blue: 0.98, alpha: 1) }),
            Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.67, green: 0.82, blue: 0.98, alpha: 1) : UIColor(red: 0.17, green: 0.39, blue: 0.66, alpha: 1) })
        ),
        (
            Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.34, green: 0.22, blue: 0.14, alpha: 1) : UIColor(red: 0.98, green: 0.91, blue: 0.86, alpha: 1) }),
            Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.95, green: 0.69, blue: 0.49, alpha: 1) : UIColor(red: 0.67, green: 0.33, blue: 0.12, alpha: 1) })
        ),
        (
            Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.16, green: 0.28, blue: 0.24, alpha: 1) : UIColor(red: 0.88, green: 0.95, blue: 0.92, alpha: 1) }),
            Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.58, green: 0.86, blue: 0.76, alpha: 1) : UIColor(red: 0.13, green: 0.47, blue: 0.36, alpha: 1) })
        ),
        (
            Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.25, green: 0.21, blue: 0.34, alpha: 1) : UIColor(red: 0.92, green: 0.90, blue: 0.98, alpha: 1) }),
            Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.77, green: 0.71, blue: 0.96, alpha: 1) : UIColor(red: 0.36, green: 0.27, blue: 0.64, alpha: 1) })
        ),
        (
            Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.31, green: 0.26, blue: 0.14, alpha: 1) : UIColor(red: 0.97, green: 0.94, blue: 0.85, alpha: 1) }),
            Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.93, green: 0.79, blue: 0.46, alpha: 1) : UIColor(red: 0.55, green: 0.40, blue: 0.08, alpha: 1) })
        ),
        (
            Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.32, green: 0.19, blue: 0.24, alpha: 1) : UIColor(red: 0.98, green: 0.89, blue: 0.92, alpha: 1) }),
            Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.94, green: 0.66, blue: 0.75, alpha: 1) : UIColor(red: 0.64, green: 0.22, blue: 0.36, alpha: 1) })
        ),
    ]

    var body: some View {
        let style = Self.palette[
            ConversationWebSourcesPresentation.domainColorIndex(
                for: domain,
                paletteCount: Self.palette.count
            )
        ]

        ZStack {
            Circle()
                .fill(style.background)

            if let initial = ConversationWebSourcesPresentation.domainInitial(for: domain) {
                Text(verbatim: initial)
                    .font(.system(size: size * 0.48, weight: .semibold, design: .rounded))
                    .foregroundStyle(style.foreground)
            } else {
                Image(systemName: "globe")
                    .font(.system(size: size * 0.46, weight: .medium))
                    .foregroundStyle(style.foreground)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
