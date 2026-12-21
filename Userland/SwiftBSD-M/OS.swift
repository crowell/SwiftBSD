// Embedded Swift bindings to SwiftBSD-M's counted byte-buffer syscall ABI.
// Every call is synchronous. Pointers only live for the duration of the trap.
enum OS {
    enum Mode { case read, write, append }
    static let stdout: Int32 = 1
    static let stderr: Int32 = 2

    static func open(_ path: StaticString, _ mode: Mode = .read) -> Int32 {
        let flags: Int32
        switch mode {
        case .read: flags = M_O_RDONLY
        case .write: flags = M_O_TRUNC
        case .append: flags = M_O_APPEND
        }
        return path.withUTF8Buffer { bytes in
            unsafe m_open(bytes.baseAddress, UInt32(flags), UInt32(bytes.count))
        }
    }

    static func read(_ fd: Int32, into bytes: inout MutableSpan<UInt8>) -> Int32 {
        bytes.withUnsafeMutableBufferPointer { buffer in
            unsafe m_read(fd, buffer.baseAddress, UInt32(buffer.count))
        }
    }

    @discardableResult
    static func write(_ fd: Int32, _ bytes: Span<UInt8>) -> Int32 {
        bytes.withUnsafeBufferPointer { buffer in
            unsafe m_write(fd, buffer.baseAddress, UInt32(buffer.count))
        }
    }

    @discardableResult
    static func write(_ fd: Int32, _ text: StaticString) -> Int32 {
        text.withUTF8Buffer { bytes in
            unsafe m_write(fd, bytes.baseAddress, UInt32(bytes.count))
        }
    }

    @discardableResult
    static func writeLine(_ fd: Int32, _ number: UInt32) -> Int32 {
        var bytes = InlineArray<11, UInt8>(repeating: 0)
        var n = number
        var start = bytes.count - 1
        bytes[start] = 10
        repeat {
            start -= 1
            bytes[start] = 48 + UInt8(n % 10)
            n /= 10
        } while n != 0
        return write(fd, bytes.span.extracting(start..<bytes.count))
    }

    @discardableResult
    static func close(_ fd: Int32) -> Int32 {
        m_call(UInt32(M_SYS_CLOSE), UInt32(bitPattern: fd), 0, 0)
    }

    @discardableResult
    static func sleep(_ milliseconds: UInt32) -> Int32 {
        m_call(UInt32(M_SYS_SLEEP), milliseconds, 0, 0)
    }

    static func getpid() -> UInt32 {
        UInt32(bitPattern: m_call(UInt32(M_SYS_GETPID), 0, 0, 0))
    }

    static func uptime() -> UInt32 {
        UInt32(bitPattern: m_call(UInt32(M_SYS_UPTIME), 0, 0, 0))
    }

    static func yield() { _ = m_call(UInt32(M_SYS_YIELD), 0, 0, 0) }
    static func exit(_ status: Int32) -> Never { m_exit(status) }
}
