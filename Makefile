# Override SWIFTC, CLANG, LD_LLD and QEMU to use installed tools.
SWIFTBIN := $(if $(wildcard .tools/swift/usr/bin/swiftc),.tools/swift/usr/bin/,)
SWIFTC ?= $(SWIFTBIN)swiftc
HOST_SWIFTC ?= swiftc
CLANG ?= $(SWIFTBIN)clang
LD_LLD ?= $(SWIFTBIN)ld.lld
QEMU ?= $(if $(shell command -v qemu-system-aarch64),qemu-system-aarch64,.build/utm-qemu)
QFLAGS = -machine virt -cpu max -accel tcg -smp 1 -m 512M -nographic -monitor none -nic none
SAFE = -swift-version 6 -strict-memory-safety -warnings-as-errors -parse-as-library
SWIFTFLAGS = $(SAFE) -target aarch64-none-none-elf -enable-experimental-feature Embedded \
    -wmo -Osize -no-allocations -Xllvm -mattr=+strict-align -module-cache-path .build/cache \
    -import-objc-header Arch/platform.h -module-name SwiftBSD
KERNEL = $(wildcard Kernel/*.swift)
OBJS = .build/boot.o .build/switch.o .build/guest.o
QEMU_DEP = $(if $(filter .build/utm-qemu,$(QEMU)),$(QEMU))
UTM = /Applications/UTM.app/Contents/Frameworks
.PHONY: all run verify clean test shell smoke
all: .build/kernel.elf

.build:
	mkdir -p $@

verify: | .build
	Tools/fetch-rescue.sh

.build/guest.o: Arch/guest.S .build/world.bin .build/rescue
.build/world.bin: Tools/pack-world.py .build/rescue
	python3 Tools/pack-world.py .build/base.txz $@

.build/rescue: Tools/fetch-rescue.sh | .build
	Tools/fetch-rescue.sh
.build/%.o: Arch/%.S | .build
	$(CLANG) -target aarch64-none-none-elf -c $< -o $@

.build/kernel.o: $(KERNEL) Arch/platform.h Makefile | .build
	$(SWIFTC) $(SWIFTFLAGS) $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@

.build/shell.o: $(KERNEL) Arch/platform.h Makefile | .build
	$(SWIFTC) $(SWIFTFLAGS) -DINTERACTIVE $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@

.build/%.elf: .build/%.o Arch/kernel.ld $(OBJS)
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(OBJS) $<

.build/utm-qemu: Tools/utm-qemu.c | .build
	clang -Wall -Wextra -Werror $< -F$(UTM) -Wl,-rpath,$(UTM) -framework qemu-aarch64-softmmu -o $@

smoke: .build/shell.elf $(QEMU_DEP)
	python3 Tests/boot.py $(QEMU) $(QFLAGS) -kernel $<

shell: .build/shell.elf $(QEMU_DEP)
	$(QEMU) $(QFLAGS) -kernel $<

run: .build/kernel.elf $(QEMU_DEP)
	$(QEMU) $(QFLAGS) -kernel $<

clean:
	rm -rf .build

.build/test-%: Tests/%Tests.swift Kernel/%.swift | .build
	$(HOST_SWIFTC) $(SAFE) -module-cache-path .build/host-cache $^ -o $@
.build/test-InitialStack: Kernel/ELF.swift

test: .build/test-Filesystem .build/world.bin .build/test-AnonymousMemory .build/test-ELF .build/test-InitialStack .build/test-DeviceTree .build/rescue
	.build/test-AnonymousMemory
	.build/test-ELF .build/rescue
	.build/test-InitialStack
	.build/test-DeviceTree
	.build/test-Filesystem .build/world.bin

.PHONY: x86_64 run-x86_64
x86_64:
	$(MAKE) -f Arch/x86_64/Makefile all

run-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile run

.PHONY: shell-x86_64 smoke-x86_64
shell-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile shell

smoke-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile smoke

.build/test-Filesystem: Tests/FilesystemTests.swift Kernel/Filesystem.swift Kernel/World.swift | .build
	$(HOST_SWIFTC) $(SAFE) -default-isolation MainActor -module-cache-path .build/host-cache $^ -o $@
