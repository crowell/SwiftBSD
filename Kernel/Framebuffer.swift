#if GRAPHICS && FRAMEBUFFER
// FreeBSD sys/sys/fbio.h and sys/dev/vt/hw/fb/vt_fb.c. The Xorg scfb
// module uses its VT descriptor for both FBIOGTYPE and mmap(2).
enum Framebuffer {
    struct Surface {
        let base, width, height, stride: UInt64
        let rgb: Bool
        var size: UInt64 { stride * height }
    }
    #if GOP
    private static let surface = unsafe VideoConsole.video
    #else
    private static let surface: Surface? = Surface(base: display_frame(), width: UInt64(DisplayHardware.width),
        height: UInt64(DisplayHardware.height), stride: UInt64(DisplayHardware.width * 4), rgb: false)
    #endif

    // Never expose pages beyond the scanout, including DMA queues or
    // registers that may share the same PCI BAR.
    struct Mapping {
        let start: UInt64
        let count: UInt64
        let protection: UInt64
        let writable: Bool

        init?(offset: UInt64, count: UInt64, protection: UInt64, writable: Bool, drm: Bool = false) {
            #if arch(arm64) && XFCE && !GOP
            if drm {
                guard writable, protection == 1 || protection == 3,
                      let address = KMS.mapping(offset, count) else { return nil }
                start = address
                self.count = count
                self.protection = protection
                self.writable = true
                return
            }
            #endif
            guard Framebuffer.available, let surface, offset & 4095 == 0,
                  offset < surface.size, count > 0, count <= surface.size - offset,
                  protection == 1 || (writable && protection == 3) else { return nil }
            self.start = surface.base + offset
            self.count = count
            self.protection = protection
            self.writable = writable
        }
    }

    // Single CPU. Only bootstrap and synchronous syscall handlers touch
    // this state, with interrupts masked. No callbacks may reschedule.
    private struct State {
        var attached = false
        #if !GOP
        var input = DisplayInput()
        #endif
        var vt = VideoTerminal()
        var owner: Int?
        var mouse = SystemMouse()
        #if GOP
        var lastKeyPoll: UInt64 = 0
        mutating func scan(_ byte: UInt8) {
            if vt.controller != nil { vt.scan(byte) }
            else { VideoConsole.scan(byte) }
        }
        #endif
    }
    private nonisolated(unsafe) static var state = State()
    private static func access<T>(_ body: (inout State) -> T) -> T {
        unsafe body(&state)
    }

    static var available: Bool { access { $0.attached } }

    static func start() {
        #if GOP && NATIVE_DISK && !XFCE
        // The EFI text console can draw into modes whose final partial
        // page must never be mapped into a user process (e.g. 800x600).
        // Its USB keyboard must remain usable even without /dev/fb0.
        _ = USBHost.start()
        #endif
        guard let surface, surface.base != 0, surface.base & 4095 == 0,
              surface.size > 0, surface.size & 4095 == 0 else { return }
        #if GOP
        access { $0.attached = true }
        Console.write("FreeBSD /dev/fb0 EFI GOP online\n")
        #else
        guard surface.size == 3_145_728, surface.base < display_dma(),
              display_dma() - surface.base == surface.size,
              DisplayHardware.attach() else {
            Console.write("Framebuffer unavailable, using serial\n")
            return
        }
        let input = access { state in
            state.attached = true
            return state.input.start()
        }
        #if arch(arm64) && NATIVE_DISK && !XFCE
        VideoConsole.start(physical: surface.base, width: Int(surface.width), height: Int(surface.height),
                           stride: Int(surface.stride / 4), flags: 2)
        #endif
        Console.write("FreeBSD /dev/fb0 1024x768 XRGB8888 online\n")
        #if NATIVE_DISK && !XFCE
        let keyboard = USBHost.start()
        #else
        let keyboard = false
        #endif
        if !input && !keyboard { Console.write("Framebuffer input incomplete\n") }
        #endif
    }

