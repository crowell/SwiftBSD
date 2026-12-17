#if GRAPHICS
// Preserve plain ASCII and line feeds exactly. Starts and lengths are an
// index into the text, so wrapping or moving a cursor never rewrites a file.
struct DisplayNotes {
    enum Status {
        case temporary, loading, new, saved, edited, requested, failed(UInt64), unavailable(UInt64)
    }
    private(set) var status = Status.temporary
    private(set) var bytes = InlineArray<552, UInt8>(repeating: 0)
    private(set) var count = 0
    private(set) var lines = 1
    private(set) var starts = InlineArray<12, Int>(repeating: 0)
    private(set) var lengths = InlineArray<12, Int>(repeating: 0)
    private var caret = 0

    #if MULTIUSER && STORAGE
    private var original = InlineArray<552, UInt8>(repeating: 0)
    private var originalCount = -1
    #endif

    var canSave: Bool {
        switch status {
        case .new, .saved, .edited, .failed: return true
        default: return false
        }
    }

    mutating func session(_ active: Bool) {
        self = DisplayNotes()
        #if MULTIUSER && STORAGE
        if active { status = .loading }
        #endif
    }

    mutating func requestSave() {
        if canSave { status = .requested }
    }

    #if MULTIUSER && STORAGE
    // Called only by the scheduler after root console authentication.
    // Failed opens never enable Save. Check the previous bytes again before
    // writing so a concurrent shell edit is not silently overwritten.
    mutating func service() -> Bool {
        switch status {
        case .loading:
            var destination = original.mutableSpan
            switch Filesystem.readNote(&destination) {
            case .value(let size):
                guard size <= bytes.count else { status = .unavailable(27); return true }
                count = Int(size)
                bytes = original
                if layout() {
                    originalCount = count
                    caret = count
                    status = .saved
                } else {
                    self = DisplayNotes()
                    status = .unavailable(27)
                }
            case .error(2): status = .new
            case .error(19): status = .temporary
            case .error(let error): status = .unavailable(error)
            }
        case .requested:
            var current = InlineArray<552, UInt8>(repeating: 0)
            var destination = current.mutableSpan
            switch Filesystem.readNote(&destination) {
            case .value(let size):
                guard size == originalCount else { status = .failed(16); return true }
                for i in 0..<originalCount where current[i] != original[i] {
                    status = .failed(16)
                    return true
                }
            case .error(2):
                guard originalCount < 0 else { status = .failed(16); return true }
            case .error(let error): status = .failed(error); return true
            }
            switch Filesystem.saveNote(bytes.span.extracting(0..<count)) {
            case .value(let n) where n == count:
                original = bytes
                originalCount = count
                status = .saved
            case .value: status = .failed(5)
            case .error(let error): status = .failed(error)
            }
        default: return false
        }
        return true
    }
    #endif

    private mutating func layout() -> Bool {
        lines = 1
        starts[0] = 0
        lengths[0] = 0
        for i in 0..<count {
            let newline = bytes[i] == 10
            if newline || lengths[lines - 1] == 45 {
                if lines == 12 { return newline && i == count - 1 }
                starts[lines] = newline ? i + 1 : i
                lengths[lines] = 0
                lines += 1
            }
            if !newline { lengths[lines - 1] += 1 }
        }
        return true
    }

    var cursor: (column: Int, row: Int) {
        var line = lines - 1
        while line > 0 && caret < starts[line] { line -= 1 }
        return (min(lengths[line], caret - starts[line]), line)
    }

    mutating func move(_ column: Int, _ row: Int) {
        let line = max(0, min(row, lines - 1))
        caret = starts[line] + min(lengths[line], max(0, column))
    }

    private mutating func remove() {
        count -= 1
        for i in caret..<count { bytes[i] = bytes[i + 1] }
        bytes[count] = 0
        _ = layout()
    }

    mutating func edit(_ code: Int, _ byte: UInt8?) {
        if byte == 19 { requestSave(); return } // Ctrl-S
        switch code {
        case 102: move(0, cursor.row)
        case 103: move(cursor.column, cursor.row - 1)
        case 105: caret = max(0, caret - 1)
        case 106: caret = min(count, caret + 1)
        case 107: move(45, cursor.row)
        case 108: move(cursor.column, cursor.row + 1)
        case 14, 111:
            if code == 14 {
                if caret == 0 { return }
                caret -= 1
            }
            if caret < count {
                remove()
                if canSave { status = .edited }
            }
        default:
            guard let byte, byte == 13 || byte >= 32 && byte < 127, count < bytes.count else { return }
            var i = count
            while i > caret { i -= 1; bytes[i + 1] = bytes[i] }
            bytes[caret] = byte == 13 ? 10 : byte
            count += 1
            guard layout() else { remove(); return }
            caret += 1
            if canSave { status = .edited }
        }
    }
}
#endif
