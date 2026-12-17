#if VM_CHECKS
// Run immediately after UserSpace.initialize(), before the first executable.
// These checks use the guest's real leaf tables, physical frames and MMU.
enum MemoryChecks {
    static func run() {
        let page: UInt64 = 4096
        let base = AnonymousMemory.lowerBound
        let size = AnonymousMemory.upperBound - base
        let data = base + page
        let code = data + page
        let extra = code + page
        let initial = UserSpace.availableFrames
        var arena = AnonymousMemory()
        func place(_ length: UInt64, flags: UInt64 = 0x1002) -> UInt64? {
            arena.allocate(hint: 0, length: length, protection: 0, flags: flags,
                           descriptor: .max, offset: 0)
        }

        // A full-arena guard exhausts virtual space without consuming RAM.
        guard place(size, flags: 0x2000) == base, UserSpace.reserveGuard(base, size),
              place(page) == nil, arena.error == 12, !UserSpace.reserveGuard(base, page),
              UserSpace.change(base, 4 * page, 3), !UserSpace.accessible(base, 1),
              UserSpace.availableFrames == initial else { Console.failure("VM guard") }

        // Only a wholly guarded range can be replaced. A PROT_NONE mapping
        // has a real frame, and releasing it makes its virtual range reusable.
        let payload: InlineArray<2, UInt8> = [0x41, 0x09]
        guard UserSpace.installMapping(data, page, 3, nil, replacing: true),
              !UserSpace.installMapping(base, 2 * page, 3, nil, replacing: true),
              UserSpace.installMapping(code, page, 5, payload.span, replacing: true),
              UserSpace.change(extra, page, nil), place(1) == extra,
              UserSpace.populate(extra, page, 0), UserSpace.availableFrames == initial - 3,
              !UserSpace.accessible(extra, 1),
              !UserSpace.installMapping(extra, page, 3, nil, replacing: true)
        else { Console.failure("VM overlay") }

        // Unmapping drops both the data and its zero-on-fork policy.
        guard UserSpace.change(extra, page, 3), UserSpace.write(extra, 1, { $0[0] = 0x7a }),
              UserSpace.inheritZero(extra, page), UserSpace.change(extra, page, nil),
              place(page) == extra, UserSpace.populate(extra, page, 3),
              UserSpace.read(extra, 1, { $0[0] }) == 0,
              UserSpace.write(extra, 1, { $0[0] = 0x22 })
        else { Console.failure("VM reuse") }

        // Reducing protections never grants the opposite permission. A failed
        // request spanning data and code must leave both mappings unchanged.
        guard !UserSpace.change(code, page, 3), UserSpace.change(code, page, 0),
              !UserSpace.accessible(code, 1), !UserSpace.change(code, page, 3),
              UserSpace.change(code, page, 5), UserSpace.read(code, 1, { $0[0] }) == 0x41,
              !UserSpace.change(data, page, 5), !UserSpace.change(data, 2 * page, 3),
              !UserSpace.accessible(code, 1, writing: true),
              UserSpace.write(data, 1, { $0[0] = 0x74 })
        else { Console.failure("VM permissions") }

        guard UserSpace.inheritZero(data, page), !UserSpace.inheritZero(base, page),
              !UserSpace.inheritZero(code, page), UserSpace.change(data, page, 0),
              UserSpace.clone(into: 1) else { Console.failure("VM clone") }
        // Parent copyout must split the alias as well as the user PTE.
        guard UserSpace.write(extra, 1, { $0[0] = 0x33 }),
              !UserSpace.splitWrite(code), !UserSpace.splitWrite(data),
              !UserSpace.splitWrite(extra), !UserSpace.splitWrite(.max),
              UserSpace.availableFrames == initial - 6
        else { Console.failure("VM parent copyout") }
        UserSpace.activate(1)
        guard UserSpace.occupied(base), !UserSpace.accessible(base, 1),
              UserSpace.availableFrames == initial - 6, !UserSpace.accessible(data, 1),
              UserSpace.change(data, page, 3), UserSpace.read(data, 1, { $0[0] }) == 0,
              UserSpace.read(extra, 1, { $0[0] }) == 0x22, !UserSpace.change(code, page, 3),
              UserSpace.read(code, 1, { $0[0] }) == 0x41
        else { Console.failure("VM child") }

        // A read-only page can still be shared when mprotect restores
        // write access. Simulate the retry path for a user-mode fault.
        guard UserSpace.change(extra, page, 1), UserSpace.clone(into: 2),
              !UserSpace.write(extra, 1, { $0[0] = 0xff }),
              !UserSpace.splitWrite(extra), UserSpace.change(extra, page, 3),
              UserSpace.write(extra + 27, 0, { _ in }),
              UserSpace.splitWrite(extra + 27), !UserSpace.splitWrite(extra),
              UserSpace.read(extra, 1, { $0[0] }) == 0x22,
              UserSpace.write(extra, 1, { $0[0] = 0x44 }),
              UserSpace.availableFrames == initial - 9
        else { Console.failure("VM restored write") }
        UserSpace.activate(2)
        guard UserSpace.read(extra, 1, { $0[0] }) == 0x22,
              !UserSpace.accessible(extra, 1, writing: true),
              UserSpace.change(extra, page, 3),
              !UserSpace.splitWrite(extra), UserSpace.write(extra, 1, { $0[0] = 0x55 })
        else { Console.failure("VM grandchild") }
        UserSpace.activate(1)
        UserSpace.destroy(2)
        guard UserSpace.read(extra, 1, { $0[0] }) == 0x44,
              UserSpace.availableFrames == initial - 6
        else { Console.failure("VM child copyout") }
        UserSpace.activate(0)
        UserSpace.destroy(1)
        guard UserSpace.read(extra, 1, { $0[0] }) == 0x33,
              UserSpace.change(data, page, 3), UserSpace.read(data, 1, { $0[0] }) == 0x74,
              UserSpace.change(base, size, nil), UserSpace.availableFrames == initial,
              place(size) == base else { Console.failure("VM cleanup") }
        Console.write("VM checks passed\n")
    }
}
#endif
