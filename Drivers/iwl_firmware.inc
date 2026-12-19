/* Metadata-only adapter for the MVM runtime image of iwlwifi-cc-a0-77.
 * The parser is assembled from unchanged lines in FreeBSD's iwl-drv.c.
 * It does not authorize, copy, stage or execute firmware. */
#if __BYTE_ORDER__ != __ORDER_LITTLE_ENDIAN__
#error "The iwlwifi parser needs a little-endian adapter"
#endif
typedef u32 __le32 __attribute__((aligned(1), may_alias));
typedef u64 __le64 __attribute__((aligned(1), may_alias));
#define le32_to_cpu(x) (x)
#define cpu_to_le32(x) (x)
#define le32_to_cpup(x) (*(x))
#define __force
#define __bitwise
#define DIV_ROUND_UP(x,n) (((x) + (n) - 1) / (n))
#define ALIGN(x,n) (((x) + (n) - 1) & ~((n) - 1))
#define DECLARE_BITMAP(name, bits) u32 name[DIV_ROUND_UP(bits, 32)]
#define test_bit(bit, bitmap) (!!((bitmap)[(bit) / 32] & BIT((bit) % 32)))
#define __set_bit(bit, bitmap) ((bitmap)[(bit) / 32] |= BIT((bit) % 32))
#define WARN_ON(condition) (condition)
#define IWL_WARN(drv, ...) ((drv)->ignored++)
#define IWL_DEBUG_INFO(drv, ...) ((drv)->ignored++)
#define IWL_ERR(drv, ...) ((drv)->error = -EINVAL)
#define IWL_DEBUG_FW(drv, ...) ((void)(drv))

#include "ax200.inc"
/* Microsoft ABI ignores typedef alignment when laying out records. */
#pragma pack(push, 1)
#include "fw_file.inc"
#pragma pack(pop)
#include "fw_img.inc"

_Static_assert(sizeof(struct iwl_tlv_ucode_header) == 88, "ucode header size");
_Static_assert(sizeof(struct iwl_ucode_tlv) == 8, "TLV header size");
_Static_assert(_Alignof(struct iwl_tlv_ucode_header) == 1, "unaligned firmware access");
_Static_assert(_Alignof(struct iwl_ucode_tlv) == 1, "unaligned TLV access");

enum { ENOMEM = 12, MAX_RUNTIME_RECORDS = 64, MAX_TLVS = 4096, MAX_IMAGE = 4 << 20 };
struct firmware { const u8 *data; size_t size; };
struct iwl_drv {
    struct {
        u32 ucode_ver;
        u8 human_readable[FW_VER_HUMAN_READABLE_SZ];
        struct fw_img img[IWL_UCODE_TYPE_MAX];
        enum iwl_fw_type type;
        struct iwl_ucode_capabilities ucode_capa;
    } fw;
    u32 build, tlvs, ignored;
    bool version_seen, cpus_seen;
    int error;
};

/* The upstream helper extends a section vector by one record. Its sole
 * allocation site receives a caller-owned, fixed-capacity vector. Check
 * capacity again before dispatch as its caller ignores allocation errors. */
#define krealloc(ptr, bytes, flags) \
    ((bytes) <= MAX_RUNTIME_RECORDS * sizeof(struct fw_sec) ? (ptr) : NULL)
#include "fw_sections.inc"
#undef krealloc

struct iwl_firmware_pieces {
    struct fw_img_parsing img[IWL_UCODE_TYPE_MAX];
};

#define memcpy aux_copy
#include "fw_open.inc"
    /* Omit kernel log-string formatting, keep the numeric build ID. */
    drv->build = build;
