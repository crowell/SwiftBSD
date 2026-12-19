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
    -wmo -O -no-allocations -module-cache-path $(OUT)/cache \
    -import-objc-header Arch/platform.h -module-name SwiftBSD
KERNEL = $(wildcard Kernel/*.swift)
MACHINE = $(filter $(OUT)/utm-qemu,$(QEMU_X86))
PLATFORM = $(OUT)/sigtramp.o $(OUT)/time.o $(OUT)/smp.o $(OUT)/entry.o $(OUT)/guest.o $(OUT)/switch.o
BOOT = $(QEMU_X86) $(QFLAGS) -drive file=$<,format=raw,if=ide,snapshot=on

.DELETE_ON_ERROR:
.PHONY: all run verify boot-test shell smoke trace
all: $(OUT)/SwiftBSD.img

$(OUT):
	mkdir -p $@

$(OUT)/utm-qemu: Tools/utm-qemu.c | $(OUT)
	clang -Wall -Wextra -Werror $< -F$(UTM) -Wl,-rpath,$(UTM) -framework qemu-x86_64-softmmu -o $@

verify: | $(OUT)
	Tools/fetch-rescue.sh amd64

$(OUT)/world.bin: Tools/pack-world.py $(OUT)/rescue
	python3 Tools/pack-world.py $(OUT)/base.txz $@

$(OUT)/rescue: Tools/fetch-rescue.sh | $(OUT)
	Tools/fetch-rescue.sh amd64
$(OUT)/guest.o: $(OUT)/world.bin $(OUT)/rescue
$(OUT)/entry.o: Arch/identity.inc
$(OUT)/%.o: $(ARCH)/%.S | $(OUT)
	$(CLANG) -target x86_64-none-none-elf -c $< -o $@
$(OUT)/switch.o $(OUT)/sigtramp.o: $(OUT)/%.o: Arch/amd64abi/%.S | $(OUT)
	$(CLANG) -target x86_64-none-none-elf -c $< -o $@

$(OUT)/shell.o: MODE = -DINTERACTIVE
$(OUT)/trace.o: MODE = -DTRACE
$(OUT)/kernel.o $(OUT)/shell.o $(OUT)/trace.o $(OUT)/init.o: $(KERNEL) Arch/platform.h $(ARCH)/Makefile | $(OUT)
	$(SWIFTC) $(SWIFTFLAGS) $(MODE) $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@
$(OUT)/BootTest.o: $(ARCH)/BootTest.swift Kernel/Console.swift Arch/platform.h $(ARCH)/Makefile | $(OUT)
	$(SWIFTC) $(SWIFTFLAGS) -emit-object $(ARCH)/BootTest.swift Kernel/Console.swift -o $@

$(OUT)/SwiftBSD.elf: $(PLATFORM) $(OUT)/kernel.o
$(OUT)/Shell.elf: $(PLATFORM) $(OUT)/shell.o
$(OUT)/Trace.elf: $(PLATFORM) $(OUT)/trace.o
$(OUT)/BootTest.elf: $(OUT)/entry.o $(OUT)/smp.o $(OUT)/time.o $(OUT)/switch.o $(OUT)/BootTest.o
$(OUT)/%.elf: $(ARCH)/kernel.ld
	$(LD_LLD) -T $(ARCH)/kernel.ld --gc-sections -o $@ $(filter %.o,$^)

$(OUT)/%.bin: $(OUT)/%.elf
	$(OBJCOPY) -O binary $< $@

$(OUT)/XfcePackages.img $(OUT)/VMPackages.img: LOADER_FLAGS = -DXFCE -DPACKAGES
$(OUT)/ObserveNet.img $(OUT)/Xfce.img $(OUT)/XfceSystem.img $(OUT)/XfceGaps.img $(OUT)/VMXfce.img: LOADER_FLAGS = -DXFCE
$(OUT)/%.img: $(OUT)/%.bin $(ARCH)/loader.S $(ARCH)/preflight.inc $(ARCH)/Makefile
	chunks=$$(( ($$(wc -c < $<) + 32767) / 32768 )); \
	    $(CLANG) -target x86_64-none-none-elf -DKERNEL_CHUNKS=$$chunks $(LOADER_FLAGS) -c $(ARCH)/loader.S -o $(OUT)/$*.loader.o
	$(LD_LLD) --image-base=0 -Ttext=0x7c00 --oformat=binary -o $(OUT)/$*.loader $(OUT)/$*.loader.o
	cat $(OUT)/$*.loader > $@
	dd if=$< bs=32768 conv=sync >> $@

boot-test: $(OUT)/BootTest.img $(MACHINE)
run: $(OUT)/SwiftBSD.img $(MACHINE)
shell: $(OUT)/Shell.img $(MACHINE)
trace: $(OUT)/Trace.img $(MACHINE)
boot-test run shell trace:
	$(BOOT)

smoke: $(OUT)/Shell.img $(MACHINE)
	python3 Tests/boot.py $(BOOT)

.PHONY: single-user smoke-init isolation
$(OUT)/init.o: MODE = -DSINGLE_USER
$(OUT)/Init.elf: $(PLATFORM) $(OUT)/init.o
single-user: $(OUT)/Init.img $(MACHINE)
	$(BOOT)
smoke-init: $(OUT)/Init.img $(MACHINE)
	python3 Tests/boot.py --init $(BOOT)
isolation: $(OUT)/SwiftBSD.img $(MACHINE)
	python3 Tests/isolation.py x86_64 --qemu $(QEMU_X86)

.PHONY: world smoke-world
$(OUT)/base.img: Tools/pack-base.py $(OUT)/rescue
	python3 Tools/pack-base.py $(OUT)/base.txz $@
$(OUT)/base-guest.o: $(ARCH)/guest.S | $(OUT)
	$(CLANG) -target x86_64-none-none-elf -DFULL_BASE -c $< -o $@
$(OUT)/base-kernel.o: $(KERNEL) Arch/platform.h $(ARCH)/Makefile | $(OUT)
	$(SWIFTC) $(SWIFTFLAGS) -DSINGLE_USER -DFULL_BASE $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@
$(OUT)/Full.elf: $(filter-out $(OUT)/guest.o,$(PLATFORM)) $(OUT)/base-guest.o $(OUT)/base-kernel.o
smoke-world: COMMAND = python3 Tests/boot.py --world
world smoke-world: $(OUT)/Full.img $(OUT)/base.img $(MACHINE)
	$(COMMAND) $(subst 768M,2G,$(BOOT)) -device loader,file=$(OUT)/base.img,addr=0x40000000,force-raw=on

.PHONY: multi-user
$(OUT)/multi-kernel.o: $(KERNEL) Arch/platform.h $(ARCH)/Makefile | $(OUT)
	$(SWIFTC) $(SWIFTFLAGS) -DSINGLE_USER -DFULL_BASE -DMULTIUSER $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@
$(OUT)/Multi.elf: $(filter-out $(OUT)/guest.o,$(PLATFORM)) $(OUT)/base-guest.o $(OUT)/multi-kernel.o
.PHONY: smoke-login
smoke-login: COMMAND = python3 Tests/boot.py --login
$(OUT)/site.img: Tools/pack-base.py $(OUT)/rescue Config/rc.conf Config/fstab Config/resolv.conf
	python3 Tools/pack-base.py --site Config $(OUT)/base.txz $@

multi-user smoke-login: $(OUT)/Multi.img $(OUT)/site.img $(MACHINE)
	$(COMMAND) $(subst 768M,2G,$(BOOT)) -device loader,file=$(OUT)/site.img,addr=0x40000000,force-raw=on

.PHONY: check-vm check-vm-full check-vm-xfce check-vm-packages
$(OUT)/vm-packages.o: VM_FLAGS = -DXFCE -DPACKAGES -DVIRTIO -DSTORAGE
$(OUT)/vm-xfce.o: VM_FLAGS = -DXFCE
$(OUT)/vm-full.o: VM_FLAGS = -DFULL_BASE -DSINGLE_USER
$(OUT)/vm.o $(OUT)/vm-full.o $(OUT)/vm-xfce.o $(OUT)/vm-packages.o: $(KERNEL) Tests/MemoryChecks.swift Arch/platform.h $(ARCH)/Makefile | $(OUT)
	$(SWIFTC) $(SWIFTFLAGS) -DVM_CHECKS $(VM_FLAGS) -emit-object $(filter %.swift,$^) -o $@
$(OUT)/VM.elf: $(PLATFORM) $(OUT)/vm.o
.PHONY: check-vm-smp check-vm-smp-packages
check-vm-smp-packages: $(OUT)/VMPackages.img $(MACHINE)
	python3 Tests/boot.py --vm-smp $(subst -smp 1,-smp $(SMP_CPUS),$(subst -machine pc,$(PACKAGE_MACHINE),$(subst 768M,4G,$(BOOT))))

check-vm-smp: $(OUT)/VM.img $(MACHINE)
	python3 Tests/boot.py --vm-smp $(subst -smp 1,-smp $(SMP_CPUS),$(BOOT))
check-vm: $(OUT)/VM.img $(MACHINE)
	python3 Tests/boot.py --vm $(BOOT)
$(OUT)/vm-guest.o: $(ARCH)/guest.S $(OUT)/world.bin | $(OUT)
	$(CLANG) -target x86_64-none-none-elf -DWORLD_ONLY -c $< -o $@
$(OUT)/VMXfce.elf $(OUT)/VMPackages.elf: $(filter-out $(OUT)/guest.o,$(PLATFORM)) $(OUT)/vm-guest.o
$(OUT)/VMXfce.elf: $(OUT)/vm-xfce.o
check-vm-xfce: $(OUT)/VMXfce.img $(MACHINE)
	python3 Tests/boot.py --vm $(subst 768M,2G,$(BOOT))
$(OUT)/VMPackages.elf: $(OUT)/virtio.o $(OUT)/vm-packages.o
PACKAGE_MACHINE = -machine pc,max-ram-below-4g=3G
check-vm-packages: $(OUT)/VMPackages.img $(MACHINE)
	python3 Tests/boot.py --vm $(subst -machine pc,$(PACKAGE_MACHINE),$(subst 768M,4G,$(BOOT)))
$(OUT)/VMFull.elf: $(filter-out $(OUT)/guest.o,$(PLATFORM)) $(OUT)/base-guest.o $(OUT)/vm-full.o
check-vm-full: $(OUT)/VMFull.img $(OUT)/base.img $(MACHINE)
	python3 Tests/boot.py --vm-full $(subst 768M,2G,$(BOOT)) \
	    -device loader,file=$(OUT)/base.img,addr=0x40000000,force-raw=on

include Tools/devices.mk
X86_DEVICES = $(QEMU_X86) $(subst -nic none,,$(subst 768M,2G,$(QFLAGS)))
X86_BLOCK = -device virtio-blk-pci,disable-modern=on,addr=0x05,$(BLOCK_ID)
X86_VOLUME = -drive file=$<,format=raw,if=ide,snapshot=on \
    -device loader,file=$(word 2,$^),addr=0x40000000,force-raw=on
DEVICE_OBJS = $(filter-out $(OUT)/guest.o,$(PLATFORM)) $(OUT)/base-guest.o $(OUT)/virtio.o
$(OUT)/virtio.o: Arch/virtio.S | $(OUT)
	$(CLANG) -target x86_64-none-none-elf -c $< -o $@
$(OUT)/storage.o: $(KERNEL) Arch/platform.h $(ARCH)/Makefile Tools/devices.mk | $(OUT)
	$(SWIFTC) $(SWIFTFLAGS) $(STORAGE_FLAGS) -emit-object $(KERNEL) -o $@
$(OUT)/Storage.elf: $(DEVICE_OBJS) $(OUT)/storage.o
.PHONY: storage
storage: $(OUT)/Storage.img $(OUT)/base.img $(MACHINE) data-disk
	$(X86_DEVICES) $(X86_VOLUME) -nic none $(DISK_FLAGS) $(X86_BLOCK)
.PHONY: check-storage
check-storage: $(OUT)/Storage.img $(OUT)/base.img $(MACHINE)
	python3 Tests/storage.py $(ARM_COMMAND) --amd64 $(X86_DEVICES) $(X86_VOLUME) -nic none $(DISK_FLAGS) $(X86_BLOCK)

X86_NET = $(NET) -device virtio-net-pci,disable-modern=on,addr=0x06,netdev=net0
$(OUT)/display.o: Arch/display.S | $(OUT)
	$(CLANG) -target x86_64-none-none-elf -c $< -o $@
$(OUT)/net.o: PROFILE = $(NET_FLAGS)
$(OUT)/packages.o: PROFILE = $(SYSTEM_FLAGS) -DPACKAGES
$(OUT)/system.o: PROFILE = $(SYSTEM_FLAGS)
$(OUT)/desktop.o: PROFILE = $(SYSTEM_FLAGS) -DGRAPHICS
$(OUT)/x11.o: PROFILE = $(X11_FLAGS)
$(OUT)/xfce.o: PROFILE = $(X11_FLAGS) -DXFCE
$(OUT)/xfce-gaps.o: PROFILE = $(XFCE_SYSTEM_FLAGS) -DABI_GAPS
$(OUT)/XfcePackages.elf: $(DEVICE_OBJS) $(OUT)/xfce-packages.o $(OUT)/display.o
$(OUT)/xfce-packages.o: PROFILE = $(XFCE_SYSTEM_FLAGS) -DPACKAGES
$(OUT)/XfcePackagesEFI.elf: $(DEVICE_OBJS) $(OUT)/xfce-packages-efi.o $(OUT)/display.o
$(OUT)/xfce-packages-efi.o: PROFILE = $(XFCE_SYSTEM_FLAGS) -DPACKAGES -DUEFI_PACKAGES
$(OUT)/xfce-system.o: PROFILE = $(XFCE_SYSTEM_FLAGS)
$(OUT)/xfce-packages-efi.o $(OUT)/xfce-packages.o $(OUT)/xfce-gaps.o $(OUT)/xfce-system.o $(OUT)/xfce.o $(OUT)/x11.o $(OUT)/net.o $(OUT)/system.o $(OUT)/packages.o $(OUT)/desktop.o: $(KERNEL) Arch/platform.h Arch/display.h $(ARCH)/Makefile Tools/devices.mk | $(OUT)
	$(SWIFTC) $(SWIFTFLAGS) $(PROFILE) $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@
$(OUT)/Xfce.elf: $(DEVICE_OBJS) $(OUT)/xfce.o $(OUT)/display.o
$(OUT)/X11.elf: $(DEVICE_OBJS) $(OUT)/x11.o $(OUT)/display.o
$(OUT)/compositor.o: Arch/display.S | $(OUT)
	$(CLANG) -target x86_64-none-none-elf -DCOMPOSITOR -c $< -o $@
$(OUT)/Desktop.elf: $(DEVICE_OBJS) $(OUT)/desktop.o $(OUT)/compositor.o
$(OUT)/System.elf: $(DEVICE_OBJS) $(OUT)/system.o
$(OUT)/Net.elf: $(DEVICE_OBJS) $(OUT)/net.o
.PHONY: system desktop network smoke-network smoke-desktop smoke-system
network smoke-network: $(OUT)/Net.img $(OUT)/base.img $(MACHINE)
	$(COMMAND) $(X86_DEVICES) $(X86_VOLUME) $(X86_NET)
smoke-network: COMMAND = python3 Tests/Network.py
.PHONY: check-network-pci
check-network-pci: $(OUT)/Net.img $(OUT)/base.img $(MACHINE)
	python3 Tests/NetworkPCI.py $(X86_DEVICES) $(X86_VOLUME)
desktop smoke-desktop: GRAPHICS = -vga none $(SCREEN)
smoke-desktop: COMMAND = python3 Tests/Display.py --capture $(OUT)/desktop.ppm
smoke-system: COMMAND = python3 Tests/boot.py --system
smoke-desktop: override DATA_DISK = $(OUT)/$@.raw
smoke-system: override DATA_DISK = $(or $(BENCH_DISK),$(OUT)/$@.raw)
system: $(OUT)/System.img $(OUT)/site.img $(MACHINE)
smoke-system: $(or $(BENCH_KERNEL),$(OUT)/System.img) $(OUT)/site.img $(MACHINE)
desktop smoke-desktop: $(OUT)/Desktop.img $(OUT)/site.img $(MACHINE)
system desktop smoke-desktop smoke-system:
	python3 Tools/data-disk.py "$(DATA_DISK)"
	$(COMMAND) $(X86_DEVICES) $(X86_VOLUME) $(X86_NET) $(DISK_FLAGS) $(X86_BLOCK) $(GRAPHICS)

.PHONY: check-notes
check-notes: $(OUT)/Desktop.img $(OUT)/site.img $(MACHINE)
	python3 Tests/Display.py --persistence --capture $(OUT)/notes.ppm $(ARM_COMMAND) --amd64 \
	    $(X86_DEVICES) $(X86_VOLUME) $(X86_NET) $(DISK_FLAGS) $(X86_BLOCK) -vga none $(SCREEN)

.PHONY: smoke-threads
$(OUT)/threads.img: Tests/threads.py Tests/threads.c Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf $(OUT)/rescue
	python3 Tests/threads.py build $(CLANG) $(OUT)/base.txz $@
smoke-threads: $(OUT)/Full.img $(OUT)/threads.img $(MACHINE)
	python3 Tests/threads.py run $(X86_DEVICES) $(X86_VOLUME) -nic none

SMP_CPUS ?= 4
.PHONY: smoke-smp
$(OUT)/smp.img: Tests/threads.py Tests/threads.c Tests/smp.c Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf $(OUT)/rescue
	python3 Tests/threads.py build-smp $(CLANG) $(OUT)/base.txz $@
smoke-smp: $(OUT)/Full.img $(OUT)/smp.img $(MACHINE)
	python3 Tests/threads.py run-smp $(subst -smp 1,-smp $(SMP_CPUS),$(X86_DEVICES)) $(X86_VOLUME) -nic none

.PHONY: smoke-processes
$(OUT)/processes.img: Tests/threads.py Tests/processes.c Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf $(OUT)/rescue
	python3 Tests/threads.py build-processes $(CLANG) $(OUT)/base.txz $@
smoke-processes: $(OUT)/XfcePackages.img $(OUT)/processes.img $(MACHINE)
	python3 Tests/threads.py run-processes $(subst -machine pc,$(PACKAGE_MACHINE),$(subst 768M,4G,$(BOOT))) \
	    -device loader,file=$(word 2,$^),addr=0x48000000,force-raw=on

.PHONY: smoke-threads80 smoke-threads256
smoke-threads80 smoke-threads256: $(OUT)/XfcePackages.img $(OUT)/threads.img $(MACHINE)
	python3 Tests/threads.py $(@:smoke-%=run-%) $(subst -machine pc,$(PACKAGE_MACHINE),$(subst 768M,4G,$(BOOT))) \
	    -device loader,file=$(word 2,$^),addr=0x48000000,force-raw=on

.PHONY: smoke-atf
$(OUT)/atf.img: $(OUT)/tests.txz $(OUT)/rescue Tools/abi/atf.py Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf
	python3 -B Tools/abi/atf.py build amd64
smoke-atf: $(OUT)/XfcePackages.img $(OUT)/atf.img $(MACHINE)
	python3 -B Tools/abi/atf.py run amd64 $(subst -machine pc,$(PACKAGE_MACHINE),$(subst 768M,4G,$(BOOT))) \
	    -device loader,file=$(word 2,$^),addr=0x48000000,force-raw=on

.PHONY: smoke-abi
$(OUT)/abi.img: Tests/threads.py $(wildcard Tests/abi/*.c Tests/abi/*.h) Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf $(OUT)/rescue
	python3 Tests/threads.py build-abi $(CLANG) $(OUT)/base.txz $@
smoke-abi: $(OUT)/Full.img $(OUT)/abi.img $(MACHINE)
	python3 Tests/threads.py run-abi $(X86_DEVICES) $(X86_VOLUME) -nic none

.PHONY: smoke-ipc
$(OUT)/ipc.img: Tests/threads.py Tests/rights.c Tests/pty.c Tests/socketat.c Tests/socketpaths.c Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf $(OUT)/rescue
	python3 Tests/threads.py build-ipc $(CLANG) $(OUT)/base.txz $@
smoke-ipc: $(OUT)/Xfce.img $(OUT)/ipc.img $(MACHINE)
	python3 Tests/threads.py run-ipc $(X86_DEVICES) $(X86_VOLUME) -nic none

XFCE_IMAGE = .build/xfce/amd64/xfce.img
$(XFCE_IMAGE): $(OUT)/rescue Tools/pack-base.py Tools/desktop/repository.py Tools/desktop/stage.py Tools/desktop/panel.sh Config/rc.conf Config/fstab Config/resolv.conf
	python3 Tools/desktop/stage.py x86_64 --image --xfce

.PHONY: xfce smoke-xfce
xfce: XFCE_DISPLAY = --hold
xfce smoke-xfce: $(OUT)/Xfce.img $(XFCE_IMAGE) $(MACHINE)
	python3 -u Tools/desktop/smoke.py x86_64 --xfce --qemu "$(QEMU_X86)" $(XFCE_DISPLAY)

$(OUT)/XfceSystem.elf: $(DEVICE_OBJS) $(OUT)/xfce-system.o $(OUT)/display.o
.PHONY: xfce-system smoke-xfce-system
xfce-system: XFCE_DISPLAY = --hold --data-disk "$(DATA_DISK)"
xfce-system smoke-xfce-system: $(OUT)/XfceSystem.img $(XFCE_IMAGE) $(MACHINE)
	python3 -u Tools/desktop/smoke.py x86_64 --system --qemu "$(QEMU_X86)" $(XFCE_DISPLAY)

$(OUT)/XfceGaps.elf: $(DEVICE_OBJS) $(OUT)/xfce-gaps.o $(OUT)/display.o
.PHONY: gaps-xfce
gaps-xfce: $(OUT)/XfceGaps.img $(XFCE_IMAGE) $(MACHINE)
	python3 -u Tools/desktop/smoke.py x86_64 --system --kernel $< --qemu "$(QEMU_X86)"
	python3 -B Tools/abi/gaps.py .build/xfce/amd64/session.log

.PHONY: smoke-ffclock
$(OUT)/ffclock.o: $(KERNEL) Arch/platform.h $(ARCH)/Makefile | $(OUT)
	$(SWIFTC) $(SWIFTFLAGS) -DSINGLE_USER -DFULL_BASE -DFFCLOCK -emit-object $(KERNEL) -o $@
$(OUT)/FeedForward.elf: $(filter-out $(OUT)/guest.o,$(PLATFORM)) $(OUT)/base-guest.o $(OUT)/ffclock.o
smoke-ffclock: $(OUT)/FeedForward.img $(OUT)/abi.img $(MACHINE)
	python3 Tests/threads.py run-ffclock $(X86_DEVICES) $(X86_VOLUME) -nic none

.PHONY: smoke-nlm
$(OUT)/nlm.img: Tests/threads.py Tests/nlm.c Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf $(OUT)/rescue
	python3 Tests/threads.py build-nlm $(CLANG) $(OUT)/base.txz $@
smoke-nlm: override NET = -netdev user,id=net0,restrict=on
smoke-nlm: $(OUT)/Net.img $(OUT)/nlm.img $(MACHINE)
	python3 Tests/threads.py run-nlm $(X86_DEVICES) $(X86_VOLUME) $(X86_NET)

.PHONY: smoke-nosignal smoke-nosignal-packages
smoke-nosignal-packages: $(OUT)/XfcePackages.img $(OUT)/nosignal.img $(MACHINE)
	python3 Tests/threads.py run-nosignal $(subst -machine pc,$(PACKAGE_MACHINE),$(subst 768M,4G,$(BOOT))) \
	    -device loader,file=$(word 2,$^),addr=0x48000000,force-raw=on
$(OUT)/nosignal.img: Tests/threads.py Tests/nosignal.c Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf $(OUT)/rescue
	python3 Tests/threads.py build-nosignal $(CLANG) $(OUT)/base.txz $@
smoke-nosignal: override NET = -netdev user,id=net0,restrict=on
smoke-nosignal: $(OUT)/Net.img $(OUT)/nosignal.img $(MACHINE)
	python3 Tests/threads.py run-nosignal $(X86_DEVICES) $(X86_VOLUME) $(X86_NET)

.PHONY: smoke-sctp
$(OUT)/sctp.img: Tests/threads.py Tests/sctp.c Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf $(OUT)/rescue
	python3 Tests/threads.py build-sctp $(CLANG) $(OUT)/base.txz $@
smoke-sctp: override NET = -netdev user,id=net0,restrict=on
smoke-sctp: $(OUT)/Net.img $(OUT)/sctp.img $(MACHINE)
	python3 Tests/threads.py run-sctp $(X86_DEVICES) $(X86_VOLUME) $(X86_NET)

.PHONY: smoke-biba
$(OUT)/biba.o: $(KERNEL) Arch/platform.h $(ARCH)/Makefile | $(OUT)
	$(SWIFTC) $(SWIFTFLAGS) -DSINGLE_USER -DFULL_BASE -DMAC_BIBA -emit-object $(KERNEL) -o $@
$(OUT)/Integrity.elf: $(filter-out $(OUT)/guest.o,$(PLATFORM)) $(OUT)/base-guest.o $(OUT)/biba.o
$(OUT)/biba.img: Tests/threads.py Tests/biba.c Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf $(OUT)/rescue
	python3 Tests/threads.py build-biba $(CLANG) $(OUT)/base.txz $@
smoke-biba: $(OUT)/Integrity.img $(OUT)/biba.img $(MACHINE)
	python3 Tests/threads.py run-biba $(X86_DEVICES) $(X86_VOLUME) -nic none

.PHONY: smoke-rctl
$(OUT)/rctl.o: $(KERNEL) Arch/platform.h $(ARCH)/Makefile | $(OUT)
	$(SWIFTC) $(SWIFTFLAGS) -DSINGLE_USER -DFULL_BASE -DRACCT -emit-object $(KERNEL) -o $@
$(OUT)/Control.elf: $(filter-out $(OUT)/guest.o,$(PLATFORM)) $(OUT)/base-guest.o $(OUT)/rctl.o
$(OUT)/rctl.img: Tests/threads.py Tests/rctl.c Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf $(OUT)/rescue
	python3 Tests/threads.py build-rctl $(CLANG) $(OUT)/base.txz $@
smoke-rctl: $(OUT)/Control.img $(OUT)/rctl.img $(MACHINE)
	python3 Tests/threads.py run-rctl $(X86_DEVICES) $(X86_VOLUME) -nic none

.PHONY: observe-all observe-ipc observe-sctp
$(OUT)/observe-net.o: $(KERNEL) Arch/platform.h Arch/display.h $(ARCH)/Makefile Tools/devices.mk | $(OUT)
	$(SWIFTC) $(SWIFTFLAGS) $(X11_FLAGS) -DXFCE -DABI_OBSERVE -emit-object $(KERNEL) -o $@
$(OUT)/ObserveNet.elf: $(DEVICE_OBJS) $(OUT)/observe-net.o $(OUT)/display.o
observe-ipc: $(OUT)/ObserveNet.img $(OUT)/ipc.img $(MACHINE)
	python3 Tests/threads.py run-ipc $(X86_DEVICES) $(X86_VOLUME) -nic none >$(OUT)/observe-ipc.log || { tail -40 $(OUT)/observe-ipc.log; exit 1; }
observe-sctp: override NET = -netdev user,id=net0,restrict=on
observe-sctp: $(OUT)/ObserveNet.img $(OUT)/sctp.img $(MACHINE)
	python3 Tests/threads.py run-sctp $(X86_DEVICES) $(X86_VOLUME) $(X86_NET) >$(OUT)/observe-sctp.log || { tail -40 $(OUT)/observe-sctp.log; exit 1; }
observe-all: observe-abi observe-ipc observe-sctp
	python3 -B Tools/abi/observe.py amd64 $(OUT)/observe.log --also $(OUT)/observe-ipc.log --also $(OUT)/observe-sctp.log --require-all --json $(OUT)/observe-all.json

.PHONY: observe-abi
$(OUT)/observe.o: $(KERNEL) Arch/platform.h $(ARCH)/Makefile | $(OUT)
	$(SWIFTC) $(SWIFTFLAGS) -DSINGLE_USER -DFULL_BASE -DABI_OBSERVE -emit-object $(KERNEL) -o $@
$(OUT)/Observe.elf: $(filter-out $(OUT)/guest.o,$(PLATFORM)) $(OUT)/base-guest.o $(OUT)/observe.o
observe-abi: $(OUT)/Observe.img $(OUT)/abi.img $(MACHINE)
	$(RM) $(OUT)/observe.json
	python3 Tests/threads.py run-abi $(X86_DEVICES) $(X86_VOLUME) -nic none >$(OUT)/observe.log || { tail -40 $(OUT)/observe.log; exit 1; }
	python3 -B Tools/abi/observe.py amd64 $(OUT)/observe.log --json $(OUT)/observe.json

.PHONY: packages smoke-packages
$(OUT)/Packages.elf: $(DEVICE_OBJS) $(OUT)/packages.o
.build/pkg/amd64/root.img: $(PACKAGE_INPUTS) $(OUT)/rescue
	python3 -B Tools/packages.py x86_64 --fetch --clang $(CLANG)
packages smoke-packages: override DATA_DISK = $(or $(PACKAGE_DISK),.local/pkg-x86_64.raw)
packages smoke-packages: override BLOCK_ID = drive=storage,serial=SwiftBSD-pkg2
smoke-packages: override DATA_DISK = @DISK@
smoke-packages: override NET = -netdev user,id=net0,restrict=on
smoke-packages: COMMAND = python3 -B Tests/packages.py amd64
packages smoke-packages: $(OUT)/Packages.img .build/pkg/amd64/root.img $(MACHINE)
	$(if $(filter packages,$@),python3 Tools/data-disk.py --packages "$(DATA_DISK)")
	@$(if $(filter packages,$@),echo "Local packages only. For the FreeBSD catalogue run python3 Tools/run.py --packages --apps --fetch --arch x86_64 on the host.")
	$(COMMAND) $(X86_DEVICES) $(X86_VOLUME) $(X86_NET) $(DISK_FLAGS) $(X86_BLOCK)

$(OUT)/native-world.bin: $(OUT)/world.bin Arch/uefi/native-world.py
	python3 -B Arch/uefi/native-world.py $< $@
$(OUT)/native-guest.o: $(ARCH)/guest.S $(OUT)/native-world.bin $(OUT)/rescue
	$(CLANG) -target x86_64-none-none-elf -DNATIVE_ROOT -DRESCUE_BYTES=$$(($$(wc -c < $(OUT)/rescue))) -c $< -o $@
$(OUT)/native.o: $(KERNEL) Arch/platform.h $(ARCH)/Makefile | $(OUT)
	$(SWIFTC) $(SWIFTFLAGS) -DINTERACTIVE -DNATIVE_ROOT -DNATIVE_ZFS $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@
$(OUT)/Native.elf: $(filter-out $(OUT)/guest.o,$(PLATFORM)) $(OUT)/native-guest.o $(OUT)/native.o $(ARCH)/kernel.ld
	$(LD_LLD) -T $(ARCH)/kernel.ld -u swiftbsd_boot_files --gc-sections -o $@ $(filter %.o,$^)

$(OUT)/native-login.bin: $(OUT)/site.img Arch/uefi/native-login.py
	python3 -B Arch/uefi/native-login.py $< $@
$(OUT)/native-login-guest.o: $(ARCH)/guest.S $(OUT)/native-login.bin
	$(CLANG) -target x86_64-none-none-elf -DNATIVE_ROOT -DFULL_BASE -c $< -o $@
$(OUT)/native-login-intel.o: MODE = -DINTEL_DRIVERS -Xcc -DINTEL_DRIVERS
$(OUT)/native-login-intel.o: Drivers/SwiftBSDDrivers.h
$(OUT)/native-login.o $(OUT)/native-login-intel.o: $(KERNEL) Arch/platform.h Arch/display.h $(ARCH)/Makefile | $(OUT)
	$(SWIFTC) $(SWIFTFLAGS) -DVIRTIO -DNETWORK -DINTERFACES -DSINGLE_USER -DFULL_BASE -DMULTIUSER -DLOCAL_SOCKETS -DNATIVE_ROOT -DNATIVE_ZFS -DNATIVE_DISK -DGRAPHICS -DFRAMEBUFFER -DGOP $(MODE) $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@
$(OUT)/NativeLogin.elf: $(OUT)/native-login.o
$(OUT)/NativeLoginIntel.elf: $(OUT)/native-login-intel.o .build/drivers/amd64.o .build/drivers/pci.o
$(OUT)/NativeLogin.elf $(OUT)/NativeLoginIntel.elf: $(filter-out $(OUT)/guest.o,$(PLATFORM)) $(OUT)/native-login-guest.o $(OUT)/virtio.o $(ARCH)/kernel.ld
	$(LD_LLD) -T $(ARCH)/kernel.ld -u swiftbsd_boot_files --gc-sections -o $@ $(filter %.o,$^)

# The top-level check-driver-amd64 target verifies and builds the C object.
.build/drivers/pci.o: $(ARCH)/pci.S
	mkdir -p $(@D)
	$(CLANG) -target x86_64-none-none-elf -c $< -o $@
$(OUT)/drivers.o: $(KERNEL) Tests/DriverBusTests.swift Arch/platform.h Drivers/SwiftBSDDrivers.h $(ARCH)/Makefile | $(OUT)
	$(SWIFTC) $(SWIFTFLAGS) -DDRIVER_CHECKS -Xcc -DDRIVER_CHECKS -emit-object $(filter %.swift,$^) -o $@
$(OUT)/Drivers.elf: $(PLATFORM) $(OUT)/drivers.o .build/drivers/amd64.o .build/drivers/pci.o
.PHONY: check-driver-amd64
check-driver-amd64: $(OUT)/Drivers.img $(MACHINE)
	python3 Tests/boot.py --drivers $(subst -smp 1,-smp 2,$(BOOT))
	python3 -B $(ARCH)/test_pci.py $< --qemu $(QEMU_X86)
