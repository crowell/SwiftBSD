#if NATIVE_DISK && !XFCE && arch(x86_64) && hasFeature(Embedded)
// Q35's integrated ICH9 EHCI controller. Only high-speed, directly
// connected HID interfaces are supported. The PCI owner verifies QEMU's
// controller and maps its BAR before handing it to this polling driver.
struct EHCI {
    private static let frames = VirtioDMA.entropy + (1 << 20)
    private static let control = frames + 4096
    private static let response = frames + 8192
    private static let run: UInt32 = 0x1_0001 // one microframe interrupt threshold
    private static let active: UInt32 = 0x0c80 // active with three error retries
    private static let input: UInt32 = 0x100
    private static let data1: UInt32 = 1 << 31

    private struct Input {
        let endpoint: USBEndpoint
        let address: UInt32
        let period: Int
        var next = 0
    }

    private var op: UInt64 = 0
    private var inputs = InlineArray<6, Input?>(repeating: nil)
    private var count = 0
    private(set) var attached = false

    private func wait(_ offset: UInt64, _ mask: UInt32, _ value: UInt32) -> Bool {
        var timeout = DiskTimeout(1)
        repeat {
            let word = storage_read32(op + offset)
            if word == .max { return false }
            if word & mask == value { return true }
            virtio_pause()
        } while !timeout.expired()
        return false
    }

    private func delay(_ milliseconds: UInt64) -> Bool {
        let start = clock_ticks()
        let ticks = min(SystemInfo.frequency, 16_000_000_000) * milliseconds / 1000
        var timeout = DiskTimeout(1)
        guard ticks != 0 else { return false }
        while clock_ticks() &- start < ticks {
            if timeout.expired() { return false }
            virtio_pause()
        }
        return true
    }

    // Everything is below 4 GiB. Each descriptor is aligned to 64 bytes,
    // each QH to 128 bytes and no individual buffer crosses a page.
    private static func transfer(_ td: UInt64, next: UInt32, data: UInt64, token: UInt32) {
        storage_write32(td, next)
        storage_write32(td + 4, next)
        storage_write32(td + 12, UInt32(data))
        storage_write32(td + 8, token | active)
    }

    private static func head(_ qh: UInt64, link: UInt32, endpoint: UInt32, mask: UInt32, td: UInt64) {
        storage_write32(qh, link)
        storage_write32(qh + 4, endpoint | 0x2000) // high speed
        storage_write32(qh + 8, mask | (1 << 30)) // one transaction
        storage_write32(qh + 16, UInt32(td))
        storage_write32(qh + 20, 1)
    }

    // EP0 has at most three stages. No DMA memory is reused until the
    // controller has acknowledged the asynchronous schedule stopping.
    private func request(_ address: UInt32, _ code: UInt16, value: UInt16, length: Int = 0) -> Bool {
        let qh = Self.control
        let setup = qh + 128, payload = setup + 64, status = payload + 64
        let packet = qh + 512
        guard (0...512).contains(length), wait(4, 1 << 15, 0) else { return false }
        VirtioDMA.withBytes(qh, 1024) { $0.update(repeating: 0) }
        storage_write32(packet, UInt32(code) | UInt32(value) << 16)
        storage_write32(packet + 4, UInt32(length) << 16)
        Self.transfer(setup, next: UInt32(length == 0 ? status : payload), data: packet,
                      token: 8 << 16 | 0x200)
        if length > 0 {
            Self.transfer(payload, next: UInt32(status), data: Self.response,
                          token: Self.data1 | Self.input | UInt32(length) << 16)
        }
        Self.transfer(status, next: 1, data: Self.response,
                      token: Self.data1 | (length == 0 ? Self.input : 0))
        Self.head(qh, link: UInt32(qh) | 2, endpoint: address | 0x4040_c000, mask: 0, td: setup)
        virtio_fence()
        storage_write32(op + 0x18, UInt32(qh))
        storage_write32(op, Self.run | 0x20)
        var timeout = DiskTimeout(1)
        var success = false
        repeat {
            let state = storage_read32(status + 8)
            if state & 0x80 == 0 {
                success = state & 0x78 == 0
                break
            }
            if storage_read32(qh + 24) & 0x40 != 0 { break }
            virtio_pause()
        } while !timeout.expired()
        storage_write32(op, Self.run)
        guard wait(4, 1 << 15, 0), success else { return false }
        virtio_fence()
        return length == 0 || storage_read32(payload + 8) & 0x7fff_00f8 == 0
    }

    private func enumerate(_ address: UInt32) -> USBEndpoint? {
        // SET_ADDRESS, GET_DESCRIPTOR(Configuration), SET_CONFIGURATION.
        // High-speed endpoint zero always uses a 64-byte maximum packet.
        guard request(0, 0x0500, value: UInt16(address)), delay(3),
              request(address, 0x0680, value: 0x0200, length: 9) else { return nil }
        let length = Int(storage_read32(Self.response) >> 16)
        guard (9...512).contains(length),
              request(address, 0x0680, value: 0x0200, length: length) else { return nil }
        var result: USBEndpoint?
        VirtioDMA.withBytes(Self.response, length) { result = USBEndpoint($0.span) }
        guard let endpoint = result, endpoint.interval <= 14,
              request(address, 0x0900, value: UInt16(endpoint.configuration)) else { return nil }
        return endpoint
    }

