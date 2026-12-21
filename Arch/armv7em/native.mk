M_NATIVE_BUILD ?= .build/swiftbsd-m-native
.PHONY: swiftbsd-m-native check-swiftbsd-m-native swiftbsd-m-native-qemu swiftbsd-m-native-web
swiftbsd-m-native:
	$(MAKE) M_BUILD=$(M_NATIVE_BUILD) M_NATIVE=1 swiftbsd-m
check-swiftbsd-m-native:
	$(MAKE) M_BUILD=$(M_NATIVE_BUILD) M_NATIVE=1 check-swiftbsd-m
swiftbsd-m-native-qemu:
	$(MAKE) M_BUILD=$(M_NATIVE_BUILD) M_NATIVE=1 swiftbsd-m-qemu
swiftbsd-m-native-web:
	$(MAKE) M_BUILD=$(M_NATIVE_BUILD) M_NATIVE=1 swiftbsd-m-web

ifeq ($(M_NATIVE),1)
ifeq ($(M_BSD211),1)
$(error Select only one userland, native or 2.11BSD)
endif
M_COMMON += native_parse.c native.c
M_SWIFT += -DWITH_NATIVE -Xcc -DWITH_NATIVE
M_CLANG += -DWITH_NATIVE
N_DIR := $(M_USER_DIR)/bsd
N_OUT := $(M_BUILD)/bsd
N_RULES := $(M_DIR)/native.mk $(M_USER_RULES) $(M_USER_HEADERS) $(N_DIR)/commands.def $(N_DIR)/bsd.h
N_OBJS := $(patsubst $(N_DIR)/%.c,$(N_OUT)/%.o,$(wildcard $(N_DIR)/*.c))
N_ELF := $(N_OUT)/rescue.elf
M_ROM := $(N_OUT)/rescue-image.o
swiftbsd-m: $(M_BUILD)/rescue.NOTICES
$(M_BUILD)/rescue.NOTICES: $(N_DIR)/NOTICES | $(M_BUILD)
	cp $< $@
$(N_OUT):
	mkdir -p $@
$(N_OUT)/%.o: $(N_DIR)/%.c $(N_RULES) | $(N_OUT)
	$(CLANG) $(M_CLANG) -I$(M_DIR) -std=c11 -frwpi -c $< -o $@
$(N_ELF): $(N_OBJS) $(M_USER_BUILD)/runtime.o $(N_DIR)/native.ld
	$(LD_LLD) -T $(N_DIR)/native.ld -z max-page-size=256 \
	    --gc-sections --strip-all -o $@ $(N_OBJS) $(M_USER_BUILD)/runtime.o
$(M_ROM): $(N_ELF) Tools/native_m.py $(M_DIR)/native.mk
	python3 -B Tools/native_m.py $(N_ELF) > $@.S
	$(CLANG) $(M_TARGET) -mcpu=cortex-m4 -mthumb -mfloat-abi=soft -c $@.S -o $@
.PHONY: check-m-native-tools
check-m-native-tools: $(M_BUILD)/mps2.elf $(M_BUILD)/test-native_parse
	$(M_BUILD)/test-native_parse
	python3 -B Tests/native_m.py --image $(N_ELF) --qemu $(QEMU_M) $(M_QFLAGS) -monitor none -serial stdio -kernel $<
check-swiftbsd-m: check-m-native-tools
endif
