// Read-only host check for zfs_checkpoint.py. Use the installed kernel's
// GPT, ZFS, and intent log parsers before and after stock FreeBSD replay.
import Foundation

private enum Failure: Error { case geometry, metadata, architecture }

@main
struct ZFSCheckpointProbe {
    static func main() {
        do { try inspect() }
        catch {
            FileHandle.standardError.write(Data("ZFS image validation failed (\(error))\n".utf8))
            exit(1)
        }
    }

    private static func inspect() throws {
        let args = CommandLine.arguments
        guard args.count == 3, args[1] == "arm64" || args[1] == "amd64" else { throw Failure.architecture }
        let url = URL(fileURLWithPath: args[2])
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw Failure.geometry }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let length = try file.seekToEnd(), capacity = length / 512
        guard length % 512 == 0, capacity >= 1024 else { throw Failure.geometry }

        func partition(backup: Bool) throws -> NativeGPT? {
            try file.seek(toOffset: backup ? length - UInt64(NativeGPT.length) : 512)
            guard let data = try file.read(upToCount: NativeGPT.length) else { return nil }
            let bytes = [UInt8](data)
            return NativeGPT(bytes.span, capacity: capacity, backup: backup)
        }
        guard let layout = try partition(backup: false), layout.zfs,
              try partition(backup: true) == layout else { throw Failure.geometry }

        func read(_ sector: UInt64, _ bytes: inout MutableSpan<UInt8>) -> Bool {
            guard sector < layout.sectors, !bytes.isEmpty, bytes.count % 512 == 0,
                  UInt64(bytes.count / 512) <= layout.sectors - sector else { return false }
            do {
                try file.seek(toOffset: (layout.start + sector) * 512)
                guard let data = try file.read(upToCount: bytes.count), data.count == bytes.count
                    else { return false }
                let input = [UInt8](data)
                for i in 0..<input.count { bytes[i] = input[i] }
                return true
            } catch { return false }
        }
        guard ZFSVdev.select(sectors: layout.sectors, read: read)?.clean == true,
              var pool = ZFS.open(sectors: layout.sectors, read: read),
              let loader = pool.info("/boot/loader.efi".utf8Span.span, read: read), loader.regular
            else { throw Failure.metadata }
        var header = [UInt8](repeating: 0, count: 512)
        var output = header.mutableSpan
        guard pool.read(loader, offset: 0, into: &output, read: read) == 512,
              header.span.zfs16(0) == 0x5a4d else { throw Failure.architecture }
        let pe = Int(header.span.zfs32(60))
        guard (64...416).contains(pe), header.span.zfs32(pe) == 0x4550,
              header.span.zfs16(pe + 4) == (args[1] == "arm64" ? 0xaa64 : 0x8664),
              header.span.zfs16(pe + 24) == 0x20b, header.span.zfs16(pe + 92) == 10
            else { throw Failure.architecture }
        let id = pool.identity
        print(layout.start, layout.sectors, id.poolGUID, id.vdevGUID, id.bootDataset,
              id.txg, pool.writable ? 1 : 0, pool.remainingTransactions, pool.transactionCapacity)
    }
}
