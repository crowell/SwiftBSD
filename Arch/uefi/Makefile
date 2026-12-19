# From the repository root: make -f Arch/uefi/Makefile run
# Distinct directories keep the embedded BASE_BYTES tied to its image.
ifeq ($(CRON),1)
ifeq ($(ONLINE_FIREFOX),1)
$(error CRON cannot use online package installation)
endif
OUT := .build/uefi/cron
PACKAGE_VOLUME := xfce-cron.img
SESSION := --autostart --cron
SMOKE_FLAGS := $(SESSION)
else ifeq ($(AUTOSTART),1)
OUT := .build/uefi/standalone
PACKAGE_VOLUME := xfce-boot.img
SESSION := --autostart
SMOKE_FLAGS := $(SESSION) $(if $(filter 1,$(ONLINE_FIREFOX)),--online-firefox)
else
OUT := .build/uefi
PACKAGE_VOLUME := xfce-pkg.img
endif
APP := EFI/BOOT/BOOTX64.EFI
SWIFTBIN := $(if $(wildcard .tools/swift/usr/bin/clang),.tools/swift/usr/bin/,)
CLANG ?= $(SWIFTBIN)clang
OBJCOPY ?= $(SWIFTBIN)llvm-objcopy
LLD_LINK ?= $(SWIFTBIN)lld-link
UTM := /Applications/UTM.app/Contents
OVMF_CODE ?= $(UTM)/Resources/qemu/edk2-x86_64-code.fd
OVMF_VARS ?= $(UTM)/Resources/qemu/edk2-i386-vars.fd
OVMF_VARS_FORMAT ?= $(if $(filter $(UTM)/%,$(OVMF_VARS)),qcow2,raw)
QEMU_X86 ?= $(if $(shell command -v qemu-system-x86_64),qemu-system-x86_64,$(OUT)/utm-qemu)
TARGET := -target x86_64-pc-windows-msvc
BASE := .build/x86_64/base.img
SITE := .build/x86_64/site.img
XPKG := .build/xfce/amd64/$(PACKAGE_VOLUME)
VOLUMES := $(BASE) $(SITE) $(XPKG)
RAM := 1G
CPU := max,-avx,-fsgsbase

.DELETE_ON_ERROR:
.PHONY: all run image shell smoke refresh world world-image smoke-world
all: $(OUT)/esp/$(APP)
image: $(OUT)/SwiftBSD.img
world-image: $(OUT)/Full.img
.PHONY: cron-image cron-arm64-image smoke-cron smoke-cron-arm64
cron-image cron-arm64-image smoke-cron smoke-cron-arm64:
	$(MAKE) -f Arch/uefi/Makefile CRON=1 $(subst cron,packages,$@)

.PHONY: packages-image
packages-image: $(OUT)/XfcePackages.img

DESKTOP_INPUTS := $(if $(SESSION),Tools/desktop/start-session.sh Tools/desktop/session.py) Tools/desktop/stage.py Tools/desktop/repository.py Tools/desktop/panel.sh \
    Tools/packages.py Tools/desktop/quarterly.py \
    Tools/pack-base.py Config/rc.conf Config/fstab Config/resolv.conf

$(XPKG): $(DESKTOP_INPUTS)
	$(MAKE) -f Arch/x86_64/Makefile .build/x86_64/rescue
	python3 Tools/desktop/stage.py x86_64 --xfce --packages --image $(SESSION) $(STAGE_FLAGS)

$(OUT):
	mkdir -p $@

.build/x86_64/SwiftBSD.elf .build/x86_64/Shell.elf .build/x86_64/Init.elf .build/x86_64/Full.elf .build/x86_64/Multi.elf .build/x86_64/System.elf .build/x86_64/Desktop.elf .build/x86_64/XfcePackagesEFI.elf $(BASE) $(SITE): refresh
	$(MAKE) -f Arch/x86_64/Makefile $@

