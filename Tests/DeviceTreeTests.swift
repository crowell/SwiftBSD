import Foundation

private extension Array where Element == UInt8 {
    mutating func put(_ at: Int, _ value: UInt32) {
        for i in 0..<4 { self[at + i] = UInt8(truncatingIfNeeded: value >> (24 - 8 * i)) }
    }

    mutating func word(_ value: UInt32) {
        append(contentsOf: [0, 0, 0, 0])
        put(count - 4, value)
    }

    mutating func text(_ value: String) {
        append(contentsOf: value.utf8)
        append(0)
        while count & 3 != 0 { append(0) }
    }
}

@main
struct DeviceTreeTests {
    static func main() throws {
        // Synthetic tree with a high memory bank and a non-first PL011 compatible.
        var tree = [UInt8](repeating: 0, count: 56)
        var names = [UInt8]()
        func property(_ key: String, _ size: UInt32) {
            tree.word(3)
            tree.word(size)
            tree.word(UInt32(names.count))
            names += key.utf8
            names.append(0)
        }
        tree.word(1)
        tree.text("")
        let first = tree.count
        property("#address-cells", 4)
        tree.word(2)
        property("#size-cells", 4)
        tree.word(2)
        tree.word(4) // NOP
        tree.word(1)
        tree.text("memory@100000000")
        property("reg", 16)
        let memory = tree.count
        for word: UInt32 in [1, 0, 0, 0x20000000] { tree.word(word) }
        property("device_type", 7)
        tree.text("memory")
        tree.word(2)
        tree.word(1)
        tree.text("uart@9000000")
        property("compatible", 17)
        tree.text("vendor\0arm,pl011")
        property("status", 5)
        let status = tree.count
        tree.text("okay")
        property("reg", 16)
        let uart = tree.count
        for word: UInt32 in [0, 0x09000000, 0, 0x1000] { tree.word(word) }
        tree.word(2)
        tree.word(1)
        tree.text("pcie@4010000000")
        property("compatible", 22)
        tree.text("pci-host-ecam-generic")
        property("reg", 16)
        let ecam = tree.count
        for word: UInt32 in [0x40, 0x10000000, 0, 0x10000000] { tree.word(word) }
        property("bus-range", 8)
        tree.word(0)
        tree.word(255)
        tree.word(2)
        tree.word(2)
        tree.word(9)
        let end = tree.count
        tree += names
        tree.put(0, 0xd00dfeed)
        tree.put(4, UInt32(tree.count))
        tree.put(8, 56)
        tree.put(12, UInt32(end))
        tree.put(16, 40)
        tree.put(20, 17)
        tree.put(24, 16)
        tree.put(32, UInt32(names.count))
        tree.put(36, UInt32(end - 56))

        let parsed = DeviceTree.parse(tree.span)!
        precondition(parsed.ramBase == 0x1_00000000 && parsed.ramSize == 0x20000000)
        precondition(parsed.uartBase == 0x09000000 && !parsed.virtual)
        precondition(parsed.pciConfig(8) == 0x40_1000_8000)
        precondition(parsed.pciConfig(0xffff) == 0x40_1fff_f000)
        precondition(parsed.pciConfig(0x10000) == nil)
        var overlap = tree
        overlap.put(ecam, 1)
        precondition(DeviceTree.parse(overlap.span)?.pciConfig(8) == nil)
        for n in 0..<tree.count {
            let prefix = Array(tree.prefix(n))
            precondition(DeviceTree.parse(prefix.span) == nil, "accepted truncation at \(n)")
        }
        func reject(_ offset: Int, _ value: UInt32, line: UInt = #line) {
            var bad = tree
            bad.put(offset, value)
            precondition(DeviceTree.parse(bad.span) == nil, "accepted malformed DTB", line: line)
        }
        for offset in [0, 4, 8, 12, 16, 20, 24, 32, 36, 40, 56, first + 4, first + 8] {
            reject(offset, .max)
        }
        reject(4, UInt32(end))     // names outside declared totalsize
        reject(12, 56)             // overlapping blocks
        reject(first + 12, 1)      // incompatible address cells
        reject(memory - 8, 12)     // short reg
        reject(memory + 12, 0)     // empty bank
        reject(memory + 8, .max)   // range overflows
        reject(status, 0x6661696c) // fail
        reject(uart + 4, 1)        // unaligned UART
        reject(uart, 1)            // UART overlaps RAM
        reject(uart + 12, 4)       // status register outside region
        reject(end - 8, 4)         // unclosed root
        reject(end - 4, 2)         // extra end-node
        reject(tree.count - 4, .max)
        print("Device tree parser tests passed")

        if let path = CommandLine.arguments.dropFirst().first {
            var blob = Array(try Data(contentsOf: URL(fileURLWithPath: path)))
            precondition(blob.count <= 2 << 20)
            blob += repeatElement(0xa5, count: (2 << 20) - blob.count)
            let machine = DeviceTree.parse(blob.span)!
            precondition(machine.ramBase == 0x40000000 && machine.ramSize == 0x20000000)
            precondition(machine.uartBase == 0x09000000 && machine.virtual)
            print("QEMU virt device tree passed")
        }
    }
}
