// One directly attached USB peer, IPv4 /24. No routing, fragmentation,
// active opens or general socket API. All frame accesses are byte aligned.
#include "net.h"
#include "mabi.h"

typedef unsigned char byte;
static const byte board[6] = {2, 0x53, 0x42, 0x53, 0x44, 2};
static const byte broadcast[6] = {255, 255, 255, 255, 255, 255};
#define SELF 0xc0a80702u
#define HOST 0xc0a80701u
#define ALL  0xffffffffu
enum { FRAME = 1514, ETH = 14, IP = 20, TCP = 20, ICMP = 1, UDP = 17, TCP_IP = 6 };
struct net_stats net_stats;

// One immediate reply for ARP, DHCP or ICMP, independent of the TCP queues.
static byte reply[FRAME];
static unsigned pending, ip_id;

static void copy(byte *d, const byte *s, unsigned n) {
    for (unsigned i = 0; i < n; ++i) d[i] = s[i];
}

static void clear(byte *p, unsigned n) {
    for (unsigned i = 0; i < n; ++i) p[i] = 0;
}

static int same(const byte *a, const byte *b, unsigned n) {
    for (unsigned i = 0; i < n; ++i) if (a[i] != b[i]) return 0;
    return 1;
}

static unsigned get16(const byte *p) { return (unsigned)p[0] << 8 | p[1]; }
static unsigned get32(const byte *p) { return get16(p) << 16 | get16(p + 2); }
static void put16(byte *p, unsigned n) { p[0] = n >> 8; p[1] = n; }
static void put32(byte *p, unsigned n) { put16(p, n >> 16); put16(p + 2, n); }

static unsigned checksum(const byte *p, unsigned n, unsigned sum) {
    while (n >= 2) { sum += get16(p); p += 2; n -= 2; }
    if (n) sum += (unsigned)*p << 8;
    while (sum >> 16) sum = (sum & 65535) + (sum >> 16);
    return (~sum) & 65535;
}

static unsigned pseudo(const byte *ip, unsigned n) {
    return get16(ip + 12) + get16(ip + 14) + get16(ip + 16) +
           get16(ip + 18) + ip[9] + n;
}

static void ethernet(byte *out, const byte *dest, unsigned type) {
    copy(out, dest, 6);
    copy(out + 6, board, 6);
    put16(out + 12, type);
}

static byte *ipv4(byte *out, const byte *mac, unsigned dest, unsigned protocol, unsigned n) {
    ethernet(out, mac, 0x800);
    byte *p = out + ETH;
    clear(p, IP);
    p[0] = 0x45;
    put16(p + 2, IP + n);
    put16(p + 4, ++ip_id);
    p[8] = 64;
    p[9] = protocol;
    put32(p + 12, SELF);
    put32(p + 16, dest);
    put16(p + 10, checksum(p, IP, 0));
    return p + IP;
}

static void arp(const byte *src, const byte *p) {
    if (get32(p) != 0x00010800 || get32(p + 4) != 0x06040001 ||
        !same(src, p + 8, 6) || get32(p + 24) != SELF) return;
    ethernet(reply, src, 0x806);
    byte *a = reply + ETH;
    copy(a, p, 6);
    put16(a + 6, 2);
    copy(a + 8, board, 6);
    put32(a + 14, SELF);
    copy(a + 18, p + 8, 10);
    pending = ETH + 28;
    ++net_stats.arp;
}

