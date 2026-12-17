// The scheduler, address spaces, getrlimit and kern.proc share one PID range.
#if XFCE
typealias ProcessSlots<Element> = InlineArray<32, Element>
#else
typealias ProcessSlots<Element> = InlineArray<17, Element>
#endif

enum ProcessCapacity {
    static let count = UInt64(ProcessSlots<UInt8>(repeating: 0).count)
}
