// FreeBSD 15.2 sys/nfs/nfs_nfssvc.c and sys/fs/nfs/nfs_commonport.c.
// The scheduler owns one control plane. Callers in capability mode or in a
// jail are filtered before dispatch. No pointer to user memory is retained.
struct NFSControl {
    private static let newStruct: UInt32 = 0x2000_0000
    private static let stats: UInt32 = 0x0040_0000

    // The registered nfsuserd port persists until explicitly deleted,
    // including across the fork/exit of the registering process.
    private var userPort: UInt16?
    #if NETWORK
    private var userSocket: Int?
    #endif

    private func statistics(_ flags: UInt32, _ address: UInt64) -> ResultCode {
        let size: UInt64
        if flags & Self.newStruct == 0 {
            size = 564 // ext_nfsstats
        } else {
            guard let version = UserSpace.read(address, 4, { data in
                UInt32(data[0]) | UInt32(data[1]) << 8 | UInt32(data[2]) << 16 | UInt32(data[3]) << 24
            }) else { return .error(14) }
            switch version {
            case 1: size = 4344 // nfsstatsov1
            case 2: size = 5272 // nfsstatsv1
            default: return .error(1)
            }
        }
        // No NFS mounts, exports or RPC I/O. Both reset sets therefore
        // stay empty. The version is input-only, including for nfsstatsv1.
        return empty(address, size)
    }

    private func empty(_ address: UInt64, _ size: UInt64) -> ResultCode {
        UserSpace.write(address, size) { $0.update(repeating: 0) } ? .value(0) : .error(14)
    }

    private func dump(_ address: UInt64, locks: Bool, fs: borrowing Filesystem) -> ResultCode {
        // nfsd_dumplocklist has a leading pathname, nfsd_dumplist does not.
        guard let (path, count, output) = UserSpace.read(address, locks ? 24 : 16, { bytes in
            (locks ? bytes.littleWord(at: 0) : 0,
             bytes.littleWord(at: locks ? 8 : 0) & 0xffff_ffff,
             bytes.littleWord(at: locks ? 16 : 8))
        }) else { return .error(14) }
        guard count > 0 && count <= 10000 else { return .error(1) }
        if locks, case .error(let e) = fs.mountID(path: path) { return .error(e) }
        // FreeBSD clears the entire requested array. The first zero
        // client ID length marks the end of the (currently empty) list.
        return empty(output, count * (locks ? 2120 : 1076))
    }

    private mutating func register(_ address: UInt64, modern: Bool) -> ResultCode {
        guard let (family, port) = UserSpace.read(address, modern ? 4 : 2, { bytes in
            let i = modern ? 2 : 0
            return (modern ? bytes[0] : 2, UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1]))
        }) else { return .error(14) }
        guard userPort == nil else { return .error(1) }
        guard family == 2 else { return .error(6) } // IPv4 only
        guard port != 0 else { return .error(49) }
        #if NETWORK
        if Network.interfaceRunning {
            let result = Network.rpcLoopback(port)
            guard case .value(let slot) = result else { return result }
            userSocket = Int(slot)
        }
        #endif
        userPort = port
        return .value(0)
    }

    mutating func call(_ r: UserFrame, fs: borrowing Filesystem, uid: UInt64) -> ResultCode {
        let flags = UInt32(truncatingIfNeeded: r.x0)
        guard uid == 0 || flags & ~(Self.stats | Self.newStruct) == 0 else { return .error(1) }
        let arg = r.x1
        switch flags & ~Self.newStruct {
        case Self.stats, Self.stats | 0x0100_0000, Self.stats | 0x0200_0000, Self.stats | 0x0300_0000:
            return statistics(flags, arg)
        case 0x1000: // NFSSVC_NFSUSERDPORT
            return register(arg, modern: flags & Self.newStruct != 0)
        case 0x2000: // NFSSVC_NFSUSERDDELPORT
            #if NETWORK
            if let slot = userSocket { Network.release(slot); userSocket = nil }
            #endif
            userPort = nil
            return .value(0)
        case 0x1_0000, 0x2_0000: // DUMPCLIENTS, DUMPLOCKS
            return dump(arg, locks: flags & 0x2_0000 != 0, fs: fs)
        case 0x1000_0000: // DUMPMNTOPTS
            guard let (path, size) = UserSpace.read(arg, 24, { ($0.littleWord(at: 0), $0.littleWord(at: 8)) })
            else { return .error(14) }
            guard size >= 256, size <= 1024 else { return .error(22) }
            if case .error(let e) = fs.mountID(path: path) { return .error(e) }
            return .error(22) // valid path on a non-NFS filesystem
        case 0x4000_0000: // FORCEDISM searches the NFS mount list by exact name
            return UserSpace.string(arg, limit: 1025, tooLong: ResultCode.error(63)) { _ in .error(22) } ?? .error(14)
        case 0: return .error(22)
        default: return .error(45) // no NFS daemon, export or identity cache yet
        }
    }
}
