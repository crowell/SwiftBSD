// One HTTP request per connection. All parsing and response generation runs
// unprivileged. Only the bundled ELF has access to the network syscalls.
private enum Route { case page, status, on, off, blink, denied, missing, bad }

private func matches(_ data: Span<UInt8>, _ value: StaticString, fold: Bool = false) -> Bool {
    value.withUTF8Buffer { bytes in
        if bytes.count != data.count { return false }
        for i in 0..<bytes.count {
            let c = data[i]
            if unsafe (fold && c >= 65 && c <= 90 ? c + 32 : c) != bytes[i] { return false }
        }
        return true
    }
}

private func hostAllowed(_ host: Span<UInt8>) -> Bool {
    if matches(host, "192.168.7.2") || matches(host, "192.168.7.2:80") { return true }
    // QEMU forwards one explicit loopback port to guest TCP/80.
    guard (11...15).contains(host.count),
          matches(host.extracting(0..<10), "127.0.0.1:") else { return false }
    for i in 10..<host.count where host[i] < 48 || host[i] > 57 { return false }
    return true
}

private func parse(_ bytes: Span<UInt8>) -> Route {
    var pos = 0
    var route = Route.missing
    var host = false, control = false, seenLength = false
    while pos < bytes.count {
        var end = pos
        while end < bytes.count && bytes[end] != 13 {
            if bytes[end] < 32 && bytes[end] != 9 { return .bad }
            end += 1
        }
        guard end + 1 < bytes.count, bytes[end + 1] == 10 else { return .bad }
        let line = bytes.extracting(pos..<end)
        if pos == 0 {
            guard line.count > 9,
                  matches(line.extracting((line.count-9)..<line.count), " HTTP/1.1") ||
                  matches(line.extracting((line.count-9)..<line.count), " HTTP/1.0") else { return .bad }
            let target = line.extracting(0..<(line.count-9))
            if matches(target, "GET /") { route = .page }
            else if matches(target, "GET /api/status") { route = .status }
            else if matches(target, "POST /api/led/on") { route = .on }
            else if matches(target, "POST /api/led/off") { route = .off }
            else if matches(target, "POST /api/led/blink") { route = .blink }
        } else if line.isEmpty {
            if !host { return .denied }
            switch route {
            case .on, .off, .blink: return control ? route : .denied
            default: return route
            }
        } else {
            var colon = 0
            while colon < line.count && line[colon] != 58 {
                guard line[colon] > 32 else { return .bad }
                colon += 1
            }
            guard colon > 0 && colon < line.count else { return .bad }
            let key = line.extracting(0..<colon)
            var start = colon + 1
            while start < line.count && (line[start] == 32 || line[start] == 9) { start += 1 }
            let val = line.extracting(start..<line.count)
            if matches(key, "host", fold: true) {
                guard !host && hostAllowed(val) else { return .denied }
                host = true
            } else if matches(key, "x-swiftbsd", fold: true) {
                guard !control && matches(val, "1") else { return .denied }
                control = true
            } else if matches(key, "content-length", fold: true) {
                guard !seenLength && matches(val, "0") else { return .bad }
                seenLength = true
            } else if matches(key, "transfer-encoding", fold: true) { return .bad }
        }
        pos = end + 2
    }
    return .bad
}

private func taskName(_ kind: UInt32) -> StaticString {
    switch kind {
    case 9: return "idle"
    case 10: return "shell"
    case 11: return "heartbeat"
    case 12: return "spin"
    case 13: return "count"
    case 14: return "sleep"
    case 15: return "blink"
    case 17: return "rescue"
    default: return "httpd"
    }
}

private struct Response {
    // Header, eight task records and 32 RAM files with 63-byte paths.
    var data = InlineArray<4608, UInt8>(repeating: 0)
    var count = 0

