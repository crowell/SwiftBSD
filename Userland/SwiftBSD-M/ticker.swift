// Read /tmp/ticks from the shell while this program runs in the background.
@_cdecl("user_main")
func main() -> Int32 {
    var ticks: UInt32 = 0
    while true {
        ticks &+= 1
        let fd = OS.open("/tmp/ticks", .write)
        guard fd >= 0 else { return 1 }
        let count = OS.writeLine(fd, ticks)
        guard OS.close(fd) == 0 && count > 0 else { return 2 }
        if OS.sleep(100) != 0 { return 3 }
    }
}
