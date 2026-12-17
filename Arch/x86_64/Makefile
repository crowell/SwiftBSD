# Run from the repository root with make -f Arch/x86_64/Makefile.
ARCH = Arch/x86_64
OUT = .build/x86_64
SWIFTBIN := $(if $(wildcard .tools/swift/usr/bin/swiftc),.tools/swift/usr/bin/,)
SWIFTC ?= $(SWIFTBIN)swiftc
CLANG ?= $(SWIFTBIN)clang
LD_LLD ?= $(SWIFTBIN)ld.lld
OBJCOPY ?= $(if $(SWIFTBIN),$(SWIFTBIN)llvm-objcopy,llvm-objcopy)
UTM = /Applications/UTM.app/Contents/Frameworks
QEMU_X86 ?= $(if $(shell command -v qemu-system-x86_64),qemu-system-x86_64,$(OUT)/utm-qemu)
QFLAGS = -machine pc -cpu max,-avx,-fsgsbase -accel tcg -m 768M -smp 1 \
    -display none -monitor none -serial stdio -nic none -no-reboot
SWIFTFLAGS = -swift-version 6 -strict-memory-safety -warnings-as-errors -parse-as-library \
    -target x86_64-unknown-none-elf -enable-experimental-feature Embedded \
    -wmo -Osize -no-allocations -module-cache-path $(OUT)/cache \
    -import-objc-header Arch/platform.h -module-name SwiftBSD
KERNEL = $(wildcard Kernel/*.swift)
MACHINE = $(filter $(OUT)/utm-qemu,$(QEMU_X86))

.PHONY: all run verify boot-test
all: $(OUT)/SwiftBSD.img

$(OUT):
	mkdir -p $@

$(OUT)/utm-qemu: Tools/utm-qemu.c | $(OUT)
	clang -Wall -Wextra -Werror $< -F$(UTM) -Wl,-rpath,$(UTM) -framework qemu-x86_64-softmmu -o $@

verify: | $(OUT)
	Tools/fetch-rescue.sh amd64

$(OUT)/rescue: Tools/fetch-rescue.sh | $(OUT)
	Tools/fetch-rescue.sh amd64
$(OUT)/guest.o: $(OUT)/rescue
$(OUT)/%.o: $(ARCH)/%.S | $(OUT)
	$(CLANG) -target x86_64-none-none-elf -c $< -o $@
$(OUT)/switch.o: Arch/amd64abi/switch.S | $(OUT)
	$(CLANG) -target x86_64-none-none-elf -c $< -o $@

$(OUT)/kernel.o: $(KERNEL) Arch/platform.h $(ARCH)/Makefile | $(OUT)
	$(SWIFTC) $(SWIFTFLAGS) $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@
$(OUT)/BootTest.o: $(ARCH)/BootTest.swift Kernel/Console.swift Arch/platform.h $(ARCH)/Makefile | $(OUT)
	$(SWIFTC) $(SWIFTFLAGS) -emit-object $(ARCH)/BootTest.swift Kernel/Console.swift -o $@

$(OUT)/SwiftBSD.elf: $(OUT)/entry.o $(OUT)/kernel.o $(OUT)/guest.o $(OUT)/switch.o
$(OUT)/BootTest.elf: $(OUT)/entry.o $(OUT)/BootTest.o
$(OUT)/%.elf: $(ARCH)/kernel.ld
	$(LD_LLD) -T $(ARCH)/kernel.ld --gc-sections -o $@ $(filter %.o,$^)

$(OUT)/%.bin: $(OUT)/%.elf
	$(OBJCOPY) -O binary $< $@

$(OUT)/%.img: $(OUT)/%.bin $(ARCH)/loader.S $(ARCH)/Makefile
	chunks=$$(( ($$(wc -c < $<) + 32767) / 32768 )); \
	    $(CLANG) -target x86_64-none-none-elf -DKERNEL_CHUNKS=$$chunks -c $(ARCH)/loader.S -o $(OUT)/$*.loader.o
	$(LD_LLD) --image-base=0 -Ttext=0x7c00 --oformat=binary -o $(OUT)/$*.loader $(OUT)/$*.loader.o
	cat $(OUT)/$*.loader > $@
	dd if=$< bs=32768 conv=sync >> $@

boot-test: $(OUT)/BootTest.img $(MACHINE)
	$(QEMU_X86) $(QFLAGS) -drive file=$<,format=raw,if=ide,readonly=off,snapshot=on

run: $(OUT)/SwiftBSD.img $(MACHINE)
	$(QEMU_X86) $(QFLAGS) -drive file=$<,format=raw,if=ide,readonly=off,snapshot=on
