// The kernel maps the main executable and its PT_INTERP. FreeBSD's own rtld
// resolves libraries, performs relocations and transfers control to AT_ENTRY.
struct Executable {
    let image: ELFImage
    let start: UInt64

    static func load(_ bytes: Span<UInt8>) -> Executable? {
        guard let image = ELFImage.parse(bytes, machine: Platform.machine) else { return nil }
        if !image.interpreted {
            guard UserSpace.load(image, bytes) else { return nil }
            return Executable(image: image, start: image.entry)
        }
        return World.withFile("/libexec/ld-elf.so.1") { linker -> Executable? in
            guard let rtld = ELFImage.parse(linker, machine: Platform.machine, linker: true),
                  UserSpace.load(image, bytes), UserSpace.install(rtld, linker) else { return nil }
            return Executable(image: image, start: rtld.entry)
        } ?? nil
    }
}
