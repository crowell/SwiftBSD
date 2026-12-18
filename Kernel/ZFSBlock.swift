// On-disk integers in a little-endian OpenZFS pool. XDR and the ZFS
// LZ4 header use network order. Callers bound each structure first.
extension Span where Element == UInt8 {
    func zfs16(_ offset: Int) -> Int {
        Int(bytes.load(fromByteOffset: offset, as: UInt16.self))
    }
    func zfs32(_ offset: Int) -> UInt32 {
        bytes.load(fromByteOffset: offset, as: UInt32.self)
    }
    func zfs64(_ offset: Int) -> UInt64 {
        bytes.load(fromByteOffset: offset, as: UInt64.self)
    }
    func xdr32(_ offset: Int) -> Int {
        Int(zfs32(offset).byteSwapped)
    }
    func zfsEquals(_ other: Span<UInt8>) -> Bool {
        guard count == other.count else { return false }
        var i = 0
        while i <= count - 16 {
            if bytes.load(fromByteOffset: i, as: UInt128.self) !=
                other.bytes.load(fromByteOffset: i, as: UInt128.self) { return false }
            i += 16
        }
        for j in i..<count where self[j] != other[j] { return false }
        return true
    }
}

enum ZFSBlock {
    private static let k: InlineArray<64, UInt32> = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    ]

    private static func ror(_ x: UInt32, _ n: Int) -> UInt32 {
        (x >> n) | (x << (32 - n))
    }

    // SHA-256 of whole sectors. For ZIO_CHECKSUM_LABEL, the last 32
    // bytes are replaced by (absolute byte offset in vdev, 0, 0, 0).
    // OpenZFS stores the four big-endian digest words in pool byte order.
    static func sha256(_ bytes: Span<UInt8>, matches expected: Span<UInt8>,
                       labelOffset: UInt64? = nil) -> Bool {
        guard expected.count == 32, bytes.count > 0, bytes.count <= 131072,
              bytes.count % 64 == 0 else { return false }
        var state: InlineArray<8, UInt32> = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
        ]
        var w = InlineArray<64, UInt32>(repeating: 0)
        for start in stride(from: 0, through: bytes.count, by: 64) {
            if start == bytes.count {
                w[0] = 0x8000_0000
                for i in 1..<15 { w[i] = 0 }
                w[15] = UInt32(bytes.count * 8)
            } else {
                for i in 0..<16 { w[i] = bytes.zfs32(start + 4 * i).byteSwapped }
                if let offset = labelOffset, start + 64 == bytes.count {
                    w[8] = UInt32(truncatingIfNeeded: offset).byteSwapped
                    w[9] = UInt32(offset >> 32).byteSwapped
                    for i in 10..<16 { w[i] = 0 }
                }
            }
            for i in 16..<64 {
                let x = w[i - 15], y = w[i - 2]
                let s0 = ror(x, 7) ^ ror(x, 18) ^ (x >> 3)
                let s1 = ror(y, 17) ^ ror(y, 19) ^ (y >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = state[0], b = state[1], c = state[2], d = state[3]
            var e = state[4], f = state[5], g = state[6], h = state[7]
            for i in 0..<64 {
                let s1 = ror(e, 6) ^ ror(e, 11) ^ ror(e, 25)
                let temp1 = h &+ s1 &+ ((e & f) ^ (~e & g)) &+ k[i] &+ w[i]
                let s0 = ror(a, 2) ^ ror(a, 13) ^ ror(a, 22)
                let temp2 = s0 &+ ((a & b) ^ (b & c) ^ (a & c))
                h = g; g = f; f = e; e = d &+ temp1
                d = c; c = b; b = a; a = temp1 &+ temp2
            }
            state[0] &+= a; state[1] &+= b; state[2] &+= c; state[3] &+= d
            state[4] &+= e; state[5] &+= f; state[6] &+= g; state[7] &+= h
        }
        for i in 0..<4 {
            let word = UInt64(state[2 * i]) << 32 | UInt64(state[2 * i + 1])
            if word != expected.zfs64(8 * i) { return false }
        }
        return true
    }

    static func label(_ block: Span<UInt8>, offset: UInt64) -> Bool {
        let n = block.count
        return n >= 40 && block.zfs64(n - 40) == 0x0210_da7a_b10c_7a11 &&
            sha256(block, matches: block.extracting((n - 32)..<n), labelOffset: offset)
    }

    static func checksum(_ kind: UInt8, _ bytes: Span<UInt8>, _ expected: Span<UInt8>) -> Bool {
        if kind == 8 { return sha256(bytes, matches: expected) }
        guard kind == 7, expected.count == 32, bytes.count % 4 == 0 else { return false }
        let (a, b, c, d) = fletcher4(bytes)
        return a == expected.zfs64(0) && b == expected.zfs64(8) &&
               c == expected.zfs64(16) && d == expected.zfs64(24)
    }

    static func fletcher4(_ bytes: Span<UInt8>) -> (UInt64, UInt64, UInt64, UInt64) {
        var a: UInt64 = 0, b: UInt64 = 0, c: UInt64 = 0, d: UInt64 = 0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            a &+= UInt64(bytes.zfs32(i))
            b &+= a
            c &+= b
            d &+= c
        }
        return (a, b, c, d)
    }

    private static func length(_ base: Int, _ input: Span<UInt8>, _ i: inout Int) -> Int? {
        var count = base
        if base == 15 {
            repeat {
                guard i < input.count else { return nil }
                count += Int(input[i])
                i += 1
            } while input[i - 1] == 255
        }
        return count
    }

    private static func lz4(_ input: Span<UInt8>, _ output: inout MutableSpan<UInt8>) -> Bool {
        var i = 0, j = 0
        while i < input.count {
            let token = Int(input[i])
            i += 1
            guard let count = length(token >> 4, input, &i),
                  count <= input.count - i, count <= output.count - j else { return false }
            for _ in 0..<count {
                output[j] = input[i]
                i += 1
                j += 1
            }
            if i == input.count { return j == output.count }
            guard input.count - i >= 2 else { return false }
            let distance = input.zfs16(i)
            i += 2
            guard distance > 0, distance <= j, let run = length(token & 15, input, &i),
                  run + 4 <= output.count - j else { return false }
            for _ in 0..<(run + 4) {
                output[j] = output[j - distance]
                j += 1
            }
        }
        return false
    }

    static func decode(_ kind: UInt8, _ bytes: Span<UInt8>, into output: inout MutableSpan<UInt8>) -> Bool {
        guard bytes.count <= 131072 else { return false }
        switch kind {
        case 2: // compression off
            guard bytes.count == output.count else { return false }
            for i in 0..<bytes.count { output[i] = bytes[i] }
            return true
        case 15: // ZIO_COMPRESS_LZ4 prefixes the stream with its length, excluding sector padding.
            guard bytes.count >= 4 else { return false }
            let end = 4 + bytes.xdr32(0)
            guard end <= bytes.count else { return false }
            return lz4(bytes.extracting(4..<end), &output)
        default:
            return false
        }
    }
}
