# Explicit checks only. These objects are never added to the default kernel.
# Run from the repo root as an include or with make -f Tools/drivers/drivers.mk.
SWIFTBIN ?= $(if $(wildcard .tools/swift/usr/bin/clang),.tools/swift/usr/bin/,)
CLANG ?= $(SWIFTBIN)clang
LLD_LINK ?= $(SWIFTBIN)lld-link
DRIVER_DIR := .build/drivers
DRIVER_HOST_OBJ := $(DRIVER_DIR)/host.o
DRIVER_AMD64_OBJ := $(DRIVER_DIR)/amd64.o
DRIVER_ARM64_OBJ := $(DRIVER_DIR)/arm64.o
DRIVER_FLAGS := -std=gnu11 -ffreestanding -fno-stack-protector -Os -Wall -Wextra -Werror \
                -IDrivers -IDrivers/include -I$(DRIVER_DIR)/include
DRIVER_SOURCES := Drivers/compat.c Drivers/iwl_firmware.inc Drivers/SwiftBSDDrivers.h Drivers/include/linux/types.h
DRIVER_IMPORT := python3 -B Tools/drivers/sources.py --output $(DRIVER_DIR)/include
DRIVER_X64_EFI := $(DRIVER_DIR)/x64/EFI/BOOT/BOOTX64.EFI
DRIVER_AA64_EFI := $(DRIVER_DIR)/aa64/EFI/BOOT/BOOTAA64.EFI

.PHONY: check-drivers check-drivers-c check-drivers-qemu fetch-driver-sources driver-sources
check-drivers: check-drivers-c check-drivers-qemu

fetch-driver-sources:
	$(DRIVER_IMPORT) --fetch

# Reverify the input hashes even when switching between source checkouts.
driver-sources:
	$(DRIVER_IMPORT) $(if $(FREEBSD_SRC),--freebsd "$(FREEBSD_SRC)") $(if $(DRM_KMOD),--drm "$(DRM_KMOD)")

$(DRIVER_HOST_OBJ): $(DRIVER_SOURCES) driver-sources
	$(CLANG) $(DRIVER_FLAGS) -nostdinc -c $< -o $@

$(DRIVER_AMD64_OBJ): $(DRIVER_SOURCES) driver-sources
	$(CLANG) -target x86_64-none-none-elf -mno-red-zone -mgeneral-regs-only $(DRIVER_FLAGS) -nostdinc -c $< -o $@

$(DRIVER_ARM64_OBJ): $(DRIVER_SOURCES) driver-sources
	$(CLANG) -target aarch64-none-none-elf -mstrict-align -mgeneral-regs-only $(DRIVER_FLAGS) -nostdinc -c $< -o $@

check-drivers-c: $(DRIVER_HOST_OBJ) $(DRIVER_AMD64_OBJ) $(DRIVER_ARM64_OBJ)
	$(CC) -std=gnu11 -Wall -Wextra -Werror -IDrivers -I$(DRIVER_DIR)/include $(DRIVER_TEST_FLAGS) Tests/driver_contract.c $(DRIVER_HOST_OBJ) -o $(DRIVER_DIR)/test
	$(DRIVER_DIR)/test

$(DRIVER_X64_EFI): DRIVER_TARGET := x86_64-pc-windows-msvc -mno-red-zone
$(DRIVER_AA64_EFI): DRIVER_TARGET := aarch64-pc-windows-msvc -mstrict-align
$(DRIVER_X64_EFI) $(DRIVER_AA64_EFI): $(DRIVER_SOURCES) Tests/driver_contract.c Arch/uefi/efi.h driver-sources
	mkdir -p $(@D)
	$(CLANG) -target $(DRIVER_TARGET) $(DRIVER_FLAGS) -nostdinc -c Drivers/compat.c -o $@.obj
	$(CLANG) -target $(DRIVER_TARGET) $(DRIVER_FLAGS) $(DRIVER_TEST_FLAGS) -DDRIVER_EFI -IArch/uefi -c Tests/driver_contract.c -o $@.test.obj
	$(LLD_LINK) /nodefaultlib /subsystem:efi_application /entry:efi_main /dynamicbase /timestamp:0 /out:$@ $@.obj $@.test.obj

check-drivers-qemu: $(DRIVER_X64_EFI) $(DRIVER_AA64_EFI)
	python3 -B Tests/driver_qemu.py $(DRIVER_X64_EFI) $(DRIVER_AA64_EFI)

# Keep locally generated test binaries containing Intel data in their own
# directory. Regular builds and driver checks never need a firmware blob.
.PHONY: fetch-driver-firmware check-driver-firmware
fetch-driver-firmware:
	python3 -B Tests/driver_firmware.py $(DRIVER_DIR) --fetch

check-driver-firmware:
	python3 -B Tests/driver_firmware.py $(DRIVER_DIR)
	$(MAKE) -f Tools/drivers/drivers.mk DRIVER_DIR=$(DRIVER_DIR)/ax200 DRIVER_TEST_FLAGS=-DDRIVER_TEST_AX200 check-drivers
