#if GRAPHICS && !GOP
// The compositor draws into a private full-size buffer. A cursor move
// restores only its previous footprint, without repainting the desktop.
extension DisplayDesktop {
    mutating func paint(seconds: UInt64, time: UInt64) {
        if newWallpaper {
            DisplayHardware.pixels(.wallpaper) { $0.landscape(night) }
            newWallpaper = false
        }
        if seconds != lastSecond {
            if windows[2].visible || time % 60 == 0 { dirty = true }
            lastSecond = seconds
        }
        guard dirty || pointerX != oldX || pointerY != oldY else { return }
        DisplayHardware.pixels(.work) { work in
            if dirty {
                DisplayHardware.pixels(.wallpaper) { source in
                    for i in 0..<work.count { work[i] = source[i] }
                }
                work.topBar(time, focus)
                for k in 0..<3 {
                    let id = order[k]
                    let win = windows[id]
                    if !win.visible { continue }
                    work.panel(win, id, focused: id == focus)
                    switch id {
                    case 0: work.console(win, terminal, focus == id)
                    case 1: work.scratch(win, notes, active: focus == id)
                    default: work.system(win, seconds)
                    }
                }
                work.dock(focus, night)
            }
            DisplayHardware.pixels(.front) { screen in
                if dirty {
                    for i in 0..<screen.count { screen[i] = work[i] }
                } else {
                    for y in oldY..<min(oldY + 24, 768) {
                        let i = y * 1024
                        for x in oldX..<min(oldX + 20, 1024) { screen[i + x] = work[i + x] }
                    }
                }
                screen.arrow(pointerX, pointerY)
            }
        }
        oldX = pointerX
        oldY = pointerY
        dirty = false
    }
}

private extension MutableSpan where Element == UInt32 {
    mutating func pixel(_ x: Int, _ y: Int, _ color: UInt32) {
        if x >= 0 && y >= 0 && x < 1024 && y < 768 { self[y * 1024 + x] = color }
    }

    mutating func rect(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ color: UInt32) {
        let a = max(x, 0), b = min(1024, x + w)
        let top = max(0, y), bottom = min(768, y + h)
        guard a < b && top < bottom else { return }
        for row in top..<bottom {
            let offset = row * 1024
            for i in (offset + a)..<(offset + b) { self[i] = color }
        }
    }

    mutating func circle(_ x: Int, _ y: Int, _ r: Int, _ color: UInt32) {
        var dx = r
        for dy in 0...r {
            while dx * dx + dy * dy > r * r { dx -= 1 }
            rect(x - dx, y + dy, dx * 2 + 1, 1, color)
            if dy > 0 { rect(x - dx, y - dy, dx * 2 + 1, 1, color) }
        }
    }

    mutating func box(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ r: Int, _ color: UInt32) {
        rect(x + r, y, w - 2 * r, h, color)
        rect(x, y + r, r, h - 2 * r, color)
        rect(x + w - r, y + r, r, h - 2 * r, color)
        for i in 0..<4 {
            circle(i & 1 == 0 ? x + r : x + w - r - 1,
                   i & 2 == 0 ? y + r : y + h - r - 1, r, color)
        }
    }

    mutating func glyph(_ x: Int, _ y: Int, _ byte: UInt8, _ color: UInt32, _ scale: Int = 1) {
        if byte <= 32 || byte > 126 { return }
        for i in 0..<2 {
            var rows = DisplayFont.rows[(Int(byte) - 32) * 2 + i]
            for row in 0..<8 {
                if rows >> 56 != 0 {
                    for j in 0..<8 where (rows >> (63 - j)) & 1 != 0 {
                        let dx = x + scale * j, dy = y + scale * (i * 8 + row)
                        if scale == 1 { pixel(dx, dy, color) }
                        else { rect(dx, dy, scale, scale, color) }
                    }
                }
                rows <<= 8
            }
        }
    }

    mutating func text(_ x: Int, _ y: Int, _ value: String, _ color: UInt32, _ scale: Int = 1) {
        let bytes = value.utf8Span.span
        for i in 0..<bytes.count { glyph(x + 8 * i * scale, y, bytes[i], color, scale) }
    }

    mutating func digits(_ x: Int, _ y: Int, _ value: UInt64, _ count: Int,
                         _ color: UInt32, _ scale: Int = 1) {
        var n = value
        for i in 1...count {
            glyph(x + (count - i) * scale * 8, y, 48 + UInt8(n % 10), color, scale)
            n /= 10
        }
    }