    mutating func byte(_ c: UInt8) {
        if count < data.count { data[count] = c; count += 1 }
    }
    mutating func put(_ text: StaticString) {
        text.withUTF8Buffer { bytes in
            for i in 0..<bytes.count { unsafe byte(bytes[i]) }
        }
    }
    mutating func number(_ n: UInt32) {
        if n >= 10 { number(n / 10) }
        byte(48 + UInt8(n % 10))
    }
    mutating func sensor(_ s: inout m_snapshot, audio: Bool) {
        guard (audio ? s.audio_ready : s.imu_ready) != 0 else { put("null"); return }
        byte(91)
        for i in 0..<UInt32(audio ? M_AUDIO_FIELDS : M_IMU_FIELDS) {
            if i != 0 { byte(44) }
            let value = unsafe m_sensor_value(&s, audio ? 1 : 0, i)
            if value < 0 { byte(45) }
            number(value.magnitude)
        }
        byte(93)
    }
    mutating func json() {
        var s = m_snapshot()
        guard unsafe m_snapshot_read(&s) == 0 else { put("{}"); return }
        put("{\"ms\":"); number(s.ms)
        put(",\"led\":"); number(s.led)
        put(",\"adc\":")
        if s.adc < 0 { put("-1") } else { number(UInt32(s.adc)) }
        put(",\"imu\":"); sensor(&s, audio: false)
        put(",\"audio\":"); sensor(&s, audio: true)
        put(",\"rx\":"); number(s.rx)
        put(",\"tx\":"); number(s.tx)
        put(",\"tasks\":[")
        var comma = false
        for i in 0..<UInt32(M_TASK_COUNT) {
            let t = unsafe m_snapshot_task(&s, i)
            if t.kind == 0 { continue }
            if comma { byte(44) }
            comma = true
            put("{\"pid\":"); number(t.pid)
            put(",\"name\":\""); put(taskName(t.kind))
            put("\",\"state\":\""); put(t.sleeping != 0 ? "sleep" : i == 1 ? "running" : "ready")
            put("\",\"runs\":"); number(t.runs)
            put(",\"work\":"); number(t.work); byte(125)
        }
        put("],\"files\":[")
        comma = false
        for i in 0..<UInt32(M_FILE_COUNT) {
            if unsafe m_filename_byte(&s, i, 0) == 0 { continue }
            if comma { byte(44) }
            comma = true
            put("{\"path\":\"")
            // VFS accepts only alphanumerics, slash, period, hyphen and underscore.
            for j in 0..<UInt32(M_PATH_MAX) {
                let c = unsafe m_filename_byte(&s, i, j)
                if c == 0 { break }
                byte(c)
            }
            put("\",\"size\":"); unsafe number(m_filesize(&s, i)); byte(125)
        }
        put("]}")
    }

    mutating func respond(_ route: Route, _ token: UInt32) {
        count = 0
        put("HTTP/1.1 ")
        switch route {
        case .page:
            put("200 OK\r\nContent-Type: text/html; charset=utf-8\r\n")
            put("Content-Security-Policy: default-src 'none'; img-src data:; connect-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'\r\n")
        case .status:
            put("200 OK\r\nContent-Type: application/json\r\n")
        case .on, .off, .blink:
            let value: StaticString = route == .on ? "1" : route == .off ? "0" : "blink"
            let fd = OS.open("/dev/led/red", .write)
            let ok = fd >= 0 && OS.write(fd, value) == Int32(value.utf8CodeUnitCount)
            if fd >= 0 { OS.close(fd) }
            put(ok ? "204 No Content\r\n" : "503 Service Unavailable\r\n")
        case .bad: put("400 Bad Request\r\n")
        case .denied: put("403 Forbidden\r\n")
        case .missing: put("404 Not Found\r\n")
        }
        put("Connection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n")
        if route == .page {
            put("Content-Length: "); number(UInt32(dashboard.utf8CodeUnitCount)); put("\r\n")
        }
        put("\r\n")
        if route == .status { json() }
        let sent = data.span.extracting(0..<count).withUnsafeBufferPointer { buf in
            unsafe send(token, buf, route != .page)
        }
        if sent && route == .page {
            dashboard.withUTF8Buffer { buf in _ = unsafe send(token, buf, true) }
        }
    }
}

private func send(_ token: UInt32, _ buf: UnsafeBufferPointer<UInt8>, _ final: Bool) -> Bool {
    var offset = 0
    while offset < buf.count {
        let size = min(buf.count - offset, Int(M_HTTP_CHUNK))
        let flags = token | (final && offset + size == buf.count ? M_HTTP_FINAL : 0)
        let result = unsafe m_reply(flags, buf.baseAddress!.advanced(by: offset), UInt32(size))
        guard result == Int32(size) else { return false }
        offset += size
    }
    return true
}

@_cdecl("user_main")
func main() -> Int32 {
    var input = InlineArray<1536, UInt8>(repeating: 0)
    var response = Response()
    while true {
        var target = input.mutableSpan
        let token = target.withUnsafeMutableBufferPointer { buf in
            unsafe m_request(buf.baseAddress, UInt32(buf.count))
        }
        if token <= 0 { return 1 }
        response.respond(parse(input.span), UInt32(token))
    }
}