static void dhcp(const byte *ip, const byte *u, unsigned n) {
    // DHCPv4 on a private point-to-point link. Offer one address, never
    // a default route or DNS server that could replace the Mac's uplink.
    if (n < 8 + 240 || get32(u) != 0x00440043 || get16(u + 4) != n ||
        (get16(u + 6) && checksum(u, n, pseudo(ip, n)))) return;
    const byte *b = u + 8;
    if (get32(b) != 0x01010600 || get32(b + 24) || get32(b + 236) != 0x63825363 ||
        !same(ip - 8, b + 28, 6)) return;
    unsigned type = 0, wanted = get32(b + 12), server = 0;
    unsigned i = 240;
    n -= 8;
    for (; i < n && b[i] != 255;) {
        unsigned opt = b[i++];
        if (!opt) continue;
        if (i >= n) return;
        unsigned len = b[i++];
        if (len > n - i) return;
        if (opt == 53 && len == 1) type = b[i];
        if (opt == 50 && len == 4) wanted = get32(b + i);
        if (opt == 54 && len == 4) server = get32(b + i);
        i += len;
    }
    if (i == n || (type != 1 && type != 3) || (server && server != SELF)) return;
    int nak = type == 3 && wanted && wanted != HOST;
    int renew = !nak && get32(b + 12) == HOST && !(b[10] & 128);
    // Minimum BOOTP message, including option padding.
    byte *udp = ipv4(reply, renew ? b + 28 : broadcast, renew ? HOST : ALL, UDP, 308);
    put32(udp, 0x00430044);
    put16(udp + 4, 308);
    put16(udp + 6, 0);
    byte *r = udp + 8;
    clear(r, 300);
    copy(r, b, 8);
    r[0] = 2;
    r[10] = b[10] & 128;
    if (!nak) put32(r + 16, HOST);
    copy(r + 28, b + 28, 6);
    put32(r + 236, 0x63825363);
    r[240] = 53; r[241] = 1; r[242] = nak ? 6 : type == 1 ? 2 : 5;
    r[243] = 54; r[244] = 4; put32(r + 245, SELF);
    if (nak) r[249] = 255;
    else {
        r[249] = 51; r[250] = 4; put32(r + 251, 3600);
        r[255] = 1; r[256] = 4; put32(r + 257, 0xffffff00);
        r[261] = 255;
    }
    unsigned check = checksum(udp, 308, pseudo(udp - IP, 308));
    put16(udp + 6, check ? check : 65535);
    pending = ETH + IP + 308;
    ++net_stats.dhcp;
}

// Browsers speculatively open sockets. Reserve a buffer only on receipt of
// actual request bytes, and reuse that buffer for the outgoing response.
enum { SLOTS = 8, BUFFERS = 2, ROOM = 1536 };
enum { FREE, HANDSHAKE, OPEN, READY, SERVING, CLOSING, LINGER, ABORT };
enum { FIN = 1, SYN = 2, RST = 4, PSH = 8, ACK = 16 };
struct connection {
    byte peer[6], state, ack, eof, final, attempts;
    unsigned short port, window, mss;
    unsigned addr, recv, seq, last, sent_at, token, length, sent;
    byte *buf;
};
static struct connection slots[SLOTS];
static byte buffers[BUFFERS][ROOM];
static int listening;
static unsigned cursor, serial, initial;

static void drop(struct connection *c, unsigned state) {
    c->state = state;
    c->buf = 0;
    c->length = c->sent = c->attempts = c->token = 0;
}

void net_reset(void) {
    pending = 0;
    for (unsigned i = 0; i < SLOTS; ++i) drop(slots + i, FREE);
}

void net_listen(int enabled) {
    listening = enabled;
    if (!enabled) for (unsigned i = 0; i < SLOTS; ++i) drop(slots + i, FREE);
}

static byte *buffer(void) {
    for (unsigned i = 0; i < BUFFERS; ++i) {
        unsigned j = 0;
        while (j < SLOTS && slots[j].buf != buffers[i]) ++j;
        if (j == SLOTS) return buffers[i];
    }
    return 0;
}

int net_receive(byte *dst, unsigned capacity) {
    if (!dst || !capacity) return -M_EINVAL;
    for (unsigned i = 0; i < SLOTS; ++i) {
        struct connection *c = slots + i;
        if (c->state != READY) continue;
        if (capacity <= c->length) return -M_EFBIG;
        copy(dst, c->buf, c->length);
        dst[c->length] = 0;
        c->length = 0;
        c->state = SERVING;
        if (++serial > 0x7fffffffu) serial = 1;
        c->token = serial;
        ++net_stats.requests;
        return (int)serial;
    }
    return 0;
}

int net_send(unsigned token, const byte *data, unsigned size, int final) {
    if (size > 1024 || (size && !data)) return -M_EINVAL;
    for (unsigned i = 0; i < SLOTS; ++i) {
        struct connection *c = slots + i;
        if (c->state != SERVING || c->token != token || c->final) continue;
        if (size > ROOM - c->length) return -M_EAGAIN;
        copy(c->buf + c->length, data, size);
        c->length += size;
        c->final = !!final;
        return (int)size;
    }
    return -M_EIO;
}