$(OUT)/esp.bin: .build/x86_64/SwiftBSD.elf
$(OUT)/SwiftBSD.bin: .build/x86_64/Shell.elf
$(OUT)/SingleUser.bin: .build/x86_64/Init.elf
$(OUT)/Full.bin: .build/x86_64/Full.elf
$(OUT)/Multi.bin: .build/x86_64/Multi.elf
$(OUT)/System.bin: .build/x86_64/System.elf
$(OUT)/Desktop.bin: .build/x86_64/Desktop.elf
$(OUT)/XfcePackages.bin: .build/x86_64/XfcePackagesEFI.elf
$(OUT)/esp.bin $(OUT)/SwiftBSD.bin $(OUT)/SingleUser.bin $(OUT)/Full.bin $(OUT)/Multi.bin $(OUT)/System.bin $(OUT)/Desktop.bin $(OUT)/XfcePackages.bin: | $(OUT)
	$(OBJCOPY) -O binary $< $@

$(OUT)/%.obj: Arch/uefi/entry.S $(OUT)/%.bin Arch/x86_64/preflight.inc Arch/uefi/Makefile
	$(CLANG) $(TARGET) -DPAYLOAD='"$(OUT)/$*.bin"' -c $< -o $@

$(OUT)/Full.loader.obj $(OUT)/Multi.loader.obj $(OUT)/System.loader.obj $(OUT)/Desktop.loader.obj $(OUT)/XfcePackages.loader.obj: LOADER_FLAGS = -DFULL_BASE -DBASE_BYTES=$$(($$(wc -c < $(filter $(VOLUMES),$^))))
$(OUT)/XfcePackages.loader.obj: LOADER_FLAGS += -DXFCE_PACKAGES
$(OUT)/Desktop.loader.obj $(OUT)/XfcePackages.loader.obj: LOADER_FLAGS += -DSERIAL_ONLY
$(OUT)/XfcePackages.loader.obj: $(XPKG)
$(OUT)/Full.loader.obj: $(BASE)
$(OUT)/Multi.loader.obj $(OUT)/System.loader.obj $(OUT)/Desktop.loader.obj: $(SITE)
$(OUT)/%.loader.obj: Arch/uefi/loader.c Arch/uefi/efi.h Arch/uefi/Makefile | $(OUT)
	$(CLANG) $(TARGET) $(LOADER_FLAGS) -O2 -ffreestanding -fno-stack-protector -mno-red-zone \
	    -Wall -Wextra -Werror -c $< -o $@

# lld-link defaults to 5 GiB, inside the UEFI desktop frame pool.
$(OUT)/XfcePackages/$(APP): EFI_FLAGS = /base:0x08000000
$(OUT)/%/$(APP): $(OUT)/%.loader.obj $(OUT)/%.obj
	mkdir -p $(dir $@)
	$(LLD_LINK) /machine:x64 /nodefaultlib /subsystem:efi_application \
	    /entry:efi_main $(EFI_FLAGS) /dynamicbase /timestamp:0 /out:$@ $^

$(OUT)/utm-qemu: Tools/utm-qemu.c | $(OUT)
	clang -Wall -Wextra -Werror $< -F$(UTM)/Frameworks -Wl,-rpath,$(UTM)/Frameworks \
	    -framework qemu-x86_64-softmmu -o $@

$(OUT)/XfcePackages.img: $(XPKG)
$(OUT)/Full.img: $(BASE)
$(OUT)/Multi.img $(OUT)/System.img $(OUT)/Desktop.img: $(SITE)
$(OUT)/%.img: $(OUT)/%/$(APP) Arch/uefi/pack.py
	python3 Arch/uefi/pack.py $< $@ $(filter $(VOLUMES),$^)

