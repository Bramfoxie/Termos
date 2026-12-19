import SwiftUI

/// An adaptive grid whose tiles share the height of the tallest tile at the current column width.
public struct HostTileGrid: Layout {
    let minimumColumnWidth: CGFloat
    let spacing = PrismSpacing.s16

    public init(minimumColumnWidth: CGFloat) {
        self.minimumColumnWidth = minimumColumnWidth
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? minimumColumnWidth
        let grid = measure(width: width, subviews: subviews)
        let rows = (subviews.count + grid.columns - 1) / grid.columns
        let height = CGFloat(rows) * grid.cell.height + CGFloat(rows - 1) * spacing
        return CGSize(width: width, height: height)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let grid = measure(width: bounds.width, subviews: subviews)
        let proposal = ProposedViewSize(grid.cell)
        for (index, subview) in subviews.enumerated() {
            let column = index % grid.columns
            let row = index / grid.columns
            subview.place(
                at: CGPoint(
                    x: bounds.minX + CGFloat(column) * (grid.cell.width + spacing),
                    y: bounds.minY + CGFloat(row) * (grid.cell.height + spacing)
                ),
                anchor: .topLeading,
                proposal: proposal
            )
        }
    }

    private func measure(width: CGFloat, subviews: Subviews) -> (columns: Int, cell: CGSize) {
        let columns = max(1, Int((width + spacing) / (minimumColumnWidth + spacing)))
        let columnWidth = (width - CGFloat(columns - 1) * spacing) / CGFloat(columns)
        let proposal = ProposedViewSize(width: columnWidth, height: nil)
        let height = subviews.map { $0.sizeThatFits(proposal).height }.max() ?? 0
        return (columns, CGSize(width: columnWidth, height: height))
    }
}
