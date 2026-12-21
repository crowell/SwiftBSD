# Explicit opt-in. Never download third-party executables in normal builds.
M_211_BUILD ?= .build/swiftbsd-m-211
.PHONY: swiftbsd-m-211 check-swiftbsd-m-211 swiftbsd-m-211-qemu swiftbsd-m-211-web
swiftbsd-m-211:
	$(MAKE) M_BUILD=$(M_211_BUILD) M_BSD211=1 swiftbsd-m
check-swiftbsd-m-211:
	$(MAKE) M_BUILD=$(M_211_BUILD) M_BSD211=1 check-swiftbsd-m
swiftbsd-m-211-qemu:
	$(MAKE) M_BUILD=$(M_211_BUILD) M_BSD211=1 swiftbsd-m-qemu
swiftbsd-m-211-web:
	$(MAKE) M_BUILD=$(M_211_BUILD) M_BSD211=1 swiftbsd-m-web

ifeq ($(M_BSD211),1)
M_COMMON += guest_mem.c guest_io.c guest_signal.c guest.c
M_SOURCES += $(M_DIR)/PDP11.swift
M_SWIFT += -DWITH_211BSD
M_CLANG += -DWITH_211BSD
M_ROM := $(M_BUILD)/rom211.o
M_211_CACHE ?= $(M_BUILD)/bsd211

$(M_BUILD)/rom211.c: Tools/bsd211.py $(M_DIR)/bsd211.mk | $(M_BUILD)
	python3 -B $< --dir $(M_211_CACHE) --output $@ $(if $(filter 1,$(M_211_OFFLINE)),--offline)
$(M_ROM): $(M_BUILD)/rom211.c $(M_DIR)/pdp.h
	$(CLANG) $(M_CLANG) -I$(M_DIR) -c $< -o $@

$(M_BUILD)/pdp-host.o: $(M_DIR)/PDP11.swift $(M_DIR)/pdp.h $(M_DIR)/bsd211.mk | $(M_BUILD)
	$(SWIFTC) $(SAFE) -enable-experimental-feature Embedded -wmo -Osize -no-allocations \
	    -module-name PDPTest -import-objc-header $(M_DIR)/pdp.h \
	    -module-cache-path $(M_BUILD)/pdpcache -emit-object $< -o $@
$(M_BUILD)/test-pdp-cpu: Tests/pdp_cpu.c $(M_BUILD)/pdp-host.o
	$(CC) -std=c11 -Wall -Wextra -Werror -I$(M_DIR) $^ -o $@
.PHONY: check-pdp
check-pdp: $(M_BUILD)/mps2.elf $(M_BUILD)/test-pdp-cpu
	$(M_BUILD)/test-pdp-cpu
	python3 -B Tests/bsd211_m.py --qemu $(QEMU_M) $(M_QFLAGS) -monitor none -serial stdio -kernel $<
check-swiftbsd-m: check-pdp

$(M_BUILD)/test-guest-io: Tests/guest_io.c $(M_DIR)/guest_io.c $(M_DIR)/vfs.c $(wildcard $(M_DIR)/*.h) | $(M_BUILD)
	$(CC) -std=c11 -Wall -Wextra -Werror -I$(M_DIR) $(filter %.c,$^) -o $@
.PHONY: check-guest-io
check-guest-io: $(M_BUILD)/test-guest-io
	$<
check-swiftbsd-m: check-guest-io
endif
