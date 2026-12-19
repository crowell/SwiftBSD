// The real desktop disk driver runs against the same simulated virtio
// transport as v2. Materialize only the prefix this fixture accesses.
import Foundation

extension Array where Element == TemporaryFile {
    init(repeating file: TemporaryFile) { self.init(repeating: file, count: DataVolume.fileCount) }
}

final class PackagePayload {
    private var data = [UInt8](repeating: 0xe5, count: 40 << 20)

    static func offset(_ index: Int) -> Int {
        if DataVolume.extents.contains(index) { return DataVolume.offset(index) }
        precondition(index < DataVolume.inlineEnd && !DataVolume.slots.contains(index))
        return (index < 32 ? index : index - DataVolume.slots.count) << 17
    }
    subscript(_ i: Int) -> UInt8 {
        get { data[i] }
        set { data[i] = newValue }
    }
    func withBytes<T>(_ range: Range<Int>, _ body: (Span<UInt8>) -> T) -> T {
        let contents = data
        return body(contents.span.extracting(range))
    }
    func store(_ source: Span<UInt8>, at offset: Int) {
        for i in 0..<source.count { data[offset + i] = source[i] }
    }
    func clear(_ range: Range<Int>) {
        for i in range { data[i] = 0 }
    }
    func move(_ source: Int, to destination: Int, size: Int) {
        if size == 0 { return }
        let src = Self.offset(DataVolume.fileCount + source)
        let dst = Self.offset(DataVolume.fileCount + destination)
        data.replaceSubrange(dst..<(dst + size), with: data[src..<(src + size)])
    }
}

#if !VIRTIO
@main
struct PackagePoolTests {
    @inline(never)
    private static func checkVolume(_ check: (inout DataVolume, inout DataVolume.Files, PackagePayload) -> Void) {
        var disk = DataVolume()
        var files = DataVolume.Files(repeating: TemporaryFile())
        var bytes = PackagePayload()
        precondition(disk.mount(&files, &bytes))
        check(&disk, &files, bytes)
    }

    private static func directoryUpgrade() throws {
        let args = CommandLine.arguments
        Platform.machine = 183
        func load(_ path: String) throws -> Int {
            Platform.base = try Data(contentsOf: URL(fileURLWithPath: path))
            let usr = BaseImage.lookup(BaseImage.root, "usr".utf8Span.span)!
            let local = BaseImage.lookup(usr, "local".utf8Span.span)!
            return BaseImage.lookup(local, "share".utf8Span.span)!
        }
        let old = try load(args[2])
        precondition(BaseImage.lookup(old, "licenses".utf8Span.span) == nil)
        // Only duplicate cases reference both old and new directory paths.
        if !args[4].hasPrefix("duplicate") {
            checkVolume { _, files, _ in
                precondition(files[36].parent == -7 - old)
                precondition(files[33].parent == (args[4] == "nested-file" ? 36 : 35))
            }
        }
        let updated = try load(args[3])
        precondition(old != updated)
        let licenses = BaseImage.lookup(updated, "licenses".utf8Span.span)!
        let nested = BaseImage.lookup(licenses, "pkg".utf8Span.span)!
        if args[4] != "merge" {
            var disk = DataVolume()
            var files = DataVolume.Files(repeating: TemporaryFile())
            var bytes = PackagePayload()
            precondition(!disk.mount(&files, &bytes))
            precondition(VirtioBlock.transferred == 0)
            return
        }

        func verify(_ disk: inout DataVolume, _ files: inout DataVolume.Files, _ bytes: PackagePayload) {
            for i in 35...36 {
                precondition(files[i].name.count == 0 && files[i].parent == -1 && !files[i].isDirectory)
            }
            precondition(files[32].name.bytes.span.extracting(0..<files[32].name.count).equals("README"))
            precondition(files[33].name.bytes.span.extracting(0..<files[33].name.count).equals("COPYING"))
            for (i, parent, byte) in [(32, licenses, UInt8(65)), (33, nested, UInt8(66))] {
                precondition(files[i].parent == -7 - parent && files[i].size == 1)
                precondition(disk.resize(i, 1, &files, bytes) == nil)
                precondition(bytes[PackagePayload.offset(files[i].backing(i))] == byte)
            }
        }
        checkVolume { disk, files, bytes in
            verify(&disk, &files, bytes)
            precondition(VirtioBlock.transferred == 0 && files[32].attributes.mode == 0o644)
            files[32].attributes.mode = 0o600
            disk.changed(32)
            precondition(disk.commit(files, bytes))
        }
        checkVolume { disk, files, bytes in
            verify(&disk, &files, bytes)
            precondition(files[32].attributes.mode == 0o600)
        }
    }