.PRECIOUS: $(OUT)/%/$(APP)
run: $(OUT)/esp.img
shell smoke: $(OUT)/SwiftBSD.img
smoke: COMMAND = python3 Tests/boot.py
.PHONY: single-user smoke-init
single-user smoke-init: $(OUT)/SingleUser.img
smoke-init: COMMAND = python3 Tests/boot.py --init
world smoke-world: $(OUT)/Full.img
# Keep the top of Q35 low RAM above the reserved 1..2 GiB volume.
# At 3 GiB the PCI split puts OVMF allocations inside that range.
world smoke-world multi-user smoke-login check-intel: RAM = 2560M
smoke-world: COMMAND = python3 Tests/boot.py --world
.PHONY: multi-user smoke-login login-image
multi-user smoke-login login-image check-intel: $(OUT)/Multi.img
.PHONY: check-intel
check-intel: CPU = Broadwell-noTSX,-hypervisor,-avx,-fsgsbase,-pcid,-tsc-deadline,-invpcid
check-intel: COMMAND = python3 Tests/cooperative.py
smoke-login: COMMAND = python3 Tests/boot.py --login
include Tools/devices.mk
.PHONY: system desktop smoke-system smoke-desktop system-image desktop-image
system smoke-system system-image: $(OUT)/System.img
desktop smoke-desktop desktop-image: $(OUT)/Desktop.img
system desktop smoke-system smoke-desktop: RAM = 2560M
system desktop smoke-system smoke-desktop: DEVICES = $(NET) -device virtio-net-pci,netdev=net0,disable-modern=on,addr=0x06 $(DISK_FLAGS) -device virtio-blk-pci,disable-modern=on,addr=0x05,$(BLOCK_ID)
desktop smoke-desktop: GRAPHICS = $(SCREEN)
smoke-system smoke-desktop: override DATA_DISK = $(OUT)/$@.raw
smoke-system: COMMAND = python3 Tests/boot.py --system
smoke-desktop: COMMAND = python3 Tests/Display.py --capture $(OUT)/desktop.ppm
run shell smoke single-user smoke-init world smoke-world multi-user smoke-login check-intel system desktop smoke-system smoke-desktop: $(filter $(OUT)/utm-qemu,$(QEMU_X86))
	$(if $(DEVICES),python3 Tools/data-disk.py "$(DATA_DISK)")
	$(COMMAND) $(QEMU_X86) -machine q35 -nodefaults -cpu $(CPU) -accel tcg -m $(RAM) -smp 1 \
	    -display none -serial stdio -monitor none $(if $(DEVICES),$(DEVICES),-nic none) $(GRAPHICS) -no-reboot \
	    -drive if=pflash,unit=0,format=raw,readonly=on,file=$(OVMF_CODE) \
	    -drive if=pflash,unit=1,format=$(OVMF_VARS_FORMAT),snapshot=on,file=$(OVMF_VARS) \
	    -drive if=virtio,format=raw,readonly=on,file=$(filter %.img,$^)

.PHONY: smoke-packages
smoke-packages: $(OUT)/XfcePackages.img $(filter $(OUT)/utm-qemu,$(QEMU_X86))
	python3 -Bu Arch/uefi/smoke-packages.py $(SMOKE_FLAGS) --qemu "$(QEMU_X86)" --image "$<" \
	    --code "$(OVMF_CODE)" --variables "$(OVMF_VARS)" --format "$(OVMF_VARS_FORMAT)"

# ARM64 boots through EDK2 with no kernel or filesystem injected by QEMU.
ARM_CODE ?= $(UTM)/Resources/qemu/edk2-aarch64-code.fd
QEMU_ARM ?= $(if $(shell command -v qemu-system-aarch64),qemu-system-aarch64,.build/utm-qemu)
ACCEL ?= tcg
ARM_SUFFIX = $(if $(filter hvf,$(ACCEL)),-hvf)
ARM_APP := EFI/BOOT/BOOTAA64.EFI
ARM_TARGET := -target aarch64-pc-windows-msvc
ARM_XFCE := $(OUT)/XfcePackagesARM64$(ARM_SUFFIX)
ARM_SYSTEM := $(OUT)/SystemARM64$(ARM_SUFFIX)
ARM_XPKG := .build/xfce/aarch64/$(PACKAGE_VOLUME)
ARM_SITE := .build/site.img
ARM_VOLUMES := $(ARM_XPKG) $(ARM_SITE)