    mutating func clock(_ x: Int, _ y: Int, _ seconds: UInt64, _ scale: Int, _ color: UInt32) {
        digits(x, y, seconds / 3600 % 24, 2, color, scale)
        text(x + 16 * scale, y, ":", color, scale)
        digits(x + 24 * scale, y, seconds / 60 % 60, 2, color, scale)
        if scale != 1 {
            text(x + 40 * scale, y, ":", color, scale)
            digits(x + 48 * scale, y, seconds % 60, 2, color, scale)
        }
    }

    mutating func label(_ x: Int, _ y: Int, _ app: Int, _ ink: UInt32) {
        switch app {
        case 0: text(x, y, "Terminal", ink)
        case 1: text(x, y, "Notes", ink)
        case 2: text(x, y, "System", ink)
        case 3: text(x, y, "Night", ink)
        case 4: text(x, y, "Sunset", ink)
        default: text(x, y, "Desktop", ink)
        }
    }

    mutating func topBar(_ time: UInt64, _ focus: Int) {
        rect(0, 0, 1024, 36, 0x121d34)
        rect(0, 36, 1024, 1, 0x53627f)
        for i in 0..<12 {
            rect(18 + i, 24 - i, 4, 2, 0x8df0df)
            rect(30 + i, 13 + i, 4, 2, 0x8df0df)
            if i >= 5 { rect(21 + i, 29 - i, 4, 2, 0x8da4fa) }
        }
        text(56, 10, "SwiftBSD", 0xf0f8ff)
        rect(139, 10, 1, 16, 0x4b5b72)
        label(160, 10, focus, 0xbad6f1)
        #if arch(x86_64)
        text(837, 10, "x86_64", 0xbad6f1)
        #else
        text(845, 10, "ARM64", 0xbad6f1)
        #endif
        rect(903, 10, 1, 16, 0x4b5b72)
        clock(928, 10, time, 1, 0xffffff)
        text(976, 10, "UTC", 0x9cb2ce)
    }

    mutating func panel(_ win: DisplayWindow, _ id: Int, focused: Bool) {
        let x = win.x, y = win.y, w = win.w, h = win.h
        let fill: UInt32 = id == 1 ? 0xfff6db : id == 0 ? 0x101828 : 0x192941
        let header: UInt32 = focused ? 0x344563 : 0x253751
        let accent: UInt32 = id == 0 ? 0x83e5d0 : id == 1 ? 0xffca69 : 0xbdadff
        box(x + 3, y + 7, w, h, 13, 0x112134)
        box(x, y, w, h, 12, focused ? 0x9fbbd5 : 0x617593)
        box(x + 1, y + 1, w - 2, h - 2, 11, fill)
        box(x + 1, y + 1, w - 2, 38, 11, header)
        rect(x + 1, y + 23, w - 2, 16, header)
        circle(x + 20, y + 20, 5, accent)
        label(x + 36, y + 13, id, 0xffffff)
        if id == 0 { text(x + 114, y + 13, "/dev/console", 0xaac1db) }
        rect(x + w - 29, y + 20, 13, 2, 0xd5e6f7)
    }

    mutating func console(_ win: DisplayWindow, _ term: borrowing DisplayTerminal, _ active: Bool) {
        let x = win.x + 16, y = win.y + 52
        for i in 0..<1920 {
            let cell = term.cells[i]
            if cell == 0 { continue }
            glyph(x + i % 80 * 8, y + i / 80 * 16, UInt8(cell & 255), DisplayTerminal.colors[Int(cell >> 8)])
        }
        if active, term.cursor {
            rect(x + min(term.x, 79) * 8, y + term.y * 16 + 14, 8, 2, 0x75ead3)
        }
    }

    mutating func scratch(_ win: DisplayWindow, _ note: borrowing DisplayNotes, active: Bool) {
        let x = win.x + 20, y = win.y + 53
        let tx = win.x + 95, ty = win.y + 13
        switch note.status {
        case .temporary: text(tx, ty, "session only", 0xaac1db)
        case .new: text(tx, ty, "/data/notes.txt", 0xaac1db)
        case .edited: text(tx, ty, "Unsaved changes", 0xffca69)
        case .saved: text(tx, ty, "Saved to /data", 0x86eed5)
        case .failed(16): text(tx, ty, "Changed on disk", 0xffa28c)
        case .failed: text(tx, ty, "Save failed", 0xffa28c)
        case .unavailable(27): text(tx, ty, "File too large", 0xffa28c)
        case .unavailable: text(tx, ty, "File unavailable", 0xffa28c)
        default: text(tx, ty, "Working...", 0xaac1db)
        }
        if note.canSave {
            box(win.x + 276, win.y + 7, 81, 26, 6, 0xffd186)
            text(win.x + 289, ty, "Save ^S", 0x192941)
        }
        for row in 0..<12 { rect(x, y + row * 20 + 16, 360, 1, 0xeedde0) }
        if note.count == 0 { text(x, y, "Type a note...", 0xaf8a55) }
        for row in 0..<note.lines {
            for column in 0..<note.lengths[row] {
                glyph(x + column * 8, y + row * 20, note.bytes[note.starts[row] + column], 0x3d3942)
            }
        }
        if active {
            let caret = note.cursor
            rect(x + caret.column * 8, y + caret.row * 20, 2, 15, 0x9c4019)
        }
    }

