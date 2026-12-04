import SwiftUI

/// Displays result content only when the caller supplies readable content from an actual source.
public struct OutcomeCard: View {
    private let title: String
    private let summary: String?
    private let readableContent: String?
    private let isMockOnly: Bool
    private let onCopy: (() -> Void)?

    public init(
        title: String,
        summary: String? = nil,
        readableContent: String? = nil,
        isMockOnly: Bool = false,
        onCopy: (() -> Void)? = nil
    ) {
        self.title = title
        self.summary = summary
        self.readableContent = readableContent
        self.isMockOnly = isMockOnly
        self.onCopy = onCopy
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                if isMockOnly {
                    ConversationMockTag()
                }

                Spacer(minLength: 4)

                if Self.hasReadableContent(readableContent), let readableContent {
                    HStack(spacing: 4) {
                        if let onCopy {
                            Button(action: onCopy) {
                                Image(systemName: "doc.on.doc")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 30, height: 30)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("card.copy", tableName: "ConversationCards"))
                            .accessibilityIdentifier("outcome-copy")
                        }

                        ShareLink(item: readableContent) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 30, height: 30)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("card.share", tableName: "ConversationCards"))
                        .accessibilityIdentifier("outcome-share")
                    }
                }
            }

            if let summary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if Self.hasReadableContent(readableContent), let readableContent {
                ConversationMarkdownText(text: readableContent)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contextMenu {
                        if let onCopy {
                            Button(action: onCopy) {
                                Label {
                                    Text("card.copy", tableName: "ConversationCards")
                                } icon: {
                                    Image(systemName: "doc.on.doc")
                                }
                            }
                        }
                    }
            } else {
                ConversationCardNotice(textKey: "card.result_unavailable", symbol: "doc.questionmark")
                    .accessibilityIdentifier("outcome-result-unavailable")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            EmberDesignTokens.chatAgentBubble,
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("outcome-card")
    }

    static func hasReadableContent(_ value: String?) -> Bool {
        guard let value else { return false }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

#Preview("Missing result · MOCK ONLY") {
    OutcomeCard(
        title: "Task result",
        summary: nil,
        readableContent: nil,
        isMockOnly: true
    )
    .padding()
    .background(EmberDesignTokens.groupedBackground)
}

#Preview("Readable sample result · MOCK ONLY") {
    OutcomeCard(
        title: "Prepared outline",
        summary: "A short sample outline is available to read.",
        readableContent: "1. Confirm the goal\n2. Gather the needed details\n3. Review the next step",
        isMockOnly: true,
        onCopy: {}
    )
    .padding()
    .background(EmberDesignTokens.groupedBackground)
}