    private static func expanded() {
        precondition(DataVolume.records == 131040 && DataVolume.cacheBlocks == 32)
        precondition(Filesystem.mountData())
        var fs = Filesystem()
        func path(_ name: String, _ at: Int = 1) -> UInt64 {
            let bytes = Array(name.utf8) + [0]
            UserSpace.memory.replaceSubrange(at..<(at + bytes.count), with: bytes)
            return UInt64(at)
        }
        func call(_ nr: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0, _ d: UInt64 = 0) -> ResultCode? {
            fs.call(UserFrame(x0: a, x1: b, x2: c, x3: d, x4: 0, x5: 0, x8: nr))
        }
        func links(_ directory: String) -> UInt64 {
            precondition(call(552, UInt64(bitPattern: -100), path(directory), 512) == .value(0))
            let bytes = UserSpace.memory
            return bytes.span.littleWord(at: 528)
        }
        func directory(_ name: String, _ expected: [String]) {
            precondition(call(552, UInt64(bitPattern: -100), path(name), 512) == .value(0))
            let bytes = UserSpace.memory
            let size = bytes.span.littleWord(at: 624)
            precondition(call(5, path(name)) == .value(3))
            var total: UInt64 = 0
            for item in [".", ".."] + expected {
                // Read one entry per call to exercise offset resumption.
                let length = UInt64((32 + item.utf8.count) & ~7)
                total += length
                precondition(call(554, 3, 512, length) == .value(length))
                precondition(UserSpace.memory[536..<(537 + item.utf8.count)].elementsEqual(Array(item.utf8) + [0]))
            }
            precondition(total == size && call(554, 3, 512, 32) == .value(0))
            precondition(call(6, 3) == .value(0))
        }
        if CommandLine.arguments.last == "--mapped-growth" {
            // SQLite maps its WAL index in 32 KiB regions. A third region
            // must grow beyond the first cache block even if its neighbour
            // is occupied and the original pages are still mapped.
            let first = UInt64(DataVolume.slotBytes)
            let size = first + 32768
            precondition(call(5, path("/data/local.sqlite-shm"), 0x202, 0o600) == .value(3))
            UserSpace.memory[256] = 0x41
            precondition(call(476, 3, 256, 1, first - 1) == .value(1))
            let occupied = Filesystem.diskBufferBytes
            precondition(occupied >= first)
            let old = fs.packageFile(3)!.index
            UserSpace.pinned = old
            precondition(call(5, path("/data/other"), 0x202, 0o600) == .value(4))
            UserSpace.memory[256] = 0x42
            precondition(call(4, 4, 256, 1) == .value(1))
            precondition(fs.packageFile(4)!.index == old + 1)
            precondition(call(95, 3) == .value(0))
            UserSpace.modified = old
            UserSpace.memory[256] = 0x43
            precondition(call(476, 3, 256, 1, size - 1) == .value(1))
            precondition(Filesystem.diskBufferBytes == occupied + 2 * first)
            let moved = fs.packageFile(3)!
            precondition(moved.index != old && moved.size == size)
            precondition(UserSpace.pinned == moved.index && UserSpace.modified == moved.index)
            precondition(call(480, 3, first) == .error(16))
            precondition(call(475, 3, 257, 2, first - 1) == .value(2))
            precondition(UserSpace.memory[257] == 0x41 && UserSpace.memory[258] == 0)
            precondition(call(475, 4, 257, 1, 0) == .value(1) && UserSpace.memory[257] == 0x42)
            precondition(call(95, 3) == .value(0) && UserSpace.modified == nil)
            UserSpace.pinned = nil
            checkVolume { disk, files, bytes in
                precondition(files[35].size == size && files[36].size == 1)
                precondition(disk.resize(35, Int(size), &files, bytes) == nil)
                precondition(disk.resize(36, 1, &files, bytes) == nil)
                let base = DataVolume.offset(files[35].backing(35))
                precondition(bytes[base + Int(first) - 1] == 0x41 && bytes[base + Int(first)] == 0)
                precondition(bytes[base + Int(size) - 1] == 0x43)
                precondition(bytes[DataVolume.offset(files[36].backing(36))] == 0x42)
            }
            print("Expanded v7 pinned WAL index growth and cold restore passed")
            return
        }
        if CommandLine.arguments.last == "--quota" {
            let mount = path("/data")
            let name = path("/data/quota", 128)
            func query(_ uid: UInt64, _ blocks: UInt64, _ inodes: UInt64) {
                precondition(call(148, mount, 0x70000, uid, 512) == .value(0))
                let memory = UserSpace.memory
                precondition(memory.span.littleWord(at: 528) == blocks)
                precondition(memory.span.littleWord(at: 552) == inodes)
            }
            precondition(call(5, name, 0x202, 0o600) == .value(3))
            precondition(call(148, mount, 0x10000, 0, name) == .value(0))
            precondition(call(4, 3, 256, 1) == .error(16))
            precondition(call(480, 3, 0) == .error(16) && fs.packageFile(3) == nil)
            precondition(call(10, name) == .error(16))
            precondition(call(148, mount, 0x80000, 0x7fff_ffff, 512) == .error(27))
            precondition(call(5, path("/data/owned", 256), 0x202, 0o600) == .value(4))
            precondition(call(480, 4, 1025) == .value(0))
            query(0, 3, 1)
            precondition(call(123, 4, 42, 0) == .value(0))
            query(0, 0, 0)
            query(42, 3, 1)
            precondition(call(9, path("/data/owned", 256), path("/data/alias", 384)) == .value(0))
            precondition(call(10, path("/data/owned", 256)) == .value(0))
            query(42, 3, 1)
            UserSpace.pinned = fs.packageFile(4)!.index
            precondition(call(10, path("/data/alias", 256)) == .value(0))
            precondition(call(6, 4) == .value(0))
            query(42, 3, 1)
            UserSpace.pinned = nil
            query(42, 0, 0)

            // Displace multiple caches' worth of ordinary files. The quota
            // file must remain addressable after every flush and eviction.
            for i in 0..<5 {
                precondition(call(5, path("/data/f\(i)", 256), 0x202, 0o600) == .value(4))
                precondition(call(480, 4, 1 << 20) == .value(0))
                precondition(call(6, 4) == .value(0))
                query(0, UInt64(i + 1) * 2048, UInt64(i + 1))
            }
            precondition(call(148, mount, 0x60000) == .value(0))
            checkVolume { disk, files, bytes in
                precondition(disk.resize(35, files[35].size, &files, bytes) == nil)
                let offset = PackagePayload.offset(files[35].backing(35))
                precondition(bytes[offset + 8] == 0 && bytes[offset + 9] == 40 && bytes[offset + 20] == 5)
            }
            precondition(call(5, path("/data/more", 256), 0x202, 0o600) == .value(4))
            VirtioBlock.failFlush = true
            precondition(call(148, mount, 0x20000) == .error(5))
            precondition(Filesystem.quotasEnabled && Filesystem.dataFailed)
            print("Quota accounting, chown, mapped unlink, eviction and failed sync passed")
            return
        }
        if CommandLine.arguments.last == "--link" {
            // Reserving a single block for a symlink can itself flush.
            // Neither the previous bank nor the new one may publish the
            // empty regular inode used while the syscall is in progress.
            precondition(call(5, path("/data/test"), 0x202, 0o600) == .value(3))
            let full = UInt64(DataVolume.cacheBlocks * DataVolume.slotBytes)
            precondition(call(480, 3, full) == .value(0))
            precondition(call(57, path("test"), path("/data/link", 128)) == .value(0))
            checkVolume { _, files, _ in precondition(files[36].name.count == 0) }
            precondition(call(95, 3) == .value(0))
            checkVolume { _, files, _ in
                precondition(files[36].isSymlink && files[36].size == 4)
            }
            print("Expanded v7 symlink snapshot under cache pressure passed")
            return
        }
        if CommandLine.arguments.last == "--high" {
            // The host generated a completely full table, with an alias
            // in slot 32 targeting the final inode under parent 131070.
            precondition(links("/data") == 3 && links("/data/dir") == 2)
            directory("/data/dir", ["file"])
            func flags(_ name: String) -> UInt64 {
                precondition(call(552, UInt64(bitPattern: -100), path(name), 512) == .value(0))
                let bytes = UserSpace.memory
                return bytes.span.littleWord(at: 512 + 132) & 0xffff_ffff
            }
            precondition(flags("/data/link") == 0x8000)
            precondition(call(34, path("/data/link"), 0x8001) == .value(0))
            precondition(flags("/data/dir/file") == 0x8001)
            let stat = UserSpace.memory
            precondition(stat.span.littleWord(at: 512 + 64) == 0) // mtime
            precondition(stat.span.littleWord(at: 512 + 80) == FileTime.now?.seconds) // ctime
            precondition(call(5, path("/data/link"), 2) == .value(3))
            precondition(call(5, path("/data/dir/file")) == .value(4))
            let clear = UserFrame(x0: 3, x1: 0, x2: 0, x3: 0, x4: 0, x5: 0, x8: 35)
            precondition(fs.call(clear, uid: 65534) == .error(1))
            precondition(call(35, 4, 2) == .error(45)) // unsupported UF_IMMUTABLE
            precondition(flags("/data/link") == 0x8001)
            precondition(call(5, path("/data/extra"), 0x202, 0o600) == .error(28))
            UserSpace.memory[256] = 42
            precondition(call(4, 3, 256, 1) == .value(1))
            precondition(call(3, 4, 257, 1) == .value(1) && UserSpace.memory[257] == 42)
            precondition(call(95, 3) == .value(0))
            checkVolume { disk, files, bytes in
                precondition(files[32].linked == 131071 && files[131071].aliases == 1)
                precondition(files[32].userFlags == 0 && files[131071].userFlags == 0x8001)
                precondition(files[131071].parent == 131070 && files[131071].size == 1)
                precondition(disk.resize(131071, 1, &files, bytes) == nil)
                precondition(bytes[PackagePayload.offset(files[131071].backing(131071))] == 42)
            }
            // One changed byte after warming both banks requires one
            // short payload, the 96-record tail and two header writes.
            precondition(call(476, 3, 256, 1, 0) == .value(1))
            precondition(call(95, 3) == .value(0))
            VirtioBlock.transferred = 0
            UserSpace.memory[256] = 78
            precondition(call(476, 3, 256, 1, 0) == .value(1))
            precondition(call(95, 3) == .value(0))
            precondition(VirtioBlock.transferred == (96 + 3) * 512)
            // Promoting the alias onto its canonical inode must touch
            // both ends of the directory, leaving the middle reusable.
            precondition(call(10, path("/data/dir/file")) == .value(0))
            VirtioBlock.transferred = 0
            precondition(call(95, 3) == .value(0))
            precondition(VirtioBlock.transferred == (128 + 96 + 3) * 512)
            checkVolume { disk, files, bytes in
                precondition(files[32].name.count == 0 && files[131071].aliases == 0)
                precondition(files[131071].userFlags == 0x8001)
                precondition(files[131071].parent == -4 && files[131071].name.count == 4)
                precondition(disk.resize(131071, 1, &files, bytes) == nil)
                precondition(bytes[PackagePayload.offset(files[131071].backing(131071))] == 78)
            }
            precondition(call(6, 3) == .value(0))
            directory("/data/dir", [])
            print("Full v7 directory, 17-bit parent, hard link promotion and bounded fsync passed")
            return
        }

        // Text exclusion is inode-based. Exercise the same package image
        // through an alias, after unlink, and across a parent exec.
        do {
            let name = path("/data/program"), alias = path("/data/also", 128)
            precondition(call(5, name, 0x202, 0o755) == .value(3))
            precondition(call(4, 3, 400, 1) == .value(1))
            precondition(call(9, name, alias) == .value(0))
            let backing = fs.packageFile(3)!.index
            func expectBusy() {
                guard case .error(26) = fs.executableResult(alias, { _ in true }) else {
                    preconditionFailure("writable executable passed exec checks")
                }
            }
            expectBusy()
            precondition(call(41, 3) == .value(4) && call(6, 3) == .value(0))
            expectBusy()
            UserSpace.pinned = backing
            UserSpace.writer = true
            precondition(call(6, 4) == .value(0))
            expectBusy()
            UserSpace.writer = false
            var image: Filesystem.ExecutableFile?
            let result = fs.executableResult(alias, identified: { image = $0 }) { $0.count == 1 }
            guard case .value(true) = result, let image else { preconditionFailure() }
            UserSpace.pinned = nil
            fs.onExec(image)
            var child = fs
            child.onFork()
            fs.onExec()
            precondition(call(33, name, 2) == .error(26) && call(33, alias, 5) == .value(0))
            precondition(call(5, name, 1) == .error(26) && call(5, alias, 0x402) == .error(26))
            precondition(call(479, alias, 0) == .error(26))
            precondition(call(10, name) == .value(0))
            precondition(call(5, alias, 2) == .error(26))
            precondition(call(10, alias) == .value(0) && fs.dataUsage.used == 4)
            precondition(call(5, name, 0x202, 0o755) == .value(3))
            precondition(fs.dataUsage.used == 5 && call(33, name, 2) == .value(0))
            child.onExit()
            precondition(fs.dataUsage.used == 4)
            precondition(call(6, 3) == .value(0) && call(10, name) == .value(0))
        }

        // Directory link counts track both parents across replacement.
        // Volatile slots resume after the persistent range, even when
        // the inline region is full.
        precondition(links("/data") == 5)
        directory("/data", ["pkgdb", "cache", "repo"])
        // Count the bytes for each name, including an alias. Changing the
        // canonical name's parent and length must update both directories.
        let wide = String(repeating: "x", count: 255)
        precondition(call(5, path("/data/repo/f"), 0x202, 0o600) == .value(3))
        precondition(call(6, 3) == .value(0))
        precondition(call(9, path("/data/repo/f"), path("/data/repo/link", 128)) == .value(0))
        directory("/data/repo", ["f", "link"])
        precondition(call(128, path("/data/repo/f"), path("/data/cache/" + wide, 128)) == .value(0))
        directory("/data/cache", [wide])
        directory("/data/repo", ["link"])
        precondition(call(137, path("/data/repo")) == .error(66))
        precondition(call(10, path("/data/cache/" + wide)) == .value(0))
        directory("/data/cache", [])
        directory("/data/repo", ["link"])
        precondition(call(10, path("/data/repo/link")) == .value(0))
        directory("/data/repo", [])
        precondition(call(136, path("/data/a"), 0o755) == .value(0))
        precondition(call(136, path("/data/repo/b"), 0o755) == .value(0))
        precondition(links("/data") == 6 && links("/data/repo") == 3)
        precondition(call(128, path("/data/a"), path("/data/repo/b", 128)) == .value(0))
        precondition(links("/data") == 5 && links("/data/repo") == 3)
        directory("/data/repo", ["b"])
        precondition(call(137, path("/data/repo/b")) == .value(0))
        directory("/data/repo", [])
        precondition(links("/data/repo") == 2)
        func checkTmp(_ used: UInt64, free: UInt64, inodes: UInt64) {
            func word(_ offset: Int) -> UInt64 { UserSpace.word(4096 + offset) }
            let request = UserFrame(x0: path("/tmp"), x1: 4096, x2: 0, x3: 0, x4: 0, x5: 0, x8: 555)
            precondition(Mounts.call(request, fs: fs) == .value(0))
            precondition(word(16) == DataVolume.slotBytes)
            precondition(word(32) == used + free)
            precondition(word(40) == free && word(48) == free)
            precondition(word(64) == inodes)
        }
        let total = DataVolume.temporaryCount
        precondition(total > 1024 && DataVolume.extentBase == 16 << 20)
        checkTmp(0, free: 32, inodes: UInt64(total))

        // Grow across the inline temporary slot using the same cache as
        // /data. Slot 0 must be a valid owner. Neither accounting nor
        // directory snapshots may include these borrowed blocks.
        let boundary = UInt64(DataVolume.temporaryBytes)
        let large = UInt64(13 * DataVolume.slotBytes + 1)
        let used = Filesystem.usedBlocks
        // A failed promotion must keep the original private mapping live.
        // Hold more than half the pool in another named temporary file.
        precondition(call(5, path("/tmp/held"), 0x202, 0o600) == .value(3))
        precondition(call(480, 3, UInt64(DataVolume.capacity / 2 + 1)) == .value(0))
        precondition(call(5, path("/tmp/mapped"), 0x202, 0o600) == .value(4))
        precondition(call(480, 4, 4096) == .value(0))
        let inline = fs.packageFile(4)!.index
        UserSpace.pinned = inline
        UserSpace.borrowed = inline
        precondition(call(480, 4, UInt64(DataVolume.capacity / 2)) == .error(28))
        checkTmp(18, free: 15, inodes: UInt64(total - 2))
        precondition(UserSpace.pinned == inline && UserSpace.borrowed == inline)
        precondition(fs.packageFile(4)!.index == inline && fs.packageFile(4)!.size == 4096)
        precondition(call(480, 4, large) == .value(0))
        checkTmp(31, free: 1, inodes: UInt64(total - 2))
        precondition(UserSpace.pinned == nil && UserSpace.borrowed == nil)
        precondition(call(10, path("/tmp/mapped")) == .value(0) && call(6, 4) == .value(0))
        precondition(call(10, path("/tmp/held")) == .value(0) && call(6, 3) == .value(0))
        for _ in 0..<4 {
            precondition(call(5, path("/tmp/large"), 0x202, 0o600) == .value(3))
            precondition(fs.packageFile(3)!.index == 0)
            UserSpace.memory[256] = 0x42
            precondition(call(476, 3, 256, 1, boundary - 1) == .value(1))
            checkTmp(2, free: 32, inodes: UInt64(total - 1))
            UserSpace.pinned = fs.packageFile(3)!.index
            precondition(call(480, 3, large) == .error(16))
            UserSpace.pinned = nil
            precondition(call(476, 3, 256, 1, large - 1) == .value(1))
            precondition(call(475, 3, 257, 2, boundary - 1) == .value(2))
            precondition(UserSpace.memory[257] == 0x42 && UserSpace.memory[258] == 0)
            let file = fs.packageFile(3)!
            precondition(file.volatile && file.size == large && DataVolume.extents.contains(file.index))
            checkTmp(14, free: 18, inodes: UInt64(total - 1))
            UserSpace.pinned = file.index
            UserSpace.modified = file.index
            precondition(call(480, 3, 0) == .error(16))
            precondition(call(95, 3) == .value(0))
            precondition(call(10, path("/tmp/large")) == .value(0))
            precondition(call(475, 3, 257, 1, large - 1) == .value(1) && UserSpace.memory[257] == 0x42)
            precondition(call(6, 3) == .value(0) && fs.temporaryUsage.used == 1)
            checkTmp(14, free: 18, inodes: UInt64(total - 1))
            UserSpace.pinned = nil
            precondition(fs.temporaryUsage.used == 0 && Filesystem.usedBlocks == used)
            checkTmp(0, free: 32, inodes: UInt64(total))
        }
        for i in 0..<total {
            precondition(call(136, path("/tmp/d\(i)"), 0o755) == .value(0))
        }
        precondition(call(136, path("/tmp/extra"), 0o755) == .error(28))
        precondition(links("/tmp") == UInt64(total + 2) && fs.temporaryUsage.used == total)
        checkTmp(0, free: 32, inodes: 0)
        // Reuse a high metadata slot. A symlink and then a regular file
        // must use separate cache runs with no stale data or attributes.
        precondition(call(137, path("/tmp/d1024")) == .value(0))
        precondition(links("/tmp") == UInt64(total + 1) && fs.temporaryUsage.used == total - 1)
        precondition(call(57, path("test"), path("/tmp/link", 128)) == .value(0))
        checkTmp(1, free: 31, inodes: 0)
        precondition(call(58, path("/tmp/link"), 256, 4) == .value(4))
        precondition(UserSpace.memory[256..<260].elementsEqual("test".utf8))
        precondition(call(10, path("/tmp/link")) == .value(0))
        precondition(call(5, path("/tmp/file"), 0x202, 0o600) == .value(3))
        precondition(call(480, 3, 512) == .value(0))
        precondition(fs.privateFileSlot(3) == nil)
        guard let high = fs.packageFile(3) else { preconditionFailure() }
        precondition(DataVolume.extents.contains(high.index) && high.volatile)
        let block = high.index - DataVolume.fileCount
        let word = Filesystem.temporaryWord(block: block, within: 4)
        precondition(word?.index == DataVolume.records + 1024 && word?.offset == 4)
        precondition(Filesystem.temporaryWord(block: block, within: 512) == nil)
        precondition(call(3, 3, 256, 4) == .value(4))
        precondition(UserSpace.memory[256..<260].allSatisfy { $0 == 0 })
        func attribute(_ nr: UInt64) -> ResultCode? {
            fs.call(UserFrame(x0: 3, x1: 1, x2: path("key"), x3: 256, x4: 1, x5: 0, x8: nr))
        }
        UserSpace.memory[256] = 91
        precondition(attribute(371) == .value(1))
        UserSpace.memory[256] = 0
        precondition(attribute(372) == .value(1) && UserSpace.memory[256] == 91)
        UserSpace.pinned = high.index
        precondition(call(10, path("/tmp/file")) == .value(0) && call(6, 3) == .value(0))
        precondition(call(5, path("/tmp/new"), 0x202, 0o600) == .error(28))
        UserSpace.pinned = nil
        precondition(call(5, path("/tmp/new"), 0x202, 0o600) == .value(3))
        precondition(attribute(372) == .error(87))
        precondition(Filesystem.temporaryWord(block: block, within: 4) == nil)
        precondition(call(6, 3) == .value(0) && call(10, path("/tmp/new")) == .value(0))
        checkTmp(0, free: 32, inodes: 1)
        precondition(fs.dataUsage.used == 3 && fs.dataUsage.capacity == 131040)

        // Statfs counts unlinked files until the last descriptor and
        // mapping disappear. Neither release needs a metadata change.
        precondition(Filesystem.usedBlocks == 0)
        precondition(call(5, path("/data/count"), 0x202, 0o600) == .value(3))
        precondition(fs.dataUsage.used == 4 && Filesystem.usedBlocks == 0)
        precondition(call(476, 3, 256, 1, 65536) == .value(1))
        // A named disk file can be evicted until pinned. The last
        // unmap also makes an unlinked file reclaimable.
        checkTmp(0, free: 32, inodes: 1)
        precondition(fs.dataUsage.used == 4 && Filesystem.usedBlocks == 2)
        UserSpace.pinned = fs.packageFile(3)!.index
        precondition(call(10, path("/data/count")) == .value(0))
        checkTmp(0, free: 30, inodes: 1)
        precondition(fs.dataUsage.used == 4 && Filesystem.usedBlocks == 2)
        precondition(call(6, 3) == .value(0))
        precondition(fs.dataUsage.used == 4 && Filesystem.usedBlocks == 2)
        UserSpace.pinned = nil
        precondition(fs.dataUsage.used == 3 && Filesystem.usedBlocks == 0)
        checkTmp(0, free: 32, inodes: 1)

        // A file stays resident while mapped. Require more than twice
        // the entire cache, with a different marker in each short tail.
        let end = UInt64(7 * DataVolume.slotBytes + 13)
        for n in 0..<10 {
            let fd = UInt64(3 + n)
            precondition(call(5, path("/data/run\(n)"), 0x202, 0o600) == .value(fd))
            UserSpace.memory[256] = UInt8(41 + n)
            precondition(call(476, fd, 256, 1, end) == .value(1))
            if n == 0 { UserSpace.pinned = fs.packageFile(fd)!.index + 4 }
        }
        precondition(VirtioBlock.transferred > 0)
        precondition(fs.packageFile(3)!.index + 4 == UserSpace.pinned)
        checkTmp(0, free: 24, inodes: 1)
        precondition(call(480, 3, 1) == .error(16))
        UserSpace.pinned = nil
        for n in 0..<10 {
            let fd = UInt64(3 + n)
            precondition(call(475, fd, 257, 2, end - 1) == .value(2))
            precondition(UserSpace.memory[257] == 0 && UserSpace.memory[258] == 41 + n)
        }
        precondition(call(95, 3) == .value(0))
        checkVolume { disk, files, bytes in
            for n in 0..<10 {
                let i = n + 35
                precondition(files[i].extent < 0 && files[i].size == end + 1)
                precondition(disk.resize(i, files[i].size, &files, bytes) == nil)
                let base = PackagePayload.offset(files[i].backing(i))
                precondition(bytes[base] == 0 && bytes[base + Int(end)] == 41 + n)
                disk.evict(-1, &files)
            }
        }
        // The newest payload fails its CRC, so mount must recover all
        // files from the prior bank, including uncached payloads.
        UserSpace.memory[256] = 94
        precondition(call(476, 3, 256, 1, 0) == .value(1))
        precondition(call(95, 3) == .value(0))
        let second = VirtioBlock.sectors / 2 + 1
        func generation(_ bank: UInt64) -> UInt64 {
            let header = VirtioBlock.writes[bank]!
            return header.span.littleWord(at: 8)
        }
        let latest: UInt64 = generation(1) > generation(second) ? 1 : second
        let table = VirtioBlock.writes[latest + 1]!
        let first = table.span.littleWord(at: 3 * 512 + 48)
        let sector = latest + 1 + UInt64(DataVolume.records) + first * 128
        precondition(VirtioBlock.writes[sector]![0] == 94)
        VirtioBlock.writes[sector]![0] ^= 1
        checkVolume { disk, files, bytes in
            precondition(disk.resize(35, files[35].size, &files, bytes) == nil)
            let base = PackagePayload.offset(files[35].backing(35))
            precondition(bytes[base] == 0 && bytes[base + Int(end)] == 41)
        }
        VirtioBlock.writes[sector]![0] ^= 1
        // Fail a durability barrier. The last published bank must survive.
        UserSpace.memory[256] = 99
        precondition(call(476, 3, 256, 1, 0) == .value(1))
        VirtioBlock.failFlush = true
        precondition(call(95, 3) == .error(5) && Filesystem.dataFailed)
        checkVolume { disk, files, bytes in
            precondition(disk.resize(35, files[35].size, &files, bytes) == nil)
            precondition(bytes[PackagePayload.offset(files[35].backing(35))] == 94)
        }
        print("Expanded v7 cache eviction, refills, CRC and failed flush rollback tests passed")
    }

