// FreeBSD 15.2 usr.bin/top/machine.c reads 32-bit managed page counts,
// an LP64 byte count for the buffer cache and 64-bit swap page counters.
enum TopMemory {
    #if hasFeature(Embedded)
    private static var usage: FrameAllocator.Usage { UserSpace.frameUsage }
    static var userWired: UInt64 { UserSpace.userWiredPages }
    #else
    // Host tests supply the small snapshot without copying a frame pool.
    nonisolated(unsafe) static var snapshot = FrameAllocator.Usage()
    private static var usage: FrameAllocator.Usage { unsafe snapshot }
    static var userWired: UInt64 { UInt64(usage.wired) }
    #endif

    static var total: UInt32 { UInt32(FrameAllocator.capacity) }
    static var free: UInt32 { total - UInt32(usage.resident) }
    static var wired: UInt32 { UInt32(usage.wired) }
    static var active: UInt32 { UInt32(usage.resident - usage.wired) }

    // Reclaim goes directly from a resident page to the swap device.
    // There is no inactive queue or asynchronous laundry worker.
    static var inactive: UInt32 { 0 }
    static var laundry: UInt32 { 0 }

    static var bufferBytes: UInt64 {
        var bytes: UInt64 = 0
        #if hasFeature(Embedded) && STORAGE
        bytes += Filesystem.diskBufferBytes
        #endif
        #if hasFeature(Embedded) && NATIVE_DISK && !XFCE
        bytes += NativeFiles.bufferBytes
        #endif
        return bytes
    }

    static var swapPagesIn: UInt64 { SwapDevice.pagesIn }
    static var swapPagesOut: UInt64 { SwapDevice.pagesOut }
}