#include "fw_walk.inc"
    /* A 4-byte aligned file *size* and the upstream length check ensure
     * each padded TLV fits. The input address itself need not be aligned. */
    if (++drv->tlvs > MAX_TLVS)
        return -E2BIG;
    if (tlv_type == IWL_UCODE_TLV_SEC_RT || tlv_type == IWL_UCODE_TLV_SECURE_SEC_RT) {
        if (tlv_len < sizeof(__le32))
            return -EINVAL;
        if (pieces->img[IWL_UCODE_REGULAR].sec_counter == MAX_RUNTIME_RECORDS)
            return -E2BIG;
    }
    if (tlv_type == IWL_UCODE_TLV_NUM_OF_CPU) {
        if (drv->cpus_seen)
            return -EINVAL;
        drv->cpus_seen = true;
    }
#include "fw_dispatch.inc"
    /* FW_VERSION is ordinarily formatted into a diagnostic string.
     * Reject conflicting versions for this single-profile reader. */
    if (drv->version_seen || major != drv->fw.ucode_ver || minor != drv->build ||
        local_comp != 0 || le32_to_cpup(ptr) != 0)
        return -EINVAL;
    drv->version_seen = true;
#include "fw_close.inc"
#undef memcpy

static u32 firmware_api(struct iwl_drv *drv)
{
    u32 api_ver;
#include "fw_api.inc"
    return api_ver;
}

/* Keep freestanding builds independent of compiler-inserted libc calls. */
static void clear_metadata(void *record, size_t size)
{
    for (size_t i = 0; i < size; ++i)
        ((volatile u8 *)record)[i] = 0;
}

SBDFirmwareInfo sbd_iwl_firmware(const unsigned char *bytes, unsigned size)
{
    SBDFirmwareInfo result;
    clear_metadata(&result, sizeof(result));
    result.error = -EINVAL;
    if (!bytes || size < sizeof(struct iwl_tlv_ucode_header) || size % 4)
        return result;
    if (size > MAX_IMAGE) {
        result.error = -E2BIG;
        return result;
    }
    const struct iwl_tlv_ucode_header *header = (const void *)bytes;
    if (header->zero)
        return result;
    struct firmware blob = { bytes, size };
    struct iwl_drv drv;
    clear_metadata(&drv, sizeof(drv));
    struct fw_sec storage[MAX_RUNTIME_RECORDS];
    struct iwl_firmware_pieces pieces = { .img[IWL_UCODE_REGULAR].sec = storage };
    bool sniffer = false;
    int rc = iwl_parse_tlv_firmware(&drv, &blob, &pieces, &drv.fw.ucode_capa, &sniffer);
    if (rc || drv.error) {
        result.error = rc ? rc : drv.error;
        return result;
    }
    u32 api = firmware_api(&drv);
    if (api < IWL_22000_UCODE_API_MIN || api > IWL_22000_UCODE_API_MAX ||
        drv.fw.type != IWL_FW_MVM) {
        result.error = -EOPNOTSUPP;
        return result;
    }
    u32 sections = 0, payload = 0;
    for (int i = 0; i < pieces.img[IWL_UCODE_REGULAR].sec_counter; ++i) {
        const struct fw_sec *sec = &storage[i];
        if (sec->offset == CPU1_CPU2_SEPARATOR_SECTION || sec->offset == PAGING_SEPARATOR_SECTION)
            continue;
        if (!sec->size || (u64)sec->offset + sec->size > (1ULL << 32))
            return result;
        sections++;
        payload += (u32)sec->size;
    }
    if (!sections)
        return result;
    result.error = 0;
    result.api = api;
    result.build = drv.build;
    result.cpu_count = drv.fw.img[IWL_UCODE_REGULAR].is_dual_cpus ? 2 : 1;
    result.flags = drv.fw.ucode_capa.flags;
    result.scan_channels = drv.fw.ucode_capa.n_scan_channels;
    result.paging_bytes = drv.fw.img[IWL_UCODE_REGULAR].paging_mem_size;
    result.runtime_sections = sections;
    result.runtime_bytes = payload;
    result.ignored_tlvs = drv.ignored;
    return result;
}