    @inline(never)
    static func legacy() {
        precondition(Filesystem.mountData())
        var fs = Filesystem()
        let name = Array("/data/datafile".utf8) + [0]
        UserSpace.memory.replaceSubrange(1...name.count, with: name)
        func call(_ nr: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0, _ d: UInt64 = 0) -> ResultCode? {
            fs.call(UserFrame(x0: a, x1: b, x2: c, x3: d, x4: 0, x5: 0, x8: nr))
        }
        let size: UInt64 = (17 << 20) + 1
        precondition(call(5, 1, 0x202, 0o600) == .value(3))
        precondition(call(480, 3, size) == .value(0))
        precondition(call(480, 3, UInt64(DataVolume.capacity) + 1) == .error(27))
        let index = fs.packageFile(3)!.index
        precondition(index == DataVolume.fileCount)
        UserSpace.pinned = index + 17
        precondition(call(480, 3, 1) == .error(16))
        UserSpace.pinned = nil
        UserSpace.memory[64] = 81
        precondition(call(476, 3, 64, 1, size - 1) == .value(1))
        precondition(call(95, 3) == .value(0))
        precondition(call(476, 3, 64, 1, 0) == .value(1))
        precondition(call(95, 3) == .value(0))

        // Overwrite one byte. Only its 64 KiB block and metadata need
        // updating, even when several MiB of the same file are live.
        VirtioBlock.transferred = 0
        UserSpace.memory[64] = 73
        precondition(call(476, 3, 64, 1, 0) == .value(1))
        precondition(call(95, 3) == .value(0))
        precondition(VirtioBlock.transferred == 65536 + 6 * 512)
        var files = DataVolume.Files(repeating: TemporaryFile())
        var bytes = PackagePayload()
        var disk = DataVolume()
        let base = DataVolume.offset(index)
        precondition(disk.mount(&files, &bytes))
        precondition(files[35].size == size && bytes[base] == 73 && bytes[base + 1] == 0)
        precondition(bytes[base + Int(size) - 1] == 81)
        // Corruption of the newest payload must restore the older copy.
        let block: UInt64 = DataVolume.sectors / 2 + 2 + UInt64(DataVolume.records)
        VirtioBlock.writes[block]![0] ^= 1
        disk = DataVolume()
        precondition(disk.mount(&files, &bytes) && bytes[base] == 81)
        // High-numbered writable entries must not reuse the inode
        // numbers of /usr/local directories on the same device.
        for i in 36...512 {
            let path = Array("/data/f\(i)".utf8) + [0]
            UserSpace.memory.replaceSubrange(1...path.count, with: path)
            precondition(call(5, 1, 0x202, 0o600) == .value(4))
            if i == 512 {
                precondition(call(551, 4, 512) == .value(0))
                let memory = UserSpace.memory
                precondition(memory.span.littleWord(at: 520) > UInt32.max)
            }
            precondition(call(6, 4) == .value(0))
        }
        // f56 and f257 collide in the disk name index. Exercise removal
        // from the middle of a chain, replacement, cross-parent moves,
        // slot reuse, and a still-open descriptor on the replaced inode.
        func guestPath(_ name: String, _ at: Int = 1) -> UInt64 {
            let bytes = Array(name.utf8) + [0]
            UserSpace.memory.replaceSubrange(at..<(at + bytes.count), with: bytes)
            return UInt64(at)
        }
        precondition(call(10, guestPath("/data/f56")) == .value(0))
        precondition(call(33, guestPath("/data/f56")) == .error(2))
        precondition(call(5, guestPath("/data/f257")) == .value(4))
        precondition(call(5, guestPath("/data/f56"), 0x202, 0o600) == .value(5))
        precondition(call(4, 5, 64, 1) == .value(1))
        precondition(call(128, guestPath("/data/f56"), guestPath("/data/f257", 128)) == .value(0))
        precondition(call(3, 4, 66, 1) == .value(0))
        precondition(call(33, guestPath("/data/f56")) == .error(2))
        precondition(call(128, guestPath("/data/f257"), guestPath("/data/cache/f257", 128)) == .value(0))
        precondition(call(33, guestPath("/data/f257")) == .error(2))
        precondition(call(5, guestPath("/data/cache/f257")) == .value(6))
        precondition(call(3, 6, 66, 1) == .value(1) && UserSpace.memory[66] == 73)
        for fd: UInt64 in 4...6 { precondition(call(6, fd) == .value(0)) }
        // Hard links are directory names for a single inode. Losing its
        // first name must not release a live file or serialize a dead ID.
        let a = guestPath("/data/f50")
        let b = guestPath("/data/hard-a", 128)
        let c = guestPath("/data/hard-b", 256)
        precondition(call(5, a, 2) == .value(4))
        precondition(call(4, 4, 64, 1) == .value(1))
        precondition(call(9, a, b) == .value(0))
        precondition(call(9, b, c) == .value(0))
        precondition(call(10, a) == .value(0))
        precondition(call(95, 4) == .value(0))
        disk = DataVolume()
        precondition(disk.mount(&files, &bytes))
        precondition(files[50].aliases == 1 && files[50].size == 1)
        precondition(files[50].name.count == 6)
        precondition(files[513].linked == 50 || files[514].linked == 50)
        precondition(call(10, b) == .value(0))
        precondition(call(128, c, a) == .value(0))
        precondition(call(6, 4) == .value(0))
        // Fill the free slot left by replacement, then reach the last
        // disk slot. An unlinked descriptor keeps its slot until close.
        for i in 512..<(32 + DataVolume.records) {
            let name = guestPath("/data/full\(i)")
            precondition(call(5, name, 0x202, 0o600) == .value(4))
            precondition(call(6, 4) == .value(0))
        }
        let extra = guestPath("/data/extra", 128)
        precondition(call(5, extra, 0x202, 0o600) == .error(28))
        let old = guestPath("/data/f36")
        precondition(call(5, old) == .value(4))
        precondition(call(10, old) == .value(0))
        precondition(call(5, extra, 0x202, 0o600) == .error(28))
        precondition(call(6, 4) == .value(0))
        precondition(call(5, extra, 0x202, 0o600) == .value(4))
        precondition(call(33, old) == .error(2) && call(6, 4) == .value(0))
        print("Desktop shared storage, directory index, dirty block and rollback tests passed")
    }

