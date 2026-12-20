# Real ARM SVC calls with simulated S140 responses, no SoftDevice binary.
.PHONY: check-s140
check-s140: $(M_BUILD)/test-s140.elf
	python3 -c 'import subprocess,sys; subprocess.run(sys.argv[1:], check=True, timeout=10)' \
	    $(QEMU_M) $(M_QFLAGS) -serial none -monitor none -semihosting -kernel $<

$(M_BUILD)/test-s140.elf: Tests/s140.c Tests/s140.ld Tests/s140.mk $(M_DIR)/s140.c \
    $(M_DIR)/s140.h $(M_DIR)/platform.h $(M_DIR)/Makefile | $(M_BUILD)
	$(CLANG) $(M_CLANG) -DS140_POWER_BASE=0x20001000u -c $(M_DIR)/s140.c -o $@.driver.o
	$(CLANG) $(M_CLANG) -I$(M_DIR) -c Tests/s140.c -o $@.test.o
	$(LD_LLD) -T Tests/s140.ld --gc-sections -o $@ $@.driver.o $@.test.o
