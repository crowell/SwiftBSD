#if NATIVE_DISK && !XFCE && hasFeature(Embedded)
// Polled xHCI on virt and q35. A single owner serializes enumeration
// and bulk transfers while dispatching completions for live HID rings.
struct XHCI {
    // The upper half of the entropy DMA reservation is unused by the
    // RNG queue and EHCI. Nothing in this layout is mapped into userland.
    private let contexts = VirtioDMA.entropy + 0x200000
    private var commands: UInt64 { contexts + 0x1000 }
    private var events: UInt64 { contexts + 0x2000 }
    private var segments: UInt64 { contexts + 0x3000 }
    private var base: UInt64 = 0
    private var op: UInt64 = 0
    private var runtime: UInt64 = 0
    private var doorbells: UInt64 = 0
    private var contextSize: UInt64 = 32
    private var nextCommand: UInt64 = 0
    private var commandCycle: UInt32 = 1
    private var ports: UInt64 = 0
    private var slots = 0
    private var owner = InlineArray<33, Int>(repeating: 0)
    private var changed: UInt64 = 0
    private var serial: UInt64 = 0
    private var tag: UInt32 = 0

    private struct Bulk {
        let endpoints: USBStorageInterface
        var send = 0, receive = 0
        var offline = false
    }
    private var storage = InlineArray<17, Bulk?>(repeating: nil)
    private(set) var media = InlineArray<80, USBMedia?>(repeating: nil)
    private var nextEvent: UInt64 = 0
    private var cycle: UInt16 = 1

    private struct Input {
        let endpoint: USBEndpoint
        let ring, buffer: UInt64
        var index: UInt64 = 0
        var cycle: UInt32 = 1
        var dci: UInt32 { 2 * UInt32(endpoint.number) + 1 }
    }
    private(set) var attached = false
    private var devices = InlineArray<17, Input?>(repeating: nil)

    private subscript(_ offset: UInt64) -> UInt32 {
        get {
            precondition(offset < 16384 && offset & 3 == 0)
            #if arch(x86_64)
            return storage_read32(base + offset)
            #else
            return virtio_read32(UInt32(base + offset))
            #endif
        }
        nonmutating set {
            precondition(offset < 16384 && offset & 3 == 0)
            #if arch(x86_64)
            storage_write32(base + offset, newValue)
            #else
            virtio_write32(UInt32(base + offset), newValue)
            #endif
        }
    }

    private func address(_ offset: UInt64, _ value: UInt64) {
        self[offset] = UInt32(truncatingIfNeeded: value)
        self[offset + 4] = UInt32(value >> 32)
    }

    private func wait(_ offset: UInt64, _ mask: UInt32, _ value: UInt32) -> Bool {
        let start = clock_ticks()
        for i in 0..<1_000_000 {
            if self[offset] & mask == value { return true }
            if i & 255 == 255 && clock_ticks() &- start > SystemInfo.frequency / 2 { break }
            virtio_pause()
        }
        return false
    }

    private func write(_ location: UInt64, _ value: UInt64) {
        VirtioDMA.withBytes(location, 8) { $0.storeWord(value, at: 0) }
    }

    private func trb(_ location: UInt64, _ pointer: UInt64, _ size: UInt32, _ control: UInt32) {
        write(location, pointer)
        write(location + 8, UInt64(size) | UInt64(control) << 32)
    }

    private struct Event {
        var pointer: UInt64 = 0
        var status: UInt64 = 0
        var type: UInt64 { status >> 42 & 63 }
        var slot: Int { Int(status >> 56) }
        var code: UInt64 { status >> 24 & 255 }
        var endpoint: UInt32 { UInt32(status >> 48 & 31) }
        var residual: Int { Int(status & 0xff_ffff) }
    }

    private mutating func pop() -> Event? {
        let entry = events + nextEvent * 16
        guard virtio_acquire(entry + 12) & 1 == cycle else { return nil }
        var event = Event()
        VirtioDMA.withBytes(entry, 16) {
            event.pointer = $0.span.littleWord(at: 0)
            event.status = $0.span.littleWord(at: 8)
        }
        nextEvent += 1
        if nextEvent == 256 { nextEvent = 0; cycle ^= 1 }
        virtio_fence()
        address(runtime + 0x38, (events + nextEvent * 16) | 8)
        return event
    }

    private mutating func completion(_ type: UInt64, at address: UInt64) -> Event? {
        let start = clock_ticks()
        for i in 0..<1_000_000 {
            if let event = pop() {
                if event.type == type && event.pointer == address {
                    guard event.code == 1 && (type != 32 || event.residual == 0) else { return nil }
                    return event
                }
                handle(event)
            }
            if i & 255 == 255 && clock_ticks() &- start > SystemInfo.frequency / 2 { break }
            virtio_pause()
        }
        return nil
    }