    // Use the same 4 GiB v7 volume with a reduced cache on the host.
    static func streaming() {
        precondition(Filesystem.mountData())
        var fs = Filesystem()
        func call(_ nr: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0, _ d: UInt64 = 0) -> ResultCode? {
            fs.call(UserFrame(x0: a, x1: b, x2: c, x3: d, x4: 0, x5: 0, x8: nr))
        }
        func path(_ value: String) -> UInt64 {
            let name = Array(value.utf8) + [0]
            UserSpace.memory.replaceSubrange(1...name.count, with: name)
            return 1
        }
        func read(_ at: UInt64, _ expected: [UInt8]) {
            precondition(call(475, 4, 128, UInt64(expected.count), at) == .value(UInt64(expected.count)))
            precondition(Array(UserSpace.memory[128..<(128 + expected.count)]) == expected)
        }
        // Warm both copies of a cached neighbour, including the very
        // first disk block. The next stage must not trust its mirror.
        UserSpace.memory[64] = 0x19
        precondition(call(5, path("/data/other"), 0x202, 0o600) == .value(3))
        precondition(call(4, 3, 64, 1) == .value(1))
        precondition(call(95, 3) == .value(0))
        precondition(call(5, path("/data/large"), 0x202, 0o600) == .value(4))
        precondition(call(95, 4) == .value(0))
        let edge = UInt64(DataVolume.capacity)
        let last = edge + 128
        precondition(call(480, 4, UInt64(DataVolume.maxFileSize + 1)) == .error(27))
        UserSpace.memory[64] = 0x67
        precondition(call(4, 4, 64, 1) == .value(1))
        UserSpace.memory[65] = 0x52
        precondition(call(476, 4, 64, 2, edge - 1) == .value(2))
        precondition(fs.packageFile(4) == nil)
        read(0, [0x67, 0])
        read(edge - 2, [0, 0x67, 0x52])
        precondition(call(480, 4, last) == .value(0))
        precondition(call(5, path("/data/large"), 0xa) == .value(5))
        VirtioBlock.transferred = 0
        precondition(call(4, 5, 65, 1) == .value(1))
        precondition(VirtioBlock.transferred == 512)
        read(last - 1, [0, 0x52])
        precondition(call(95, 4) == .value(0))
        read(edge - 1, [0x67, 0x52])
        read(last, [0x52])
        // Restore using a new driver's state, never the producing cache.
        var cold = DataVolume()
        var files = DataVolume.Files(repeating: TemporaryFile())
        var bytes = PackagePayload()
        precondition(cold.mount(&files, &bytes))
        precondition(files[36].extent < 0 && files[36].size == last + 1)
        var out = [UInt8](repeating: 0, count: 2)
        var span = out.mutableSpan
        precondition(cold.readRun(36, size: Int(last + 1), at: Int(edge - 1), into: &span))
        precondition(out == [0x67, 0x52])
        precondition(cold.resize(35, 1, &files, bytes) == nil)
        precondition(bytes[DataVolume.offset(files[35].backing(35))] == 0x19)

        // Shrink and re-extend through a partial sector. No discarded
        // tail may become visible, even before fsync.
        precondition(call(480, 4, edge) == .value(0))
        precondition(call(480, 4, last + 1) == .value(0))
        read(edge - 1, [0x67, 0])
        read(last, [0])
        precondition(call(95, 4) == .value(0))
        let base = UInt64(DataVolume.records + 2)
        VirtioBlock.writes[base + edge / 512]![0] ^= 1
        // A corrupt newest direct payload must select the previous bank.
        cold = DataVolume()
        precondition(cold.mount(&files, &bytes))
        var again = out.mutableSpan
        precondition(cold.readRun(36, size: Int(last + 1), at: Int(edge - 1), into: &again))
        precondition(out == [0x67, 0x52])
        precondition(call(480, 4, 0) == .value(0))
        precondition(call(3, 4, 128, 1) == .value(0))
        // Interleave two direct writers, force an implicit seal and
        // copy across a block boundary using explicit off_t cursors.
        precondition(call(5, path("/data/sibling"), 0x202, 0o600) == .value(6))
        precondition(call(476, 4, 64, 2, edge - 1) == .value(2))
        precondition(call(476, 6, 65, 1, last) == .value(1))
        let offIn: UInt64 = 192, offOut: UInt64 = 200
        precondition(UserSpace.write(offIn, 16) {
            $0.storeWord(edge - 2, at: 0)
            $0.storeWord(edge - 1, at: 8)
        })
        let copy = UserFrame(x0: 4, x1: offIn, x2: 6, x3: offOut, x4: 3, x5: 0, x8: 569)
        precondition(fs.call(copy) == .value(3))
        precondition(UserSpace.read(offIn, 16) {
            $0.littleWord(at: 0) == edge + 1 && $0.littleWord(at: 8) == edge + 2
        } == true)
        precondition(call(475, 6, 128, 3, edge - 1) == .value(3))
        precondition(Array(UserSpace.memory[128..<131]) == [0, 0x67, 0x52])
        precondition(UserSpace.write(offIn, 16) {
            $0.storeWord(edge, at: 0)
            $0.storeWord(1, at: 8)
        })
        precondition(call(580, 6, 1, offIn) == .value(0))
        precondition(call(95, 6) == .value(0))
        precondition(call(475, 6, 128, 3, edge - 1) == .value(3))
        precondition(Array(UserSpace.memory[128..<131]) == [0, 0, 0x52])
        read(edge - 1, [0x67, 0x52])
        // A private cold run must follow bank switches after unlink
        // without retaining a directory record or exposing another inode.
        precondition(call(10, path("/data/sibling")) == .value(0))
        precondition(call(476, 4, 65, 1, last) == .value(1))
        precondition(call(95, 4) == .value(0))
        precondition(call(475, 6, 128, 2, edge) == .value(2))
        precondition(Array(UserSpace.memory[128..<130]) == [0, 0x52])
        precondition(call(6, 6) == .value(0))
        precondition(call(480, 4, 0) == .value(0))
        VirtioBlock.failFlush = true
        VirtioBlock.transferred = 0
        precondition(call(480, 4, last) == .error(5))
        precondition(VirtioBlock.transferred == 512 && Filesystem.dataFailed)
        print("v7 direct I/O, append, truncate, cold restore and CRC fallback passed")
    }

