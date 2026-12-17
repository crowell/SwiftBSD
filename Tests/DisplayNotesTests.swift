// Host test for the same bounded editor used by the desktop. Authentication
// state enters through session(), independently of any terminal text.
enum ResultCode { case value(UInt64), error(UInt64) }

enum Filesystem {
    static var disk: [UInt8]?
    static var error: UInt64?
    static var reads = 0, writes = 0

    static func readNote(_ destination: inout MutableSpan<UInt8>) -> ResultCode {
        reads += 1
        if let error { return .error(error) }
        guard let disk else { return .error(2) }
        guard disk.count <= destination.count else { return .error(27) }
        for i in 0..<disk.count { destination[i] = disk[i] }
        return .value(UInt64(disk.count))
    }

    static func saveNote(_ data: Span<UInt8>) -> ResultCode {
        writes += 1
        disk = (0..<data.count).map { data[$0] }
        return .value(UInt64(data.count))
    }
}

@main
struct DisplayNotesTests {
    static func main() {
        var notes = DisplayNotes()
        func enter(_ text: String) {
            for b in text.utf8 { notes.edit(b == 10 ? 28 : 30, b == 10 ? 13 : b) }
        }
        func save() {
            notes.edit(31, 19)
            precondition(notes.service())
        }
        enter("root@swiftbsd:~ # ")
        notes.requestSave()
        precondition(!notes.service() && !notes.canSave && Filesystem.reads == 0 && Filesystem.writes == 0)
        notes.session(true)
        precondition(notes.service() && notes.count == 0 && notes.canSave)
        enter("one\ntwo")
        notes.move(0, 1)
        notes.edit(14, 127)
        precondition(notes.lines == 1 && notes.count == 6)
        notes.edit(28, 13)
        save()
        precondition(Filesystem.disk == Array("one\ntwo".utf8) && Filesystem.writes == 1)
        notes.session(false)
        notes.requestSave()
        precondition(!notes.service() && notes.count == 0 && !notes.canSave)
        for i in 0..<notes.bytes.count { precondition(notes.bytes[i] == 0) }
        notes.session(true)
        precondition(notes.service() && notes.lines == 2 && notes.cursor == (3, 1))
        enter("!")
        Filesystem.disk = Array("another shell edited the file".utf8)
        save()
        guard case .failed(16) = notes.status else { preconditionFailure() }
        precondition(Filesystem.writes == 1)
        notes.session(false)
        Filesystem.disk = Array(repeating: 65, count: 540)
        notes.session(true)
        precondition(notes.service() && notes.canSave && notes.lines == 12)
        enter("a")
        precondition(notes.count == 540)
        notes.edit(14, 127)
        enter("Z")
        save()
        precondition(Filesystem.disk?.last == 90 && Filesystem.disk?.count == 540)
        for text in [String(repeating: "a", count: 553), String(repeating: "a", count: 541),
                     String(repeating: "\n", count: 13)] {
            Filesystem.disk = Array(text.utf8)
            notes.session(true)
            precondition(notes.service() && !notes.canSave && notes.count == 0)
            notes.requestSave()
            precondition(!notes.service() && Filesystem.writes == 2)
        }
        Filesystem.error = 19
        notes.session(true)
        precondition(notes.service() && !notes.canSave)

        var term = DisplayTerminal()
        func write(_ text: String) { for b in text.utf8 { term.write(b) } }
        write(String(repeating: "f", count: 80 * 25))
        precondition(term.x == 80 && term.y == 23)
        write("\u{1b}[999999;999999H\u{1b}[2J")
        precondition(term.x == 79 && term.y == 23)
        for i in 0..<term.cells.count { precondition(term.cells[i] == 0) }
        write("\u{1b}[1;1H\u{1b}[32mOK\u{1b}[0m\r\n")
        precondition(term.cells[0] == 0x24f && term.cells[1] == 0x24b && term.x == 0 && term.y == 1)
        var keyboard = DisplayKeyboard()
        precondition(keyboard.translate(42, down: true) == nil)
        precondition(keyboard.translate(30, down: true) == 65)
        precondition(keyboard.translate(42, down: false) == nil)
        precondition(keyboard.translate(53, down: true) == 47)
        precondition(keyboard.translate(29, down: true) == nil)
        precondition(keyboard.translate(31, down: true) == 19)
        print("PASS display notes, access gate, limits, conflicts, ANSI cursor and keyboard")
    }
}