.PHONY: packages-arm64-image system-arm64-image smoke-packages-arm64 smoke-system-arm64
packages-arm64-image: $(ARM_XFCE).img
system-arm64-image: $(ARM_SYSTEM).img

$(ARM_XPKG): $(DESKTOP_INPUTS)
	$(MAKE) .build/rescue
	python3 Tools/desktop/stage.py arm64 --xfce --packages --image $(SESSION) $(STAGE_FLAGS)

.build/xfce-packages$(ARM_SUFFIX).elf .build/system$(ARM_SUFFIX).elf $(ARM_SITE) .build/utm-qemu: refresh
	$(MAKE) $@

$(ARM_XFCE).bin: .build/xfce-packages$(ARM_SUFFIX).elf
$(ARM_SYSTEM).bin: .build/system$(ARM_SUFFIX).elf
$(ARM_XFCE).bin $(ARM_SYSTEM).bin: | $(OUT)
	$(OBJCOPY) -O binary $< $@

$(ARM_XFCE).obj $(ARM_SYSTEM).obj: $(OUT)/%.obj: Arch/uefi/arm64.S $(OUT)/%.bin Arch/uefi/Makefile
	$(CLANG) $(ARM_TARGET) -DPAYLOAD='"$(OUT)/$*.bin"' -c $< -o $@

$(ARM_XFCE).loader.obj: ARM_PROFILE = -DXFCE_PACKAGES
$(ARM_XFCE).loader.obj: $(ARM_XPKG)
$(ARM_SYSTEM).loader.obj: $(ARM_SITE)
$(ARM_XFCE).loader.obj $(ARM_SYSTEM).loader.obj: Arch/uefi/arm64.c Arch/uefi/efi.h Arch/uefi/Makefile | $(OUT)
	$(CLANG) $(ARM_TARGET) -DFULL_BASE $(ARM_PROFILE) -DBASE_BYTES=$$(($$(wc -c < $(filter $(ARM_VOLUMES),$^)))) \
	    -O2 -ffreestanding -fno-stack-protector -Wall -Wextra -Werror -c Arch/uefi/arm64.c -o $@

# Load the EFI app itself in the final GiB, outside the reserved kernel RAM.
$(ARM_XFCE)/$(ARM_APP): PREFERRED = 0x1e0000000
$(ARM_SYSTEM)/$(ARM_APP): PREFERRED = 0xe0000000
$(ARM_XFCE)/$(ARM_APP) $(ARM_SYSTEM)/$(ARM_APP): $(OUT)/%/$(ARM_APP): $(OUT)/%.loader.obj $(OUT)/%.obj
	mkdir -p $(dir $@)
	$(LLD_LINK) /machine:arm64 /nodefaultlib /subsystem:efi_application /base:$(PREFERRED) \
	    /entry:efi_main /dynamicbase /timestamp:0 /out:$@ $^

$(ARM_XFCE).img: $(ARM_XPKG)
$(ARM_SYSTEM).img: $(ARM_SITE)
$(ARM_XFCE).img $(ARM_SYSTEM).img: $(OUT)/%.img: $(OUT)/%/$(ARM_APP) Arch/uefi/pack.py
	python3 Arch/uefi/pack.py --arch arm64 $(OUT)/$*/$(ARM_APP) $@ $(filter $(ARM_VOLUMES),$^)

smoke-packages-arm64: $(ARM_XFCE).img
smoke-system-arm64: $(ARM_SYSTEM).img
smoke-system-arm64: TEST_PROFILE = --system
smoke-packages-arm64 smoke-system-arm64: $(filter .build/utm-qemu,$(QEMU_ARM))
	python3 -Bu Arch/uefi/smoke-packages.py $(SMOKE_FLAGS) --arm64 --accel "$(ACCEL)" --qemu "$(QEMU_ARM)" \
	    --image "$(filter %.img,$^)" --code "$(ARM_CODE)" $(TEST_PROFILE)

