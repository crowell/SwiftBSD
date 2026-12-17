# Device-enabled builds. The interactive profiles share a single data disk.
# A separate, disposable disk is used by the storage tests.
DATA_DISK ?= .local/data.raw
DISK_FLAGS = -drive if=none,id=storage,format=raw,file=$(DATA_DISK)
BLOCK_ID = drive=storage,serial=SwiftBSD-data
DEVICE_FLAGS = -DSINGLE_USER -DFULL_BASE -DVIRTIO
STORAGE_FLAGS = $(DEVICE_FLAGS) -DSTORAGE
.PHONY: data-disk
data-disk:
	python3 Tools/data-disk.py "$(DATA_DISK)"
