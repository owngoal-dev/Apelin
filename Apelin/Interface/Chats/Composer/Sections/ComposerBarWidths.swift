import CoreGraphics

/// Shares the width of the composer's model bar among its buttons.
enum ComposerBarWidths {
    struct Item: Equatable {
        /// With its whole title.
        var full: CGFloat
        /// With its icon alone.
        var icon: CGFloat
        /// Its title is a name, which may be cut in the middle; any other title shows whole or not at all.
        var isName = false
    }

    static let shortestName: CGFloat = 80

    /// Names share what the others leave, a short one keeping its whole length. When that is too little to
    /// read, titles go one by one in the order of `yielding`, which holds positions in `items`.
    static func fit(_ items: [Item], yielding: [Int], spacing: CGFloat, in available: CGFloat) -> [CGFloat] {
        let room = available - spacing * CGFloat(max(items.count - 1, 0))
        var widths = items.map(\.full)
        var names = items.indices.filter { items[$0].isName }
        for step in 0 ... yielding.count {
            if step > 0 {
                let position = yielding[step - 1]
                widths[position] = items[position].icon
                names.removeAll { $0 == position }
            }
            var left = room - items.indices.filter { !names.contains($0) }.reduce(0) { $0 + widths[$1] }
            var isReadable = left >= 0
            for (index, position) in names.sorted(by: { items[$0].full < items[$1].full }).enumerated() {
                let share = min(items[position].full, max(left / CGFloat(names.count - index), items[position].icon))
                isReadable = isReadable && share >= min(items[position].full, shortestName)
                widths[position] = share
                left -= share
            }
            if isReadable {
                break
            }
        }
        return widths
    }
}
