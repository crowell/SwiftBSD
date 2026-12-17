# Device-enabled builds. The interactive profiles share a single data disk.
# A separate, disposable disk is used by the storage tests.
DATA_DISK ?= .local/data.raw
DISK_FLAGS = -drive if=none,id=storage,format=raw,file=$(DATA_DISK)
BLOCK_ID = drive=storage,serial=SwiftBSD-data
PACKAGE_INPUTS = Tools/packages.py Tools/desktop/quarterly.py Tools/desktop/repository.py Tools/pack-base.py Tests/pkgmap.c Config/rc.conf Config/fstab Config/resolv.conf
DEVICE_FLAGS = -DSINGLE_USER -DFULL_BASE -DVIRTIO
STORAGE_FLAGS = $(DEVICE_FLAGS) -DSTORAGE
.PHONY: data-disk
data-disk:
	python3 Tools/data-disk.py "$(DATA_DISK)"

# No port forwarding. The optional VNC listener is loopback-only.
NET = -netdev user,id=net0
NET_FLAGS = $(DEVICE_FLAGS) -DNETWORK -DINTERFACES
X11_FLAGS = $(NET_FLAGS) -DGRAPHICS -DFRAMEBUFFER -DLOCAL_SOCKETS
XFCE_SYSTEM_FLAGS = $(X11_FLAGS) -DXFCE -DSTORAGE -DMULTIUSER
SYSTEM_FLAGS = $(NET_FLAGS) -DSTORAGE -DMULTIUSER
VNC ?= 1
SCREEN = -device ramfb -vnc 127.0.0.1:$(VNC)
