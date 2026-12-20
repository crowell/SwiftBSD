#if arch(arm64) && GRAPHICS && XFCE && FRAMEBUFFER && !GOP
// FreeBSD LP64 drm.h / drm_mode.h, legacy (non-atomic) modesetting.
// A single root-owned X server controls one connector, encoder and CRTC.
// The two scanout slots allow Xorg to prepare a new screen before releasing
// the old one. Neither DMA addresses nor queue pages are user supplied.
enum KMS {
    typealias Mode = VirtioGPU.Mode
    static let bufferBytes: UInt64 = 32 << 20
    static let cursorBytes: UInt64 = 256 << 10
    private static let connector: UInt64 = 1, encoder: UInt64 = 2, crtc: UInt64 = 3

    private struct Request {
        var bytes = InlineArray<104, UInt8>(repeating: 0)

        func get(_ at: Int, _ width: Int = 4) -> UInt64 {
            var n: UInt64 = 0
            for i in 0..<width { n |= UInt64(bytes[at + i]) << (8 * i) }
            return n
        }
        mutating func put(_ at: Int, _ value: UInt64, _ width: Int = 4) {
            for i in 0..<width { bytes[at + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
        }
        mutating func string(_ at: Int, _ text: String) -> Bool {
            let bytes = text.utf8Span.span
            let count = min(get(at, 8), UInt64(bytes.count))
            put(at, UInt64(bytes.count), 8)
            return count == 0 || get(at + 8, 8) == 0 || UserSpace.write(get(at + 8, 8), count) { out in
                for i in 0..<out.count { out[i] = bytes[i] }
            }
        }
        mutating func ids(_ at: Int, _ countAt: Int, _ first: UInt64, _ second: UInt64 = 0) -> Bool {
            let n: UInt64 = (first != 0 ? 1 : 0) + (second != 0 ? 1 : 0)
            let capacity = get(countAt)
            put(countAt, n)
            return n == 0 || capacity < n || UserSpace.write(get(at, 8), n * 4) { out in
                out.put(0, first != 0 ? first : second, width: 4)
                if n == 2 { out.put(4, second, width: 4) }
            }
        }

        // Virtual timings at 60 Hz. Only the active area is scanned out.
        mutating func timing(_ at: Int, _ mode: Mode, preferred: Bool) {
            let w = mode.width, h = mode.height
            for i in 0..<68 { bytes[at + i] = 0 }
            put(at, ((w + 160) * (h + 45) * 60 + 500) / 1000)
            put(at + 4, w, 2)
            put(at + 6, w + 48, 2)
            put(at + 8, w + 80, 2)
            put(at + 10, w + 160, 2)
            put(at + 14, h, 2)
            put(at + 16, h + 3, 2)
            put(at + 18, h + 8, 2)
            put(at + 20, h + 45, 2)
            put(at + 24, 60)
            put(at + 28, 9) // +hsync -vsync
            put(at + 32, preferred ? 72 : 64)
            var p = at + 36
            for i in 0..<2 {
                let n = i == 0 ? w : h
                var divisor: UInt64 = 1000
                while divisor > 0 {
                    if n >= divisor {
                        bytes[p] = 48 + UInt8(n / divisor % 10)
                        p += 1
                    }
                    divisor /= 10
                }
                if i == 0 { bytes[p] = 120; p += 1 }
            }
        }

        mutating func modes() -> Bool {
            let preferred = VirtioGPU.preferred
            let list: InlineArray<7, Mode> = [preferred, .initial, Mode(width: 800, height: 600),
                Mode(width: 1280, height: 720), Mode(width: 1280, height: 960),
                Mode(width: 1600, height: 900), Mode(width: 1920, height: 1080)]
            var count = 1
            for i in 1..<list.count where list[i] != preferred { count += 1 }
            let capacity = get(32)
            put(32, UInt64(count))
            if capacity < count { return true }
            return UserSpace.write(get(8, 8), UInt64(count * 68)) { out in
                var at = 0
                var item = Request()
                for i in 0..<list.count where i == 0 || list[i] != preferred {
                    item.timing(0, list[i], preferred: i == 0)
                    for j in 0..<68 { out[at + j] = item.bytes[j] }
                    at += 68
                }
            }
        }
    }

    private struct Buffer {
        var mode = Mode.initial
        var handle: UInt64 = 0
        var fb: UInt64 = 0
        var length: UInt64 { (mode.size + 4095) & ~4095 }
        var offset: UInt64 { handle * KMS.bufferBytes }
    }

    private struct Card {
        var base: UInt64 = 0
        var owner: Int?
        var master = false
        var buffers = InlineArray<3, Buffer>(repeating: Buffer())
        var current: UInt64 = 0
        var sequence: UInt64 = 16

        mutating func next() -> UInt64 {
            sequence = sequence == 0x7fff_ffff ? 16 : sequence + 1
            return sequence
        }
        func lookup(_ id: UInt64, fb: Bool = false) -> Int? {
            guard id != 0 else { return nil }
            for i in 0..<buffers.count where (fb ? buffers[i].fb : buffers[i].handle) == id { return i }
            return nil
        }
        mutating func disable() -> Bool {
            if current == 0 { return true }
            guard VirtioGPU.select(1, .initial) else { return false }
            current = 0
            return true
        }
        mutating func destroy(_ i: Int) -> Bool {
            if current != 0 && current == buffers[i].fb && !disable() { return false }
            guard VirtioGPU.destroy(UInt64(i + 2)) else { return false }
            buffers[i] = Buffer()
            return true
        }
        mutating func close(_ slot: Int) {
            guard slot == owner else { return }
            for i in 0..<buffers.count where buffers[i].handle != 0 { _ = destroy(i) }
            owner = nil
            master = false
        }

        mutating func query(_ cmd: UInt64, _ r: inout Request) -> UInt64 {
            switch cmd {
            case 0xc0406400: // VERSION
                r.put(0, 1); r.put(4, 0); r.put(8, 0)
                guard r.string(16, "virtio_gpu"), r.string(32, ""), r.string(48, "VirtIO GPU 2D") else { return 14 }
            case 0xc0106401: // GET_UNIQUE
                if !r.string(0, "platform:virtio-gpu") { return 14 }
            case 0xc0106407: // SET_VERSION
                r.put(0, 1); r.put(4, 4); r.put(8, 1); r.put(12, 0)
            case 0xc010640c: // GET_CAP
                switch r.get(0, 8) {
                case 1, 4: r.put(8, 1, 8) // DUMB_BUFFER, PREFER_SHADOW
                case 3: r.put(8, 24, 8)
                case 2, 5, 6, 7, 0x10, 0x11, 0x12, 0x13, 0x14: r.put(8, 0, 8)
                default: return 22
                }
            case 0x8010640d: return 22 // no atomic, universal planes or stereo
            case 0xc04064a0: // GETRESOURCES
                guard r.ids(0, 32, buffers[0].fb, buffers[1].fb),
                      r.ids(8, 36, crtc), r.ids(16, 40, connector), r.ids(24, 44, encoder) else { return 14 }
                r.put(48, 640); r.put(52, 3840); r.put(56, 480); r.put(60, 2160)
            case 0xc06864a1: // GETCRTC
                guard r.get(12) == crtc else { return 2 }
                r.put(16, current); r.put(20, 0); r.put(24, 0); r.put(28, 0)
                r.put(32, current == 0 ? 0 : 1)
                if current != 0 { r.timing(36, VirtioGPU.active, preferred: false) }
            case 0xc01464a6: // GETENCODER
                guard r.get(0) == encoder else { return 2 }
                r.put(4, 5); r.put(8, current == 0 ? 0 : crtc); r.put(12, 1); r.put(16, 1)
            case 0xc05064a7: // GETCONNECTOR
                guard r.get(48) == connector else { return 2 }
                guard r.ids(0, 40, encoder), r.modes() else { return 14 }
                r.put(36, 0); r.put(44, current == 0 ? 0 : encoder)
                r.put(52, 15); r.put(56, 1); r.put(60, 1)
                r.put(64, 0); r.put(68, 0); r.put(72, 1); r.put(76, 0)
            case 0xc01064b5: // GETPLANERESOURCES, no legacy overlay planes
                r.put(8, 0)
            case 0xc02064b9: // OBJ_GETPROPERTIES, no optional properties
                let id = r.get(20), type = r.get(24)
                guard (id == crtc && type == 0xcccccccc) ||
                      (id == connector && type == 0xc0c0c0c0) ||
                      (id == encoder && type == 0xe0e0e0e0) else { return 2 }
                r.put(16, 0)
            case 0xc01c64ad: // GETFB
                guard let i = lookup(r.get(0), fb: true) else { return 2 }
                let mode = buffers[i].mode
                r.put(4, mode.width); r.put(8, mode.height); r.put(12, mode.width * 4)
                r.put(16, 32); r.put(20, 24); r.put(24, 0)
            default: return 25
            }
            return 0
        }

        // Coalesce the Xorg shadow damage into one rectangular upload.
        // The GPU reads the actual pixels from the active dumb buffer.
        // Copy/fill annotations require no emulation on the host.
        func dirty(_ r: Request) -> UInt64 {
            guard let i = lookup(r.get(0), fb: true) else { return 2 }
            let mode = buffers[i].mode
            let count = r.get(12)
            guard count <= 256, r.get(4) & ~3 == 0 else { return 22 }
            var x: UInt64 = 0, y: UInt64 = 0, right = mode.width, bottom = mode.height
            if count != 0 {
                let ok = UserSpace.read(r.get(16, 8), count * 8) { clips in
                    x = mode.width
                    y = mode.height
                    right = 0
                    bottom = 0
                    func coordinate(_ at: Int) -> UInt64 {
                        UInt64(clips[at]) | UInt64(clips[at + 1]) << 8
                    }
                    for j in 0..<Int(count) {
                        let x1 = coordinate(j * 8), y1 = coordinate(j * 8 + 2)
                        let x2 = coordinate(j * 8 + 4), y2 = coordinate(j * 8 + 6)
                        guard x1 < x2, y1 < y2, x2 <= mode.width, y2 <= mode.height else { return false }
                        x = min(x, x1)
                        y = min(y, y1)
                        right = max(right, x2)
                        bottom = max(bottom, y2)
                    }
                    return true
                }
                guard let ok else { return 14 }
                if !ok { return 22 }
            }
            if current != buffers[i].fb { return 0 }
            return VirtioGPU.damage(x, y, right - x, bottom - y) ? 0 : 5
        }

        mutating func ioctl(_ cmd: UInt64, _ r: inout Request, _ slot: Int, _ writable: Bool) -> UInt64 {
            if cmd == 0x2000641e { // SET_MASTER
                guard writable, owner == nil || owner == slot else { return 16 }
                owner = slot
                master = true
                return 0
            }
            if cmd == 0x2000641f { // DROP_MASTER
                guard owner == slot else { return 13 }
                master = false
                return 0
            }
            if cmd == 0xc06864a2 && !master { return 13 }
            switch cmd {
            case 0xc02064b2, 0xc01064b3, 0xc00464b4, 0xc01c64ae, 0xc00464af, 0xc06864a2, 0xc01864b1:
                guard writable && owner == slot else { return 13 }
            default: return query(cmd, &r)
            }
            switch cmd {
            case 0xc02064b2: // CREATE_DUMB
                let mode = Mode(width: r.get(4), height: r.get(0))
                guard mode.width > 0, mode.width <= 3840, mode.height > 0, mode.height <= 2160,
                      r.get(8) == 32, r.get(12) == 0, mode.size <= KMS.bufferBytes else { return 22 }
                // Xorg probes a hardware cursor buffer even with SWcursor.
                // Keep that allocation separate during a live mode change.
                let i = mode.size <= KMS.cursorBytes && buffers[2].handle == 0
                    ? 2 : (buffers[0].handle == 0 ? 0 : 1)
                guard buffers[i].handle == 0 else { return 12 }
                let address = base + UInt64(i) * KMS.bufferBytes
                let b = Buffer(mode: mode, handle: next())
                UserSpace.clearScanout(address, b.length)
                guard VirtioGPU.create(UInt64(i + 2), mode, address) else { return 5 }
                buffers[i] = b
                r.put(16, b.handle); r.put(20, mode.width * 4); r.put(24, b.length, 8)
            case 0xc01064b3: // MAP_DUMB
                guard let i = lookup(r.get(0)) else { return 2 }
                r.put(8, buffers[i].offset, 8)
            case 0xc00464b4: // DESTROY_DUMB
                guard let i = lookup(r.get(0)) else { return 2 }
                if !destroy(i) { return 5 }
            case 0xc01c64ae: // ADDFB
                guard let i = lookup(r.get(24)) else { return 2 }
                let mode = buffers[i].mode
                guard i < 2, buffers[i].fb == 0, mode.width == r.get(4), mode.height == r.get(8),
                      r.get(12) == mode.width * 4, r.get(16) == 32, r.get(20) == 24 else { return 22 }
                let id = next()
                buffers[i].fb = id
                r.put(0, id)
            case 0xc00464af: // RMFB
                guard let i = lookup(r.get(0), fb: true) else { return 2 }
                if current == r.get(0) && !disable() { return 5 }
                buffers[i].fb = 0
            case 0xc06864a2: // SETCRTC
                guard r.get(12) == crtc else { return 2 }
                if r.get(32) == 0 && r.get(8) == 0 { return disable() ? 0 : 5 }
                guard let i = lookup(r.get(16), fb: true), r.get(8) == 1, r.get(32) == 1,
                      r.get(20, 8) == 0 else { return 22 }
                guard let valid = UserSpace.read(r.get(0, 8), 4, {
                    $0[0] == 1 && $0[1] == 0 && $0[2] == 0 && $0[3] == 0
                }) else { return 14 }
                let mode = buffers[i].mode
                guard valid, mode.width == r.get(40, 2), mode.height == r.get(50, 2) else { return 22 }
                guard VirtioGPU.select(UInt64(i + 2), mode) else { return 5 }
                current = buffers[i].fb
            case 0xc01864b1: return dirty(r)
            default: return 25
            }
            return 0
        }
    }

    private nonisolated(unsafe) static var card = Card()
    static var available: Bool { unsafe card.base != 0 && VirtioGPU.available }

    static func start() {
        if let address = UserSpace.reserveScanouts() {
            unsafe card.base = address
            Console.write("DRM /dev/dri/card0 online\n")
        }
    }

    // The first writable primary-node opener implicitly becomes DRM master.
    static func open(_ slot: Int) {
        if unsafe card.owner == nil {
            unsafe card.owner = slot
            unsafe card.master = true
        }
    }
    static func owns(_ slot: Int) -> Bool { unsafe card.owner == slot }
    static func close(_ slot: Int) { unsafe card.close(slot) }

    static func mapping(_ offset: UInt64, _ count: UInt64) -> UInt64? {
        guard available, count > 0, offset % bufferBytes == 0,
              let i = unsafe card.lookup(offset / bufferBytes), count <= (unsafe card.buffers[i].length) else { return nil }
        return unsafe card.base + UInt64(i) * bufferBytes
    }

    static func ioctl(_ command: UInt64, _ arg: UInt64, slot: Int, writable: Bool) -> ResultCode {
        let size = (command >> 16) & 8191
        guard size <= 104 else { return .error(25) }
        if command & 0x40000000 != 0 && !UserSpace.accessible(arg, size, writing: true) { return .error(14) }
        var request = Request()
        if size != 0 {
            guard UserSpace.read(arg, size, { data in
                for i in 0..<data.count { request.bytes[i] = data[i] }
                return true
            }) == true else { return .error(14) }
        }
        let error = unsafe card.ioctl(command, &request, slot, writable)
        #if KMS_TRACE
        Console.write("DRM "); Console.hex(command); Console.write(" -> "); Console.hex(error); Console.write("\n")
        #endif
        if error != 0 { return .error(error) }
        if command & 0x40000000 != 0 && !UserSpace.write(arg, size, { data in
            for i in 0..<data.count { data[i] = request.bytes[i] }
        }) { return .error(14) }
        return .value(0)
    }
}
#endif
