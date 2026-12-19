#ifndef SWIFTBSD_DRIVERS_H
#define SWIFTBSD_DRIVERS_H

/* No kernel or libc headers. All bus arguments are values. The context
 * token is passed back unchanged, so no pointer escapes from Swift. */
enum {
    SBD_DRIVER_NONE = 0,
    SBD_DRIVER_I915 = 1,
    SBD_DRIVER_IWLWIFI = 2
};

/* Match only the upstream PCI tables. This does not attach a device.
 * base_class is the high byte of the PCI class code (03 display, 02 network). */
unsigned sbd_driver_match(unsigned short vendor, unsigned short device,
                          unsigned short subvendor, unsigned short subdevice,
                          unsigned char base_class);

/* read32 returns a zero-extended register value or a negative errno.
 * write (width in bytes) and delay return 0 or a negative errno.
 * Callback errors stop further I/O for this call. */
typedef struct {
    unsigned long long context;
    unsigned bar_size;
    long long (*read32)(unsigned long long context, unsigned offset);
    int (*write)(unsigned long long context, unsigned offset, unsigned width, unsigned value);
    int (*delay)(unsigned long long context, unsigned microseconds);
} SBDDriverIO;

/* Return a zero-extended CSR_HW_REV or negative errno, including -EIO
 * for a disconnected device. No writes or delays are issued. */
long long sbd_iwl_hw_revision(SBDDriverIO io);
int sbd_iwl_poll(SBDDriverIO io, unsigned offset, unsigned bits,
                 unsigned mask, unsigned timeout_us);
int sbd_iwl_write(SBDDriverIO io, unsigned offset, unsigned width,
                  unsigned long long value);

/* An i915 AUX packet holds up to 20 wire bytes, MSB first in each word.
 * The callback sends the request and returns up to reply_limit bytes, or
 * sets error to a negative errno. It owns controller sequencing and power. */
typedef struct {
    unsigned word0, word1, word2, word3, word4;
    unsigned length;
    int error;
} SBDAuxPacket;
typedef struct {
    unsigned long long context;
    SBDAuxPacket (*transfer)(unsigned long long context, SBDAuxPacket request,
                             unsigned reply_limit);
} SBDAuxBus;
typedef struct {
    int error;
    unsigned clock_recovered;
    unsigned channel_equalized;
    /* Four independent training bytes, lane 0 in the low byte. */
    unsigned adjust;
} SBDLinkStatus;
SBDLinkStatus sbd_i915_link_status(SBDAuxBus bus, unsigned lanes);

/* Native DPCD receiver capabilities. The caller powers the sink and
 * serializes transfers. Return -EAGAIN for a deferred native reply. */
enum {
    SBD_DP_ENHANCED_FRAME = 1,
    SBD_DP_FAST_TRAINING = 2,
    SBD_DP_TPS3 = 4,
    SBD_DP_TPS4 = 8,
    SBD_DP_BRANCH = 16
};
typedef struct {
    int error;
    unsigned revision, max_lanes, max_8b10b_rate_khz, flags;
} SBDReceiverCaps;
SBDReceiverCaps sbd_i915_receiver_caps(SBDAuxBus bus);

/* Metadata-only inspection of an AX200 cc-a0 API 77 TLV image. Supply
 * immutable bytes for this call only. No pointers survive the call. */
typedef struct {
    int error;
    unsigned api, build, cpu_count, flags, scan_channels, paging_bytes;
    unsigned runtime_sections, runtime_bytes, ignored_tlvs;
} SBDFirmwareInfo;
SBDFirmwareInfo sbd_iwl_firmware(const unsigned char *bytes, unsigned size);

#endif