    private mutating func command(_ kind: UInt32, slot: Int = 0, input: UInt64 = 0) -> Int? {
        let entry = commands + nextCommand * 16
        if nextCommand == 254 {
            trb(commands + 255 * 16, commands, 0, 6 << 10 | 2 | commandCycle)
        }
        trb(entry, input, 0, UInt32(slot) << 24 | kind << 10 | commandCycle)
        nextCommand += 1
        if nextCommand == 255 { nextCommand = 0; commandCycle ^= 1 }
        virtio_fence()
        self[doorbells] = 0
        return completion(33, at: entry)?.slot
    }

    // GET_DESCRIPTOR(Configuration) or SET_CONFIGURATION. Use a separate
    // status stage, with the opposite transfer direction and IOC, for each.
    private mutating func control(_ slot: Int, ring: UInt64, buffer: UInt64,
                                  length: Int = 0, configuration: UInt8 = 0) -> Bool {
        let read = length > 0
        let setup = read ? UInt64(length) << 48 | 0x0200_0680 : UInt64(configuration) << 16 | 0x0900
        trb(ring, setup, 8, (read ? 3 << 16 : 0) | 2 << 10 | 65)
        if read { trb(ring + 16, buffer, UInt32(length), 1 << 16 | 3 << 10 | 1) }
        let status = ring + (read ? 32 : 16)
        trb(status, 0, 0, (read ? 0 : 1 << 16) | 4 << 10 | 33)
        virtio_fence()
        self[doorbells + UInt64(slot) * 4] = 1
        guard let event = completion(32, at: status) else { return false }
        return event.slot == slot && event.endpoint == 1
    }

    private mutating func configure(_ slot: Int, port: UInt64, speed: UInt64) -> USBEndpoint? {
        let pages = contexts + UInt64(slot) * 0x10000
        let input = pages + 4096, ring = pages + 8192, buffer = pages + 12288
        let interrupt = pages + 16384
        let context = input + contextSize
        let controlEP = context + contextSize
        let route = speed << 20 | port << 48
        write(contexts + UInt64(slot) * 8, pages)
        write(input, 3 << 32)
        write(context, route | 1 << 27)
        let maxPacket: UInt64 = speed == 4 ? 512 : speed == 3 ? 64 : 8
        write(controlEP, ((maxPacket << 16) | 4 << 3 | 6) << 32)
        write(controlEP + 8, ring | 1)
        write(controlEP + 16, 8)
        guard command(11, slot: slot, input: input) == slot,
              control(slot, ring: ring, buffer: buffer, length: 9) else { return nil }
        var length = 0
        VirtioDMA.withBytes(buffer, 9) { length = Int($0[2]) + Int($0[3]) * 256 }
        guard (9...512).contains(length) else { return nil }
        VirtioDMA.withBytes(buffer, length) { $0.update(repeating: 0) }
        guard control(slot, ring: ring + 48, buffer: buffer, length: length) else { return nil }
        var endpoint: USBEndpoint?
        var mass: USBStorageInterface?
        VirtioDMA.withBytes(buffer, length) {
            endpoint = USBEndpoint($0.span)
            mass = USBStorageInterface($0.span, speed: speed)
        }
        if let mass {
            let rx = UInt64(mass.input) * 2 + 1, tx = UInt64(mass.output) * 2
            write(input, (1 | 1 << rx | 1 << tx) << 32)
            write(context, route | max(rx, tx) << 27)
            for i in 0..<2 {
                let ep = context + (i == 0 ? rx : tx) * contextSize
                let kind: UInt64 = i == 0 ? 6 : 2
                write(ep, ((UInt64(mass.packet) << 16) | kind << 3 | 6) << 32)
                write(ep + 8, (pages + (i == 0 ? 16384 : 20480)) | 1)
                write(ep + 16, 512)
            }
            guard command(12, slot: slot, input: input) == slot,
                  control(slot, ring: ring + 96, buffer: buffer, configuration: mass.configuration)
            else { return nil }
            storage[slot] = Bulk(endpoints: mass)
            probe(slot)
            return nil
        }
        guard let endpoint, speed != 3 || endpoint.interval <= 16 else { return nil }
        let dci = UInt64(endpoint.number) * 2 + 1
        let packet = UInt64(endpoint.packet)
        let period = speed == 3 ? Int(endpoint.interval) - 1 : 10 - endpoint.interval.leadingZeroBitCount
        let ep = context + dci * contextSize
        write(input, (1 | 1 << dci) << 32)
        write(context, route | dci << 27)
        write(ep, ((packet << 16) | 7 << 3 | 6) << 32 | UInt64(period) << 16)
        write(ep + 8, interrupt | 1)
        write(ep + 16, packet << 16 | packet)
        guard command(12, slot: slot, input: input) == slot,
              control(slot, ring: ring + 96, buffer: buffer, configuration: endpoint.configuration)
        else { return nil }
        devices[slot] = Input(endpoint: endpoint, ring: interrupt, buffer: buffer)
        return endpoint
    }

