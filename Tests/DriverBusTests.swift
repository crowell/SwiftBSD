#if DRIVER_CHECKS
// Same Swift -> C -> Swift boundary on the host and in a freestanding
// kernel. The transport has no access to the physical PCI functions.
private func sampleRegister(_ token: UInt64, _ reg: UInt32) -> Int64 {
    guard token == 0x1234 else { return -5 }
    return reg == 0x28 ? 0x80001234 : 0x80
}

private func waitRegister(_ token: UInt64, _ duration: UInt32) -> Int32 {
    token == 0x1234 && duration == 10 ? 0 : -5
}

private func storeRegister(_ token: UInt64, _ reg: UInt32, _ width: UInt32, _ value: UInt32) -> Int32 {
    token == 0x1234 && reg == 0x20 && width == 4 && value == 3 ? 0 : -5
}

private func sampleAUX(_ token: UInt64, _ request: SBDAuxPacket, _ limit: UInt32) -> SBDAuxPacket {
    var response = SBDAuxPacket()
    guard token == 0x4567 && request.word0 == 0x90020205 && request.length == 4 && limit == 7 else {
        response.error = -5
        return response
    }
    response.length = 7
    response.word0 = 0x00777701
    response.word1 = 0x0049ea00
    return response
}

enum DriverBusChecks {
    static func run() -> Bool {
        var bus = DriverBus()
        let gpu = DriverBus.Function(address: 16, vendor: 0x8086, device: 0x5912,
                                     subvendor: 0, subdevice: 0, baseClass: 3)
        let wifi = DriverBus.Function(address: 0x100, vendor: 0x8086, device: 0x2723,
                                      subvendor: 0, subdevice: 0, baseClass: 2)
        var io = SBDDriverIO(context: 0x1234, bar_size: 0x2c, read32: sampleRegister,
                             write: storeRegister, delay: waitRegister)
        let aux = SBDAuxBus(context: 0x4567, transfer: sampleAUX)
        guard bus.bindDisplay(wifi, aux: aux) == nil, bus.bindRadio(gpu, io: io) == nil,
              let display = bus.bindDisplay(gpu, aux: aux),
              let radio = bus.bindRadio(wifi, io: io),
              bus.bindRadio(wifi, io: io) == nil, bus.revision(display) == -6,
              bus.revision(radio) == 0x80001234, bus.link(radio, lanes: 4).error == -6,
              bus.poll(radio, register: 0x24, bits: 0x80, mask: 0x80, microseconds: 50) == 0,
              bus.poll(radio, register: 0x24, bits: 1, mask: 1, microseconds: 20) == -60,
              bus.write(radio, register: 0x20, width: 4, value: 3) == 0,
              bus.write(radio, register: 0x28, width: 8, value: 3) == -22,
              bus.write(radio, register: .max, width: 4, value: 3) == -22,
              bus.release(radio), !bus.release(radio) else { return false }
        io.write = nil
        guard let next = bus.bindRadio(wifi, io: io), bus.revision(radio) == -6,
              bus.revision(next) == 0x80001234, !bus.release(radio),
              bus.write(next, register: 0x20, width: 4, value: 3) == -1 else { return false }
        let status = bus.link(display, lanes: 4)
        return status.error == 0 && status.clock_recovered == 1 &&
            status.channel_equalized == 1 && status.adjust == 0x1a120811 &&
            bus.link(display, lanes: 3).error == -22 &&
            bus.release(display) && bus.link(display, lanes: 4).error == -6
    }
}

#if !hasFeature(Embedded)
@main struct DriverBusTests {
    static func main() {
        precondition(DriverBusChecks.run())
        print("Driver bus checks passed")
    }
}
#endif
#endif