    static func number(_ argument: UInt64, _ value: UInt64, bytes: UInt64 = 4) -> ResultCode {
        UserSpace.write(argument, bytes) { data in
            for i in 0..<data.count { data[i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
        } ? .value(0) : .error(14)
    }

    static func ioctl(_ command: UInt64, _ argument: UInt64) -> ResultCode {
        guard available, let surface else { return .error(6) }
        switch command {
        case 0x4018_4600, 0x400c_4674: // FBIOGTYPE, FBIO_GETRGBOFFS
            let type = command == 0x4018_4600
            let words: InlineArray<6, UInt64> = [
                type ? 7 : (surface.rgb ? 0 : 16), // FBTYPE_MEMCOLOR or red offset
                type ? surface.height : 8,
                type ? surface.width : (surface.rgb ? 16 : 0), 32, 0, surface.size
            ]
            return UserSpace.write(argument, type ? 24 : 12) { data in
                for i in 0..<data.count {
                    data[i] = UInt8(truncatingIfNeeded: words[i / 4] >> (8 * (i % 4)))
                }
            } ? .value(0) : .error(14)
        case 0x4004_466b: return number(argument, 0) // FBIO_GETWINORG
        case 0x4008_466d: return number(argument, 0, bytes: 8) // FBIO_GETDISPSTART
        case 0x4004_466f: return number(argument, surface.stride) // FBIO_GETLINEWIDTH
        default: return .error(25) // no palette, power management or mode setting
        }
    }

    static func vtClose(_ slot: Int) {
        access { state in
            if state.vt.controller == slot {
                state.vt = VideoTerminal()
                #if NATIVE_DISK && !XFCE
                VideoConsole.selectVT(graphics: false, keyboard: false)
                #endif
            }
        }
    }

    static func vtIoctl(_ command: UInt64, _ argument: UInt64, slot: Int, writable: Bool) -> ResultCode {
        if command & 0xff00 == 0x4600 {
            guard access({ $0.vt.graphics }) else { return .error(25) }
            return ioctl(command, argument)
        }
        return access { state in
            let result = state.vt.ioctl(command, argument, slot: slot, writable: writable)
            #if NATIVE_DISK && !XFCE
            VideoConsole.selectVT(graphics: state.vt.graphics, keyboard: state.vt.controller != nil)
            #endif
            return result
        }
    }

    static func canMap(_ slot: Int) -> Bool {
        access { $0.vt.graphics && $0.vt.controller == slot }
    }

    static func mouseOpen(_ slot: Int) -> Bool {
        access { state in
            guard state.owner == nil else { return false }
            #if GOP
            if let surface {
                state.mouse.setScreen(width: Int(surface.width), height: Int(surface.height))
            }
            if VideoConsole.hasPS2 { PS2Controller.mouse(enable: true) { state.scan($0) } }
            #endif
            state.owner = slot
            return true
        }
    }

    static func mouseClose(_ slot: Int) {
        access { state in
            if state.owner == slot {
                #if GOP
                if VideoConsole.hasPS2 { PS2Controller.mouse(enable: false) { state.scan($0) } }
                #endif
                state.mouse = SystemMouse()
                state.owner = nil
            }
        }
    }

    static func mouseIoctl(_ command: UInt64, _ address: UInt64) -> ResultCode {
        access { $0.mouse.ioctl(command, address) }
    }

    #if NATIVE_DISK && !XFCE
    static func usbKey(_ code: Int, _ down: Bool) {
        access { state in
            if state.vt.controller != nil { state.vt.key(code, down: down) }
            else { VideoConsole.key(code, down: down) }
        }
    }

    static func usbPointer(_ event: USBPointer) {
        guard let surface else { return }
        access { state in
            if state.owner != nil {
                state.mouse.usb(event, width: Int(surface.width), height: Int(surface.height))
            }
        }
    }
    #endif

    // Poll the attached keyboard and pointer. There is no path to the serial
    // terminal queue, including when a process has both descriptors.
    static func poll() -> Bool {
        let before = access { $0.vt.count + $0.mouse.count }
        #if NATIVE_DISK && !XFCE
        // Completion handlers deliver reports through usbKey/usbPointer,
        // so release exclusive access to the seat while driving the host.
        USBHost.poll()
        #endif
        guard available else { return false }
        #if arch(arm64) && XFCE && !GOP
        if DisplayEvents.poll() { return true }
        #endif
        return access { state in
            #if GOP
            if !VideoConsole.hasPS2 { return before != state.vt.count + state.mouse.count }
            // The controller has a small FIFO. Drain it even while a
            // foreground program has no reader, without doing port I/O
            // on every syscall.
            if state.vt.controller == nil && state.owner == nil {
                let now = clock_ticks()
                guard now &- state.lastKeyPoll >= SystemInfo.frequency / 500 else { return false }
                state.lastKeyPoll = now
            }
            #elseif !(arch(arm64) && NATIVE_DISK && !XFCE)
            guard state.vt.controller != nil || state.owner != nil else { return false }
            #endif
            #if GOP
            for _ in 0..<64 {
                let status = virtio_read8(0x64)
                if status == 0xff || status & 1 == 0 { break }
                let auxiliary = status & 0x20 != 0
                let byte = virtio_read8(0x60)
                if status & 0xc0 != 0 { continue }
                if auxiliary {
                    if state.owner != nil { state.mouse.ps2(byte) }
                } else { state.scan(byte) }
            }
            #else
            #if arch(arm64) && XFCE
            let mode = VirtioGPU.active
            state.mouse.setScreen(width: Int(mode.width), height: Int(mode.height))
            #endif
            var input = state.input
            input.poll({
                #if arch(arm64) && NATIVE_DISK && !XFCE
                if state.vt.controller == nil { VideoConsole.key($0, down: $1); return }
                #endif
                if state.vt.controller != nil { state.vt.key($0, down: $1) }
            }, {
                if state.owner != nil { state.mouse.update($0, $1, $2) }
            })
            state.input = input
            #endif
            return before != state.vt.count + state.mouse.count
        }
    }

    static func ready(mouse: Bool) -> Bool {
        _ = poll()
        return access { mouse ? $0.mouse.count != 0 : $0.vt.count != 0 }
    }

    static func read(_ address: UInt64, _ count: UInt64, mouse: Bool) -> ResultCode {
        if count == 0 { return .value(0) }
        guard count <= Int.max else { return .error(22) }
        _ = poll()
        if mouse { return access { $0.mouse.read(address, count) } }
        guard access({ $0.vt.count != 0 }) else { return .error(35) }
        return access { $0.vt.read(address, Int(count)) }
    }
}

// One physical seat and one VT, numbered from 1 for ioctls. The open
// description owns the graphics lease through dup and fork. A request
// to switch to a different terminal fails, so no release signal is due.
private struct VideoTerminal {
    #if MULTIUSER
    // The stock /etc/ttys requests getty on ttyv0 through ttyv7.
    private static let index: UInt64 = 9 // ttyv8
    #else
    private static let index: UInt64 = 1 // ttyv0
    #endif
    var controller: Int?
    private(set) var graphics = false
    private var mode: UInt64 = 0
    private var raw = false
    // The graphics VT is a byte-stream device. Keep its noncanonical
    // termios separate from the serial/login line. FreeBSD LP64 offsets
    // are four flag words, 20 control characters and two speed words.
    private var termios: InlineArray<44, UInt8> = [
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0x0b, 0, 0, 0, 0, 0, 0,
        4, 255, 255, 127, 23, 21, 18, 8, 3, 28, 26, 25, 17, 19, 22, 15, 1, 0, 20, 255,
        0x80, 0x25, 0, 0, 0x80, 0x25, 0, 0
    ]
    private var translation = DisplayKeyboard()
    private var bytes = InlineArray<256, UInt8>(repeating: 0)
    private var head = 0
    private(set) var count = 0

    mutating func ioctl(_ command: UInt64, _ argument: UInt64, slot: Int, writable: Bool) -> ResultCode {
        switch command {
        case 0x4004_634a: return Framebuffer.number(argument, 0x200) // CONS_GETVERS
        case 0x4004_7601: return Framebuffer.number(argument, controller == nil ? Self.index : UInt64(UInt32.max))
        case 0x4004_7607, 0x4004_7608: return Framebuffer.number(argument, Self.index) // GETACTIVE, GETINDEX
        case 0x2004_7605, 0x2004_7606: // VT_ACTIVATE, VT_WAITACTIVE
            return argument == Self.index || (command == 0x2004_7606 && argument == 0) ? .value(0) : .error(22)
        case 0x4008_7603: return Framebuffer.number(argument, mode, bytes: 8) // VT_GETMODE
        case 0x4004_4b09: return Framebuffer.number(argument, graphics ? 1 : 0) // KDGETMODE
        case 0x4004_4b06: return Framebuffer.number(argument, raw ? 0 : 1) // KDGKBMODE
        case 0x402c_7413: // TIOCGETA
            return UserSpace.write(argument, 44) { output in
                for i in 0..<44 { output[i] = termios[i] }
            } ? .value(0) : .error(14)
        case 0x802c_7414, 0x802c_7415, 0x802c_7416: break
        case 0x8008_7602, 0x2004_4b0a, 0x2004_4b07: break
        default: return .error(25)
        }
        guard writable else { return .error(9) }
        guard controller == nil || controller == slot else { return .error(1) }
        switch command {
        case 0x802c_7414, 0x802c_7415, 0x802c_7416: // TIOCSETA, TIOCSETAW, TIOCSETAF
            return UserSpace.read(argument, 44) { data -> ResultCode in
                // No canonical reader or timed reads on this VT. Xorg
                // uses raw, nonblocking input and a synchronous display.
                guard data[13] & 1 == 0, data[32] <= 1, data[33] == 0 else { return .error(22) }
                let ignoreControl = data[8] & 1 != 0 // CIGNORE
                for i in 0..<44 {
                    if ignoreControl && ((8..<12).contains(i) || i >= 36) { continue }
                    termios[i] = data[i]
                }
                if command == 0x802c_7416 { count = 0 }
                return .value(0)
            } ?? .error(14)
        case 0x8008_7602: // VT_SETMODE
            guard let proposed = UserSpace.read(argument, 8, { data -> UInt64 in
                var value: UInt64 = 0
                for i in 0..<8 { value |= UInt64(data[i]) << (8 * i) }
                return value
            }) else { return .error(14) }
            if proposed & 255 == 0 { mode = 0 }
            else {
                guard proposed & 255 == 1, (1...128).contains((proposed >> 16) & 65535),
                      (1...128).contains((proposed >> 32) & 65535) else { return .error(22) }
                mode = proposed
            }
        case 0x2004_4b0a: // KDSETMODE
            guard argument <= 2 else { return .error(22) }
            graphics = argument == 1
        default: // KDSKBMODE
            guard argument <= 1 else { return .error(22) }
            raw = argument == 0
            translation = DisplayKeyboard()
            count = 0
        }
        controller = graphics || raw || mode != 0 ? slot : nil
        return .value(0)
    }

    private mutating func enqueue(_ input: UInt8) {
        var byte = termios[0] & 0x20 == 0 ? input : input & 127 // ISTRIP
        if byte == 13 {
            if termios[0] & 0x80 != 0 { return } // IGNCR
            if termios[1] & 1 != 0 { byte = 10 } // ICRNL
        } else if byte == 10 && termios[0] & 0x40 != 0 { byte = 13 } // INLCR
        bytes[(head + count) % bytes.count] = byte
        count += 1
    }

    #if GOP
    // The firmware has already selected translated scan set 1. Forward
    // extended make/break sequences byte-for-byte to the raw VT.
    mutating func scan(_ byte: UInt8) {
        if raw {
            if count < bytes.count { enqueue(byte) }
        } else { key(Int(byte & 127), down: byte < 128) }
    }
    #endif

    mutating func key(_ code: Int, down: Bool) {
        if !raw {
            if let byte = translation.translate(code, down: down), count < bytes.count { enqueue(byte) }
            return
        }
        // Translate the extended virtio and USB key codes to set 1 make/break.
        let scan: UInt8
        switch code {
        case 1...83, 86...88: scan = UInt8(code)
        case 96: scan = 0x1c
        case 97: scan = 0x1d
        case 98: scan = 0x35
        case 100: scan = 0x38
        case 102...111:
            let table: InlineArray<10, UInt8> = [71, 72, 73, 75, 77, 79, 80, 81, 82, 83]
            scan = table[code - 102]
        case 125...127: scan = UInt8(code - 34)
        default: return
        }
        guard count <= bytes.count - (code >= 96 ? 2 : 1) else { return }
        if code >= 96 { enqueue(0xe0) }
        enqueue(scan | (down ? 0 : 0x80))
    }

    mutating func read(_ destination: UInt64, _ limit: Int) -> ResultCode {
        let n = min(limit, count)
        guard UserSpace.write(destination, UInt64(n), { data in
            for i in 0..<n { data[i] = bytes[(head + i) % bytes.count] }
        }) else { return .error(14) }
        count -= n
        head = (head + n) % bytes.count
        return .value(UInt64(n))
    }
}
#endif
