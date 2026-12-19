# make -f Arch/uefi/desktop.mk desktop-amd64
# make -f Arch/uefi/desktop.mk desktop-arm64 ACCEL=hvf
# Keep the disk-loaded Xfce manifest separate from the text login image.
.PHONY: desktop-amd64 desktop-arm64
desktop-amd64 desktop-arm64:
	$(MAKE) -f Arch/uefi/desktop.mk DESKTOP_CPU=$(patsubst desktop-%,%,$@) desktop-efi

ifneq ($(DESKTOP_CPU),)
ifeq ($(DESKTOP_CPU),amd64)
include Arch/x86_64/Makefile
DESKTOP_DIR := .build/natdesk/amd64
DESKTOP_PLATFORM := $(filter-out $(OUT)/base-guest.o,$(DEVICE_OBJS)) $(OUT)/display.o
DESKTOP_VOLUME := .build/xfce/amd64/xfce-boot.img
# Keep -O and let --gc-sections discard unused Swift functions. The
# firmware and kernel reserve one 2 MiB executable block on amd64.
DESKTOP_FLAGS := -DUEFI_PACKAGES -Xfrontend -function-sections
GUEST_ARCH := x86_64-none-none-elf
DESKTOP_GUEST := Arch/x86_64/guest.S
DESKTOP_LINK := Arch/x86_64/kernel.ld
EFI_FLAGS := -target x86_64-pc-windows-msvc -mno-red-zone -DSERIAL_ONLY
EFI_LINK := /machine:x64 /base:0x08000000
EFI_ENTRY := Arch/uefi/entry.S
EFI_LOADER := Arch/uefi/loader.c
EFI_APP := BOOTX64.EFI
else ifeq ($(DESKTOP_CPU),arm64)
include Makefile
ARM_TIME := $(if $(filter hvf,$(ACCEL)),-hvf)
DESKTOP_DIR := .build/natdesk/arm64$(ARM_TIME)
DESKTOP_PLATFORM := .build/time$(ARM_TIME).o $(filter-out .build/base-guest.o .build/time.o,$(ARM_OBJS)) .build/display.o
DESKTOP_VOLUME := .build/xfce/aarch64/xfce-boot.img
GUEST_ARCH := aarch64-none-none-elf
DESKTOP_GUEST := Arch/guest.S
DESKTOP_LINK := Arch/kernel.ld
EFI_FLAGS := -target aarch64-pc-windows-msvc
EFI_LINK := /machine:arm64 /base:0x1e0000000
EFI_ENTRY := Arch/uefi/arm64.S
EFI_LOADER := Arch/uefi/arm64.c
EFI_APP := BOOTAA64.EFI
else
$(error DESKTOP_CPU must be amd64 or arm64)
endif

.DELETE_ON_ERROR:
.PHONY: desktop-efi desktop-inputs
OBJCOPY ?= $(SWIFTBIN)llvm-objcopy
LLD_LINK ?= $(SWIFTBIN)lld-link
desktop-efi: $(DESKTOP_DIR)/$(EFI_APP)

$(DESKTOP_DIR):
	mkdir -p $@

# Use exactly the authenticated applications and guest-side session script
# selected by the standalone Xfce build. This volume is a host build input.
$(DESKTOP_VOLUME): desktop-inputs
	$(MAKE) -f Arch/uefi/Makefile AUTOSTART=1 $@

$(DESKTOP_DIR)/kernel.o: $(KERNEL) Arch/platform.h Arch/display.h Arch/uefi/desktop.mk Tools/devices.mk | $(DESKTOP_DIR)
	$(SWIFTC) $(SWIFTFLAGS) $(XFCE_SYSTEM_FLAGS) -DPACKAGES $(DESKTOP_FLAGS) \
	    -DNATIVE_ROOT -DNATIVE_DISK -DNATIVE_ZFS $(EXTRA_FLAGS) -emit-object $(KERNEL) -o $@

$(DESKTOP_DIR)/manifest.bin: $(DESKTOP_VOLUME) Arch/uefi/native-login.py Tools/pack-base.py | $(DESKTOP_DIR)
	python3 -B Arch/uefi/native-login.py --desktop $< $@

$(DESKTOP_DIR)/guest.o: $(DESKTOP_GUEST) $(DESKTOP_DIR)/manifest.bin Arch/uefi/desktop.mk
	$(CLANG) -target $(GUEST_ARCH) -DNATIVE_ROOT -DFULL_BASE -DDESKTOP_MANIFEST='"$(DESKTOP_DIR)/manifest.bin"' -c $< -o $@

$(DESKTOP_DIR)/kernel.elf: $(DESKTOP_DIR)/kernel.o $(DESKTOP_DIR)/guest.o $(DESKTOP_PLATFORM) $(DESKTOP_LINK)
	$(LD_LLD) -T $(DESKTOP_LINK) -u swiftbsd_boot_files --gc-sections -o $@ $(filter %.o,$^)

$(DESKTOP_DIR)/kernel.bin: $(DESKTOP_DIR)/kernel.elf
	$(OBJCOPY) -O binary $< $@

$(DESKTOP_DIR)/entry.obj: $(EFI_ENTRY) $(DESKTOP_DIR)/kernel.bin Arch/x86_64/preflight.inc Arch/uefi/desktop.mk
	$(CLANG) $(EFI_FLAGS) -DPAYLOAD='"$(DESKTOP_DIR)/kernel.bin"' -c $< -o $@

$(DESKTOP_DIR)/loader.obj: $(EFI_LOADER) $(DESKTOP_DIR)/kernel.elf Arch/uefi/efi.h Arch/uefi/native.h Arch/uefi/desktop.mk
	$(CLANG) $(EFI_FLAGS) -DFULL_BASE -DNATIVE_ROOT -DXFCE_PACKAGES \
	    -DNATIVE_ENTRY=0x$$($(SWIFTBIN)llvm-nm $(filter %.elf,$^) | awk '$$3=="swiftbsd_boot_files"{print $$1}') \
	    -O2 -ffreestanding -fno-stack-protector -Wall -Wextra -Werror -c $< -o $@

$(DESKTOP_DIR)/stack.obj: Arch/uefi/native.S Arch/uefi/desktop.mk | $(DESKTOP_DIR)
	$(CLANG) $(EFI_FLAGS) -c $< -o $@

$(DESKTOP_DIR)/$(EFI_APP): $(DESKTOP_DIR)/entry.obj $(DESKTOP_DIR)/loader.obj $(DESKTOP_DIR)/stack.obj
	$(LLD_LINK) $(EFI_LINK) /nodefaultlib /subsystem:efi_application \
	    /entry:efi_main /dynamicbase /timestamp:0 /out:$@ $^
endif