    private static func coldMirror() {
        let size = DataVolume.slotBytes + 1
        checkVolume { disk, files, bytes in
            files[35].name = TemporaryFile.Name("two".utf8Span.span)
            files[35].parent = -4
            precondition(disk.resize(35, size, &files, bytes) == nil)
            files[35].size = size
            let base = DataVolume.offset(files[35].backing(35))
            bytes[base] = 0x21
            bytes[base + size - 1] = 0x22
            for _ in 0..<2 {
                disk.changed(35)
                precondition(disk.commit(files, bytes))
            }
        }
        // Both banks now have the same payload. A cold commit still
        // publishes a directory and two headers but no payload sectors.
        checkVolume { disk, files, bytes in
            disk.changed(35)
            VirtioBlock.transferred = 0
            precondition(disk.commit(files, bytes))
            precondition(VirtioBlock.transferred == 6 * 512)
        }
        // Alter one byte of the inactive bank. The directory and CRCs
        // still match, so only a byte comparison detects this damage.
        let directory = VirtioBlock.writes[2]!
        let first = directory.span.littleWord(at: 3 * 512 + 48)
        let tail = 2 + UInt64(DataVolume.records) + (first + 1) * 128
        VirtioBlock.writes[tail]![0] ^= 1
        checkVolume { disk, files, bytes in
            disk.changed(35)
            VirtioBlock.transferred = 0
            precondition(disk.commit(files, bytes))
            precondition(VirtioBlock.transferred == 7 * 512)
            precondition(VirtioBlock.writes[tail]![0] == 0x22)
        }
        print("Expanded v7 cold mirror reuse and damaged sector repair passed")
    }

