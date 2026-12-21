private func show(_ path: StaticString) -> Bool {
    let fd = OS.open(path)
    guard fd >= 0 else { return false }
    defer { OS.close(fd) }
    var bytes = InlineArray<64, UInt8>(repeating: 0)
    var target = bytes.mutableSpan
    let count = OS.read(fd, into: &target)
    guard count > 0 else { return false }
    return OS.write(OS.stdout, bytes.span.extracting(0..<Int(count))) == count
}

@_cdecl("user_main")
func main() -> Int32 {
    OS.write(OS.stdout, "hello from Swift, pid ")
    OS.writeLine(OS.stdout, OS.getpid())
    let fd = OS.open("/tmp/hello.txt", .write)
    guard fd >= 0 else { return 1 }
    let message: StaticString = "hello from Swift\n"
    let count = OS.write(fd, message)
    guard OS.close(fd) == 0 && count == Int32(message.utf8CodeUnitCount) else { return 2 }
    OS.write(OS.stdout, "read back /tmp/hello.txt: ")
    guard show("/tmp/hello.txt") else { return 3 }
    OS.write(OS.stdout, "uptime: ")
    return show("/proc/uptime") ? 0 : 4
}
