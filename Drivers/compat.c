/* Freestanding source compatibility for selected LinuxKPI driver routines.
 * The .inc files are generated from verified upstream sources by sources.py.
 * Never include a kernel header from the build host. */
#include "SwiftBSDDrivers.h"
#include <linux/types.h>

/* FreeBSD ABI errno values. */
enum { EIO = 5, E2BIG = 7, EINVAL = 22, EAGAIN = 35, EOPNOTSUPP = 45, ETIMEDOUT = 60 };

/* These optional kernel symbol exports and tracing events have no consumers
 * in a statically linked check image. Transport operations are mandatory. */
#define EXPORT_SYMBOL(name)
#define IWL_EXPORT_SYMBOL(name)
#define trace_iwlwifi_dev_ioread32(dev, ofs, value) ((void)0)
#define trace_iwlwifi_dev_iowrite8(dev, ofs, value) ((void)0)
#define trace_iwlwifi_dev_iowrite32(dev, ofs, value) ((void)0)
#define trace_iwlwifi_dev_iowrite64(dev, ofs, value) ((void)0)

/* PCI recognition uses FreeBSD's pci_match_id and both real ordered tables.
 * Only immutable profile names are retained in driver_data. */
struct pci_dev {
    u32 vendor, device, subsystem_vendor, subsystem_device, class;
};
#define PCI_VENDOR_ID_INTEL 0x8086
#define PCI_BASE_CLASS_DISPLAY 3
#include "linux_pci.inc"
#include "pciids.h"
#include "i915_names.inc"
#include "i915_ids.inc"
#include "iwl_config.inc"
#define IS_ENABLED(option) (option)
#define VISIBLE_IF_IWLWIFI_KUNIT static
#define _ASSIGN_CFG(cfg) ((kernel_ulong_t)#cfg)
#include "iwl_ids.inc"

unsigned sbd_driver_match(u16 vendor, u16 device, u16 subvendor, u16 subdevice, u8 base_class)
{
    struct pci_dev dev = { vendor, device, subvendor, subdevice, (u32)base_class << 16 };
    if (pci_match_id(pciidlist, &dev))
        return SBD_DRIVER_I915;
    if (base_class == 2 && pci_match_id(iwl_hw_card_ids, &dev))
        return SBD_DRIVER_IWLWIFI;
    return SBD_DRIVER_NONE;
}

#include "iwl-csr.h"

/* This is a source adapter, not the binary layout of struct iwl_trans.
 * Preserve the first failure across upstream void functions, including
 * a failed low word of a split 64-bit write. No global callback state. */
struct iwl_trans {
    const SBDDriverIO *bus;
    int error;
};

static bool bar_access(SBDDriverIO bus, u32 offset, u32 width)
{
    return width <= bus.bar_size && offset <= bus.bar_size - width &&
           (offset & ((width == 8 ? 4 : width) - 1)) == 0;
}

static u32 iwl_trans_read32(struct iwl_trans *trans, u32 offset)
{
    if (trans->error)
        return 0;
    long long value = trans->bus->read32(trans->bus->context, offset);
    if (value >= 0 && value <= 0xffffffffLL)
        return (u32)value;
    trans->error = value < 0 && value >= -__INT_MAX__ ? (int)value : -EIO;
    return 0;
}

static void store_status(struct iwl_trans *trans, int rc)
{
    trans->error = rc > 0 ? -EIO : rc;
}

static void iwl_trans_write8(struct iwl_trans *trans, u32 offset, u8 value)
{
    store_status(trans, trans->bus->write(trans->bus->context, offset, 1, value));
}

static void iwl_trans_write32(struct iwl_trans *trans, u32 offset, u32 value)
{
    if (!trans->error)
        store_status(trans, trans->bus->write(trans->bus->context, offset, 4, value));
}

#define lower_32_bits(value) ((u32)(value))
#define upper_32_bits(value) ((u32)((value) >> 32))
/* iwl_poll_bits_mask is the only delay caller in this selection.
 * Abort the loop on a callback failure, even if a failed read returned 0. */
#define udelay(usecs) do { \
    if (!trans->error) \
        store_status(trans, trans->bus->delay(trans->bus->context, (usecs))); \
    if (trans->error) \
        return trans->error; \
} while (0)
#include "iwl_io.inc"
#undef udelay

long long sbd_iwl_hw_revision(SBDDriverIO io)
{
    if (!io.read32 || !bar_access(io, CSR_HW_REV, 4))
        return -EINVAL;
    struct iwl_trans trans = { .bus = &io };
    u32 revision = iwl_read32(&trans, CSR_HW_REV);
    if (trans.error)
        return trans.error;
    /* As in FreeBSD's iwl_pci_probe, a removed device reads all ones. */
    return revision == 0xffffffffu ? -EIO : (long long)revision;
}