    private static func directoryTail() {
        checkVolume { disk, files, bytes in
            // The first chunk changes length across a sparse gap. On
            // both banks a remount must validate its new zero padding.
            let name = TemporaryFile.Name("map".utf8Span.span)
            files[35].name = name
            files[35].parent = -4
            precondition(disk.resize(35, 1, &files, bytes) == nil)
            files[35].size = 1
            let index = files[35].backing(35)
            bytes[DataVolume.offset(index)] = 71
            for _ in 0..<2 {
                disk.changed(35)
                precondition(disk.commit(files, bytes))
            }
            files[310].name = TemporaryFile.Name("end".utf8Span.span)
            files[310].parent = -4
            for i in [310, 35] {
                disk.changed(i)
                precondition(disk.commit(files, bytes))
            }
            // A shared mapping can change payload bytes without any
            // file write syscall or metadata update.
            bytes[DataVolume.offset(index)] = 72
            UserSpace.modified = index
            VirtioBlock.transferred = 0
            disk.collectMappings()
            precondition(disk.commit(files, bytes) && VirtioBlock.transferred == 65536 + 3 * 512)
            checkVolume { cold, entries, data in
                precondition(entries[310].name.count == 3)
                precondition(cold.resize(35, 1, &entries, data) == nil)
                precondition(data[DataVolume.offset(entries[35].backing(35))] == 72)
            }
            files[310] = TemporaryFile()
            disk.changed(310)
            precondition(disk.commit(files, bytes))
            checkVolume { _, entries, _ in
                precondition(entries[310].name.count == 0 && entries[35].size == 1)
            }
            // A rejected newer bank can describe blocks beyond the
            // older bank's active prefix. Reusing one of those slots
            // must never free blocks from the recovered live map.
            files[310].name = TemporaryFile.Name("bad".utf8Span.span)
            files[310].parent = -4
            precondition(disk.resize(310, 1, &files, bytes) == nil)
            files[310].size = 1
            disk.changed(310)
            precondition(disk.commit(files, bytes))
            let second = VirtioBlock.sectors / 2 + 1
            let tail = VirtioBlock.writes[second + 257]!
            let first = tail.span.littleWord(at: (310 - 32 - 256) * 512 + 48)
            let payload = second + 1 + UInt64(DataVolume.records) + first * 128
            VirtioBlock.writes[payload]![0] ^= 1
            checkVolume { restored, entries, data in
                precondition(entries[310].name.count == 0)
                restored.changed(35)
                precondition(restored.commit(entries, data))
                restored.discard(310, &entries)
            }
        }
        print("Expanded v7 sparse directory growth, mapped changes and trimming passed")
    }

