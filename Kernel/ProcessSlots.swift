// One process slot holds a thread per PID. The remaining threads share
// the peer pool. IPC waiters must cover both, including sleeping senders.
#if XFCE || NATIVE_DISK
// 384 descriptors at 16 bytes keep the per-process array at 6 KiB.
typealias DescriptorSlots<Element> = InlineArray<384, Element>
typealias OpenFileSlots<Element> = InlineArray<768, Element>
typealias PeerSlots<Element> = InlineArray<384, Element>
#if PACKAGES || NATIVE_DISK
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

// Keep the IPC sysctls tied to the actual kernel pool sizes.
typealias SharedMemorySlots<Element> = InlineArray<8, Element>
typealias AttachmentSlots<Element> = InlineArray<8, Element>
enum SharedMemoryCapacity {
    static let segments = UInt64(SharedMemorySlots<UInt8>(repeating: 0).count)
    static let attachments = UInt64(AttachmentSlots<UInt8>(repeating: 0).count)
}

typealias MessageQueueSlots<Element> = InlineArray<40, Element>
typealias MessageSlots<Element> = InlineArray<40, Element>
typealias MessageBytes = InlineArray<16384, UInt8>
enum MessageCapacity {
    static let queues = UInt64(MessageQueueSlots<UInt8>(repeating: 0).count)
    static let messages = UInt64(MessageSlots<UInt8>(repeating: 0).count)
    static let bytes = UInt64(MemoryLayout<MessageBytes>.size)
    static let perQueue: UInt64 = 2048
}

typealias AsyncSlots<Element> = InlineArray<16, Element>
typealias KsemSlots<Element> = InlineArray<30, Element>
typealias PosixTimerSlots<Element> = InlineArray<32, Element>
enum RealtimeCapacity {
    static let aio = UInt64(AsyncSlots<UInt8>(repeating: 0).count)
    static let semaphores = UInt64(KsemSlots<UInt8>(repeating: 0).count)
    static let timers = UInt64(PosixTimerSlots<UInt8>(repeating: 0).count)
    static let queuedSignals: UInt64 = 32
}

typealias ListenSlots<Element> = InlineArray<8, Element>
typealias SemaphoreSets<Element> = InlineArray<50, Element>
typealias SemaphoreCells<Element> = InlineArray<340, Element>
typealias SemaphoreOps<Element> = InlineArray<100, Element>
typealias SemaphoreUndo<Element> = InlineArray<50, Element>
enum SemaphoreCapacity {
    static let sets = UInt64(SemaphoreSets<UInt8>(repeating: 0).count)
    static let cells = UInt64(SemaphoreCells<UInt8>(repeating: 0).count)
    static let operations = UInt64(SemaphoreOps<UInt8>(repeating: 0).count)
    static let undo = UInt64(SemaphoreUndo<UInt8>(repeating: 0).count)
    static let maximum = 32767
    static let adjustment = 16384
}

// One slot is reserved for the IN_Q_OVERFLOW record.
typealias InotifySlots<Element> = InlineArray<33, Element>

enum DescriptorCapacity {
    static let backlog = UInt64(ListenSlots<UInt8>(repeating: 0).count)
    static let socketBuffer: UInt64 = 16384
    static let events = InotifySlots<UInt8>(repeating: 0).count - 1
    static let perProcess = DescriptorSlots<UInt8>(repeating: 0).count
    static let system = OpenFileSlots<UInt8>(repeating: 0).count
}

enum ProcessCapacity {
    static let count = UInt64(ProcessSlots<UInt8>(repeating: 0).count)
}
