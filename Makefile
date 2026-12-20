# Override SWIFTC, CLANG, LD_LLD and QEMU to use installed tools.
SWIFTBIN := $(if $(wildcard .tools/swift/usr/bin/swiftc),.tools/swift/usr/bin/,)
SWIFTC ?= $(SWIFTBIN)swiftc
HOST_SWIFTC ?= swiftc
CLANG ?= $(SWIFTBIN)clang
LD_LLD ?= $(SWIFTBIN)ld.lld
QEMU ?= $(if $(shell command -v qemu-system-aarch64),qemu-system-aarch64,.build/utm-qemu)
QFLAGS = -machine virt,gic-version=2 -cpu max -accel tcg -smp 1 -m 512M -nographic -monitor none -nic none
SAFE = -swift-version 6 -strict-memory-safety -warnings-as-errors -parse-as-library
SWIFTFLAGS = $(SAFE) -target aarch64-none-none-elf -enable-experimental-feature Embedded \
    -wmo -O -no-allocations -Xllvm -mattr=+strict-align -module-cache-path .build/cache \
    -import-objc-header Arch/platform.h -module-name SwiftBSD
KERNEL = $(wildcard Kernel/*.swift)
OBJS = .build/sigtramp.o .build/time.o .build/boot.o .build/switch.o .build/guest.o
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
.build/boot.o: Arch/identity.inc Arch/arm64/smp.S
.build/%.o: Arch/%.S | .build
	$(CLANG) -target aarch64-none-none-elf -c $< -o $@

.build/kernel.o: $(KERNEL) Arch/platform.h Makefile | .build
	$(SWIFTC) $(SWIFTFLAGS) $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@

.build/shell.o: $(KERNEL) Arch/platform.h Makefile | .build
	$(SWIFTC) $(SWIFTFLAGS) -DINTERACTIVE $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@

.build/kernel.elf .build/shell.elf .build/init.elf: .build/%.elf: .build/%.o Arch/kernel.ld $(OBJS)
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
.build/test-Filesystem .build/test-PackageDisk .build/test-PackagePool .build/test-VirtioBlock .build/test-Storage .build/test-Storage-XFCE .build/test-LocalStreams .build/test-LocalStreams-XFCE: Kernel/TimerFD.swift Kernel/SysVSemaphores.swift Kernel/PosixMQ.swift Kernel/PosixSHM.swift Kernel/FrameAllocator.swift Kernel/ProcessSlots.swift Kernel/AccessControl.swift Kernel/Capsicum.swift Kernel/MountRequest.swift
.build/test-Credentials .build/test-Filesystem .build/test-PackageDisk .build/test-PackagePool .build/test-VirtioBlock .build/test-Storage .build/test-Storage-XFCE .build/test-LocalStreams .build/test-LocalStreams-XFCE: Kernel/MACLabel.swift
.build/test-Network .build/test-Network-Packages .build/test-LocalStreams .build/test-LocalStreams-XFCE .build/test-KernelModules .build/test-SystemInfo .build/test-UserMutex: Kernel/MACInterface.swift
.build/test-UserMutex: Kernel/SystemInfo.swift Kernel/FrameAllocator.swift
test: .build/test-KernelModules .build/test-ProcessInfo-XFCE
.build/test-ProcessInfo-XFCE: Tests/ProcessInfoTests.swift Kernel/ProcessInfo.swift Kernel/ProcessSlots.swift | .build
	$(HOST_SWIFTC) $(SAFE) -DXFCE -module-cache-path .build/host-cache $^ -o $@
.build/test-ProcessInfo .build/test-ProcessResources .build/test-FrameAllocator .build/test-SystemInfo .build/test-UserMutex: Kernel/ProcessSlots.swift
.build/test-ProcessInfo .build/test-ProcessInfo-XFCE: Kernel/MemoryUsage.swift
.build/test-InitialStack: Kernel/ELF.swift
.build/test-SystemInfo: SAFE += -DNETWORK
.build/test-SystemInfo: Kernel/FrameAllocator.swift
.build/test-SystemInfo .build/test-UserMutex: Kernel/TopMemory.swift Kernel/CPUAccounting.swift Kernel/BusDevices.swift
.build/test-TopMemory: Kernel/FrameAllocator.swift Kernel/ProcessSlots.swift
.build/test-ReadyQueues: Kernel/ProcessSlots.swift
test: .build/test-TopMemory .build/test-CPUAccounting .build/test-ReadyQueues
.build/test-ELF: Kernel/MemoryUsage.swift Kernel/Executable.swift Kernel/World.swift Kernel/InitialStack.swift
.build/test-ARM64SignalFrame: SIGNAL_FLAG = -DTEST_ARM64_SIGNAL
.build/test-AMD64SignalFrame: SIGNAL_FLAG = -DTEST_AMD64_SIGNAL
.build/test-ARM64SignalFrame .build/test-AMD64SignalFrame: .build/test-%: Tests/%Tests.swift Kernel/%.swift Arch/platform.h | .build
	$(HOST_SWIFTC) $(SAFE) $(SIGNAL_FLAG) -import-objc-header Arch/platform.h -module-cache-path .build/host-cache $(filter %.swift,$^) -o $@

test: .build/test-KernelEnvironment .build/test-IOWait .build/test-Credentials .build/test-ProcessResources .build/test-StatFS .build/test-ARM64SignalFrame .build/test-AMD64SignalFrame .build/test-FrameAllocator .build/test-Pipe .build/test-ProcessInfo .build/test-SystemInfo .build/test-Filesystem .build/world.bin .build/test-AnonymousMemory .build/test-ELF .build/test-InitialStack .build/test-DeviceTree .build/rescue
	.build/test-IOWait
	.build/test-AnonymousMemory
	.build/test-Pipe
	.build/test-StatFS
	.build/test-StatFS --full
	.build/test-ProcessResources
	.build/test-Credentials
	.build/test-FrameAllocator
	.build/test-SystemInfo
	.build/test-TopMemory
	.build/test-CPUAccounting
	.build/test-ReadyQueues
	.build/test-ProcessInfo
	.build/test-ProcessInfo-XFCE
	.build/test-ARM64SignalFrame
	.build/test-AMD64SignalFrame
	.build/test-ELF .build/rescue .build/world.bin
	.build/test-InitialStack
	.build/test-KernelEnvironment
	.build/test-KernelModules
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

.build/test-Filesystem: Tests/FilesystemTests.swift Kernel/Filesystem.swift Kernel/AsyncIO.swift Kernel/Inotify.swift Kernel/Ksem.swift Kernel/ExtendedAttributes.swift Kernel/Kqueue.swift Kernel/Pseudoterminal.swift Kernel/World.swift Kernel/Pipe.swift Kernel/BaseImage.swift Kernel/Credentials.swift | .build
	$(HOST_SWIFTC) $(SAFE) -default-isolation MainActor -module-cache-path .build/host-cache $^ -o $@

.PHONY: uefi run-uefi shell-uefi smoke-uefi
uefi:
	$(MAKE) -f Arch/uefi/Makefile image
run-uefi:
	$(MAKE) -f Arch/uefi/Makefile run
shell-uefi:
	$(MAKE) -f Arch/uefi/Makefile shell
smoke-uefi:
	$(MAKE) -f Arch/uefi/Makefile smoke

.PHONY: single-user
.build/init.o: $(KERNEL) Arch/platform.h Makefile | .build
	$(SWIFTC) $(SWIFTFLAGS) -DSINGLE_USER $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@

single-user: .build/init.elf $(QEMU_DEP)
	$(QEMU) $(QFLAGS) -kernel $<

.PHONY: smoke-init single-user-x86_64 smoke-init-x86_64 isolation isolation-x86_64
smoke-init: .build/init.elf $(QEMU_DEP)
	python3 Tests/boot.py --init $(QEMU) $(QFLAGS) -kernel $<
single-user-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile single-user
smoke-init-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile smoke-init
isolation: .build/kernel.elf $(QEMU_DEP)
	python3 Tests/isolation.py arm64 --qemu $(QEMU)
isolation-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile isolation

.PHONY: single-user-uefi smoke-init-uefi
single-user-uefi:
	$(MAKE) -f Arch/uefi/Makefile single-user
smoke-init-uefi:
	$(MAKE) -f Arch/uefi/Makefile smoke-init

.build/test-Pipe: Tests/PipeTests.swift Kernel/Pipe.swift Kernel/ProcessSlots.swift | .build
	$(HOST_SWIFTC) $(SAFE) -default-isolation MainActor -module-cache-path .build/host-cache $^ -o $@

# Submakes share x86_64 artifacts, so finish each boot before the next.
.PHONY: check
check:
	$(MAKE) test
	$(MAKE) check-vm
	$(MAKE) smoke
	$(MAKE) smoke-init
	$(MAKE) isolation
	$(MAKE) smoke-x86_64
	$(MAKE) smoke-init-x86_64
	$(MAKE) isolation-x86_64
	$(MAKE) smoke-uefi
	$(MAKE) smoke-init-uefi

# A full release is too large for the firmware boot disks. Let the QEMU
# loader place it in a separate region, without a second embedded userland.
.PHONY: world world-x86_64 smoke-world smoke-world-x86_64
.build/base.img: Tools/pack-base.py .build/rescue
	python3 Tools/pack-base.py .build/base.txz $@

.build/base-guest.o: Arch/guest.S | .build
	$(CLANG) -target aarch64-none-none-elf -DFULL_BASE -c $< -o $@
.build/base-kernel.o: $(KERNEL) Arch/platform.h Makefile | .build
	$(SWIFTC) $(SWIFTFLAGS) -DSINGLE_USER -DFULL_BASE $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@
.build/base.elf: .build/base-kernel.o Arch/kernel.ld $(filter-out .build/guest.o,$(OBJS)) .build/base-guest.o
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)
smoke-world: COMMAND = python3 Tests/boot.py --world
world smoke-world: .build/base.elf .build/base.img $(QEMU_DEP)
	$(COMMAND) $(QEMU) $(subst 512M,2G,$(QFLAGS)) -kernel $< \
	    -device loader,file=.build/base.img,addr=0x80000000,force-raw=on
world-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile world
smoke-world-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile smoke-world

.PHONY: check-world
check-world:
	$(MAKE) .build/base.img .build/world.bin .build/test-BaseImage .build/test-Filesystem .build/test-ELF
	$(MAKE) -f Arch/x86_64/Makefile .build/x86_64/base.img .build/x86_64/world.bin
	.build/test-BaseImage .build/base.img .build/x86_64/base.img
	.build/test-ELF .build/x86_64/rescue .build/x86_64/world.bin
	.build/test-Filesystem .build/world.bin .build/base.img
	.build/test-Filesystem .build/x86_64/world.bin .build/x86_64/base.img
	$(MAKE) smoke-world
	$(MAKE) smoke-world-x86_64

.build/multi-kernel.o: $(KERNEL) Arch/platform.h Makefile | .build
	$(SWIFTC) $(SWIFTFLAGS) -DSINGLE_USER -DFULL_BASE -DMULTIUSER $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@
.build/multi.elf: .build/multi-kernel.o Arch/kernel.ld $(filter-out .build/guest.o,$(OBJS)) .build/base-guest.o
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)

.PHONY: world-uefi smoke-world-uefi image-world-uefi
world-uefi:
	$(MAKE) -f Arch/uefi/Makefile world
smoke-world-uefi:
	$(MAKE) -f Arch/uefi/Makefile smoke-world
image-world-uefi:
	$(MAKE) -f Arch/uefi/Makefile world-image

.PHONY: multi-user multi-user-x86_64
smoke-login: COMMAND = python3 Tests/boot.py --login
.build/site.img: Tools/pack-base.py .build/rescue Config/rc.conf Config/fstab Config/resolv.conf
	python3 Tools/pack-base.py --site Config .build/base.txz $@

multi-user smoke-login: .build/multi.elf .build/site.img $(QEMU_DEP)
	$(COMMAND) $(QEMU) $(subst 512M,2G,$(QFLAGS)) -kernel $< \
	    -device loader,file=.build/site.img,addr=0x80000000,force-raw=on
multi-user-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile multi-user

.PHONY: multi-user-uefi smoke-login smoke-login-x86_64 smoke-login-uefi image-login-uefi check-login
multi-user-uefi:
	$(MAKE) -f Arch/uefi/Makefile multi-user
image-login-uefi:
	$(MAKE) -f Arch/uefi/Makefile login-image
smoke-login-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile smoke-login
smoke-login-uefi:
	$(MAKE) -f Arch/uefi/Makefile smoke-login
check-login:
	$(MAKE) smoke-login
	$(MAKE) smoke-login-x86_64
	$(MAKE) smoke-login-uefi

.PHONY: check-all
check-all:
	$(MAKE) check
	$(MAKE) check-world
	$(MAKE) check-site
	$(MAKE) smoke-world-uefi
	$(MAKE) check-login

# Link the VM invariants only into dedicated test images. Then run the normal
# user-mode demo to ensure the test left all pages and frames usable.
.PHONY: check-vm check-vm-full check-vm-xfce check-vm-packages
.build/vm-packages.o: VM_FLAGS = -DXFCE -DPACKAGES -DVIRTIO -DSTORAGE
.build/vm-xfce.o: VM_FLAGS = -DXFCE
.build/vm-full.o: VM_FLAGS = -DFULL_BASE -DSINGLE_USER
.build/vm-hvf.o: VM_FLAGS = -DVIRTIO
.build/vm.o .build/vm-hvf.o .build/vm-full.o .build/vm-xfce.o .build/vm-packages.o: $(KERNEL) Tests/MemoryChecks.swift Arch/platform.h Makefile | .build
	$(SWIFTC) $(SWIFTFLAGS) -DVM_CHECKS $(VM_FLAGS) -emit-object $(filter %.swift,$^) -o $@
.build/vm.elf: .build/vm.o Arch/kernel.ld $(OBJS)
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(OBJS) $<
.PHONY: check-vm-smp check-vm-smp-packages
check-vm-smp-packages: .build/vm-packages.elf $(QEMU_DEP)
	python3 Tests/boot.py --vm-smp $(QEMU) $(subst -smp 1,-smp $(SMP_CPUS),$(subst 512M,4G,$(QFLAGS))) -kernel $<
	$(MAKE) -f Arch/x86_64/Makefile check-vm-smp-packages SMP_CPUS=$(SMP_CPUS)

check-vm-smp: .build/vm.elf $(QEMU_DEP)
	python3 Tests/boot.py --vm-smp $(QEMU) $(subst -smp 1,-smp $(SMP_CPUS),$(QFLAGS)) -kernel $<
	$(MAKE) -f Arch/x86_64/Makefile check-vm-smp SMP_CPUS=$(SMP_CPUS)

check-vm: .build/vm.elf $(QEMU_DEP)
	python3 Tests/boot.py --vm $(QEMU) $(QFLAGS) -kernel $<
	$(MAKE) -f Arch/x86_64/Makefile check-vm

check-vm-xfce: .build/vm-xfce.elf $(QEMU_DEP)
	python3 Tests/boot.py --vm $(QEMU) $(subst 512M,2G,$(QFLAGS)) -kernel $<
	$(MAKE) -f Arch/x86_64/Makefile check-vm-xfce

.build/vm-guest.o: Arch/guest.S .build/world.bin | .build
	$(CLANG) -target aarch64-none-none-elf -DWORLD_ONLY -c $< -o $@
.build/vm-packages.elf: .build/virtio.o
.build/vm-xfce.elf .build/vm-packages.elf: .build/%.elf: .build/%.o Arch/kernel.ld $(filter-out .build/guest.o,$(OBJS)) .build/vm-guest.o
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)
check-vm-packages: .build/vm-packages.elf $(QEMU_DEP)
	python3 Tests/boot.py --vm $(QEMU) $(subst 512M,4G,$(QFLAGS)) -kernel $<
	$(MAKE) -f Arch/x86_64/Makefile check-vm-packages

.build/vm-full.elf: .build/vm-full.o Arch/kernel.ld $(filter-out .build/guest.o,$(OBJS)) .build/base-guest.o
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)
check-vm-full: .build/vm-full.elf .build/base.img $(QEMU_DEP)
	python3 Tests/boot.py --vm-full $(QEMU) $(subst 512M,2G,$(QFLAGS)) -kernel $< \
	    -device loader,file=.build/base.img,addr=0x80000000,force-raw=on
	$(MAKE) -f Arch/x86_64/Makefile check-vm-full

.PHONY: audit-base
.build/base-executables: Tests/BaseExecutables.swift Kernel/BaseImage.swift Kernel/ELF.swift Kernel/InitialStack.swift | .build
	$(HOST_SWIFTC) $(SAFE) -O -module-cache-path .build/host-cache $^ -o $@
audit-base: .build/base-executables .build/base.img
	$(MAKE) -f Arch/x86_64/Makefile .build/x86_64/base.img
	.build/base-executables .build/base.img .build/x86_64/base.img

.PHONY: check-intel
check-intel:
	$(MAKE) -f Arch/uefi/Makefile check-intel

.PHONY: check-site
check-site: .build/base.img .build/site.img
	$(MAKE) -f Arch/x86_64/Makefile .build/x86_64/base.img .build/x86_64/site.img
	python3 Tests/verify-site.py .build/base.img .build/site.img
	python3 Tests/verify-site.py .build/x86_64/base.img .build/x86_64/site.img

include Tools/devices.mk
ARM_MACHINE = -machine virt,gic-version=2 -cpu max -accel tcg
ARM_DEVICES = $(QEMU) $(ARM_MACHINE) -smp 1 -m 2G \
    -display none -serial stdio -monitor none -global virtio-mmio.force-legacy=true
ARM_BLOCK = -device virtio-blk-device,$(BLOCK_ID)
ARM_VOLUME = -device loader,file=$(word 2,$^),addr=0x80000000,force-raw=on
ARM_OBJS = $(filter-out .build/guest.o,$(OBJS)) .build/base-guest.o .build/virtio.o
.build/storage.o: $(KERNEL) Arch/platform.h Makefile Tools/devices.mk | .build
	$(SWIFTC) $(SWIFTFLAGS) $(STORAGE_FLAGS) -emit-object $(KERNEL) -o $@
.build/storage.elf: .build/storage.o $(ARM_OBJS) Arch/kernel.ld
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)
.PHONY: storage storage-x86_64 check-storage
storage: .build/storage.elf .build/base.img $(QEMU_DEP) data-disk
	$(ARM_DEVICES) -kernel $< $(ARM_VOLUME) -nic none $(DISK_FLAGS) $(ARM_BLOCK)
storage-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile storage
QEMU_X86 ?= $(if $(shell command -v qemu-system-x86_64),qemu-system-x86_64,.build/x86_64/utm-qemu)
check-storage: .build/storage.elf .build/base.img $(QEMU_DEP)
	$(MAKE) -f Arch/x86_64/Makefile check-storage \
	    ARM_COMMAND="$(ARM_DEVICES) -kernel $< $(ARM_VOLUME) -nic none $(DISK_FLAGS) $(ARM_BLOCK)" \
	    DATA_DISK=@DISK@ QEMU_X86="$(QEMU_X86)"
check-storage: override DATA_DISK = @DISK@

ARM_NET = $(NET) -device virtio-net-device,netdev=net0
ARM_SCREEN = $(SCREEN) -device virtio-keyboard-device -device virtio-tablet-device
.build/net.o: PROFILE = $(NET_FLAGS)
.build/packages.o: PROFILE = $(SYSTEM_FLAGS) -DPACKAGES
.build/system.o: PROFILE = $(SYSTEM_FLAGS)
.build/desktop.o: PROFILE = $(SYSTEM_FLAGS) -DGRAPHICS
.build/x11.o: PROFILE = $(X11_FLAGS)
.build/x11.o .build/desktop.o .build/net.o .build/system.o .build/packages.o: $(KERNEL) Arch/platform.h Arch/display.h Makefile Tools/devices.mk | .build
	$(SWIFTC) $(SWIFTFLAGS) $(PROFILE) $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@
.build/compositor.o: Arch/display.S | .build
	$(CLANG) -target aarch64-none-none-elf -DCOMPOSITOR -c $< -o $@
.build/desktop.elf: .build/compositor.o
.build/x11.elf: .build/display.o
.build/x11.elf .build/desktop.elf .build/system.elf .build/net.elf .build/packages.elf: .build/%.elf: .build/%.o $(ARM_OBJS) Arch/kernel.ld
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)

.PHONY: system desktop smoke-desktop smoke-network smoke-system network
network smoke-network: .build/net.elf .build/base.img $(QEMU_DEP)
	$(COMMAND) $(ARM_DEVICES) -kernel $< $(ARM_VOLUME) $(ARM_NET)
smoke-network: COMMAND = python3 Tests/Network.py
desktop smoke-desktop: GRAPHICS = $(ARM_SCREEN)
smoke-desktop: COMMAND = python3 Tests/Display.py --capture .build/desktop.ppm
smoke-system: COMMAND = python3 Tests/boot.py --system
smoke-desktop: override DATA_DISK = .build/$@.raw
smoke-system: override DATA_DISK = $(or $(BENCH_DISK),.build/$@.raw)
ACCEL ?= tcg
ARM_ACCEL_SUFFIX = $(if $(filter hvf,$(ACCEL)),-hvf)
ifeq ($(ACCEL),hvf)
system smoke-system packages smoke-packages: ARM_MACHINE = -machine virt,gic-version=3 -cpu host -accel hvf -device virtio-rng-device
endif
system: .build/system$(ARM_ACCEL_SUFFIX).elf .build/site.img $(QEMU_DEP)
smoke-system: $(or $(BENCH_KERNEL),.build/system$(ARM_ACCEL_SUFFIX).elf) .build/site.img $(QEMU_DEP)
desktop smoke-desktop: .build/desktop.elf .build/site.img $(QEMU_DEP)
system desktop smoke-desktop smoke-system:
	python3 Tools/data-disk.py "$(DATA_DISK)"
	$(COMMAND) $(ARM_DEVICES) -kernel $< $(ARM_VOLUME) $(ARM_NET) $(DISK_FLAGS) $(ARM_BLOCK) $(GRAPHICS)

.PHONY: system-x86_64 desktop-x86_64 network-x86_64 smoke-system-x86_64 smoke-desktop-x86_64 smoke-network-x86_64
system-x86_64 desktop-x86_64 network-x86_64 smoke-system-x86_64 smoke-desktop-x86_64 smoke-network-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile $(patsubst %-x86_64,%,$@)

.build/test-LocalStreams-XFCE: SAFE += -O -DXFCE
.build/test-LocalStreams .build/test-LocalStreams-XFCE: Tests/LocalStreamsTests.swift Tests/FilesystemTests.swift Kernel/Filesystem.swift Kernel/AsyncIO.swift Kernel/Inotify.swift Kernel/Ksem.swift Kernel/ExtendedAttributes.swift Kernel/Kqueue.swift Kernel/Pseudoterminal.swift Kernel/Credentials.swift Kernel/Pipe.swift Kernel/LocalStreams.swift Kernel/World.swift Kernel/BaseImage.swift $(wildcard Kernel/Network*.swift) | .build
	$(HOST_SWIFTC) $(SAFE) -default-isolation MainActor -DNETWORK -DLOCAL_SOCKETS -module-cache-path .build/host-cache $^ -o $@
.PHONY: test-local
test-local: .build/test-LocalStreams .build/test-LocalStreams-XFCE
	.build/test-LocalStreams
	.build/test-LocalStreams-XFCE
test: test-local

.build/test-Network-Packages: SAFE += -O -DXFCE -DPACKAGES
.build/test-Network .build/test-Network-Packages: Tests/NetworkTests.swift Tests/InterfacesTests.swift Kernel/Interfaces.swift $(wildcard Kernel/Network*.swift) | .build
	$(HOST_SWIFTC) $(SAFE) -default-isolation MainActor -DNETWORK -DINTERFACES -module-cache-path .build/host-cache $^ -o $@
.PHONY: test-network check-network check-system check-desktop
test-network: .build/test-Network .build/test-Network-Packages
	.build/test-Network
	.build/test-Network-Packages
test: test-network
check-network: test-network
	$(MAKE) smoke-network
	$(MAKE) smoke-network-x86_64
check-system:
	$(MAKE) smoke-system
	$(MAKE) smoke-system-x86_64
check-desktop:
	$(MAKE) smoke-desktop
	$(MAKE) smoke-desktop-x86_64

.PHONY: system-uefi desktop-uefi smoke-system-uefi smoke-desktop-uefi system-image-uefi desktop-image-uefi
system-uefi desktop-uefi smoke-system-uefi smoke-desktop-uefi system-image-uefi desktop-image-uefi:
	$(MAKE) -f Arch/uefi/Makefile $(patsubst %-uefi,%,$@)

.build/test-DisplayNotes: Tests/DisplayNotesTests.swift Kernel/DisplayNotes.swift Kernel/DisplayTerminal.swift | .build
	$(HOST_SWIFTC) $(SAFE) -default-isolation MainActor -module-cache-path .build/host-cache \
	    -DGRAPHICS -DMULTIUSER -DSTORAGE $^ -o $@
.PHONY: test-desktop
test-desktop: .build/test-DisplayNotes
	$<
test: test-desktop test-system-mouse
.PHONY: test-system-mouse
.build/test-SystemMouse: Kernel/USBInput.swift
test-system-mouse: .build/test-SystemMouse
	$<

.PHONY: check-notes
check-notes: override DATA_DISK = @DISK@
check-notes: .build/desktop.elf .build/site.img $(QEMU_DEP)
	$(MAKE) -f Arch/x86_64/Makefile check-notes \
	    ARM_COMMAND="$(ARM_DEVICES) -kernel $< $(ARM_VOLUME) $(ARM_NET) $(DISK_FLAGS) $(ARM_BLOCK) $(ARM_SCREEN)" \
	    DATA_DISK=@DISK@ QEMU_X86="$(QEMU_X86)"

.build/test-Storage-XFCE: SAFE += -DXFCE
STORAGE_TEST_SOURCES = Kernel/Quota.swift Tests/FilesystemTests.swift Kernel/Filesystem.swift Kernel/AsyncIO.swift Kernel/Inotify.swift Kernel/Ksem.swift Kernel/ExtendedAttributes.swift Kernel/Kqueue.swift Kernel/Pseudoterminal.swift Kernel/World.swift Kernel/Pipe.swift Kernel/BaseImage.swift Kernel/Credentials.swift Kernel/DataVolume.swift
.build/test-Storage .build/test-Storage-XFCE: Tests/StorageTests.swift $(STORAGE_TEST_SOURCES) | .build
	$(HOST_SWIFTC) $(SAFE) -O -DSTORAGE -default-isolation MainActor -module-cache-path .build/host-cache $^ -o $@
.PHONY: test-storage
test-storage: .build/test-Storage .build/test-Storage-XFCE
	.build/test-Storage
	.build/test-Storage-XFCE
test: test-storage

.build/time-hvf.o: Arch/time.S | .build
	$(CLANG) -target aarch64-none-none-elf -DGICV3 -c $< -o $@

.build/x11-hvf.elf: .build/x11.o .build/time-hvf.o $(filter-out .build/time.o,$(ARM_OBJS)) .build/display.o Arch/kernel.ld
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)

.build/xfce.o: $(KERNEL) Arch/platform.h Arch/display.h Makefile Tools/devices.mk | .build
	$(SWIFTC) $(SWIFTFLAGS) $(X11_FLAGS) -DXFCE $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@
	touch $@

.build/xfce-hvf.elf: .build/xfce.o .build/time-hvf.o $(filter-out .build/time.o,$(ARM_OBJS)) .build/display.o Arch/kernel.ld
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)

.build/xfce.elf: .build/xfce.o $(ARM_OBJS) .build/display.o Arch/kernel.ld
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)

.PHONY: test-umtx check-threads smoke-threads smoke-threads-x86_64
test-umtx: .build/test-UserMutex
	$<
test: test-umtx
.build/threads.img: Tests/threads.py Tests/threads.c Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf .build/rescue
	python3 Tests/threads.py build $(CLANG) .build/base.txz $@
smoke-threads: .build/base.elf .build/threads.img $(QEMU_DEP)
	python3 Tests/threads.py run $(ARM_DEVICES) -kernel $< $(ARM_VOLUME) -nic none
smoke-threads-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile smoke-threads
check-threads: test-umtx smoke-threads smoke-threads-x86_64

SMP_CPUS ?= 4
.PHONY: check-smp smoke-smp smoke-smp-x86_64
.build/smp.img: Tests/threads.py Tests/threads.c Tests/smp.c Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf .build/rescue
	python3 Tests/threads.py build-smp $(CLANG) .build/base.txz $@
smoke-smp: .build/base.elf .build/smp.img $(QEMU_DEP)
	python3 Tests/threads.py run-smp $(subst -smp 1,-smp $(SMP_CPUS),$(ARM_DEVICES)) -kernel $< $(ARM_VOLUME) -nic none
smoke-smp-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile smoke-smp SMP_CPUS=$(SMP_CPUS)
check-smp: smoke-smp smoke-smp-x86_64

# Apple silicon HVF uses GICv3. Supply virtio-rng for the ELF stack canary
# on hosts without guest RNDR. Keep these images separate from TCG builds.
.PHONY: check-smp-hvf
SMP_HVF = $(QEMU) -machine virt,gic-version=3 -cpu host -accel hvf -smp $(SMP_CPUS) \
    -nographic -monitor none -nic none -global virtio-mmio.force-legacy=true -device virtio-rng-device
SMP_HVF_OBJS = $(filter-out .build/time.o .build/guest.o,$(OBJS)) .build/time-hvf.o .build/virtio.o
.build/base-hvf.o: $(KERNEL) Arch/platform.h Makefile | .build
	$(SWIFTC) $(SWIFTFLAGS) -DSINGLE_USER -DFULL_BASE -DVIRTIO -emit-object $(KERNEL) -o $@
.build/base-hvf.elf: .build/base-hvf.o $(SMP_HVF_OBJS) .build/base-guest.o Arch/kernel.ld
.build/vm-hvf.elf: .build/vm-hvf.o $(SMP_HVF_OBJS) .build/guest.o Arch/kernel.ld
.build/vm-packages-hvf.elf: .build/vm-packages.o $(SMP_HVF_OBJS) .build/vm-guest.o Arch/kernel.ld
.build/base-hvf.elf .build/vm-hvf.elf .build/vm-packages-hvf.elf:
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)
check-smp-hvf: .build/base-hvf.elf .build/smp.img .build/vm-hvf.elf .build/vm-packages-hvf.elf $(QEMU_DEP)
	python3 Tests/boot.py --vm-smp $(SMP_HVF) -m 512M -kernel .build/vm-hvf.elf
	python3 Tests/boot.py --vm-smp $(SMP_HVF) -m 4G -kernel .build/vm-packages-hvf.elf
	python3 Tests/threads.py run-smp $(SMP_HVF) -m 2G -kernel $< $(ARM_VOLUME)

.PHONY: check-processes smoke-processes smoke-processes-x86_64
.build/processes.img: Tests/threads.py Tests/processes.c Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf .build/rescue
	python3 Tests/threads.py build-processes $(CLANG) .build/base.txz $@
smoke-processes: .build/xfce-packages$(ARM_ACCEL_SUFFIX).elf .build/processes.img $(QEMU_DEP)
	python3 Tests/threads.py run-processes $(subst 2G,4G,$(ARM_DEVICES)) -kernel $< $(ARM_VOLUME) -nic none -device virtio-rng-device
smoke-processes-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile smoke-processes
check-processes: smoke-processes smoke-processes-x86_64
	python3 -B Tools/abi/reference.py arm64 --image .build/processes.img $(REFERENCE_FLAGS)
	python3 -B Tools/abi/reference.py amd64 --image .build/x86_64/processes.img $(REFERENCE_FLAGS)

# Reuse the check-threads ELF and volume on the desktop package kernel.
# No additional disk, graphical session or network device is needed.
.PHONY: check-threads80 smoke-threads80 smoke-threads80-x86_64
.PHONY: check-threads256 smoke-threads256 smoke-threads256-x86_64
ifeq ($(ACCEL),hvf)
smoke-threads80 smoke-threads256 smoke-processes: ARM_MACHINE = -machine virt,gic-version=3 -cpu host -accel hvf
endif
smoke-threads80 smoke-threads256: .build/xfce-packages$(ARM_ACCEL_SUFFIX).elf .build/threads.img $(QEMU_DEP)
	python3 Tests/threads.py $(@:smoke-%=run-%) $(subst 2G,4G,$(ARM_DEVICES)) -kernel $< $(ARM_VOLUME) -nic none -device virtio-rng-device
smoke-threads80-x86_64 smoke-threads256-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile $(@:-x86_64=)
check-threads80: smoke-threads80 smoke-threads80-x86_64
check-threads256: smoke-threads256 smoke-threads256-x86_64
check-threads80 check-threads256:
	python3 -B Tools/abi/reference.py arm64 --$(@:check-%=%) $(REFERENCE_FLAGS)
	python3 -B Tools/abi/reference.py amd64 --$(@:check-%=%) $(REFERENCE_FLAGS)

# Selected unmodified FreeBSD release ATF executables on both kernels.
.PHONY: fetch-atf smoke-atf smoke-atf-x86_64 check-atf inventory-atf
fetch-atf:
	python3 -B Tools/abi/atf.py fetch arm64
	python3 -B Tools/abi/atf.py fetch amd64
.build/atf.img: .build/tests.txz .build/rescue Tools/abi/atf.py Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf
	python3 -B Tools/abi/atf.py build arm64
ifeq ($(ACCEL),hvf)
smoke-atf: ARM_MACHINE = -machine virt,gic-version=3 -cpu host -accel hvf
endif
smoke-atf: .build/xfce-packages$(ARM_ACCEL_SUFFIX).elf .build/atf.img $(QEMU_DEP)
	python3 -B Tools/abi/atf.py run arm64 $(subst 2G,4G,$(ARM_DEVICES)) -kernel $< $(ARM_VOLUME) -nic none -device virtio-rng-device
smoke-atf-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile smoke-atf
inventory-atf: .build/rescue
	$(MAKE) -f Arch/x86_64/Makefile .build/x86_64/rescue
	python3 -B Tools/abi/atf.py inventory arm64 $(REFERENCE_FLAGS)
	python3 -B Tools/abi/atf.py inventory amd64 $(REFERENCE_FLAGS)
check-atf: smoke-atf smoke-atf-x86_64
	python3 -B Tools/abi/atf.py stock arm64 $(REFERENCE_FLAGS)
	python3 -B Tools/abi/atf.py stock amd64 $(REFERENCE_FLAGS)
	python3 -B Tools/abi/atf.py compare

.PHONY: smoke-abi smoke-abi-x86_64 check-abi
.build/abi.img: Tests/threads.py $(wildcard Tests/abi/*.c Tests/abi/*.h) Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf .build/rescue
	python3 Tests/threads.py build-abi $(CLANG) .build/base.txz $@
smoke-abi: .build/base.elf .build/abi.img $(QEMU_DEP)
	python3 Tests/threads.py run-abi $(ARM_DEVICES) -kernel $< $(ARM_VOLUME) -nic none
smoke-abi-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile smoke-abi
check-abi: smoke-abi smoke-abi-x86_64

.PHONY: check-reference
# A single amd64 submake owns the Full.img shared by the ABI and pthread
# tests. Independent recursive makes can both start writing it under -j.
check-reference: test-umtx smoke-abi smoke-threads smoke-ipc
	$(MAKE) -f Arch/x86_64/Makefile smoke-abi smoke-threads smoke-ipc
	python3 -B Tools/abi/reference.py arm64 --also .build/threads.img --also .build/ipc.img $(REFERENCE_FLAGS)
	python3 -B Tools/abi/reference.py amd64 --also .build/x86_64/threads.img --also .build/x86_64/ipc.img $(REFERENCE_FLAGS)

# Run IPC tests on the local-socket kernel without package downloads,
# graphical devices, networking or persistent storage.
.PHONY: smoke-ipc smoke-ipc-x86_64 check-ipc
.build/ipc.img: Tests/threads.py Tests/rights.c Tests/pty.c Tests/socketat.c Tests/socketpaths.c Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf .build/rescue
	python3 Tests/threads.py build-ipc $(CLANG) .build/base.txz $@
smoke-ipc: .build/xfce.elf .build/ipc.img $(QEMU_DEP)
	python3 Tests/threads.py run-ipc $(ARM_DEVICES) -kernel $< $(ARM_VOLUME) -nic none -device virtio-rng-device
smoke-ipc-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile smoke-ipc
check-ipc: smoke-ipc smoke-ipc-x86_64

# The desktop uses a distinct kernel/volume. Switching accelerators never
# reuses the other interrupt controller or changes any persistent disk.
XFCE_IMAGE = .build/xfce/aarch64/xfce.img
XFCE_KERNEL = .build/xfce$(ARM_ACCEL_SUFFIX).elf
$(XFCE_IMAGE): .build/rescue Tools/pack-base.py Tools/desktop/repository.py Tools/desktop/stage.py Tools/desktop/panel.sh Config/rc.conf Config/fstab Config/resolv.conf
	python3 Tools/desktop/stage.py arm64 --image --xfce

.PHONY: xfce smoke-xfce
xfce: XFCE_DISPLAY = --hold
xfce smoke-xfce: $(XFCE_KERNEL) $(XFCE_IMAGE) $(QEMU_DEP)
	python3 -u Tools/desktop/smoke.py arm64 --xfce --accel $(ACCEL) --qemu "$(QEMU)" $(XFCE_DISPLAY)

.PHONY: xfce-x86_64 smoke-xfce-x86_64 check-xfce
xfce-x86_64 smoke-xfce-x86_64 xfce-system-x86_64 smoke-xfce-system-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile $(patsubst %-x86_64,%,$@)
check-xfce: smoke-xfce smoke-xfce-x86_64

# Run the stock multiuser startup before launching the same Xfce session.
.build/system-hvf.elf: .build/system.o .build/time-hvf.o $(filter-out .build/time.o,$(ARM_OBJS)) Arch/kernel.ld
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)
.build/xfce-gaps.o: EXTRA_FLAGS += -DABI_GAPS
.build/xfce-packages.o: EXTRA_FLAGS += -DPACKAGES
.build/xfce-packages.elf: .build/xfce-packages.o $(ARM_OBJS) .build/display.o Arch/kernel.ld
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)
.build/xfce-packages-hvf.elf: .build/xfce-packages.o .build/time-hvf.o $(filter-out .build/time.o,$(ARM_OBJS)) .build/display.o Arch/kernel.ld
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)
.build/xfce-gaps.o .build/xfce-system.o .build/xfce-packages.o: $(KERNEL) Arch/platform.h Arch/display.h Makefile Tools/devices.mk | .build
	$(SWIFTC) $(SWIFTFLAGS) $(XFCE_SYSTEM_FLAGS) $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@
.build/xfce-system.elf: .build/xfce-system.o $(ARM_OBJS) .build/display.o Arch/kernel.ld
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)
.build/xfce-system-hvf.elf: .build/xfce-system.o .build/time-hvf.o $(filter-out .build/time.o,$(ARM_OBJS)) .build/display.o Arch/kernel.ld
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)

.PHONY: xfce-system smoke-xfce-system xfce-system-x86_64 smoke-xfce-system-x86_64
xfce-system: XFCE_DISPLAY = --hold --data-disk "$(DATA_DISK)"
xfce-system smoke-xfce-system: .build/xfce-system$(ARM_ACCEL_SUFFIX).elf $(XFCE_IMAGE) $(QEMU_DEP)
	python3 -u Tools/desktop/smoke.py arm64 --system --accel $(ACCEL) --qemu "$(QEMU)" $(XFCE_DISPLAY)

# Dedicated objects keep diagnostic output out of normal boot images.
.build/xfce-gaps.elf: .build/xfce-gaps.o $(ARM_OBJS) .build/display.o Arch/kernel.ld
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)
.build/xfce-gaps-hvf.elf: .build/xfce-gaps.o .build/time-hvf.o $(filter-out .build/time.o,$(ARM_OBJS)) .build/display.o Arch/kernel.ld
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)

.PHONY: gaps-xfce gaps-xfce-x86_64
gaps-xfce: .build/xfce-gaps$(ARM_ACCEL_SUFFIX).elf $(XFCE_IMAGE) $(QEMU_DEP)
	python3 -u Tools/desktop/smoke.py arm64 --system --kernel $< --accel $(ACCEL) --qemu "$(QEMU)"
	python3 -B Tools/abi/gaps.py .build/xfce/aarch64/session.log
gaps-xfce-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile gaps-xfce

.PHONY: check-stack
check-stack: .build/xfce-system.o .build/xfce-packages.o
	$(MAKE) -f Arch/x86_64/Makefile .build/x86_64/xfce-system.o .build/x86_64/xfce-packages.o
	python3 -B Tools/check-stack.py --objdump $(SWIFTBIN)llvm-objdump $^ .build/x86_64/xfce-system.o .build/x86_64/xfce-packages.o

# Keep the syscall survey out of release and ordinary benchmark images.
.PHONY: smoke-ffclock smoke-ffclock-x86_64 check-ffclock
.build/ffclock.o: $(KERNEL) Arch/platform.h Makefile | .build
	$(SWIFTC) $(SWIFTFLAGS) -DSINGLE_USER -DFULL_BASE -DFFCLOCK -emit-object $(KERNEL) -o $@
.build/ffclock.elf: .build/ffclock.o Arch/kernel.ld $(filter-out .build/guest.o,$(OBJS)) .build/base-guest.o
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)
smoke-ffclock: .build/ffclock.elf .build/abi.img $(QEMU_DEP)
	python3 Tests/threads.py run-ffclock $(ARM_DEVICES) -kernel $< $(ARM_VOLUME) -nic none
smoke-ffclock-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile smoke-ffclock
check-ffclock: smoke-ffclock smoke-ffclock-x86_64
	python3 -B Tools/abi/reference.py arm64 $(REFERENCE_FLAGS) --only ffclock
	python3 -B Tools/abi/reference.py amd64 $(REFERENCE_FLAGS) --only ffclock

.PHONY: check-nlm smoke-nlm smoke-nlm-x86_64
.build/nlm.img: Tests/threads.py Tests/nlm.c Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf .build/rescue
	python3 Tests/threads.py build-nlm $(CLANG) .build/base.txz $@
smoke-nlm: override NET = -netdev user,id=net0,restrict=on
smoke-nlm: .build/net.elf .build/nlm.img $(QEMU_DEP)
	python3 Tests/threads.py run-nlm $(ARM_DEVICES) -kernel $< $(ARM_VOLUME) $(ARM_NET)
smoke-nlm-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile smoke-nlm
check-nlm: smoke-nlm smoke-nlm-x86_64
	python3 -B Tools/abi/reference.py arm64 --image .build/nlm.img $(REFERENCE_FLAGS)
	python3 -B Tools/abi/reference.py amd64 --image .build/x86_64/nlm.img $(REFERENCE_FLAGS)

.PHONY: check-nosignal smoke-nosignal smoke-nosignal-x86_64
.build/nosignal.img: Tests/threads.py Tests/nosignal.c Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf .build/rescue
	python3 Tests/threads.py build-nosignal $(CLANG) .build/base.txz $@
smoke-nosignal: override NET = -netdev user,id=net0,restrict=on
smoke-nosignal: .build/net.elf .build/nosignal.img $(QEMU_DEP)
	python3 Tests/threads.py run-nosignal $(ARM_DEVICES) -kernel $< $(ARM_VOLUME) $(ARM_NET)
smoke-nosignal-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile smoke-nosignal
# The package TCP ring can accept a header larger than a single copy.
.PHONY: smoke-nosignal-packages smoke-nosignal-packages-x86_64
ifeq ($(ACCEL),hvf)
smoke-nosignal-packages: ARM_MACHINE = -machine virt,gic-version=3 -cpu host -accel hvf
endif
smoke-nosignal-packages: .build/xfce-packages$(ARM_ACCEL_SUFFIX).elf .build/nosignal.img $(QEMU_DEP)
	python3 Tests/threads.py run-nosignal $(subst 2G,4G,$(ARM_DEVICES)) -kernel $< $(ARM_VOLUME) -nic none -device virtio-rng-device
smoke-nosignal-packages-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile smoke-nosignal-packages
check-nosignal: smoke-nosignal smoke-nosignal-x86_64 smoke-nosignal-packages smoke-nosignal-packages-x86_64
	python3 -B Tools/abi/reference.py arm64 --image .build/nosignal.img $(REFERENCE_FLAGS)
	python3 -B Tools/abi/reference.py amd64 --image .build/x86_64/nosignal.img $(REFERENCE_FLAGS)

.PHONY: check-sctp smoke-sctp smoke-sctp-x86_64
.build/sctp.img: Tests/threads.py Tests/sctp.c Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf .build/rescue
	python3 Tests/threads.py build-sctp $(CLANG) .build/base.txz $@
smoke-sctp: override NET = -netdev user,id=net0,restrict=on
smoke-sctp: .build/net.elf .build/sctp.img $(QEMU_DEP)
	python3 Tests/threads.py run-sctp $(ARM_DEVICES) -kernel $< $(ARM_VOLUME) $(ARM_NET)
smoke-sctp-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile smoke-sctp
check-sctp: smoke-sctp smoke-sctp-x86_64
	python3 -B Tools/abi/reference.py arm64 --image .build/sctp.img $(REFERENCE_FLAGS)
	python3 -B Tools/abi/reference.py amd64 --image .build/x86_64/sctp.img $(REFERENCE_FLAGS)

.PHONY: smoke-biba smoke-biba-x86_64 check-biba
.build/biba.o: $(KERNEL) Arch/platform.h Makefile | .build
	$(SWIFTC) $(SWIFTFLAGS) -DSINGLE_USER -DFULL_BASE -DMAC_BIBA -emit-object $(KERNEL) -o $@
.build/biba.elf: .build/biba.o Arch/kernel.ld $(filter-out .build/guest.o,$(OBJS)) .build/base-guest.o
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)
.build/biba.img: Tests/threads.py Tests/biba.c Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf .build/rescue
	python3 Tests/threads.py build-biba $(CLANG) .build/base.txz $@
smoke-biba: .build/biba.elf .build/biba.img $(QEMU_DEP)
	python3 Tests/threads.py run-biba $(ARM_DEVICES) -kernel $< $(ARM_VOLUME) -nic none
smoke-biba-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile smoke-biba
check-biba: smoke-biba smoke-biba-x86_64
	python3 -B Tools/abi/reference.py arm64 --biba $(REFERENCE_FLAGS)
	python3 -B Tools/abi/reference.py amd64 --biba $(REFERENCE_FLAGS)

.PHONY: smoke-rctl smoke-rctl-x86_64 check-rctl
.build/rctl.o: $(KERNEL) Arch/platform.h Makefile | .build
	$(SWIFTC) $(SWIFTFLAGS) -DSINGLE_USER -DFULL_BASE -DRACCT -emit-object $(KERNEL) -o $@
.build/rctl.elf: .build/rctl.o Arch/kernel.ld $(filter-out .build/guest.o,$(OBJS)) .build/base-guest.o
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)
.build/rctl.img: Tests/threads.py Tests/rctl.c Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf .build/rescue
	python3 Tests/threads.py build-rctl $(CLANG) .build/base.txz $@
smoke-rctl: .build/rctl.elf .build/rctl.img $(QEMU_DEP)
	python3 Tests/threads.py run-rctl $(ARM_DEVICES) -kernel $< $(ARM_VOLUME) -nic none
smoke-rctl-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile smoke-rctl
check-rctl: smoke-rctl smoke-rctl-x86_64
	python3 -B Tools/abi/reference.py arm64 --racct $(REFERENCE_FLAGS)
	python3 -B Tools/abi/reference.py amd64 --racct $(REFERENCE_FLAGS)

.PHONY: observe-abi observe-abi-arm64 observe-abi-amd64
.build/observe.o: $(KERNEL) Arch/platform.h Makefile | .build
	$(SWIFTC) $(SWIFTFLAGS) -DSINGLE_USER -DFULL_BASE -DABI_OBSERVE -emit-object $(KERNEL) -o $@
.build/observe.elf: .build/observe.o Arch/kernel.ld $(filter-out .build/guest.o,$(OBJS)) .build/base-guest.o
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)
observe-abi-arm64: .build/observe.elf .build/abi.img $(QEMU_DEP)
	$(RM) .build/observe.json
	python3 Tests/threads.py run-abi $(ARM_DEVICES) -kernel $< $(ARM_VOLUME) -nic none >.build/observe.log || { tail -40 .build/observe.log; exit 1; }
	python3 -B Tools/abi/observe.py arm64 .build/observe.log --json .build/observe.json
observe-abi-amd64:
	$(MAKE) -f Arch/x86_64/Makefile observe-abi
observe-abi: observe-abi-arm64 observe-abi-amd64

# Boot separate, isolated IPC and SCTP workloads on the same diagnostic
# kernel. The ordinary ABI guest keeps its network-free configuration.
.PHONY: observe-all observe-all-arm64 observe-all-amd64 observe-ipc observe-sctp
.build/observe-net.o: $(KERNEL) Arch/platform.h Arch/display.h Makefile Tools/devices.mk | .build
	$(SWIFTC) $(SWIFTFLAGS) $(X11_FLAGS) -DXFCE -DABI_OBSERVE -emit-object $(KERNEL) -o $@
.build/observe-net.elf: .build/observe-net.o $(ARM_OBJS) .build/display.o Arch/kernel.ld
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)
observe-ipc: .build/observe-net.elf .build/ipc.img $(QEMU_DEP)
	python3 Tests/threads.py run-ipc $(ARM_DEVICES) -kernel $< $(ARM_VOLUME) -nic none -device virtio-rng-device >.build/observe-ipc.log || { tail -40 .build/observe-ipc.log; exit 1; }
observe-sctp: override NET = -netdev user,id=net0,restrict=on
observe-sctp: .build/observe-net.elf .build/sctp.img $(QEMU_DEP)
	python3 Tests/threads.py run-sctp $(ARM_DEVICES) -kernel $< $(ARM_VOLUME) $(ARM_NET) -device virtio-rng-device >.build/observe-sctp.log || { tail -40 .build/observe-sctp.log; exit 1; }
observe-all-arm64: observe-abi-arm64 observe-ipc observe-sctp
	python3 -B Tools/abi/observe.py arm64 .build/observe.log --also .build/observe-ipc.log --also .build/observe-sctp.log --require-all --json .build/observe-all.json
observe-all-amd64:
	$(MAKE) -f Arch/x86_64/Makefile observe-all
observe-all: observe-all-arm64 observe-all-amd64

# Compare the exact workload binaries on stock FreeBSD. Keep the two
# architecture runs sequential because reference logs are per CPU.
.PHONY: check-native
check-native: observe-all smoke-threads smoke-threads-x86_64
	python3 -B Tools/abi/reference.py arm64 --also .build/ipc.img --also .build/sctp.img --also .build/threads.img $(REFERENCE_FLAGS)
	python3 -B Tools/abi/reference.py amd64 --also .build/x86_64/ipc.img --also .build/x86_64/sctp.img --also .build/x86_64/threads.img $(REFERENCE_FLAGS)

# A separate package disk per ABI. Tests only use private temporary disks.
.PHONY: packages packages-x86_64 smoke-packages smoke-packages-x86_64 check-packages check-packages-reference
.build/packages-hvf.elf: .build/packages.o .build/time-hvf.o $(filter-out .build/time.o,$(ARM_OBJS)) Arch/kernel.ld
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)
.build/pkg/aarch64/root.img: $(PACKAGE_INPUTS) .build/rescue
	python3 -B Tools/packages.py arm64 --fetch --clang $(CLANG)
packages smoke-packages: override DATA_DISK = $(or $(PACKAGE_DISK),.local/pkg-arm64.raw)
packages smoke-packages: override BLOCK_ID = drive=storage,serial=SwiftBSD-pkg2
smoke-packages: override DATA_DISK = @DISK@
smoke-packages: override NET = -netdev user,id=net0,restrict=on
smoke-packages: COMMAND = python3 -B Tests/packages.py arm64
packages smoke-packages: .build/packages$(ARM_ACCEL_SUFFIX).elf .build/pkg/aarch64/root.img $(QEMU_DEP)
	$(if $(filter packages,$@),python3 Tools/data-disk.py --packages "$(DATA_DISK)")
	@$(if $(filter packages,$@),echo "Local packages only. For the FreeBSD catalogue run python3 Tools/run.py --packages --apps --fetch --arch arm64 on the host.")
	$(COMMAND) $(ARM_DEVICES) -kernel $< $(ARM_VOLUME) $(ARM_NET) $(DISK_FLAGS) $(ARM_BLOCK)

packages-x86_64 smoke-packages-x86_64:
	$(MAKE) -f Arch/x86_64/Makefile $(patsubst %-x86_64,%,$@)
check-packages: test-package-disk smoke-packages smoke-packages-x86_64
check-packages-reference: .build/pkg/aarch64/root.img .build/pkg/amd64/root.img
	python3 -B Tools/abi/pkg_reference.py arm64 --accel $(ACCEL)
	python3 -B Tools/abi/pkg_reference.py amd64 --accel tcg
.build/pkg/amd64/root.img: $(PACKAGE_INPUTS)
	$(MAKE) -f Arch/x86_64/Makefile $@

.build/test-VirtioBlock: SAFE += -DVIRTIO
.build/test-VirtioBlock: Tests/VirtioBlockTests.swift Kernel/VirtioBlock.swift Kernel/InstalledDisk.swift
.build/test-PackagePool .build/test-VirtioBlock: SAFE += -DXFCE
.build/test-PackagePool .build/test-VirtioBlock: Tests/PackagePoolTests.swift Kernel/PackagePool.swift Kernel/StatFS.swift
.build/test-PackageDisk .build/test-PackagePool .build/test-VirtioBlock: Tests/PackageDiskTests.swift $(STORAGE_TEST_SOURCES) | .build
	$(HOST_SWIFTC) $(SAFE) -O -DSTORAGE -DPACKAGES -default-isolation MainActor -module-cache-path .build/host-cache $^ -o $@
.PHONY: test-package-disk
test-package-disk: .build/test-PackageDisk .build/test-PackagePool
	python3 -B Tests/package_disk.py $^
.PHONY: test-virtio-block
test-virtio-block: .build/test-VirtioBlock
	python3 -B Tests/virtio_block.py $<
test: test-package-disk test-virtqueue test-virtio-block test-native-gpt test-nvme

.PHONY: test-nvme
.build/test-NVMe: Tests/NVMeTests.swift Kernel/NVMe.swift | .build
	$(HOST_SWIFTC) $(SAFE) -O -DNVME_TEST -default-isolation MainActor -module-cache-path .build/host-cache $^ -o $@
test-nvme: .build/test-NVMe
	.build/test-NVMe

.build/native-boot-io: Tests/NativeBootIO.swift Kernel/BaseImage.swift Kernel/NativeGPT.swift Kernel/UFS2.swift $(wildcard Kernel/ZFS*.swift) | .build
	$(HOST_SWIFTC) $(SAFE) -O -DNATIVE_ROOT -DFULL_BASE -DNATIVE_BOOT_IO -module-cache-path .build/host-cache $^ -o $@

.build/test-NativeGPT: Tests/NativeGPTTests.swift Kernel/NativeGPT.swift | .build
	$(HOST_SWIFTC) $(SAFE) -O -DNATIVE_DISK -module-cache-path .build/host-cache $^ -o $@
.PHONY: test-native-gpt
test-native-gpt: .build/test-NativeGPT .build/test-NativeMissCache .build/test-NativeSectorCache
	python3 -B Tests/native_gpt.py $<
	.build/test-NativeMissCache
	.build/test-NativeSectorCache
.build/test-NativeSectorCache: Tests/NativeSectorCacheTests.swift Kernel/NativeSectorCache.swift | .build
	$(HOST_SWIFTC) $(SAFE) -O -DNATIVE_DISK -module-cache-path .build/host-cache $^ -o $@
.build/test-NativeMissCache: Tests/NativeMissCacheTests.swift Kernel/NativeMissCache.swift | .build
	$(HOST_SWIFTC) $(SAFE) -O -DNATIVE_DISK -module-cache-path .build/host-cache $^ -o $@
.PHONY: test-usb-endpoint
.build/test-USBEndpoint: Tests/USBEndpointTests.swift Tests/USBFATTests.swift Kernel/USBEndpoint.swift Kernel/USBStorage.swift Kernel/USBFAT.swift | .build
	$(HOST_SWIFTC) $(SAFE) -default-isolation MainActor -O -DNATIVE_DISK -module-cache-path .build/host-cache $^ -o $@
test-usb-endpoint: .build/test-USBEndpoint
	$<
test: test-usb-endpoint

.PHONY: test-virtqueue
.build/test-VirtQueue: Tests/VirtQueueTests.swift Kernel/Virtio.swift | .build
	$(HOST_SWIFTC) $(SAFE) -O -DVIRTIO -default-isolation MainActor -module-cache-path .build/host-cache $^ -o $@
test-virtqueue: .build/test-VirtQueue
	$<

# Read the compact world's bytes from a FreeBSD partition at UEFI boot.
.build/native-world.bin: .build/world.bin Arch/uefi/native-world.py
	python3 -B Arch/uefi/native-world.py $< $@
.build/native-guest.o: Arch/guest.S .build/native-world.bin .build/rescue
	$(CLANG) -target aarch64-none-none-elf -DNATIVE_ROOT -DRESCUE_BYTES=$$(($$(wc -c < .build/rescue))) -c $< -o $@
.build/native.o: $(KERNEL) Arch/platform.h Makefile | .build
	$(SWIFTC) $(SWIFTFLAGS) -DINTERACTIVE -DVIRTIO -DNATIVE_ROOT -DNATIVE_ZFS $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@
.build/native.elf: .build/time.o
.build/native-hvf.elf: .build/time-hvf.o
.build/native.elf .build/native-hvf.elf: .build/native.o .build/native-guest.o .build/virtio.o $(filter-out .build/time.o .build/guest.o,$(OBJS)) Arch/kernel.ld
	$(LD_LLD) -T Arch/kernel.ld -u swiftbsd_boot_files --gc-sections -o $@ $(filter %.o,$^)

.PHONY: test-ufs2
test-ufs2: .build/test-UFS2
	$<
test: test-ufs2

.build/test-ZFS: Tests/ZFSTests.swift $(wildcard Kernel/ZFS*.swift) | .build
	$(HOST_SWIFTC) $(SAFE) -O -module-cache-path .build/host-cache $^ -o $@
.PHONY: test-zfs
test-zfs: .build/test-ZFS
	$<
test: test-zfs

.build/native-login.bin: .build/site.img Arch/uefi/native-login.py
	python3 -B Arch/uefi/native-login.py $< $@
.build/native-login-guest.o: Arch/guest.S .build/native-login.bin
	$(CLANG) -target aarch64-none-none-elf -DNATIVE_ROOT -DFULL_BASE -c $< -o $@
.build/native-login.o: $(KERNEL) Arch/platform.h Arch/display.h Makefile | .build
	$(SWIFTC) $(SWIFTFLAGS) -DVIRTIO -DNETWORK -DINTERFACES -DSINGLE_USER -DFULL_BASE -DMULTIUSER -DLOCAL_SOCKETS -DNATIVE_ROOT -DNATIVE_ZFS -DNATIVE_DISK -DGRAPHICS -DFRAMEBUFFER $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@
.build/native-login.elf: .build/time.o
.build/native-login-hvf.elf: .build/time-hvf.o
.build/native-login.elf .build/native-login-hvf.elf: .build/native-login.o .build/native-login-guest.o .build/virtio.o .build/display.o $(filter-out .build/time.o .build/guest.o,$(OBJS)) Arch/kernel.ld
	$(LD_LLD) -T Arch/kernel.ld -u swiftbsd_boot_files --gc-sections -o $@ $(filter %.o,$^)

# Build opt-in kernels separately. The default images have no dependency on
# external driver sources, generated C objects, or the PCI discovery scan.
include Tools/drivers/drivers.mk
DRIVER_SWIFT = -DDRIVER_CHECKS -Xcc -DDRIVER_CHECKS
.PHONY: check-driver-bus check-driver-arm64 check-driver-amd64
check-drivers: check-driver-bus check-driver-arm64 check-driver-amd64
check-driver-bus: $(DRIVER_HOST_OBJ) Kernel/DriverBus.swift Tests/DriverBusTests.swift
	$(HOST_SWIFTC) $(SAFE) -module-cache-path .build/ModuleCache -DDRIVER_CHECKS \
	    -import-objc-header Drivers/SwiftBSDDrivers.h $(filter %.swift,$^) $< -o $(DRIVER_DIR)/test-bus
	$(DRIVER_DIR)/test-bus

.build/drivers/kernel.o: $(KERNEL) Tests/DriverBusTests.swift Arch/platform.h Drivers/SwiftBSDDrivers.h Makefile | .build
	mkdir -p $(@D)
	$(SWIFTC) $(SWIFTFLAGS) $(DRIVER_SWIFT) -emit-object $(filter %.swift,$^) -o $@
.build/drivers/kernel.elf: .build/drivers/kernel.o $(DRIVER_ARM64_OBJ) $(OBJS) Arch/kernel.ld
	$(LD_LLD) -T Arch/kernel.ld --gc-sections -o $@ $(filter %.o,$^)
check-driver-arm64: .build/drivers/kernel.elf $(QEMU_DEP)
	python3 Tests/boot.py --drivers $(QEMU) $(subst -smp 1,-smp 2,$(QFLAGS)) -kernel $<

check-driver-amd64: $(DRIVER_AMD64_OBJ)
	$(MAKE) -f Arch/x86_64/Makefile check-driver-amd64

.PHONY: intel-efi
intel-efi: $(DRIVER_AMD64_OBJ)
	$(MAKE) -f Arch/uefi/Makefile native-efi NATIVE_LOGIN=1 INTEL_DRIVERS=1

include Arch/armv7em/Makefile