static unsigned parse_mss(const byte *p, unsigned n) {
    unsigned mss = 536;
    for (unsigned i = TCP; i < n && p[i];) {
        unsigned type = p[i++];
        if (type == 1) continue;
        if (i == n || p[i] < 2 || p[i] > n - i + 1) return 0;
        if (type == 2 && p[i] == 4) mss = get16(p + i + 1);
        i += p[i] - 1;
    }
    return mss < 1460 ? mss : 1460;
}

static void request_data(struct connection *c, const byte *s, unsigned n) {
    for (unsigned i = 0; i < n; ++i) {
        if (!s[i] || c->length == ROOM - 1) { drop(c, ABORT); return; }
        c->buf[c->length++] = s[i];
        if (c->length >= 4 && get32(c->buf + c->length - 4) == 0x0d0a0d0au) {
            c->state = READY;
            return; // single HTTP header per connection, no pipelining
        }
    }
    if (c->length == ROOM - 1) drop(c, ABORT);
}

static void tcp_input(const byte *ip, const byte *p, unsigned n, unsigned now) {
    if (!listening || n < TCP || !get16(p) || get16(p + 2) != 80 ||
        checksum(p, n, pseudo(ip, n))) return;
    unsigned h = (p[12] >> 4) * 4;
    if (h < TCP || h > n) return;
    unsigned src = get32(ip + 12), port = get16(p), seq = get32(p + 4);
    unsigned flags = p[13], ack = get32(p + 8);
    const byte *mac = ip - 8;
    struct connection *c = 0, *vacant = 0;
    for (unsigned i = 0; i < SLOTS; ++i) {
        struct connection *s = slots + i;
        if (s->state != FREE && port == s->port && src == s->addr && same(s->peer, mac, 6)) {
            c = s;
            break;
        }
        if (s->state == FREE || (!vacant && s->state == LINGER)) vacant = s;
    }
    if (flags & SYN) {
        if (flags & (ACK | FIN | RST)) return;
        if (c && c->state != LINGER) {
            if (c->state == HANDSHAKE && c->recv == seq + 1) c->attempts = 0;
            return;
        }
        unsigned mss = parse_mss(p, h);
        if (!mss || (!c && !vacant)) return;
        if (!c) c = vacant;
        clear((byte *)c, sizeof *c);
        c->state = HANDSHAKE;
        c->port = port;
        c->addr = src;
        copy(c->peer, mac, 6);
        c->mss = mss;
        c->recv = seq + 1;
        initial += 65537;
        c->seq = initial + now * 250;
        c->last = now;
        ++net_stats.syn;
        return;
    }
    if (!c || c->state == ABORT) return;
    if (flags & RST) {
        if (seq == c->recv) drop(c, FREE);
        return;
    }
    if (!(flags & ACK)) return;
    if (c->state == HANDSHAKE) {
        if (seq != c->recv || ack != c->seq + 1 || !c->attempts) return;
        c->state = OPEN;
        c->seq = ack;
        c->last = now;
        c->attempts = 0;
    }
    if (seq != c->recv || ack - c->seq > c->sent) {
        c->ack = 1; // duplicate or out of order
        return;
    }
    c->window = get16(p + 14);
    if (ack != c->seq) {
        unsigned accepted = ack - c->seq;
        c->seq = ack;
        c->sent -= accepted;
        c->last = c->sent_at = now;
        c->attempts = !!c->sent;
        if (accepted > c->length) { // our FIN was acknowledged
            drop(c, c->eof ? LINGER : CLOSING);
        } else {
            c->length -= accepted;
            // Move unacknowledged and unsent bytes down, preserving order.
            copy(c->buf, c->buf + accepted, c->length);
        }
    }
    unsigned len = n - h;
    if (!len && !(flags & FIN)) return;
    c->ack = 1;
    if (c->eof) return;
    if (len && c->state == OPEN) {
        if (!c->buf && !(c->buf = buffer())) return; // sender will retry
        request_data(c, p + h, len);
    }
    c->last = now;
    c->recv += len;
    if (flags & FIN) {
        c->recv++;
        c->eof = 1;
        if (c->state == CLOSING) drop(c, LINGER);
        if (c->state == OPEN) drop(c, ABORT);
    }
}