    mutating func system(_ win: DisplayWindow, _ seconds: UInt64) {
        let x = win.x + 20, y = win.y
        text(x, y + 55, "UPTIME", 0xa3bcdc)
        clock(x, y + 77, seconds, 2, 0xf5fcff)
        text(x, y + 128, "USER MEMORY", 0xa3bcdc)
        let used = FrameAllocator.capacity - UserSpace.free
        box(x, y + 151, 200, 8, 3, 0x405777)
        rect(x, y + 151, used * 200 / FrameAllocator.capacity, 8, 0x8be7d2)
        digits(x, y + 171, UInt64(used / 256), 3, 0xb6eada)
        text(x + 32, y + 171, "of 256 MiB used", 0xe1ebf8)
    }

    mutating func dock(_ focus: Int, _ night: Bool) {
        box(224, 681, 576, 68, 16, 0x101a2f)
        box(224, 677, 576, 68, 16, 0x526483)
        box(225, 678, 574, 66, 15, 0x17263e)
        for i in 0..<4 {
            let x = 238 + i * 142
            if focus == i { box(x - 3, 685, 128, 52, 11, 0x364c69) }
            let tint: UInt32 = i == 0 ? 0x86eed5 : i == 1 ? 0xffd186 : i == 2 ? 0xc7b8ff : 0xffa28c
            let ink: UInt32 = 0x19334b
            let px = x + 7
            box(px, 695, 32, 32, 8, tint)
            switch i {
            case 0:
                for j in 0..<6 {
                    rect(px + 7 + j, 704 + j, 3, 2, ink)
                    rect(px + 7 + j, 714 - j, 3, 2, ink)
                }
                rect(px + 16, 715, 9, 2, ink)
            case 1:
                for j in 0..<3 { rect(px + 8, 704 + j * 6, j == 2 ? 10 : 16, 2, ink) }
            case 2:
                rect(px + 7, 710, 4, 9, ink)
                rect(px + 14, 702, 4, 17, ink)
                rect(px + 21, 706, 4, 13, ink)
            default:
                circle(px + 16, 711, 9, ink)
                if !night { circle(px + 20, 708, 8, tint) }
            }
            label(x + 50, 694, night && i == 3 ? 4 : i, 0xf3f7ff)
            text(x + 50, 713, "F", tint)
            glyph(x + 58, 713, 49 + UInt8(i), tint)
        }
    }

    mutating func arrow(_ x: Int, _ y: Int) {
        for i in 0..<17 {
            let w = i * 3 / 4
            rect(x, y + i, w + 2, 1, 0x081424)
            if i >= 3 && i < 15 { rect(x + 1, y + i, w - 1, 1, 0xffffff) }
        }
        for i in 0..<10 {
            rect(x + 5 + i / 2, y + 13 + i, 5, 1, 0x081424)
            if i < 9 { rect(x + 6 + i / 2, y + 13 + i, 3, 1, 0xffffff) }
        }
    }