    mutating func start(_ base: UInt64) -> Bool {
        self.base = base
        op = UInt64(self[0] & 255)
        slots = min(16, Int(self[4] & 255))
        ports = UInt64(self[4] >> 24)
        doorbells = UInt64(self[20] & ~3)
        runtime = UInt64(self[24] & ~31)
        contextSize = self[16] & 4 == 0 ? 32 : 64
        guard (32...256).contains(op), op % 4 == 0, slots > 0, (1...32).contains(ports),
              doorbells >= 0x800, doorbells < 0x3f00, runtime >= 0x800, runtime < 0x3f00,
              self[8] & 0xffe0_0000 == 0, self[op + 8] & 1 != 0 else { return false }
        self[op] = 0
        guard wait(op + 4, 1, 1) else { return false }
        self[op] = 2
        guard wait(op, 2, 0), wait(op + 4, 1 << 11, 0) else { return false }
        VirtioDMA.withBytes(contexts, (slots + 1) * 65536) { $0.update(repeating: 0) }
        write(segments, events)
        write(segments + 8, 256)
        virtio_fence()
        self[op + 0x38] = UInt32(slots)
        address(op + 0x30, contexts)
        address(op + 0x18, commands | 1)
        self[runtime + 0x28] = 1
        address(runtime + 0x38, events)
        address(runtime + 0x30, segments)
        self[op] = 1
        guard wait(op + 4, 1, 0) else { return false }
        attached = true
        for port in 1...ports { scan(port) }
        for slot in 1...slots where devices[slot]?.endpoint.kind == .keyboard { return true }
        return false
    }

    private mutating func scan(_ port: UInt64) {
        let status = op + 0x3f0 + port * 16
        let index = Int(port)
        let old = owner[index]
        let state = self[status]
        if old != 0 {
            if state & 1 != 0 && state & (1 << 17) == 0 { return }
            // Withdraw all aliases before disabling the slot. Recycle
            // DMA pages only after a successful Disable Slot command.
            devices[old] = nil
            storage[old] = nil
            for i in 0..<media.count where media[i]?.slot == old { media[i] = nil }
            guard command(10, slot: old) != nil else { return }
            owner[index] = 0
        }
        self[status] = 0x20200 // PP, acknowledge CSC
        guard state & 1 != 0 else { return }
        if state >> 10 & 15 != 4 || state & 2 == 0 {
            self[status] = 0x210
            guard wait(status, 19, 3) else { return }
        }
        let speed = UInt64(self[status] >> 10 & 15)
        guard (1...4).contains(speed), let slot = command(9), (1...slots).contains(slot) else { return }
        owner[index] = slot
        VirtioDMA.withBytes(contexts + UInt64(slot) * 65536, 65536) { $0.update(repeating: 0) }
        if configure(slot, port: port, speed: speed) != nil { arm(slot) }
    }

    private func arm(_ slot: Int) {
        guard let device = devices[slot] else { return }
        if device.index == 254 {
            // Link back to the first entry, toggling the producer cycle.
            trb(device.ring + 255 * 16, device.ring, 0, 6 << 10 | 2 | device.cycle)
        }
        trb(device.ring + device.index * 16, device.buffer, UInt32(device.endpoint.packet),
            1 << 10 | 36 | device.cycle)
        virtio_fence()
        self[doorbells + UInt64(slot) * 4] = device.dci
    }

    private mutating func handle(_ event: Event) {
        if event.type == 34 {
            let port = event.pointer >> 24 & 255
            if port > 0 && port <= ports { changed |= 1 << port }
            return
        }
        guard event.type == 32, event.slot > 0, event.slot < devices.count,
              var device = devices[event.slot], event.endpoint == device.dci,
              event.pointer == device.ring + device.index * 16 else { return }
        let count = Int(device.endpoint.packet) - event.residual
        guard (event.code == 1 || event.code == 13), count >= 0 else {
            devices[event.slot] = nil
            return
        }
        if count > 0 {
            VirtioDMA.withBytes(device.buffer, count) { device.endpoint.deliver($0.span) }
        }
        device.index += 1
        if device.index == 255 { device.cycle ^= 1; device.index = 0 }
        devices[event.slot] = device
        arm(event.slot)
    }

    mutating func poll() {
        for _ in 0..<32 {
            guard let event = pop() else { break }
            handle(event)
        }
        let mask = changed
        changed = 0
        if mask != 0 {
            for port in 1...ports where mask & (1 << port) != 0 { scan(port) }
        }
    }