static unsigned tcp_output(struct connection *c, byte *dst, unsigned now) {
    if (c->state == FREE) return 0;
    unsigned elapsed = now - c->last;
    if (elapsed >= (c->state == LINGER ? 3000u : 15000u)) {
        drop(c, FREE);
        return 0;
    }
    unsigned flags = ACK, h = TCP, start = c->sent, bytes = 0;
    unsigned timer = c->attempts ? 250u << (c->attempts - 1) : 0;
    int resend = timer && now - c->sent_at >= timer;
    if (resend && c->attempts == 5) { drop(c, FREE); return 0; }
    if (c->state == ABORT) flags |= RST;
    else if (c->state == HANDSHAKE) {
        if (!resend && c->attempts) return 0;
        flags |= SYN;
        h += 4;
    } else if (c->state == SERVING) {
        if (resend) start = 0;
        if (start < c->window && start <= c->length) {
            unsigned room = c->window - start;
            bytes = c->length - start;
            if (bytes > room) bytes = room;
            if (bytes > c->mss) bytes = c->mss;
            if (bytes) flags |= PSH;
            if (c->final && bytes < room && start + bytes == c->length) flags |= FIN;
        }
        if (!bytes && !(flags & FIN) && !c->ack) return 0;
    } else if (!c->ack) return 0;

    unsigned n = h + bytes;
    byte *p = ipv4(dst, c->peer, c->addr, TCP_IP, n);
    put16(p, 80);
    put16(p + 2, c->port);
    put32(p + 4, c->seq + start);
    put32(p + 8, c->recv);
    p[12] = h << 2;
    p[13] = flags;
    put16(p + 14, c->state == OPEN ? ROOM - 1 - c->length : ROOM - 1);
    put32(p + 16, 0);
    if (flags & SYN) put32(p + TCP, 0x020405b4); // MSS 1460
    if (bytes) copy(p + h, c->buf + start, bytes);
    put16(p + 16, checksum(p, n, pseudo(p - IP, n)));
    c->ack = 0;
    if (flags & RST) drop(c, FREE);
    if (bytes || (flags & (SYN | FIN))) {
        unsigned end = start + bytes + !!(flags & FIN);
        if (end > c->sent) c->sent = end;
        if (!c->attempts || resend) {
            if (resend) ++net_stats.retries;
            c->sent_at = now;
            ++c->attempts;
        }
    }
    return ETH + IP + n;
}

void net_input(const byte *f, unsigned n, unsigned now) {
    if (!f || n < ETH || n > FRAME) return;
    ++net_stats.rx;
    if ((f[6] & 1) || (!same(f, board, 6) && !same(f, broadcast, 6))) return;
    const byte *ip = f + ETH;
    if (get16(f + 12) == 0x806) {
        if (!pending && n >= ETH + 28) arp(f + 6, ip);
        return;
    }
    if (get16(f + 12) != 0x800 || n < ETH + IP || ip[0] != 0x45 || !ip[8] ||
        (get16(ip + 6) & 0xbfff) || checksum(ip, IP, 0)) return;
    unsigned len = get16(ip + 2), src = get32(ip + 12), dst = get32(ip + 16);
    if (len < IP || len > n - ETH) return;
    len -= IP;
    const byte *p = ip + IP;
    if (ip[9] == UDP && !pending && (dst == SELF || dst == ALL || dst == (SELF | 255u))) {
        dhcp(ip, p, len);
        return;
    }
    if (dst != SELF || src == SELF || (src >> 8) != (SELF >> 8) ||
        !(src & 255) || (src & 255) == 255 || !same(f, board, 6)) return;
    if (ip[9] == TCP_IP) tcp_input(ip, p, len, now);
    if (ip[9] == ICMP && !pending && len >= 8 && get16(p) == 0x0800 && !checksum(p, len, 0)) {
        byte *q = ipv4(reply, f + 6, src, ICMP, len);
        copy(q, p, len);
        put32(q, 0);
        put16(q + 2, checksum(q, len, 0));
        pending = ETH + IP + len;
        ++net_stats.ping;
    }
}

unsigned net_output(byte *dst, unsigned capacity, unsigned now) {
    if (!dst || capacity < FRAME) return 0;
    unsigned n = pending;
    if (n) {
        copy(dst, reply, n);
        pending = 0;
    } else if (listening) {
        for (unsigned i = 0; i < SLOTS && !n; ++i) {
            cursor = (cursor + 1) % SLOTS;
            n = tcp_output(slots + cursor, dst, now);
        }
    }
    if (!n) return 0;
    ++net_stats.tx;
    if (n < 60) { clear(dst + n, 60 - n); return 60; }
    return n;
}
