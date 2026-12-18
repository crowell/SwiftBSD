#if arch(x86_64) && NATIVE_DISK && VIRTIO && hasFeature(Embedded)
// AHCI 1.3.1, one direct SATA disk, one non-NCQ command at a time.
// All DMA structures are below 4 GiB, including on a 32-bit HBA.
struct AHCI {
    private static let list = VirtioDMA.storage
    private static let received = list + 1024
    private static let table = list + 2048
    private static let identify = list + 4096
    private var port: UInt64 = 0
    private var flush: UInt64 = 0

    mutating func start(_ regs: IntelRegisters, port index: UInt32) -> UInt64? {
        guard index < 32, regs[0] != .max, regs[0x0c] & (1 << index) != 0,
              regs[4] & 1 == 0 else { return nil }
        if regs[0x24] & 1 != 0 {
            regs[0x28] = 2 // OS owned semaphore
            guard regs.wait(0x28, mask: 0x11, value: 0) else { return nil }
        }
        // Leave all other ports and the global reset bit alone.
        regs[4] = (regs[4] | 0x8000_0000) & ~2
        port = 0x100 + 128 * UInt64(index)
        let cmd = port + 0x18
        guard regs[4] & 0x8000_0000 != 0, regs[port + 0x28] & 15 == 3,
              regs[cmd] & 0x0202_0000 == 0, regs[port + 0x34] == 0, regs[port + 0x38] == 0
        else { return nil }
        regs[port + 0x14] = 0
        regs[cmd] &= ~1
        guard regs.wait(cmd, mask: 0x8000, value: 0) else { return nil }
        regs[cmd] &= ~0x10
        guard regs.wait(cmd, mask: 0x4000, value: 0) else { return nil }
        VirtioDMA.withBytes(Self.list, 4096) { $0.update(repeating: 0) }
        regs[port] = UInt32(Self.list)
        regs[port + 4] = 0
        regs[port + 8] = UInt32(Self.received)
        regs[port + 12] = 0
        regs[port + 0x30] = .max
        regs[port + 0x10] = .max
        virtio_fence()
        regs[cmd] |= 0x10
        guard regs.wait(cmd, mask: 0x4000, value: 0x4000),
              regs.wait(port + 0x20, mask: 0x88, value: 0) else { return nil }
        regs[cmd] |= 1
        guard regs.wait(cmd, mask: 0x8000, value: 0x8000),
              send(regs, 0xec, sector: 0, length: 512, payload: Self.identify)
        else { return nil }
        var count: UInt64?
        VirtioDMA.withBytes(Self.identify, 512) {
            let bytes = $0.span
            let features = bytes.littleWord(at: 83 * 2) & 0xffff
            let geometry = bytes.littleWord(at: 106 * 2) & 0xffff
            let logical = bytes.littleWord(at: 234) & 0xffff_ffff
            // DMA, LBA, 48-bit addressing, cache flush and 512-byte LBAs.
            guard bytes[1] & 0x80 == 0, bytes[99] & 3 == 3,
                  features & 0xc400 == 0x4400, features & 0x3000 != 0,
                  geometry & 0xd000 != 0x5000 || logical == 256
            else { return }
            flush = features & 0x2000 != 0 ? 0xea : 0xe7
            count = bytes.littleWord(at: 200)
        }
        return count
    }

    func issue(_ regs: IntelRegisters, _ command: IntelDisk.Command,
               sector: UInt64, length: Int, payload: UInt64) -> Bool {
        let opcode: UInt64 = command == .flush ? flush : (command == .read ? 0x25 : 0x35)
        return send(regs, opcode, sector: sector, length: length, payload: payload)
    }

    private func send(_ regs: IntelRegisters, _ opcode: UInt64, sector: UInt64,
                      length: Int, payload: UInt64) -> Bool {
        guard regs[port + 0x38] == 0, regs[port + 0x34] == 0,
              regs.wait(port + 0x20, mask: 0x88, value: 0) else { return false }
        VirtioDMA.withBytes(Self.list, 32) {
            let flags: UInt64 = opcode == 0x35 ? 0x45 : 5 // five DWORDs, W on DMA OUT
            $0.storeWord(flags | (length == 0 ? 0 : 1 << 16), at: 0)
            $0.storeWord(Self.table, at: 8)
        }
        VirtioDMA.withBytes(Self.table, 144) {
            $0.update(repeating: 0)
            var fis = UInt64(0x8027) | (opcode << 16) // Register H2D, command
            if opcode == 0x25 || opcode == 0x35 {
                fis |= (sector & 0xff_ffff) << 32 | (1 << 62)
                $0.storeWord((sector >> 24) | UInt64(length / 512) << 32, at: 8)
            }
            $0.storeWord(fis, at: 0)
            if length > 0 {
                $0.storeWord(payload, at: 128)
                $0.storeWord(UInt64(length - 1) << 32, at: 136)
            }
        }
        regs[port + 0x10] = .max
        virtio_fence()
        regs[port + 0x38] = 1
        var timeout = DiskTimeout(30)
        while regs[port + 0x38] & 1 != 0 {
            if regs[port + 0x10] & 0x7d80_0000 != 0 || timeout.expired() { return false }
            virtio_pause()
        }
        virtio_fence()
        var bytes: UInt64 = 0
        VirtioDMA.withBytes(Self.list, 8) { bytes = $0.span.littleWord(at: 0) >> 32 }
        return bytes == length && regs[port + 0x10] & 0x7d80_0000 == 0 &&
               regs[port + 0x20] & 0xa9 == 0 && regs[port + 0x28] & 15 == 3
    }
}
#endif