    private func payload(_ slot: Int) -> UInt64 { contexts + UInt64(slot) * 65536 + 32768 }

    // Separate producer cycles and dequeue pointers for each bulk endpoint.
    // The data buffer occupies the last 32 KiB of the slot, so a TD never
    // crosses a 64 KiB boundary. Never reuse it after a transport failure.
    private mutating func bulk(_ slot: Int, input: Bool, buffer: UInt64, count: Int) -> Bool {
        guard var b = storage[slot], !b.offline else { return false }
        let ring = payload(slot) - (input ? 16384 : 12288)
        let endpoint = input ? UInt32(b.endpoints.input) * 2 + 1 : UInt32(b.endpoints.output) * 2
        let cursor = input ? b.receive : b.send
        let index = UInt64(cursor % 255)
        let cycle = UInt32(cursor < 255 ? 1 : 0)
        if index == 254 { trb(ring + 255 * 16, ring, 0, 6 << 10 | 2 | cycle) }
        let entry = ring + index * 16
        trb(entry, buffer, UInt32(count), 1 << 10 | 36 | cycle)
        virtio_fence()
        self[doorbells + UInt64(slot) * 4] = endpoint
        guard let done = completion(32, at: entry), done.slot == slot, done.endpoint == endpoint else {
            storage[slot]?.offline = true
            return false
        }
        if input { b.receive = (cursor + 1) % 510 }
        else { b.send = (cursor + 1) % 510 }
        storage[slot] = b
        return true
    }

    private mutating func scsi(_ slot: Int, _ operation: USBStorageCommand.Operation,
                               lba: UInt64 = 0, count: Int = 0) -> Bool? {
        guard storage[slot]?.offline == false else { return nil }
        tag = tag == .max ? 1 : tag + 1
        guard let c = USBStorageCommand(operation, tag: tag, lba: lba, count: count) else { return nil }
        let data = payload(slot), wrapper = data - 8192
        VirtioDMA.withBytes(wrapper, 31) { c.encode(&$0) }
        guard bulk(slot, input: false, buffer: wrapper, count: 31),
              c.length == 0 || bulk(slot, input: c.input, buffer: data, count: c.length),
              bulk(slot, input: true, buffer: wrapper + 64, count: 13) else { return nil }
        var result: Bool?
        VirtioDMA.withBytes(wrapper + 64, 13) { result = c.status($0.span) }
        if result == nil { storage[slot]?.offline = true }
        return result
    }

    private mutating func probe(_ slot: Int) {
        var index = 0
        while index < media.count && media[index] != nil { index += 5 }
        guard index < media.count, scsi(slot, .inquiry) == true else { return }
        var direct = false
        VirtioDMA.withBytes(payload(slot), 36) { direct = $0[0] == 0 }
        guard direct else { return }
        if scsi(slot, .capacity) != true {
            guard scsi(slot, .sense) == true, scsi(slot, .capacity) == true else { return }
        }
        var length: UInt64?
        VirtioDMA.withBytes(payload(slot), 8) { length = USBStorageCommand.capacity($0.span) }
        guard let length, scsi(slot, .read, count: 512) == true else { return }
        serial &+= 1
        let disk = USBMedia(unit: index / 5, slot: slot, generation: serial, start: 0,
                            sectors: length, slice: 0)
        media[index] = disk
        VirtioDMA.withBytes(payload(slot), 512) { mbr in
            for i in 1...4 { media[index + i] = disk.partition(mbr.span, i) }
        }
        Console.write("USB storage attached, sectors ")
        Console.hex(length)
        Console.write("\n")
    }

    private func present(_ disk: USBMedia) -> Bool {
        media[disk.unit * 5 + disk.slice] == disk && storage[disk.slot]?.offline == false
    }

    mutating func read(_ disk: USBMedia, offset: UInt64, into bytes: inout MutableSpan<UInt8>) -> Bool {
        guard present(disk), let lba = disk.lba(offset, count: bytes.count),
              scsi(disk.slot, .read, lba: lba, count: bytes.count) == true else { return false }
        VirtioDMA.withBytes(payload(disk.slot), bytes.count) { data in
            for i in 0..<data.count { bytes[i] = data[i] }
        }
        return true
    }

    mutating func write(_ disk: USBMedia, offset: UInt64, bytes: Span<UInt8>) -> Bool {
        guard present(disk), bytes.count <= 32768, let lba = disk.lba(offset, count: bytes.count) else { return false }
        VirtioDMA.withBytes(payload(disk.slot), bytes.count) { data in
            for i in 0..<data.count { data[i] = bytes[i] }
        }
        return scsi(disk.slot, .write, lba: lba, count: bytes.count) == true
    }

    mutating func sync(_ disk: USBMedia) -> Bool {
        present(disk) && scsi(disk.slot, .sync) == true
    }
}
#endif
