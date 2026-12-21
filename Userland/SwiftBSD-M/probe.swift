// A rejected syscall must return to its caller with a negative result.
@_cdecl("user_main")
func main() -> Int32 {
    guard m_thread_control() & 3 == 3 else { return 8 } // unprivileged thread with PSP
    guard m_call(UInt32.max, 0, 0, 0) == -M_ENOSYS else { return 1 }
    guard m_call(UInt32(M_SYS_WRITE), 1, 0, 1) == -M_EFAULT else { return 2 }
    guard OS.close(99) == -M_EBADF else { return 3 }
    let fd = OS.open("/dev/zero")
    guard fd >= 0 else { return 4 }
    guard m_call(UInt32(M_SYS_READ), UInt32(fd), 0, 1) == -M_EFAULT else { return 5 }
    guard OS.close(fd) == 0 else { return 6 }
    let start = OS.uptime()
    OS.yield()
    guard OS.sleep(5) == 0 && OS.uptime() &- start >= 5 else { return 7 }
    guard OS.open("/proc/uptime", .write) == -M_EROFS else { return 9 }
    guard OS.open("/flash/probe", .write) == -M_EROFS else { return 10 }
    guard m_call(UInt32(M_SYS_WRITE), 1, UInt32.max, 8) == -M_EFAULT else { return 11 }
    // Uploaded programs do not inherit the bundled server's capabilities.
    guard m_call(UInt32(M_SYS_HTTP_RECV), 0, 0, 0) == -M_EACCES else { return 14 }
    guard m_call(UInt32(M_SYS_HTTP_SEND), 0, 0, 0) == -M_EACCES else { return 15 }
    guard m_call(UInt32(M_SYS_SNAPSHOT), 0, 0, 0) == -M_EACCES else { return 16 }
    // Deliberately leave all five handles open to exercise exit cleanup.
    for expected: Int32 in 3...7 {
        if OS.open("/dev/null") != expected { return 12 }
    }
    guard OS.open("/dev/zero") == -M_EMFILE else { return 13 }
    OS.write(OS.stdout, "syscall checks passed\n")
    return 0
}