# A self-starting desktop installed from optical media onto one blank disk.
.PHONY: iso iso-arm64 smoke-iso smoke-iso-arm64
ifneq ($(AUTOSTART),1)
iso iso-arm64 smoke-iso smoke-iso-arm64:
	$(MAKE) -f Arch/uefi/Makefile $@ AUTOSTART=1
else
ARM_ISO := $(OUT)/SwiftBSD-arm64$(ARM_SUFFIX)
X64_ISO := $(OUT)/SwiftBSD-amd64
iso: $(X64_ISO).iso
iso-arm64: $(ARM_ISO).iso
$(ARM_ISO).iso: ISO_ARCH = arm64
$(X64_ISO).iso: ISO_ARCH = x86_64
$(ARM_ISO).iso: ISO_TARGET = $(ARM_TARGET)
$(X64_ISO).iso: ISO_TARGET = $(TARGET) -mno-red-zone
$(ARM_ISO).iso: $(ARM_XFCE).img
$(X64_ISO).iso: $(OUT)/XfcePackages.img
$(ARM_ISO).iso $(X64_ISO).iso: Arch/uefi/iso.py Arch/uefi/manifest.py Arch/uefi/install.c Arch/uefi/efi.h Arch/uefi/Makefile Tools/data-disk.py
	python3 -B Arch/uefi/manifest.py $(filter %.img,$^) $(@:.iso=.h)
	$(CLANG) $(ISO_TARGET) -O2 -ffreestanding -fno-stack-protector -Wall -Wextra -Werror \
	    -include $(@:.iso=.h) -c Arch/uefi/install.c -o $(@:.iso=.obj)
	$(LLD_LINK) /nodefaultlib /subsystem:efi_application /entry:efi_main /dynamicbase \
	    /timestamp:0 /out:$(@:.iso=.efi) $(@:.iso=.obj)
	python3 -B Arch/uefi/iso.py --arch $(ISO_ARCH) $(@:.iso=.efi) $(filter %.img,$^) $@
smoke-iso: $(X64_ISO).iso $(filter $(OUT)/utm-qemu,$(QEMU_X86))
	python3 -Bu Arch/uefi/smoke-packages.py $(SMOKE_FLAGS) --iso --qemu "$(QEMU_X86)" --image "$<" \
	    --code "$(OVMF_CODE)" --variables "$(OVMF_VARS)" --format "$(OVMF_VARS_FORMAT)"
smoke-iso-arm64: $(ARM_ISO).iso $(filter .build/utm-qemu,$(QEMU_ARM))
	python3 -Bu Arch/uefi/smoke-packages.py $(SMOKE_FLAGS) --iso --arm64 --accel "$(ACCEL)" --qemu "$(QEMU_ARM)" \
	    --image "$(filter %.iso,$^)" --code "$(ARM_CODE)"
endif

.PHONY: check-intel-console
check-intel-console: $(OUT)/SwiftBSD.img $(OUT)/Multi.img $(filter $(OUT)/utm-qemu,$(QEMU_X86))
	python3 -B Tests/IntelConsole.py --qemu "$(QEMU_X86)" --code "$(OVMF_CODE)" --variables "$(OVMF_VARS)" --format "$(OVMF_VARS_FORMAT)" $(OUT)/SwiftBSD.img
	python3 -B Tests/IntelConsole.py --qemu "$(QEMU_X86)" --code "$(OVMF_CODE)" --variables "$(OVMF_VARS)" --format "$(OVMF_VARS_FORMAT)" --login $(OUT)/Multi.img