    private static func queue(_ index: Int) -> UInt64 { frames + UInt64(index + 3) * 4096 }

    // Put the least frequent QH first in a frame. All periods are powers
    // of two, so links always run towards an equal or faster endpoint.
    private func schedule() {
        for i in 0..<count {
            guard let device = inputs[i] else { continue }
            let qh = Self.queue(i)
            let ep = device.endpoint
            let endpoint = UInt32(ep.packet) << 16 | UInt32(ep.number) << 8 | device.address
            let mask: UInt32 = switch ep.interval {
            case 1: 0xff
            case 2: 0x55
            case 3: 0x11
            default: 1
            }
            let link = i == 0 ? 1 : UInt32(Self.queue(i - 1)) | 2
            Self.head(qh, link: link, endpoint: endpoint, mask: mask, td: qh + 128)
            for n in 0..<2 {
                let td = qh + 128 + UInt64(n) * 64
                Self.transfer(td, next: UInt32(td ^ 64), data: td + 256,
                              token: Self.input | UInt32(ep.packet) << 16)
            }
            for frame in stride(from: 0, to: 1024, by: device.period) {
                storage_write32(Self.frames + 4 * UInt64(frame), UInt32(qh) | 2)
            }
        }
        virtio_fence()
        storage_write32(op + 0x14, UInt32(Self.frames))
        storage_write32(op, Self.run | 0x10)
    }

    mutating func start(_ base: UInt64) -> Bool {
        let caps = storage_read32(base)
        let length = UInt64(caps & 255)
        let ports = storage_read32(base + 4) & 15
        guard caps >> 16 == 0x100, length >= 12, length & 3 == 0,
              (1...6).contains(ports), op == 0 else { return false }
        op = base + length
        storage_write32(op + 8, 0)
        storage_write32(op, 0)
        guard wait(4, 0x1000, 0x1000) else { return false }
        storage_write32(op, 2)
        guard wait(0, 2, 0) else { return false }
        VirtioDMA.withBytes(Self.frames, 4096) { $0.update(repeating: 1) }
        VirtioDMA.withBytes(Self.control, 8 * 4096) { $0.update(repeating: 0) }
        storage_write32(op + 8, 0)
        storage_write32(op + 0x10, 0)
        storage_write32(op, Self.run)
        storage_write32(op + 0x40, 1)
        guard wait(4, 0x1000, 0), delay(20) else { return false }
        var keyboard = false
        for i in 0..<ports {
            let port = op + 0x44 + UInt64(i) * 4
            // Power on, reset for at least 50 ms, then wait for recovery.
            guard storage_read32(port) & 0x2011 == 1 else { continue }
            storage_write32(port, 0x1100)
            guard delay(55) else { return false }
            storage_write32(port, 0x1000)
            guard delay(12), storage_read32(port) & 0x2115 == 5,
                  let endpoint = enumerate(i + 1) else {
                storage_write32(port, 0x1000)
                continue
            }
            if case .keyboard = endpoint.kind { keyboard = true }
            let period = 1 << max(0, Int(endpoint.interval) - 4)
            var index = count
            while index > 0, let prior = inputs[index - 1], prior.period > period {
                inputs[index] = prior
                index -= 1
            }
            inputs[index] = Input(endpoint: endpoint, address: i + 1, period: period)
            count += 1
        }
        guard count != 0 else { return false }
        schedule()
        guard wait(4, 0x4000, 0x4000) else { return false }
        attached = true
        return keyboard
    }

    mutating func poll() {
        for i in 0..<count {
            guard var input = inputs[i] else { continue }
            // Each endpoint owns two alternating qTDs. Do not modify a
            // live QH overlay or overwrite an unconsumed report.
            for _ in 0..<2 {
                let td = Self.queue(i) + 128 + UInt64(input.next) * 64
                let state = storage_read32(td + 8)
                if state & 0x80 != 0 { break }
                let residual = Int((state >> 16) & 0x7fff)
                let size = Int(input.endpoint.packet) - residual
                guard state & 0x78 == 0, size >= 0 else {
                    inputs[i] = nil
                    break
                }
                virtio_fence()
                if size > 0 {
                    VirtioDMA.withBytes(td + 256, size) { input.endpoint.deliver($0.span) }
                }
                storage_write32(td + 12, UInt32(td + 256))
                virtio_fence()
                storage_write32(td + 8, Self.active | Self.input | UInt32(input.endpoint.packet) << 16)
                input.next ^= 1
                inputs[i] = input
            }
        }
    }
}
#endif
