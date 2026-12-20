#include "cdc.h"

// Seeed XIAO nRF52840 application identity (the bootloader uses PID 0044).
static const uint8_t device[] = {
    18, 1, 0, 2, 0xef, 2, 1, 64, 0x86, 0x28, 0x44, 0x80, 0, 1, 1, 2, 0, 1
};
static const uint8_t config[] = {
    9, 2, 75, 0, 2, 1, 0, 0x80, 50, // bus powered, 100 mA
    8, 11, 0, 2, 2, 2, 0, 0,        // interface association
    9, 4, 0, 0, 1, 2, 2, 0, 0,      // ACM control
    5, 0x24, 0, 0x20, 1,            // CDC 1.20
    5, 0x24, 1, 0, 1,               // call management
    4, 0x24, 2, 2,                  // ACM line coding and control lines
    5, 0x24, 6, 0, 1,               // union of interfaces 0 and 1
    7, 5, 0x82, 3, 16, 0, 16,       // interrupt IN
    9, 4, 1, 0, 2, 10, 0, 0, 0,     // CDC data
    7, 5, 0x01, 2, 64, 0, 0,        // bulk OUT
    7, 5, 0x81, 2, 64, 0, 0,        // bulk IN
};
static const uint8_t language[] = {4, 3, 9, 4};
static const uint8_t manufacturer[] = {12, 3, 'S',0,'e',0,'e',0,'e',0,'d',0};
static const uint8_t product[] = {
    50, 3, 'S',0,'w',0,'i',0,'f',0,'t',0,'B',0,'S',0,'D',0,'-',0,'M',0,' ',0,
    'X',0,'I',0,'A',0,'O',0,' ',0,'n',0,'R',0,'F',0,'5',0,'2',0,'8',0,'4',0,'0',0
};

void cdc_reset(struct cdc_state *s) {
    s->configured = s->dtr = s->halted = 0;
    s->line[0] = 0; s->line[1] = 0xc2; s->line[2] = 1; s->line[3] = 0;
    s->line[4] = 0; s->line[5] = 0; s->line[6] = 8; // 115200, 8N1
}

static unsigned endpoint(unsigned index) {
    switch (index) {
    case 1: return CDC_OUT1;
    case 0x81: return CDC_IN1;
    case 0x82: return CDC_IN2;
    default: return 0;
    }
}

int cdc_setup(struct cdc_state *s, const uint8_t setup[8], const uint8_t **reply) {
    unsigned value = setup[2] | (setup[3] << 8);
    unsigned index = setup[4] | (setup[5] << 8);
    unsigned length = setup[6] | (setup[7] << 8);
    unsigned size;
    s->reply[0] = s->reply[1] = 0;
    *reply = s->reply;

    // Match the direction, type and recipient together with the request.
    switch (setup[0] << 8 | setup[1]) {
    case 0x8006: // GET_DESCRIPTOR
        if (index && (value >> 8 != 3 || index != 0x0409)) return CDC_STALL;
        switch (value) {
        case 0x0100: *reply = device; size = sizeof device; break;
        case 0x0200: *reply = config; size = sizeof config; break;
        case 0x0300: *reply = language; size = sizeof language; break;
        case 0x0301: *reply = manufacturer; size = sizeof manufacturer; break;
        case 0x0302: *reply = product; size = sizeof product; break;
        default: return CDC_STALL;
        }
        return length < size ? length : size;
    case 0x0005: // SET_ADDRESS
        return !s->configured && value < 128 && !index && !length ? CDC_ADDRESS : CDC_STALL;
    case 0x0009: // SET_CONFIGURATION
        if (value > 1 || index || length) return CDC_STALL;
        cdc_reset(s);
        s->configured = value;
        return 0;
    case 0x8008: // GET_CONFIGURATION
        if (value || index || length != 1) return CDC_STALL;
        *reply = &s->configured;
        return 1;
    case 0x810a: // GET_INTERFACE, only alternate setting 0
    case 0x010b: // SET_INTERFACE
        if (!s->configured || index > 1 || value || length != (setup[1] == 10))
            return CDC_STALL;
        return length;
    case 0x8000: // GET_STATUS, bus powered with no remote wakeup
        return !value && !index && length == 2 ? 2 : CDC_STALL;
    case 0x8100:
        return s->configured && !value && index < 2 && length == 2 ? 2 : CDC_STALL;
    case 0x8200:
        if (value || length != 2) return CDC_STALL;
        if (index == 0 || index == 0x80) return 2;
        if (!s->configured || !endpoint(index)) return CDC_STALL;
        s->reply[0] = !!(s->halted & endpoint(index));
        return 2;
    case 0x0201: // CLEAR_FEATURE(ENDPOINT_HALT)
    case 0x0203: // SET_FEATURE(ENDPOINT_HALT)
        if (!s->configured || value || length || !endpoint(index)) return CDC_STALL;
        if (setup[1] == 1) {
            s->halted &= ~endpoint(index);
            return CDC_CLEAR;
        }
        s->halted |= endpoint(index);
        return CDC_HALT;
    case 0x2120: // SET_LINE_CODING
        return s->configured && !index && !value && length == 7 ? CDC_LINE_OUT : CDC_STALL;
    case 0xa121: // GET_LINE_CODING
        if (!s->configured || index || value || length != 7) return CDC_STALL;
        *reply = s->line;
        return 7;
    case 0x2122: // SET_CONTROL_LINE_STATE
        if (!s->configured || index || value > 3 || length) return CDC_STALL;
        s->dtr = value & 1;
        return 0;
    default:
        return CDC_STALL;
    }
}
