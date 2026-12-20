// macOS only. See Docs/SwiftBSD-M-ble-test.md. No pairing or third-party libraries.
import CoreBluetooth
import Darwin
import Foundation

struct TestError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

// Optional automation via an explicitly selected USB serial console.
final class Console {
    private let fd: Int32
    private var saved = termios()
    private var restoreRadio = false
    private var usbFailed = false
    private let off = "ble: off, queued 0, dropped 0"

    init(_ path: String) throws {
        guard path.hasPrefix("/dev/cu.usbmodem") || path.hasPrefix("/dev/tty.usbmodem") else {
            throw TestError("Specify a macOS USB serial device, e.g. /dev/cu.usbmodem2101")
        }
        fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { throw TestError("Cannot open \(path): \(String(cString: strerror(errno)))") }
        guard tcgetattr(fd, &saved) == 0 else {
            close(fd)
            throw TestError("Cannot read serial settings on \(path)")
        }
        var raw = saved
        cfmakeraw(&raw)
        guard cfsetspeed(&raw, speed_t(B115200)) == 0, tcsetattr(fd, TCSANOW, &raw) == 0 else {
            close(fd)
            throw TestError("Cannot configure \(path)")
        }
    }

    // A stalled target may still have part of our last line queued. Do not
    // send a cleanup command until the console has returned a full prompt.
    private func transportError(_ cmd: String, _ reason: String, _ data: [UInt8]) -> TestError {
        usbFailed = true
        let tail = String(reflecting: String(decoding: data.suffix(512), as: UTF8.self))
        return TestError("USB \(cmd) failed (\(reason)). Received \(data.count) bytes, tail \(tail). " +
                         "Press reset once to restart the board with BLE off, then wait for USB to return.")
    }

    // The initial USB banner and earlier prompts may arrive in the same read.
    private func command(_ cmd: String, expecting expected: String, trace: Bool = false) throws {
        let bytes = Array((cmd + "\r").utf8)
        let sent = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard sent == bytes.count else {
            let reason = sent < 0 ? String(cString: strerror(errno)) : "short write of \(sent) bytes"
            throw transportError(cmd, reason, [])
        }
        var data = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 512)
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let end = DispatchTime.now() + .seconds(4)
        var steps = 0
        while DispatchTime.now() < end && data.count < 4096 {
            let ready = poll(&pfd, 1, 100)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            if ready < 0 { throw transportError(cmd, "poll failed, \(String(cString: strerror(errno)))", data) }
            guard pfd.revents & Int16(POLLIN) != 0 else {
                throw transportError(cmd, "USB port error, poll flags \(pfd.revents)", data)
            }
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 && (errno == EAGAIN || errno == EINTR) { continue }
            if n < 0 { throw transportError(cmd, "read failed, \(String(cString: strerror(errno)))", data) }
            if n == 0 { throw transportError(cmd, "end of stream", data) }
            data.append(contentsOf: buffer.prefix(n))
            let text = String(decoding: data, as: UTF8.self)
            guard let start = text.range(of: cmd + "\r\n")?.upperBound else { continue }
            let lines = text[start...].components(separatedBy: "\r\n")
            // Print only complete trace lines. Quoting protects the terminal
            // from control characters, even if the reply ends mid-command.
            if trace {
                while steps + 1 < lines.count && lines[steps].hasPrefix("ble step ") {
                    print("USB \(String(reflecting: lines[steps]))")
                    steps += 1
                }
            }
            guard let prompt = lines.firstIndex(where: { $0.hasPrefix("swiftbsd-m# ") }) else { continue }
            guard prompt == steps + 1 && lines[steps] == expected else {
                let reply = lines.prefix(prompt).joined(separator: "\r\n")
                throw TestError("USB \(cmd) returned \(String(reflecting: reply)), expected \(expected)")
            }
            print("USB \(cmd) -> \(expected)")
            return
        }
        throw transportError(cmd, data.count >= 4096 ? "reply too large" : "4 second timeout", data)
    }

    func start(trace: Bool) throws {
        // Clear an unfinished command without executing it and allow DTR to settle.
        guard write(fd, "\u{15}", 1) == 1 else { throw TestError("USB console unavailable") }
        usleep(100_000)
        try command("uname -a", expecting: "SwiftBSD-M armv7em Cortex-M4 XIAO nRF52840")
        try command("ble status", expecting: off)
        restoreRadio = true
        try command(trace ? "ble on trace" : "ble on",
                    expecting: "ble: advertising, queued 0, dropped 0", trace: trace)
    }

    func reply() throws {
        try command("ble recv", expecting: "ble: ping")
        try command("ble send pong", expecting: "ble: sent")
    }

    func finish() throws {
        defer { close(fd) }
        do {
            if restoreRadio && !usbFailed { try command("ble off", expecting: off) }
        } catch {
            tcsetattr(fd, TCSANOW, &saved)
            if usbFailed { throw error }
            throw TestError("Check the board and run ble off manually. \(error)")
        }
        guard tcsetattr(fd, TCSANOW, &saved) == 0 else {
            throw TestError("Could not restore USB serial settings")
        }
    }
}

