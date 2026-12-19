#if DRIVER_CHECKS || INTEL_DRIVERS
// Only the serialized kernel owns PCI resources. Matching an ID never
// grants access. A platform attachment must supply a bounded BAR transport
// or a display controller's AUX channel separately.
struct DriverBus {
    enum Kind { case graphics, wireless }

    struct Function {
        let address: UInt16 // segment zero bus:device:function
        let vendor: UInt16
        let device: UInt16
        let subvendor: UInt16
        let subdevice: UInt16
        let baseClass: UInt8

        var kind: Kind? {
            DriverBus.match(vendor: vendor, device: device, subvendor: subvendor,
                            subdevice: subdevice, baseClass: baseClass)
        }
    }

    // A type-0 PCI header describes addresses, not lengths or ownership.
    // Inspect all six DWORDs together so the high half of a memory BAR
    // can never be mistaken for an independent resource.
    struct BAR {
        enum Space { case ports, below1MiB, memory32, memory64, invalid }
        enum State { case assigned, unassigned, disabled, malformed }
        let space: Space
        let base: UInt64
        let prefetchable: Bool
        let state: State

        // A platform must independently supply the aperture size and
        // address limit before either driver can use a register window.
        // Do not infer a length from a base address or probe with writes.
        func registerRange(size: UInt64, limit: UInt64) -> Range<UInt64>? {
            guard state == .assigned, !prefetchable, size >= 16,
                  size & (size - 1) == 0, base & (size - 1) == 0 else { return nil }
            let end: UInt64
            switch space {
            case .below1MiB: end = min(limit, 1 << 20)
            case .memory32: end = min(limit, 1 << 32)
            case .memory64: end = limit
            default: return nil
            }
            guard base < end, size <= end - base else { return nil }
            return base..<(base + size)
        }
    }

    struct Resources {
        private var slots = InlineArray<6, BAR?>(repeating: nil)

        init?(command: UInt16, bars: Span<UInt32>) {
            guard command != .max, bars.count == slots.count else { return nil }
            var i = 0
            while i < slots.count {
                let slot = i, low = bars[i]
                i += 1
                var space: BAR.Space
                var address = UInt64(low & ~15)
                let io = low & 1 != 0
                if io {
                    space = low & 2 == 0 ? .ports : .invalid
                    address = UInt64(low & ~3)
                } else {
                    switch low & 6 {
                    case 0: space = .memory32
                    case 2: space = address < 1 << 20 ? .below1MiB : .invalid
                    case 4:
                        space = .invalid
                        if i < slots.count {
                            let high = bars[i]
                            i += 1
                            // A failed configuration read is all ones.
                            if high != .max {
                                space = .memory64
                                address |= UInt64(high) << 32
                            }
                        }
                    default: space = .invalid
                    }
                }
                let state: BAR.State
                if space == .invalid { state = .malformed }
                else if address == 0 { state = .unassigned }
                else if command & (io ? 1 : 2) == 0 { state = .disabled }
                else { state = .assigned }
                slots[slot] = BAR(space: space, base: space == .invalid ? 0 : address,
                                  prefetchable: !io && low & 8 != 0, state: state)
            }
        }

        subscript(_ slot: Int) -> BAR? {
            guard slot >= 0, slot < slots.count else { return nil }
            return slots[slot]
        }
    }

    static func match(vendor: UInt16, device: UInt16, subvendor: UInt16,
                      subdevice: UInt16, baseClass: UInt8) -> Kind? {
        switch sbd_driver_match(vendor, device, subvendor, subdevice, baseClass) {
        case UInt32(SBD_DRIVER_I915): return .graphics
        case UInt32(SBD_DRIVER_IWLWIFI): return .wireless
        default: return nil
        }
    }

    // The address alone is insufficient after a device is removed and
    // replaced. Never recycle the old attachment's handle.
    struct Handle {
        fileprivate let slot: Int
        fileprivate let generation: UInt64
    }
    private enum Resource {
        case radio(SBDDriverIO)
        case display(SBDAuxBus)
    }
    private struct Binding {
        let function: Function
        let resource: Resource
        let generation: UInt64
    }
    private var devices = InlineArray<8, Binding?>(repeating: nil)
    private var sequence: UInt64 = 0

    private mutating func claim(_ function: Function, _ resource: Resource) -> Handle? {
        var slot: Int?
        guard sequence < UInt64.max else { return nil }
        for i in 0..<devices.count {
            if let entry = devices[i] {
                if entry.function.address == function.address { return nil }
            } else if slot == nil { slot = i }
        }
        guard let slot else { return nil }
        sequence += 1
        devices[slot] = Binding(function: function, resource: resource, generation: sequence)
        return Handle(slot: slot, generation: sequence)
    }

    mutating func bindRadio(_ function: Function, io: SBDDriverIO) -> Handle? {
        guard function.kind == .wireless, io.bar_size >= 0x2c,
              io.read32 != nil, io.delay != nil else { return nil }
        return claim(function, .radio(io))
    }

    mutating func bindDisplay(_ function: Function, aux: SBDAuxBus) -> Handle? {
        guard function.kind == .graphics, aux.transfer != nil else { return nil }
        return claim(function, .display(aux))
    }

    private func resource(_ handle: Handle) -> Resource? {
        guard let entry = devices[handle.slot], entry.generation == handle.generation else { return nil }
        return entry.resource
    }

    mutating func release(_ handle: Handle) -> Bool {
        guard resource(handle) != nil else { return false }
        devices[handle.slot] = nil
        return true
    }

    // Negative FreeBSD errno values cross the C boundary unchanged.
    func revision(_ handle: Handle) -> Int64 {
        guard case .radio(let io) = resource(handle) else { return -6 }
        return sbd_iwl_hw_revision(io)
    }

    func inspectAX200(_ handle: Handle, image: Span<UInt8>) -> SBDFirmwareInfo {
        var error = SBDFirmwareInfo()
        guard case .radio = resource(handle), devices[handle.slot]?.function.device == 0x2723 else {
            error.error = -6
            return error
        }
        guard image.count <= 4 << 20 else {
            error.error = -7
            return error
        }
        return image.withUnsafeBufferPointer { bytes in
            unsafe sbd_iwl_firmware(bytes.baseAddress, UInt32(bytes.count))
        }
    }

    func poll(_ handle: Handle, register: UInt32, bits: UInt32,
              mask: UInt32, microseconds: UInt32) -> Int32 {
        guard case .radio(let io) = resource(handle) else { return -6 }
        return sbd_iwl_poll(io, register, bits, mask, microseconds)
    }

    func write(_ handle: Handle, register: UInt32, width: UInt32, value: UInt64) -> Int32 {
        guard case .radio(let io) = resource(handle) else { return -6 }
        guard io.write != nil else { return -1 }
        return sbd_iwl_write(io, register, width, value)
    }

    func receiver(_ handle: Handle) -> SBDReceiverCaps {
        guard case .display(let aux) = resource(handle) else {
            var result = SBDReceiverCaps()
            result.error = -6
            return result
        }
        return sbd_i915_receiver_caps(aux)
    }

    func link(_ handle: Handle, lanes: UInt32) -> SBDLinkStatus {
        guard case .display(let aux) = resource(handle) else {
            return SBDLinkStatus(error: -6, clock_recovered: 0, channel_equalized: 0, adjust: 0)
        }
        return sbd_i915_link_status(aux, lanes)
    }
}
#endif
