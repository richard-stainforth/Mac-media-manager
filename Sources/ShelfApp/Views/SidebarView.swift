import SwiftUI

enum SidebarSection: String, CaseIterable, Identifiable, Sendable, Hashable {
    case sources
    case movies
    case tvShows
    case needsReview
    case plan
    case duplicates
    case activity

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sources:
            return "Sources"
        case .movies:
            return "Movies"
        case .tvShows:
            return "TV Shows"
        case .needsReview:
            return "Needs review"
        case .plan:
            return "Plan"
        case .duplicates:
            return "Duplicates"
        case .activity:
            return "Activity"
        }
    }

    var systemImage: String {
        switch self {
        case .sources:
            return "folder"
        case .movies:
            return "film"
        case .tvShows:
            return "tv"
        case .needsReview:
            return "exclamationmark.triangle"
        case .plan:
            return "list.bullet.rectangle"
        case .duplicates:
            return "square.on.square"
        case .activity:
            return "clock"
        }
    }
}

struct SidebarView: View {
    @Binding var selection: SidebarSection
    let counts: [SidebarSection: Int]

    var body: some View {
        List(
            SidebarSection.allCases,
            selection: Binding(
                get: { Optional(selection) },
                set: { if let newValue = $0 { selection = newValue } }
            )
        ) { section in
            HStack {
                Label(section.title, systemImage: section.systemImage)
                Spacer()
                if let count = counts[section], count > 0, section != .activity {
                    Text("\(count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(badgeForegroundColor(for: section))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(
                            Capsule()
                                .fill(badgeBackgroundColor(for: section))
                        )
                }
            }
            .tag(section)
        }
        .listStyle(.sidebar)
        .navigationTitle("shelf")
    }

    private func badgeForegroundColor(for section: SidebarSection) -> Color {
        switch section {
        case .needsReview:
            return .orange
        case .duplicates:
            return .secondary
        default:
            return .secondary
        }
    }

    private func badgeBackgroundColor(for section: SidebarSection) -> Color {
        switch section {
        case .needsReview:
            return Color.orange.opacity(0.16)
        default:
            return Color.secondary.opacity(0.14)
        }
    }
}
