import Foundation

enum Ordering {
    /// The full order after moving `moved` to the slot of `target` within `visible`.
    ///
    /// Repositories reorder by a complete id list. A filtered view only rearranges its own
    /// members, so the members keep the positions they occupy in `all` and only their
    /// sequence changes; records outside `visible` stay where they are.
    static func move(_ moved: UUID, before target: UUID?, visible: [UUID], all: [UUID]) -> [UUID]? {
        guard visible.contains(moved), target != moved else { return nil }
        var members = visible
        members.removeAll { $0 == moved }
        if let target, let index = members.firstIndex(of: target) {
            members.insert(moved, at: index)
        } else {
            members.append(moved)
        }
        guard members != visible else { return nil }
        let memberSet = Set(visible)
        var iterator = members.makeIterator()
        return all.map { memberSet.contains($0) ? iterator.next()! : $0 }
    }

    /// The order after moving `moved` one step up or down among `visible`.
    static func step(_ moved: UUID, by offset: Int, visible: [UUID], all: [UUID]) -> [UUID]? {
        guard let index = visible.firstIndex(of: moved) else { return nil }
        let destination = index + offset
        guard visible.indices.contains(destination) else { return nil }
        var members = visible
        members.swapAt(index, destination)
        let memberSet = Set(visible)
        var iterator = members.makeIterator()
        return all.map { memberSet.contains($0) ? iterator.next()! : $0 }
    }
}
