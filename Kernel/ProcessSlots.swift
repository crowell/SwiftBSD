// One process slot holds a thread per PID. The remaining threads share
// the peer pool. IPC waiters must cover both, including sleeping senders.
#if XFCE
typealias DescriptorSlots<Element> = InlineArray<256, Element>
typealias OpenFileSlots<Element> = InlineArray<768, Element>
typealias ProcessSlots<Element> = InlineArray<32, Element>
typealias PeerSlots<Element> = InlineArray<192, Element>
typealias ThreadWaitSlots<Element> = InlineArray<224, Element>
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
