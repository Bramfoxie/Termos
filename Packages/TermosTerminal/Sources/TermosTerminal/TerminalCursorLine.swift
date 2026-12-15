import SwiftTerm

/// The line the cursor is on, as the terminal shows it.
public struct TerminalCursorLine: Sendable, Equatable {
    /// Scroll-invariant number of the row the cursor is on. It grows as lines scroll off, so
    /// two reads with the same number are the same line of output.
    public var row: Int
    /// The text of the line from its start to the cursor, with the rows of a wrapped line
    /// joined and trailing blanks removed.
    public var text: String

    public init(row: Int, text: String) {
        self.row = row
        self.text = text
    }
}

extension TerminalSession {
    private static let wrappedRowLimit = 3

    /// The line the cursor is on, or nil in the alternate screen and after `dispose()`.
    /// Reads one row, or a few for a wrapped line, under the terminal lock.
    public func cursorLine() -> TerminalCursorLine? {
        guard !disposed,
            let head = terminalView.terminalContentSnapshot(region: .rows(0..<0)),
            !head.inputState.isAlternateBuffer
        else { return nil }
        let cursor = head.cursorRow
        guard let snapshot = terminalView.terminalContentSnapshot(region: .rows((cursor - Self.wrappedRowLimit)..<(cursor + 1))),
            snapshot.cursorRow == cursor, snapshot.rows.last?.absoluteRow == cursor
        else { return nil }
        let rows = snapshot.rows
        var start = rows.count - 1
        while start > 0, rows[start].isWrapped { start -= 1 }
        var text = ""
        for index in start..<rows.count {
            let cells = rows[index].cells
            for cell in index == rows.count - 1 ? cells.prefix(snapshot.cursorColumn) : cells[...] {
                text += cell.isBlank ? (cell.width == 0 ? "" : " ") : cell.text
            }
        }
        while text.last == " " { text.removeLast() }
        return TerminalCursorLine(row: rows[start].absoluteRow, text: text)
    }
}
