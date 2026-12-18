// One process slot holds a thread per PID. The remaining threads share
// the peer pool. IPC waiters must cover both, including sleeping senders.
#if XFCE
// 384 descriptors at 16 bytes keep the per-process array at 6 KiB.
typealias DescriptorSlots<Element> = InlineArray<384, Element>
typealias OpenFileSlots<Element> = InlineArray<768, Element>
typealias PeerSlots<Element> = InlineArray<384, Element>
#if PACKAGES
typealias ProcessSlots<Element> = InlineArray<64, Element>
typealias ThreadWaitSlots<Element> = InlineArray<448, Element>
#else
typealias ProcessSlots<Element> = InlineArray<32, Element>
typealias ThreadWaitSlots<Element> = InlineArray<416, Element>
#endif
#else
typealias DescriptorSlots<Element> = InlineArray<19, Element>
typealias OpenFileSlots<Element> = InlineArray<128, Element>
typealias ProcessSlots<Element> = InlineArray<17, Element>
typealias PeerSlots<Element> = InlineArray<64, Element>
typealias ThreadWaitSlots<Element> = InlineArray<96, Element>
#endif

enum DescriptorCapacity {
    static let perProcess = DescriptorSlots<UInt8>(repeating: 0).count
    static let system = OpenFileSlots<UInt8>(repeating: 0).count
}

enum ProcessCapacity {
    static let count = UInt64(ProcessSlots<UInt8>(repeating: 0).count)
}