    // The background is generated once per theme. Draw the skyline, then
    // reflect it across the water with a few pixels of horizontal jitter.
    mutating func landscape(_ night: Bool) {
        func mix(_ a: UInt32, _ b: UInt32, _ amount: Int) -> UInt32 {
            let alpha = UInt32(min(256, max(0, amount)))
            let redBlue = (((a & 0xff00ff) * (256 - alpha) + (b & 0xff00ff) * alpha) >> 8) & 0xff00ff
            let green = (((a & 0xff00) * (256 - alpha) + (b & 0xff00) * alpha) >> 8) & 0xff00
            return redBlue | green
        }
        func hash(_ i: Int) -> Int {
            var n = UInt32(truncatingIfNeeded: i) &* 0x45d9f3b
            n = (n ^ n >> 16) &* 0x45d9f3b
            return Int(n ^ n >> 16)
        }
        let zenith: UInt32 = night ? 0x07132d : 0x303d80
        let middle: UInt32 = night ? 0x233d78 : 0xc380aa
        let horizon: UInt32 = night ? 0x63bdc8 : 0xffc28c
        let sun: UInt32 = night ? 0xd0fbff : 0xffebb6
        for y in 0..<520 {
            let sky = y < 210 ? mix(zenith, middle, y * 256 / 210) : mix(middle, horizon, (y - 210) * 256 / 173)
            rect(0, y, 1024, 1, sky)
            if y > 36 && y < 315 {
                for x in 715..<1000 {
                    let distance = (x - 855) * (x - 855) + (y - 171) * (y - 171)
                    if distance < 19600 {
                        let amount = (19600 - distance) / 200
                        pixel(x, y, mix(sky, sun, amount * amount / 125))
                    }
                }
            }
        }
        for i in 0..<(night ? 460 : 100) {
            let x = hash(i) % 1024, y = 38 + hash(i + 137) % 206
            let ink = mix(middle, 0xffffff, hash(i + 69) % 180 + 40)
            pixel(x, y, ink)
            if i % 19 == 0 {
                rect(x - 1, y, 3, 1, ink)
                rect(x, y - 2, 1, 5, ink)
            }
        }
        circle(855, 171, 46, sun)
        if night {
            circle(837, 163, 39, 0x475f86)
            circle(834, 162, 39, 0x3e547c)
        }
        for i in 0..<38 {
            let x = hash(i + 311) % 1152 - 75, y = 175 + hash(i + 91) % 143
            let color = mix(middle, horizon, (y - 155) + 24)
            rect(x, y, 25 + hash(i + 147) % 112, 2, color)
            rect(x + 14, y + 3, 13 + hash(i + 179) % 67, 1, color)
        }
        // Three overlapping ridgelines. The high ridges catch the last
        // light while the trees along the shoreline are in silhouette.
        let far: UInt32 = night ? 0x355683 : 0xa76587
        let mid: UInt32 = night ? 0x21365d : 0x615282
        let near: UInt32 = night ? 0x102340 : 0x303c6a
        let trees: UInt32 = night ? 0x0a1831 : 0x172b4c
        for x in 0..<1024 {
            let ridge = min(84 + abs(x - 864) * 3 / 5, 60 + abs(x - 185) * 2 / 3)
            let jagged = abs(x % 67 - 33) / 3 + abs(x % 27 - 13) / 2 + hash(x / 3) % 4
            let high = min(385, 176 + ridge) + jagged
            let lower = min(442, 299 + min(abs(x - 975), abs(x - 157)) / 3) + jagged / 2
            let low = min(458, 311 + min(x, 1023 - x) / 2) + jagged / 3
            let side = x < 864 && x > 595
            rect(x, high, 1, 520 - high, side ? far : mix(far, mid, 101))
            if high < 293 && abs(x - 864) < 64 {
                let snow = mix(far, sun, side ? 188 : 72)
                rect(x, high, 1, max(0, 304 - high - abs(x % 27 - 14) - hash(x / 2) % 4), snow)
            }
            rect(x, lower, 1, 520 - lower, mid)
            rect(x, low, 1, 520 - low, near)
            let shore = 519 - min(104, max(1, 169 - min(x, 1023 - x)) / 2)
            rect(x, shore, 1, 520 - shore, trees)
            if x % 5 == 0 && (x < 276 || x > 718) {
                pine(x, shore, 13 + hash(x + 42) % 33, trees)
            }
        }
        for y in 520..<768 {
            let dist = y - 520
            let shift = hash(y) % (4 + dist / 4) - (2 + dist / 8)
            let depth = mix(night ? 0x366f8a : 0xdc90a0, 0x17274e, dist)
            for x in 0..<1024 {
                let offset = (519 - dist) * 1024 + max(0, min(1023, x + shift))
                let reflection = self[offset]
                pixel(x, y, mix(reflection, depth, 69 + dist / 2))
            }
            if y % 4 == 0 {
                let glint = mix(depth, sun, hash(y + 643) % 155 + 50)
                rect(852 + shift * 2 - dist / 9, y, 4 + hash(y + 411) % 68, 1, glint)
            }
            for i in 0..<4 {
                let n = hash(i * 123 + y)
                rect(n % 1024, y, (n >> 10) % 95, 1, mix(depth, near, 115 + n % 85))
            }
        }
        let forest: UInt32 = night ? 0x060f24 : 0x0c1c38
        for i in 0..<2 {
            for j in 0..<260 {
                let x = i == 0 ? j : 1023 - j
                let top = 680 + j / 3 - hash(j + i) % 6
                rect(x, top, 1, 768 - top, forest)
                if j % 13 == 0 { pine(x, top + 15, max(16, 121 - j / 2 + hash(x) % 65), forest) }
            }
        }
    }

    mutating func pine(_ x: Int, _ base: Int, _ height: Int, _ color: UInt32) {
        rect(x - 1, base - height, 3, height, color)
        for i in 0..<height {
            let spread = i / 7 + (i % max(3, height / 6)) / 3
            rect(x - spread, base - height + i, spread * 2 + 1, 1, color)
        }
    }
}
#endif
