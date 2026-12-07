import SwiftUI

enum PageWidth {
    static let reading: CGFloat = 720
    static let wide: CGFloat = 960
}

struct TabPage<Content: View>: View {
    var maxWidth: CGFloat = PageWidth.reading
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            content
                .padding(.horizontal, 24)
                .padding(.top, 18)
                .padding(.bottom, 24)
                .frame(maxWidth: maxWidth)
                .frame(maxWidth: .infinity)
        }
    }
}

struct PageColumns<Primary: View, Secondary: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var spacing: CGFloat = 24
    @ViewBuilder var primary: Primary
    @ViewBuilder var secondary: Secondary

    var body: some View {
        AdaptiveColumns(
            minimumColumnsWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : AdaptiveColumns.phoneColumnsWidth,
            rowSpacing: spacing
        ) {
            VStack(alignment: .leading, spacing: spacing) { primary }
                .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: spacing) { secondary }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct AdaptiveColumns: Layout {
    static let phoneColumnsWidth: CGFloat = 640

    var minimumColumnsWidth: CGFloat = AdaptiveColumns.phoneColumnsWidth
    var columnSpacing: CGFloat = 32
    var rowSpacing: CGFloat = 24

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }

        if let column = columnWidth(in: proposal.width, count: subviews.count), let width = proposal.width {
            let columnProposal = ProposedViewSize(width: column, height: nil)
            let height = subviews.map { $0.sizeThatFits(columnProposal).height }.max() ?? 0
            return CGSize(width: width, height: height)
        }

        let rowProposal = ProposedViewSize(width: proposal.width, height: nil)
        let sizes = subviews.map { $0.sizeThatFits(rowProposal) }
        return CGSize(
            width: sizes.map(\.width).max() ?? 0,
            height: sizes.map(\.height).reduce(0, +) + rowSpacing * CGFloat(subviews.count - 1)
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        if let column = columnWidth(in: proposal.width, count: subviews.count) {
            let columnProposal = ProposedViewSize(width: column, height: nil)
            for (index, subview) in subviews.enumerated() {
                let x = bounds.minX + CGFloat(index) * (column + columnSpacing)
                subview.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading, proposal: columnProposal)
            }
            return
        }

        let rowProposal = ProposedViewSize(width: proposal.width, height: nil)
        var y = bounds.minY
        for subview in subviews {
            subview.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading, proposal: rowProposal)
            y += subview.sizeThatFits(rowProposal).height + rowSpacing
        }
    }

    private func columnWidth(in width: CGFloat?, count: Int) -> CGFloat? {
        guard count > 1, let width, width.isFinite, width >= minimumColumnsWidth else { return nil }
        return (width - columnSpacing * CGFloat(count - 1)) / CGFloat(count)
    }
}

struct ToolbarActionButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    var confirms = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
        }
        .tint(confirms ? AppTheme.primaryControl : nil)
    }
}
