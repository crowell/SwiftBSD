// The MPU should stop this task at the store. The kernel and shell stay live.
@_cdecl("user_main")
func main() -> Int32 {
    m_test_readonly()
    OS.write(OS.stderr, "unexpected write to read-only memory\n")
    return 1
}
