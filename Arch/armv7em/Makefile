# Included by the top-level Makefile. No FreeBSD base image or SDK required.
QEMU_M ?= qemu-system-arm
OBJCOPY_M ?= $(SWIFTBIN)llvm-objcopy
M_DIR := Arch/armv7em
M_BUILD := .build/swiftbsd-m
M_SOURCES := $(M_DIR)/Shell.swift $(M_DIR)/Tasks.swift Kernel/ReadyQueues.swift Kernel/Console.swift
M_TARGET := -target armv7em-none-none-eabi
M_SWIFT = $(SAFE) $(M_TARGET) -target-cpu cortex-m4 -DSWIFTBSD_M -enable-experimental-feature Embedded \
    -wmo -Osize -no-allocations -Xfrontend -function-sections -module-name SwiftBSDM \
    -import-objc-header $(M_DIR)/platform.h -module-cache-path $(M_BUILD)/cache
M_CLANG := $(M_TARGET) -mcpu=cortex-m4 -mthumb -mfloat-abi=soft -Oz -ffreestanding \
    -ffunction-sections -fdata-sections -Wall -Wextra -Werror
M_QFLAGS := -machine mps2-an386 -cpu cortex-m4 -display none

.PHONY: swiftbsd-m swiftbsd-m-qemu swiftbsd-m-demo check-swiftbsd-m
swiftbsd-m: $(M_BUILD)/swiftbsd-m.uf2
swiftbsd-m-qemu: $(M_BUILD)/mps2.elf
	$(QEMU_M) $(M_QFLAGS) -serial mon:stdio -kernel $<
swiftbsd-m-demo: $(M_BUILD)/mps2.elf swiftbsd-m-userspace
	python3 -B Tests/user_m.py --dir $(M_USER_BUILD) --demo $(QEMU_M) $(M_QFLAGS) -monitor none -serial stdio -kernel $<
check-swiftbsd-m: $(M_BUILD)/mps2.elf $(addprefix $(M_BUILD)/test-,cdc flashfs peripherals ble elfload upload vfs net imu mic sensors) check-s140 swiftbsd-m-userspace
	M_NATIVE=$(M_NATIVE) M_BSD211=$(M_BSD211) python3 Tests/boot_m.py $(QEMU_M) $(M_QFLAGS) -monitor none -serial stdio -kernel $<
	$(M_BUILD)/test-imu
	$(M_BUILD)/test-mic
	$(M_BUILD)/test-sensors
	$(M_BUILD)/test-cdc
	$(M_BUILD)/test-flashfs
	$(M_BUILD)/test-peripherals
	$(M_BUILD)/test-ble
	$(M_BUILD)/test-elfload $(M_USER_ELFS)
	$(M_BUILD)/test-net
	$(M_BUILD)/test-vfs
	$(M_BUILD)/test-upload
	python3 -B Tests/user_m.py --dir $(M_USER_BUILD) --qemu $(QEMU_M) $(M_QFLAGS) -monitor none -serial stdio -kernel $<
	python3 -B Tests/web_m.py --qemu $(QEMU_M) $(M_QFLAGS) -monitor none -serial stdio -kernel $<
	python3 -B Tests/test_uf2.py
	$(MAKE) swiftbsd-m

include Tests/s140.mk
include $(M_DIR)/user.mk

$(M_BUILD)/test-ble: CPPFLAGS += -DXIAO
$(M_BUILD)/test-%: Tests/%.c $(M_DIR)/%.c $(wildcard $(M_DIR)/*.h) | $(M_BUILD)
	$(CC) $(CPPFLAGS) -std=c11 -Wall -Wextra -Werror -I$(M_DIR) $(filter %.c,$^) -o $@

$(M_BUILD):
	mkdir -p $@

M_COMMON := imu.c mic.c sensors.c net.c start.c tasks.c switch.S process.c elfload.c upload.c vfs.c devices.c flash.c flashfs.c peripherals.c ble.c
M_HW := xiao.c usb.c cdc.c s140.c
M_SIM := mps2.c lan9118.c
include $(M_DIR)/bsd211.mk
include $(M_DIR)/native.mk
M_HEADERS := $(wildcard $(M_DIR)/*.h)

$(M_BUILD)/mps2.elf: M_BASE = 0
$(M_BUILD)/mps2.elf: $(addprefix $(M_DIR)/,$(M_SIM))
$(M_BUILD)/xiao.elf: M_BASE = 0x27000
$(M_BUILD)/xiao.elf: M_BOARD = -DXIAO
$(M_BUILD)/xiao.elf: $(addprefix $(M_DIR)/,$(M_HW))
$(M_BUILD)/mps2.elf $(M_BUILD)/xiao.elf: $(M_BUILD)/%.elf: $(addprefix $(M_DIR)/,$(M_COMMON)) \
    $(M_HEADERS) $(M_DIR)/native.mk $(M_DIR)/bsd211.mk $(M_ROM) $(M_BUILD)/httpd.o $(M_DIR)/kernel.ld $(M_DIR)/Makefile $(M_SOURCES) Makefile | $(M_BUILD)
	mkdir -p $(M_BUILD)/$*
	$(SWIFTC) $(M_SWIFT) $(M_BOARD) -emit-object $(M_SOURCES) -o $(M_BUILD)/$*/swift.o
	@set -e; for src in $(filter %.c %.S,$^); do \
	    $(CLANG) $(M_CLANG) $(M_BOARD) -c $$src -o $(M_BUILD)/$*/$$(basename $$src).o; \
	done
	$(LD_LLD) --defsym=APP_BASE=$(M_BASE) -T $(M_DIR)/kernel.ld --gc-sections \
	    -o $@ $(M_ROM) $(M_BUILD)/httpd.o $(M_BUILD)/$*/swift.o $(addprefix $(M_BUILD)/$*/,$(addsuffix .o,$(notdir $(filter %.c %.S,$^))))

$(M_BUILD)/swiftbsd-m.bin: $(M_BUILD)/xiao.elf
	$(OBJCOPY_M) -O binary $< $@

$(M_BUILD)/swiftbsd-m.uf2: $(M_BUILD)/swiftbsd-m.bin Tools/uf2.py
	python3 Tools/uf2.py $< $@

.PHONY: swiftbsd-m-ble-test
swiftbsd-m-ble-test: $(M_BUILD)/xiao_ble
$(M_BUILD)/xiao_ble: Tests/xiao_ble.swift Tests/xiao_ble.plist | $(M_BUILD)
	/usr/bin/swiftc -module-cache-path $(M_BUILD)/mac-cache $< -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist \
	    -Xlinker Tests/xiao_ble.plist -o $@

.PHONY: swiftbsd-m-web
M_HTTP_PORT ?= 8080
swiftbsd-m-web: $(M_BUILD)/mps2.elf
	@echo "Type web start at the guest shell, then open http://127.0.0.1:$(M_HTTP_PORT)/"
	$(QEMU_M) $(M_QFLAGS) -serial mon:stdio -kernel $< \
	    -nic user,restrict=on,net=192.168.7.0/24,host=192.168.7.1,dns=192.168.7.3,hostfwd=tcp:127.0.0.1:$(M_HTTP_PORT)-192.168.7.2:80
