// A memory-backed controller completes each command synchronously, before
// the driver can poll. Inject CSTS changes around one I/O queue submission.
extension Span where Element == UInt8 {
    func littleWord(at offset: Int) -> UInt64 {
        var n: UInt64 = 0
        for i in 0..<8 { n |= UInt64(self[offset + i]) << (8 * i) }
        return n
    }
}

extension MutableSpan where Element == UInt8 {
    mutating func storeWord(_ value: UInt64, at offset: Int) {
        for i in 0..<8 { self[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
    }
}

enum IntelDisk { enum Command { case read, write, flush } }
struct DiskTimeout {
    init(_ seconds: UInt64) {}
    mutating func expired() -> Bool { preconditionFailure("unexpected wait") }
}
func virtio_fence() {}
func virtio_pause() { preconditionFailure("unexpected wait") }
func virtio_acquire(_ address: UInt64) -> UInt16 {
    UInt16(VirtioDMA.memory[Int(address)])
}

enum VirtioDMA {
    static let storage: UInt64 = 0
    static var memory = [UInt8](repeating: 0, count: 24576)
    static func withBytes(_ address: UInt64, _ count: Int, _ body: (inout MutableSpan<UInt8>) -> Void) {
        let range = Int(address)..<(Int(address) + count)
        var data = Array(memory[range])
        var bytes = data.mutableSpan
        body(&bytes)
        memory.replaceSubrange(range, with: data)
    }
}

final class IntelRegisters {
    var status: UInt32 = 0
    var afterSubmission: UInt32 = 1
    var completeIO = true
    var submitted = 0
    var acknowledged = 0

    func contains(_ offset: UInt64) -> Bool { offset < 0x2000 }
    func wait(_ offset: UInt64, mask: UInt32, value: UInt32, seconds: UInt64) -> Bool {
        self[offset] & mask == value
    }

    subscript(_ offset: UInt64) -> UInt32 {
        get {
            switch offset {
            case 0: return 63 // 64 queue entries
            case 4: return 1 << 5 // NVM command set
            case 0x1c: return status
            default: return 0
            }
        }
        set {
            switch offset {
            case 0x14: status = newValue & 1
            case 0x1000, 0x1008:
                let id = (offset - 0x1000) / 8
                let tail = UInt64(newValue)
                let base = id * 8192
                let cmd = VirtioDMA.memory.span.littleWord(at: Int(base + (tail - 1) * 64))
                if id == 0 && cmd & 255 == 6 {
                    VirtioDMA.withBytes(16384, 4096) {
                        if cmd >> 32 == 0 {
                            $0[512] = 6
                            $0[513] = 4
                            $0[516] = 1
                        } else {
                            $0.storeWord(2048, at: 0)
                            $0.storeWord(2048, at: 8)
                            $0[130] = 9 // 512-byte LBAs
                        }
                    }
                }
                let cid = (cmd >> 16) & 0xffff
                if id == 1 {
                    submitted += 1
                    status = afterSubmission
                    if !completeIO { return }
                }
                let result = tail | (id << 16) | (cid << 32) | (1 << 48)
                VirtioDMA.withBytes(base + 4096 + (tail - 1) * 16, 16) { $0.storeWord(result, at: 8) }
            case 0x100c: acknowledged += 1
            default: break
            }
        }
    }
}

@main struct NVMeTests {
    static func main() {
        for before: UInt32 in [1, 0, 3, .max] {
            for after: UInt32 in [1, 0, 3, .max] {
                var drive = NVMe()
                let regs = IntelRegisters()
                precondition(drive.start(regs, namespace: 1) == 2048)
                regs.status = before
                regs.afterSubmission = after
                let accepted = drive.issue(regs, .flush, sector: 0, length: 0, payload: 0)
                precondition(accepted == (before == 1 && after == 1))
                precondition(regs.submitted == (before == 1 ? 1 : 0))
                precondition(regs.acknowledged == (accepted ? 1 : 0))
            }
        }
        // Fatal status without a completion must also stop immediately.
        var drive = NVMe()
        let regs = IntelRegisters()
        precondition(drive.start(regs, namespace: 1) == 2048)
        regs.completeIO = false
        regs.afterSubmission = 3
        precondition(!drive.issue(regs, .flush, sector: 0, length: 0, payload: 0))
        precondition(regs.submitted == 1 && regs.acknowledged == 0)
        print("PASS NVMe immediate completion, controller not ready, fatal error and missing device")
    }
}