    // Force a persistent block from offset 3 into the gap at 0. The
    // writable view has already closed. A cold mount must see its write.
    private static func movedDirty() {
        checkVolume { disk, files, bytes in
            let block = DataVolume.slotBytes
            let first = DataVolume.fileCount
            for i in 0...1 {
                files[i].name = TemporaryFile.Name("temp".utf8Span.span)
                files[i].largeTemporary = true
            }
            precondition(disk.pool.resize(0, block * 3, &files, bytes) == nil)
            files[0].size = block * 3
            files[35].name = TemporaryFile.Name("map".utf8Span.span)
            files[35].parent = -4
            precondition(disk.resize(35, 4096, &files, bytes) == nil)
            files[35].size = 4096
            let index = files[35].backing(35)
            precondition(index == first + 3)
            bytes[DataVolume.offset(index)] = 71
            for _ in 0..<2 {
                disk.changed(35)
                precondition(disk.commit(files, bytes))
            }
            precondition(disk.pool.resize(1, 3 * block, &files, bytes) == nil)
            files[1].size = 3 * block
            disk.pool.discardTemporary(0, &files)
            bytes[DataVolume.offset(index)] = 72
            UserSpace.modified = index
            precondition(disk.pool.resize(2, 28 * block, &files, bytes) == nil)
            files[2].largeTemporary = true
            files[2].size = 28 * block
            precondition(files[35].backing(35) == first)
            disk.collectMappings()
            precondition(disk.dirty && disk.commit(files, bytes))
            checkVolume { cold, entries, data in
                precondition(cold.resize(35, 4096, &entries, data) == nil)
                precondition(data[DataVolume.offset(entries[35].backing(35))] == 72)
            }
        }
    }

