#if NVME_TEST || (arch(x86_64) && NATIVE_DISK && VIRTIO && hasFeature(Embedded))
// NVM Express PCIe, NVM command set. One admin and one I/O queue pair,
// one command in flight. No interrupts or controller memory buffer.
struct NVMe {
    private static let identify = VirtioDMA.storage + 16384
    private static let prps = identify + 4096
    private var admin = Queue()
    private var io = Queue()
    private var namespace: UInt32 = 0
    private var maximum = 131072

    private struct Queue {
        var id: UInt64 = 0
        var entries: UInt64 = 0
        var stride: UInt64 = 0
        var submit: UInt64 { VirtioDMA.storage + id * 8192 }
        var complete: UInt64 { submit + 4096 }
        var tail: UInt64 = 0
        var head: UInt64 = 0
        var phase: UInt16 = 1
        var tag: UInt16 = 0

        // CSTS.RDY must stay set and CSTS.CFS clear. A fast completion
        // can skip the polling loop entirely, so check both edges too.
        private func ready(_ regs: IntelRegisters) -> Bool { regs[0x1c] & 3 == 1 }

        mutating func send(_ regs: IntelRegisters, _ opcode: UInt64, ns: UInt32 = 0,
                           first: UInt64 = 0, second: UInt64 = 0,
                           cdw10: UInt64 = 0, cdw12: UInt64 = 0) -> Bool {
            tag &+= 1
            let command = opcode | (UInt64(tag) << 16) | (UInt64(ns) << 32)
            VirtioDMA.withBytes(submit + tail * 64, 64) {
                $0.update(repeating: 0)
                $0.storeWord(command, at: 0)
                $0.storeWord(first, at: 24)
                $0.storeWord(second, at: 32)
                $0.storeWord(cdw10, at: 40)
                $0.storeWord(cdw12, at: 48)
            }
            tail = (tail + 1) % entries
            let doorbell = 0x1000 + 2 * id * stride
            virtio_fence()
            guard ready(regs) else { return false }
            regs[doorbell] = UInt32(tail)
            let completion = complete + head * 16
            var timeout = DiskTimeout(30)
            while virtio_acquire(completion + 14) & 1 != phase {
                if !ready(regs) || timeout.expired() { return false }
                virtio_pause()
            }
            virtio_fence()
            guard ready(regs) else { return false }
            var result: UInt64 = 0
            VirtioDMA.withBytes(completion, 16) { result = $0.span.littleWord(at: 8) }
            // Matching SQ head, queue id, CID, phase and successful status.
            guard result & 0xffff == tail, result >> 16 & 0xffff == id,
                  result >> 32 & 0xffff == tag, result >> 48 == phase else { return false }
            head += 1
            if head == entries { head = 0; phase ^= 1 }
            virtio_fence()
            regs[doorbell + stride] = UInt32(head)
            return true
        }
    }

    mutating func start(_ regs: IntelRegisters, namespace ns: UInt32) -> UInt64? {
        let cap = UInt64(regs[0]) | (UInt64(regs[4]) << 32)
        let depth = min(64, (cap & 0xffff) + 1)
        let stride = UInt64(4) << ((cap >> 32) & 15)
        // CAP.CSS supports NVM, MPSMIN permits 4 KiB host pages.
        guard depth >= 2, cap & (1 << 37) != 0, cap >> 48 & 15 == 0,
              regs.contains(0x1000 + 3 * stride), regs[0x14] != .max else { return nil }
        admin = Queue(id: 0, entries: depth, stride: stride)
        io = Queue(id: 1, entries: depth, stride: stride)
        namespace = ns
        let timeout = max(5, ((cap >> 24) & 255) / 2 + 1)
        regs[0x14] = 0
        guard regs.wait(0x1c, mask: 1, value: 0, seconds: timeout) else { return nil }
        regs[0x0c] = .max // mask all interrupt vectors
        VirtioDMA.withBytes(VirtioDMA.storage, 24576) { $0.update(repeating: 0) }
        regs[0x24] = UInt32(depth - 1) * 0x10001
        regs[0x28] = UInt32(admin.submit)
        regs[0x2c] = 0
        regs[0x30] = UInt32(admin.complete)
        regs[0x34] = 0
        virtio_fence()
        regs[0x14] = 0x0046_0001 // 64-byte SQE, 16-byte CQE, MPS=0, EN
        guard regs.wait(0x1c, mask: 3, value: 1, seconds: timeout),
              admin.send(regs, 6, first: Self.identify, cdw10: 1) else { return nil }
        var valid = false
        VirtioDMA.withBytes(Self.identify, 4096) {
            let mdts = Int($0[77])
            if mdts != 0 && mdts < 5 { maximum = 4096 << mdts }
            valid = $0[512] & 15 == 6 && $0[513] & 15 == 4 &&
                    $0.span.littleWord(at: 516) & 0xffff_ffff >= ns
        }
        guard valid, admin.send(regs, 6, ns: ns, first: Self.identify) else { return nil }
        var count: UInt64?
        VirtioDMA.withBytes(Self.identify, 4096) {
            let format = Int($0[26] & 15)
            let bytes = $0.span
            let offset = 128 + format * 4
            guard format <= $0[25], $0[26] & 0x60 == 0, $0[29] & 7 == 0,
                  $0[offset] == 0, $0[offset + 1] == 0, $0[offset + 2] == 9,
                  bytes.littleWord(at: 8) != 0 else { return }
            count = bytes.littleWord(at: 0)
        }
        // Request one queue pair, create the CQ before the SQ, both
        // physically contiguous. CQ interrupts remain disabled.
        let description = ((depth - 1) << 16) | 1
        guard let count, admin.send(regs, 9, cdw10: 7),
              admin.send(regs, 5, first: io.complete, cdw10: description | (1 << 32)),
              admin.send(regs, 1, first: io.submit, cdw10: description | (0x10001 << 32))
        else { return nil }
        return count
    }

    mutating func issue(_ regs: IntelRegisters, _ command: IntelDisk.Command,
                        sector: UInt64, length: Int, payload: UInt64) -> Bool {
        if command == .flush { return io.send(regs, 0, ns: namespace) }
        var done = 0
        while done < length {
            let size = min(maximum, length - done)
            let data = payload + UInt64(done)
            var next: UInt64 = 0
            if size > 8192 {
                next = Self.prps
                VirtioDMA.withBytes(next, 4096) {
                    for i in 1..<((size + 4095) / 4096) {
                        $0.storeWord(data + UInt64(i * 4096), at: (i - 1) * 8)
                    }
                }
            } else if size > 4096 {
                next = data + 4096
            }
            guard io.send(regs, command == .write ? 1 : 2, ns: namespace,
                          first: data, second: next, cdw10: sector + UInt64(done / 512),
                          cdw12: UInt64(size / 512 - 1)) else { return false }
            done += size
        }
        return true
    }
}
#endif
