#if GRAPHICS && !GOP
// One desktop, polled by the single-CPU scheduler. Interrupt handlers
// never touch state and the callbacks below never suspend or reenter it.
enum Display {
    private struct State {
        var input = DisplayInput()
        var desk = DisplayDesktop()
        var active = false
        var start: UInt64 = 0
        var epoch: UInt64 = 0
        var last: UInt64 = 0
    }

    private nonisolated(unsafe) static var state = State()
    private static func access<T>(_ body: (inout State) -> T) -> T {
        unsafe body(&state)
    }

    static func start() {
        guard DisplayHardware.attach() else { Console.write("No ramfb, using serial\n"); return }
        access { state in
            if !state.input.start() { Console.write("Display input incomplete, serial active\n") }
            state.start = clock_ticks()
            #if arch(x86_64)
            state.epoch = SystemInfo.unixSeconds(clock_rtc()) ?? 0
            #else
            state.epoch = clock_rtc()
            #endif
            state.active = true
            state.desk.paint(seconds: 0, time: state.epoch)
        }
        Console.write("Desktop 1024x768 online\n")
    }

    // The scheduler identifies a successful root login and the end of that
    // login shell. No keystroke or byte of terminal output grants access.
    static func rootSession(_ active: Bool) {
        access { state in
            state.desk.session(active)
        }
    }

    static func tick() {
        access { state in
            guard state.active else { return }
            let now = clock_ticks()
            let hz = max(1, SystemInfo.frequency)
            guard now &- state.last >= hz / 60 else { return }
            state.last = now
            #if MULTIUSER && STORAGE
            if state.desk.notes.service() { state.desk.dirty = true }
            #endif
            state.input.poll({ state.desk.key($0, down: $1) }, { state.desk.mouse($0, $1, $2) })
            let seconds = (now &- state.start) / hz
            state.desk.paint(seconds: seconds, time: state.epoch &+ seconds)
        }
    }

    static func write(_ byte: UInt8) {
        uart_write(byte)
        access { state in
            guard state.active else { return }
            state.desk.terminal.write(byte)
            if state.desk.windows[0].visible { state.desk.dirty = true }
        }
    }

    static func ready() -> UInt8 {
        access { $0.desk.pending != 0 } ? 1 : uart_ready()
    }

    static func read() -> UInt8 {
        while true {
            if let byte = access({ $0.desk.take() }) { return byte }
            if uart_ready() != 0 { return uart_read() }
            tick()
        }
    }
}

struct DisplayWindow {
    var x, y, w, h: Int
    var visible = true
}

struct DisplayDesktop {
    var terminal = DisplayTerminal()
    private var keyboard = DisplayKeyboard()
    var windows: InlineArray<3, DisplayWindow> = [
        DisplayWindow(x: 44, y: 105, w: 672, h: 450),
        DisplayWindow(x: 392, y: 256, w: 400, h: 318, visible: false),
        DisplayWindow(x: 744, y: 344, w: 242, h: 208)
    ]
    var order: InlineArray<3, Int> = [1, 2, 0]
    var focus = 0
    var dirty = true
    var newWallpaper = true
    var night = false
    var lastSecond: UInt64 = 0
    var pointerX = 729, pointerY = 355
    var oldX = 729, oldY = 355
    private var pressed = false
    private var dragging = false
    private var gripX = 0, gripY = 0

    var notes = DisplayNotes()
    private var queue = InlineArray<256, UInt8>(repeating: 0)
    private var head = 0
    private(set) var pending = 0

    mutating func session(_ active: Bool) {
        notes.session(active)
        if !active {
            windows[1].visible = false
            show(0)
            terminal = DisplayTerminal()
            pending = 0
            head = 0
        }
        dirty = true
    }

    mutating func take() -> UInt8? {
        guard pending > 0 else { return nil }
        let value = queue[head]
        head = (head + 1) % queue.count
        pending -= 1
        return value
    }

    private mutating func enqueue(_ byte: UInt8) {
        guard pending < queue.count else { return }
        queue[(head + pending) % queue.count] = byte
        pending += 1
    }

    private mutating func show(_ index: Int) {
        dirty = true
        if index == 3 {
            night.toggle()
            newWallpaper = true
            return
        }
        windows[index].visible = true
        focus = index
        if order[0] == index { order[0] = order[1]; order[1] = order[2] }
        else if order[1] == index { order[1] = order[2] }
        order[2] = index
    }

    private mutating func minimize() {
        if focus < 0 { return }
        windows[focus].visible = false
        dirty = true
        focus = -1
        for i in 0..<3 where windows[order[i]].visible { focus = order[i] }
        if focus >= 0 { show(focus) }
    }

    mutating func mouse(_ x: Int, _ y: Int, _ down: Bool) {
        pointerX = x
        pointerY = y
        if !down { pressed = false; dragging = false; return }
        if pressed {
            if dragging && focus >= 0 {
                let win = windows[focus]
                windows[focus].x = min(1020 - win.w, max(4, x - gripX))
                windows[focus].y = min(666 - win.h, max(42, y - gripY))
                dirty = true
            }
            return
        }
        pressed = true
        if y >= 681 && y < 745 && x >= 228 && x < 796 {
            let app = (x - 228) / 142
            if app == focus { minimize() } else { show(app) }
            return
        }
        for n in 0..<3 {
            let index = order[2 - n]
            let win = windows[index]
            let dx = x - win.x, dy = y - win.y
            if !win.visible || dx < 0 || dy < 0 || dx >= win.w || dy >= win.h { continue }
            show(index)
            if dy < 40 {
                if dx >= win.w - 40 { minimize() }
                else if index == 1 && dx >= win.w - 123 && notes.canSave {
                    notes.requestSave()
                } else { dragging = true; gripX = dx; gripY = dy }
            } else if index == 1 {
                notes.move((dx - 16) / 8, (dy - 53) / 20)
            }
            return
        }
    }

    mutating func key(_ code: Int, down: Bool) {
        let byte = keyboard.translate(code, down: down)
        guard down else { return }
        if code >= 59 && code <= 62 {
            dragging = false
            show(code - 59)
            return
        }
        if focus != 0 && code == 1 { show(0); return }
        if focus == 1 {
            notes.edit(code, byte)
            dirty = true
            return
        }
        guard focus == 0 else { return }
        if let byte { enqueue(byte); return }
        let suffix: UInt8
        switch code {
        case 102: suffix = 72
        case 103: suffix = 65
        case 105: suffix = 68
        case 106: suffix = 67
        case 107: suffix = 70
        case 108: suffix = 66
        case 111: suffix = 51
        default: return
        }
        if pending > queue.count - 4 { return }
        enqueue(27)
        enqueue(91)
        enqueue(suffix)
        if code == 111 { enqueue(126) }
    }
}
#endif
