// Host audit only. No file is executed. Include every regular file with any
// execute bit, counting hard-linked names separately from distinct inodes.
import Foundation
import Synchronization

enum Platform {
    static let image = Mutex(Data())
    static var machine: UInt16 { image.withLock { UInt16($0[4]) | UInt16($0[5]) << 8 } }

    static func withBase<T>(_ body: (Span<UInt8>) -> T) -> T {
        let snapshot = image.withLock { $0 }
        return body(snapshot.span)
    }
}

private struct Count {
    var paths = 0
    var inodes = Set<UInt64>()

    mutating func add(_ inode: UInt64) {
        paths += 1
        inodes.insert(inode)
    }

    func report(_ description: String) {
        let names = paths == 1 ? "path" : "paths"
        let files = inodes.count == 1 ? "inode" : "inodes"
        print("  \(paths) \(names), \(inodes.count) \(files)  \(description)")
    }
}

@main
struct BaseExecutables {
    // The kernel parser deliberately returns nil without a diagnostic.
    // Classify only observable differences after it rejects a main program.
    static func rejection(_ bytes: Span<UInt8>, machine: UInt16) -> String {
        guard bytes.count >= 64 else { return "short ELF header" }
        if bytes[4] == 1 { return "ELF32" }
        if bytes[7] != 9 { return "OSABI \(bytes[7]) instead of FreeBSD" }
        if ELFImage.parse(bytes, machine: machine, linker: true) != nil {
            return "accepted as runtime linker only"
        }
        return "other ELF parser check"
    }

    static func audit(_ file: String) throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: file), options: .mappedIfSafe)
        guard data.count >= 24 else { fatalError("Short image \(file)") }
        Platform.image.withLock { $0 = data }
        defer { Platform.image.withLock { $0 = Data() } }
        let machine = Platform.machine
        guard (machine == 183 || machine == 62), BaseImage.active else {
            fatalError("Invalid base image \(file)")
        }
        var regular = Count(), elf = Count(), accepted = Count(), rejected = Count()
        var dynamic = Count(), fixed = Count(), scripts = Count(), shell = Count(), other = Count()
        var unsupported = Count(), scriptErrors = [String: Count]()
        var failures = [String](), oversized = [String]()
        for index in 0..<BaseImage.count {
            guard let info = BaseImage.stat(index) else { fatalError("Invalid metadata at \(index)") }
            guard info.mode & 0o170000 == 0o100000, info.mode & 0o111 != 0 else { continue }
            let inode = info.inode
            regular.add(inode)
            guard let path = BaseImage.path(index, { name in
                String(decoding: (0..<name.count).map { name[$0] }, as: UTF8.self)
            }) else { fatalError("Invalid path at \(index)") }
            let visited: Void? = BaseImage.contents(index) { bytes in
                if bytes.count >= 4, bytes[0] == 127, bytes[1] == 69, bytes[2] == 76, bytes[3] == 70 {
                    elf.add(inode)
                    guard let image = ELFImage.parse(bytes, machine: machine) else {
                        rejected.add(inode)
                        failures.append("\(path)  \(rejection(bytes, machine: machine))")
                        return
                    }
                    accepted.add(inode)
                    guard image.interpreted else { fixed.add(inode); return }
                    dynamic.add(inode)
                    // This is one additional address-space constraint, not a
                    // simulation of the page mapper, rtld or syscall support.
                    for i in 0..<image.phnum {
                        guard let segment = image.segment(at: i, in: bytes), segment.memorySize > 0 else { continue }
                        if image.base + segment.address + segment.memorySize > image.interpreterBase {
                            oversized.append(path)
                            break
                        }
                    }
                } else if bytes.count >= 2, bytes[0] == 35, bytes[1] == 33 {
                    scripts.add(inode)
                    var args = ExecArguments()
                    let name = path.utf8Span.span
                    precondition(args.append(name, environment: false))
                    if let error = args.stageScript(bytes, path: name) {
                        unsupported.add(inode)
                        let first = (2..<min(bytes.count, 4096)).prefix { bytes[$0] != 10 && bytes[$0] != 0 }
                        let line = String(decoding: first.map { bytes[$0] }, as: UTF8.self)
                        let interpreter = line.split(whereSeparator: { $0.isWhitespace }).first ?? "<empty>"
                        scriptErrors["\(interpreter) (errno \(error))", default: Count()].add(inode)
                    } else {
                        precondition(args.shellScript)
                        shell.add(inode)
                    }
                } else {
                    other.add(inode)
                }
            }
            guard visited != nil else { fatalError("Invalid file \(path)") }
        }
        precondition(elf.paths + scripts.paths + other.paths == regular.paths)
        precondition(accepted.paths + rejected.paths == elf.paths)
        precondition(shell.paths + unsupported.paths == scripts.paths)
        print("\(machine == 183 ? "arm64" : "amd64")  \(file)  \(BaseImage.count) entries")
        regular.report("executable-mode regular files, excluding symlinks")
        elf.report("ELF candidates")
        accepted.report("accepted by the main ELF parser")
        dynamic.report("  dynamically linked")
        fixed.report("  static")
        rejected.report("rejected by the main ELF parser")
        for reason in failures.sorted() { print("    \(reason)") }
        print("  \(oversized.count) accepted paths exceed the dynamic linker address boundary")
        for path in oversized.sorted() { print("    \(path)") }
        scripts.report("shebang scripts")
        shell.report("  staged by the /bin/sh script handler")
        unsupported.report("  rejected by the script handler")
        for key in scriptErrors.keys.sorted() { scriptErrors[key]!.report("    \(key)") }
        other.report("neither ELF nor shebang")
        print("Parser checks only. No program was executed.")
    }

    static func main() throws {
        guard CommandLine.arguments.count > 1 else { fatalError("Supply one or more base images") }
        for file in CommandLine.arguments.dropFirst() { try audit(file) }
    }
}
