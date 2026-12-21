# Freestanding programs link independently of both firmware images.
M_USER_DIR := Userland/SwiftBSD-M
M_USER_BUILD := $(M_BUILD)/user
M_USER ?= $(M_USER_DIR)/hello.swift
M_USER_APPS := hello ticker probe fault httpd
M_USER_ELFS := $(addsuffix .elf,$(addprefix $(M_USER_BUILD)/,$(M_USER_APPS)))
M_USER_HEADERS := $(M_USER_DIR)/user.h $(M_DIR)/mabi.h
M_USER_RULES := $(M_DIR)/user.mk $(M_DIR)/Makefile Makefile

.PHONY: swiftbsd-m-userspace swiftbsd-m-user FORCE_SWIFTBSD_M_USER
swiftbsd-m-userspace: $(M_USER_ELFS)
swiftbsd-m-user: $(M_USER_BUILD)/app.elf

$(M_USER_BUILD):
	mkdir -p $@

$(M_USER_BUILD)/runtime.o: $(M_USER_DIR)/runtime.c $(M_USER_HEADERS) $(M_USER_RULES) | $(M_USER_BUILD)
	$(CLANG) $(M_CLANG) -I$(M_DIR) -c $< -o $@

$(M_USER_ELFS): $(M_USER_BUILD)/%.elf: $(M_USER_DIR)/%.swift
# M_USER can change between invocations even if the source timestamp is older.
$(M_USER_BUILD)/app.elf: $(M_USER) FORCE_SWIFTBSD_M_USER

$(M_USER_ELFS) $(M_USER_BUILD)/app.elf: $(M_USER_DIR)/OS.swift $(M_USER_BUILD)/runtime.o \
    $(M_USER_DIR)/user.ld $(M_USER_HEADERS) $(M_USER_RULES) | $(M_USER_BUILD)
	$(SWIFTC) $(SAFE) $(M_TARGET) -target-cpu cortex-m4 -enable-experimental-feature Embedded \
	    -wmo -Osize -no-allocations -Xfrontend -function-sections -module-name SwiftBSDUser \
	    -import-objc-header $(M_USER_DIR)/user.h -Xcc -I$(M_DIR) \
	    -module-cache-path $(M_USER_BUILD)/cache -emit-object $(filter %.swift,$^) -o $@.o
	$(LD_LLD) -T $(M_USER_DIR)/user.ld -z max-page-size=256 --gc-sections --strip-all \
	    -o $@ $(M_USER_BUILD)/runtime.o $@.o

# Embed the exact HTML bytes as a read-only StaticString inside the user ELF.
$(M_USER_BUILD)/httpd.elf: $(M_USER_BUILD)/Dashboard.swift
$(M_USER_BUILD)/Dashboard.swift: $(M_USER_DIR)/dashboard.html $(M_DIR)/user.mk | $(M_USER_BUILD)
	python3 -c 'import sys,json; print("let dashboard: StaticString = " + json.dumps(sys.stdin.read(), ensure_ascii=False))' < $< > $@

# Keep the bundled executable in firmware flash, outside the RAM filesystem.
$(M_BUILD)/httpd.o: $(M_USER_BUILD)/httpd.elf $(M_DIR)/user.mk
	printf '%s\n' '.section .rodata.httpd,"a"' '.global httpd_begin,httpd_end' \
	    'httpd_begin: .incbin "$<"' 'httpd_end:' | $(CLANG) $(M_TARGET) -mcpu=cortex-m4 -mthumb -mfloat-abi=soft -x assembler -c -o $@ -