@MainActor
final class Check: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    private let service = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    private let rx = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    private let tx = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")
    private var manager: CBCentralManager!
    private var board: CBPeripheral?
    private var input: CBCharacteristic?
    private var console: Console?
    private var path: String?
    private var trace = false
    private var waitingForPong = false
    private var stage = "Bluetooth permission"
    private let cancellation = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)

    func run(port: String?, trace: Bool) {
        self.trace = trace
        signal(SIGINT, SIG_IGN)
        cancellation.setEventHandler { self.finish("Interrupted") }
        cancellation.resume()
        path = port
        manager = CBCentralManager(delegate: self, queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) {
            self.finish("Timed out waiting for \(self.stage)")
        }
    }

    func finish(_ problem: String? = nil) -> Never {
        if manager.state == .poweredOn {
            if manager.isScanning { manager.stopScan() }
            if let board { manager.cancelPeripheralConnection(board) }
        }
        if let problem { print("FAIL: \(problem)") }
        do { try console?.finish() }
        catch { print("FAIL: \(error)"); exit(1) }
        if problem != nil { exit(1) }
        print("SwiftBSD-M Bluetooth UART passed")
        exit(0)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .unknown: return
        case .unauthorized: finish("Allow Bluetooth access in System Settings > Privacy & Security")
        case .poweredOff: finish("Turn on Bluetooth on this Mac")
        case .poweredOn: break
        default: finish("Bluetooth unavailable (state \(central.state.rawValue))")
        }
        guard board == nil, !central.isScanning else { return }
        if let path {
            do {
                console = try Console(path)
                try console?.start(trace: trace)
            } catch { finish(String(describing: error)) }
        } else {
            print("In the SwiftBSD-M USB shell run: ble on")
        }
        stage = "SwiftBSD-M advertising the Nordic UART Service"
        print("Scanning for SwiftBSD-M…")
        // The UUID is in the advertisement and the local name is in the scan response.
        central.scanForPeripherals(withServices: [service],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard board == nil, advertisementData[CBAdvertisementDataLocalNameKey] as? String == "SwiftBSD-M"
        else { return }
        central.stopScan()
        board = peripheral
        peripheral.delegate = self
        stage = "a connection"
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        stage = "Nordic UART service discovery"
        peripheral.discoverServices([service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        finish(error?.localizedDescription ?? "Connection failed")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        finish(error?.localizedDescription ?? "Disconnected while waiting for \(stage)")
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error { finish(error.localizedDescription) }
        guard let uart = peripheral.services?.first(where: { $0.uuid == service }) else {
            finish("Missing Nordic UART Service")
        }
        stage = "RX and TX characteristics"
        peripheral.discoverCharacteristics([rx, tx], for: uart)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        if let error { finish(error.localizedDescription) }
        guard let writer = service.characteristics?.first(where: { $0.uuid == rx }),
              let reader = service.characteristics?.first(where: { $0.uuid == tx }),
              writer.properties.contains(.write), reader.properties.contains(.notify)
        else { finish("Expected a writable RX and a notifying TX") }
        input = writer
        stage = "TX notification subscription"
        peripheral.setNotifyValue(true, for: reader)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error { finish(error.localizedDescription) }
        guard characteristic.uuid == tx, characteristic.isNotifying, let input else {
            finish("TX subscription failed")
        }
        stage = "ping acknowledgement"
        peripheral.writeValue(Data("ping".utf8), for: input, type: .withResponse)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error { finish(error.localizedDescription) }
        guard characteristic.uuid == rx else { return }
        waitingForPong = true
        stage = "a pong notification"
        print("Bluetooth ping acknowledged")
        if let console {
            do { try console.reply() }
            catch { finish(String(describing: error)) }
        } else {
            print("Run ble recv in the USB shell. If it prints ble: ping, run ble send pong")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let error { finish(error.localizedDescription) }
        guard waitingForPong, characteristic.uuid == tx, characteristic.value == Data("pong".utf8)
        else { finish("Unexpected Bluetooth notification") }
        print("Received Bluetooth pong")
        finish()
    }
}

let args = CommandLine.arguments
let trace = args.contains("--trace")
let options = args.dropFirst().filter { $0 != "--trace" }
if args.count != 1 && !(args.count == (trace ? 4 : 3) && options.count == 2 && options[0] == "--port") {
    print("usage: xiao_ble [--port /dev/cu.usbmodem... [--trace]]")
    exit(args.count == 2 && args[1] == "--help" ? 0 : 2)
}
DispatchQueue.main.async {
    Check().run(port: options.last, trace: trace)
}
dispatchMain()
