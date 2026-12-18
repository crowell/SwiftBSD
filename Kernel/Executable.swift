// The kernel maps the main executable and its PT_INTERP. FreeBSD's own rtld
// resolves libraries, performs relocations and transfers control to AT_ENTRY.
struct Executable {
    let image: ELFImage
    let start: UInt64
    let canary: StackCanary
    let memory: MemoryUsage

    // Boot has no process filesystem yet. User execs supply the linker
    // resolved by their own filesystem, never a fallback to the boot image.
    static func load(_ bytes: Span<UInt8>, shellScript: Bool = false) -> Executable? {
        if shellScript { return World.withFile("/bin/sh") { load($0) } ?? nil }
        return loadELF(bytes, directLinker: false) { World.withFile("/libexec/ld-elf.so.1", $0) ?? nil }
    }

    static func loadELF(_ bytes: Span<UInt8>, directLinker: Bool, stackLimit: UInt64? = nil,
                        lookup: ((Span<UInt8>) -> Executable?) -> Executable?) -> Executable? {
        guard let image = ELFImage.parse(bytes, machine: Platform.machine, linker: directLinker),
              let canary = StackCanary(using: cpu_random) else { return nil }
        if !image.interpreted {
            guard let memory = UserSpace.loadWithUsage(image, bytes, stackLimit: stackLimit) else { return nil }
            return Executable(image: image, start: image.entry, canary: canary, memory: memory)
        }
        return lookup { linker -> Executable? in
            guard let rtld = ELFImage.parse(linker, machine: Platform.machine, linker: true,
                                            highLinker: image.interpreterBase == ELFImage.highLinkerBase),
                  let memory = UserSpace.loadWithUsage(image, bytes, linker: rtld, library: linker,
                                                       stackLimit: stackLimit) else { return nil }
            return Executable(image: image, start: rtld.entry, canary: canary, memory: memory)
        }
    }
}