# FreeBSD boot1.efi starts this app from /boot/loader.efi on UFS2 or ZFS.
LOGIN := $(if $(filter 1,$(NATIVE_LOGIN)),Login)
X_PROFILE := Native$(LOGIN)$(if $(filter 1,$(INTEL_DRIVERS)),Intel)
X_NATIVE := $(OUT)/$(X_PROFILE)
ARM_NATIVE := $(OUT)/Native$(LOGIN)ARM64$(ARM_SUFFIX)
.PHONY: native-efi native-arm64-efi
native-efi: $(X_NATIVE)/$(APP)
native-arm64-efi: $(ARM_NATIVE)/$(ARM_APP)
.build/x86_64/$(X_PROFILE).elf: refresh
	$(MAKE) -f Arch/x86_64/Makefile $@
.build/native$(if $(LOGIN),-login)$(ARM_SUFFIX).elf: refresh
	$(MAKE) $@
$(X_NATIVE).bin: .build/x86_64/$(X_PROFILE).elf
$(ARM_NATIVE).bin: .build/native$(if $(LOGIN),-login)$(ARM_SUFFIX).elf
$(X_NATIVE).bin $(ARM_NATIVE).bin: | $(OUT)
	$(OBJCOPY) -O binary $< $@
$(ARM_NATIVE).obj: Arch/uefi/arm64.S $(ARM_NATIVE).bin Arch/uefi/Makefile
	$(CLANG) $(ARM_TARGET) -DPAYLOAD='"$(ARM_NATIVE).bin"' -c $< -o $@

$(X_NATIVE).loader.obj: MANIFEST = -DNATIVE_WORLD=0x$$($(SWIFTBIN)llvm-nm $(filter %.elf,$^) | awk '$$3=="world_begin"{print $$1}')
$(X_NATIVE).loader.obj: Arch/uefi/loader.c .build/x86_64/$(X_PROFILE).elf
$(ARM_NATIVE).loader.obj: Arch/uefi/arm64.c .build/native$(if $(LOGIN),-login)$(ARM_SUFFIX).elf
$(X_NATIVE).loader.obj $(X_NATIVE).stack.obj: ARCH_FLAGS = $(TARGET) -mno-red-zone
$(ARM_NATIVE).loader.obj $(ARM_NATIVE).stack.obj: ARCH_FLAGS = $(ARM_TARGET) -DBASE_BYTES=0
$(X_NATIVE).loader.obj $(ARM_NATIVE).loader.obj: Arch/uefi/native.h Arch/uefi/efi.h Arch/uefi/Makefile | $(OUT)
	$(CLANG) $(ARCH_FLAGS) -DNATIVE_ROOT $(if $(LOGIN),-DFULL_BASE $(MANIFEST)) -DNATIVE_ENTRY=0x$$($(SWIFTBIN)llvm-nm $(filter %.elf,$^) | awk '$$3=="swiftbsd_boot_files"{print $$1}') \
	    -O2 -ffreestanding -fno-stack-protector -Wall -Wextra -Werror -c $(filter %.c,$^) -o $@
$(X_NATIVE).stack.obj $(ARM_NATIVE).stack.obj: Arch/uefi/native.S Arch/uefi/Makefile | $(OUT)
	$(CLANG) $(ARCH_FLAGS) -c $< -o $@
# Keep the EFI image below the kernel. The linker's default 5 GiB
# address would split the login frame pool at [4 GiB, 6 GiB).
$(X_NATIVE)/$(APP): NATIVE_MACHINE = /machine:x64 /base:0x08000000
$(ARM_NATIVE)/$(ARM_APP): NATIVE_MACHINE = /machine:arm64 /base:0xe0000000
$(X_NATIVE)/$(APP): $(X_NATIVE).obj $(X_NATIVE).loader.obj $(X_NATIVE).stack.obj
$(ARM_NATIVE)/$(ARM_APP): $(ARM_NATIVE).obj $(ARM_NATIVE).loader.obj $(ARM_NATIVE).stack.obj
$(X_NATIVE)/$(APP) $(ARM_NATIVE)/$(ARM_APP):
	mkdir -p $(dir $@)
	$(LLD_LINK) $(NATIVE_MACHINE) /nodefaultlib /subsystem:efi_application \
	    /entry:efi_main /dynamicbase /timestamp:0 /out:$@ $^