int sbd_iwl_poll(SBDDriverIO io, u32 offset, u32 bits, u32 mask, u32 timeout_us)
{
    /* Bound the signed upstream time counter and polling cost. */
    if (!io.read32 || !io.delay || !bar_access(io, offset, 4) ||
        !mask || timeout_us > 1000000u)
        return -EINVAL;
    struct iwl_trans trans = { .bus = &io };
    int rc = iwl_poll_bits_mask(&trans, offset, bits, mask, (int)timeout_us);
    return trans.error ? trans.error : rc;
}

int sbd_iwl_write(SBDDriverIO io, u32 offset, u32 width, unsigned long long value)
{
    if (!io.write || (width != 1 && width != 4 && width != 8) ||
        !bar_access(io, offset, width) || (width == 1 && value > 0xffu) ||
        (width == 4 && value > 0xffffffffu))
        return -EINVAL;
    struct iwl_trans trans = { .bus = &io };
    switch (width) {
    case 1: iwl_write8(&trans, offset, (u8)value); break;
    case 4: iwl_write32(&trans, offset, (u32)value); break;
    case 8: iwl_write64(&trans, offset, value); break;
    }
    return trans.error;
}

#include "drm_dp.h"
#include "dp_message.inc"
#include "dp_status.inc"
#include "aux_regs.inc"
#include "aux_pack.inc"

/* i915's byte-oriented AUX transfer routine owns message encoding and
 * reply parsing. The bus hook owns a single physical packet exchange. */
struct drm_dp_aux { SBDAuxBus bus; };
struct intel_display { int error; };
struct intel_dp { struct drm_dp_aux aux; struct intel_display display; };
#define container_of(p, type, member) ((type *)((u8 *)(p) - __builtin_offsetof(type, member)))
#define to_intel_display(dp) (&(dp)->display)
#define drm_WARN_ON(dev, condition) ((condition) ? (display->error = -EINVAL, true) : false)
#define clamp_t(type, value, lo, hi) \
    ((type)(value) < (type)(lo) ? (type)(lo) : \
    ((type)(value) > (type)(hi) ? (type)(hi) : (type)(value)))

static int intel_dp_aux_xfer(struct intel_dp *dp, const u8 *send, int length,
                             u8 *receive, int limit, u32 flags)
{
    if (dp->display.error)
        return dp->display.error;
    if (flags || !dp->aux.bus.transfer)
        return -EOPNOTSUPP;
    if (length < 1 || length > 20 || limit < 1 || limit > 20)
        return -EINVAL;
    u32 words[5] = {0};
    for (int i = 0; i < length; i += 4)
        words[i / 4] = intel_dp_aux_pack(send + i, length - i);
    SBDAuxPacket request = { words[0], words[1], words[2], words[3], words[4], (u32)length, 0 };
    SBDAuxPacket reply = dp->aux.bus.transfer(dp->aux.bus.context, request, (u32)limit);
    if (reply.error)
        return reply.error < 0 ? reply.error : -EIO;
    if (!reply.length || reply.length > (u32)limit)
        return -EIO;
    u32 incoming[5] = { reply.word0, reply.word1, reply.word2, reply.word3, reply.word4 };
    for (int i = 0; i < (int)reply.length; i += 4)
        intel_dp_aux_unpack(incoming[i / 4], receive + i, (int)reply.length - i);
    return (int)reply.length;
}

static void *aux_copy(void *dst, const void *src, size_t size)
{
    for (size_t i = 0; i < size; ++i)
        ((u8 *)dst)[i] = ((const u8 *)src)[i];
    return dst;
}

#define memcpy aux_copy
#include "aux_transfer.inc"
#undef memcpy

SBDLinkStatus sbd_i915_link_status(SBDAuxBus bus, unsigned lanes)
{
    SBDLinkStatus result = { .error = -EINVAL };
    if (lanes != 1 && lanes != 2 && lanes != 4)
        return result;
    struct intel_dp dp = { .aux.bus = bus };
    u8 status[DP_LINK_STATUS_SIZE];
    struct drm_dp_aux_msg message = {
        .address = DP_LANE0_1_STATUS,
        .request = DP_AUX_NATIVE_READ,
        .size = sizeof(status),
        .buffer = status
    };
    ssize_t bytes = intel_dp_aux_transfer(&dp.aux, &message);
    if (bytes < 0) {
        result.error = (int)bytes;
        return result;
    }
    if (message.reply != DP_AUX_NATIVE_REPLY_ACK || bytes != sizeof(status)) {
        result.error = message.reply == DP_AUX_NATIVE_REPLY_DEFER ? -EAGAIN : -EIO;
        return result;
    }
    result.error = 0;
    result.clock_recovered = drm_dp_clock_recovery_ok(status, (int)lanes);
    result.channel_equalized = drm_dp_channel_eq_ok(status, (int)lanes);
    for (unsigned lane = 0; lane < lanes; ++lane) {
        u32 adjust = drm_dp_get_adjust_request_voltage(status, lane) |
                     drm_dp_get_adjust_request_pre_emphasis(status, lane);
        result.adjust |= adjust << (lane * 8);
    }
    return result;
}

#include "iwl_firmware.inc"