    private static func pageWrites() {
        var pool = PackagePool()
        let index = DataVolume.firstSlot
        pool.claim(index, 2..<5)
        for i in 2..<5 {
            precondition(pool.blocks[i].dirtyPages == .max)
            pool.blocks[i].dirtyPages = 0
        }
        pool.invalidate(2, 4096..<8192)
        pool.invalidate(2, 65535..<65537)
        pool.invalidate(2, 65536 + 8191 ..< 3 * 65536)
        precondition(!pool.dirty(2 * 16) && pool.dirty(2 * 16 + 1))
        precondition(pool.blocks[2].dirtyPages == 0x8002)
        precondition(pool.blocks[3].dirtyPages == .max && pool.blocks[4].dirtyPages == .max)
        pool.relocate(index, from: 2, to: 3, count: 3)
        precondition(pool.blocks[2].owner == nil && pool.blocks[3].dirtyPages == 0x8002)
        pool.relocate(index, from: 3, to: 1, count: 3)
        precondition(pool.blocks[4].owner == nil && pool.blocks[5].owner == nil)
        precondition(pool.blocks[1].dirtyPages == 0x8002 && pool.blocks[3].owner == index)
        pool.release(index, 1..<4)
    }

    static func main() throws {
        pageWrites()
        let path = URL(fileURLWithPath: CommandLine.arguments[1])
        VirtioBlock.fixture = try Data(contentsOf: path, options: .alwaysMapped)
        if CommandLine.arguments.last == "--dirty-move" { movedDirty() }
        else if CommandLine.arguments.last == "--directory-upgrade" { try directoryUpgrade() }
        else if CommandLine.arguments.last == "--mirror" { coldMirror() }
        else if CommandLine.arguments.last == "--tail" { directoryTail() }
        else if CommandLine.arguments.last == "--stream" { streaming() }
        else if DataVolume.expanded { expanded() }
        else { legacy() }
    }
}
#endif
