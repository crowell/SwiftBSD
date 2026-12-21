// Raw Ethernet tests independent of the USB and LAN9118 drivers.
#include "net.h"
#include "mabi.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

typedef unsigned char byte;
static const byte board[] = {2, 0x53, 0x42, 0x53, 0x44, 2};
static const byte host[] = {2, 0x53, 0x42, 0x53, 0x44, 1};
static byte frame[1514], out[1514], request[1536];
static byte *const ip = frame + 14, *const payload = frame + 34;
static byte *const answer = out + 34;
static unsigned now = 0xffffff00; // wrap while a packet is in flight
enum { FIN = 1, SYN = 2, RST = 4, ACK = 16 };

static unsigned u16(const byte *p) { return 256u * p[0] + p[1]; }
static unsigned u32(const byte *p) { return 65536u * u16(p) + u16(p + 2); }
static void put(byte *p, unsigned x) { p[0] = x >> 8; p[1] = x; }
static void put32(byte *p, unsigned x) { put(p, x >> 16); put(p + 2, x); }

static unsigned check(const byte *p, unsigned size, unsigned initial) {
    for (unsigned i = 0; i < size; ++i) initial += p[i] << (i & 1 ? 0 : 8);
    while (initial > 65535) initial -= 65535;
    return 65535 - initial;
}

static void begin(unsigned protocol, unsigned length) {
    memset(frame, 0, sizeof frame);
    memcpy(frame, board, 6);
    memcpy(frame + 6, host, 6);
    put(frame + 12, 0x800);
    ip[0] = 0x45;
    put(ip + 2, 20 + length);
    ip[8] = 64;
    ip[9] = protocol;
    put32(ip + 12, 0xc0a80701);
    put32(ip + 16, 0xc0a80702);
}

static unsigned pseudo(const byte *p) {
    return 65535 - check(p + 12, 8, p[9] + u16(p + 2) - 20);
}

static void send_frame(void) {
    unsigned n = u16(ip + 2);
    put(ip + 10, check(ip, 20, 0));
    if (ip[9] == 6) put(payload + 16, check(payload, n - 20, pseudo(ip)));
    net_input(frame, 14 + n, now);
}

static unsigned receive(unsigned protocol) {
    assert(!net_output(out, sizeof out - 1, now));
    unsigned n = net_output(out, sizeof out, now);
    byte *header = out + 14;
    assert(n >= 60 && n <= sizeof out);
    assert(!memcmp(out + 6, board, 6));
    assert(u16(out + 12) == 0x800 && header[9] == protocol);
    assert(u32(header + 12) == 0xc0a80702 && !check(header, 20, 0));
    unsigned len = u16(header + 2) - 20;
    assert(len + 34 <= n && !check(answer, len, protocol == 1 ? 0 : pseudo(header)));
    return len;
}

static void addressing(void) {
    memset(frame, 255, 6);
    memcpy(frame + 6, host, 6);
    put(frame + 12, 0x806);
    put32(ip, 0x00010800);
    put32(ip + 4, 0x06040001);
    memcpy(ip + 8, host, 6);
    put32(ip + 14, 0xc0a80701);
    put32(ip + 24, 0xc0a80702);
    for (unsigned i = 0; i < 42; ++i) net_input(frame, i, now);
    assert(!net_output(out, sizeof out, now));
    net_input(frame, 42, now);
    assert(net_output(out, sizeof out, now) == 60);
    assert(u16(out + 20) == 2 && !memcmp(out + 22, board, 6));
    assert(u32(out + 28) == 0xc0a80702 && u32(out + 38) == 0xc0a80701);

    for (unsigned step = 0; step < 4; ++step) {
        begin(17, 308);
        if (step != 2) {
            memset(frame, 255, 6);
            put32(ip + 12, 0);
            put32(ip + 16, 0xffffffff);
        }
        put32(payload, 0x00440043);
        put(payload + 4, 308);
        byte *b = payload + 8;
        put32(b, 0x01010600);
        put32(b + 4, 0x87654321);
        if (step == 2) put32(b + 12, 0xc0a80701);
        memcpy(b + 28, host, 6);
        put32(b + 236, 0x63825363);
        b[240] = 53; b[241] = 1; b[242] = step == 0 ? 1 : 3;
        b[243] = 50; b[244] = 4; put32(b + 245, step == 3 ? 0xc0a80780 : 0xc0a80701);
        b[249] = 255;
        send_frame();
        assert(receive(17) == 308 && u32(answer) == 0x00430044);
        b = answer + 8;
        assert(b[0] == 2 && u32(b + 4) == 0x87654321);
        assert(b[242] == (step == 0 ? 2 : step == 3 ? 6 : 5));
        assert(u32(b + 16) == (step == 3 ? 0 : 0xc0a80701u));
        assert(u32(b + 245) == 0xc0a80702);
        assert(u32(out + 30) == (step == 2 ? 0xc0a80701u : 0xffffffffu));
    }
    begin(1, 11);
    payload[0] = 8;
    memcpy(payload + 8, "foo", 3);
    put(payload + 2, check(payload, 11, 0));
    send_frame();
    assert(receive(1) == 11 && answer[0] == 0 && !memcmp(answer + 8, "foo", 3));
    assert(net_stats.arp == 1 && net_stats.dhcp == 4 && net_stats.ping == 1);
    payload[10] ^= 1;
    net_input(frame, 45, now);
    assert(!net_output(out, sizeof out, now));
}

struct client { unsigned port, seq, ack; };

static void segment(struct client *c, unsigned flags, const void *data, unsigned len) {
    unsigned header = flags & SYN ? 24 : 20;
    assert(len + header <= 1480);
    begin(6, header + len);
    put(payload, c->port);
    put(payload + 2, 80);
    put32(payload + 4, c->seq);
    put32(payload + 8, c->ack);
    payload[12] = header << 2;
    payload[13] = flags;
    put(payload + 14, 8192);
    if (flags & SYN) put32(payload + 20, 0x02040200); // cap server segments at 512
    if (len) memcpy(payload + header, data, len);
    send_frame();
}

static unsigned result(struct client *c, unsigned flags) {
    unsigned n = receive(6);
    assert(u16(answer) == 80 && u16(answer + 2) == c->port);
    assert((answer[13] & ~8u) == flags && u32(answer + 8) == c->seq);
    assert((flags & SYN) || u32(answer + 4) == c->ack);
    unsigned size = n - (answer[12] >> 4) * 4;
    assert(size <= 512);
    return size;
}

static struct client connect_to(unsigned port) {
    struct client c = {port, 0xfffffff8u, 0};
    segment(&c, SYN, 0, 0);
    ++c.seq;
    assert(!result(&c, SYN | ACK) && u32(answer + 20) == 0x020405b4);
    c.ack = u32(answer + 4) + 1;
    segment(&c, ACK, 0, 0);
    return c;
}

static const byte get[] = "GET / HTTP/1.1\r\nHost: 192.168.7.2\r\n\r\n";

static void tcp(void) {
    struct client before = {44555, 100, 0};
    segment(&before, SYN, 0, 0);
    assert(!net_output(out, sizeof out, now));
    net_listen(1);
    struct client idle = connect_to(44554);
    struct client c = connect_to(44555);
    segment(&c, ACK, get, 12);
    c.seq += 12;
    assert(!result(&c, ACK) && !net_receive(request, sizeof request));
    net_input(frame, 66, now); // duplicate first fragment
    assert(!result(&c, ACK));
    segment(&c, ACK, get + 12, sizeof get - 13);
    c.seq += sizeof get - 13;
    assert(net_receive(request, 5) == -M_EFBIG);
    int token = net_receive(request, sizeof request);
    assert(token > 0 && !strcmp((char *)request, (const char *)get));
    assert(!net_receive(request, sizeof request));
    byte data[1024];
    for (unsigned i = 0; i < sizeof data; ++i) data[i] = i;
    assert(net_send(token, data, sizeof data, 0) == 1024);
    assert(net_send(token, data, sizeof data, 0) == -M_EAGAIN);
    assert(result(&c, ACK) == 512 && !memcmp(answer + 20, data, 512));
    c.ack += 512;
    assert(result(&c, ACK) == 512);
    now += 270;
    c.ack -= 512;
    assert(result(&c, ACK) == 512 && net_stats.retries == 1);
    c.ack += 1024;
    segment(&c, ACK, 0, 0);
    assert(net_send(token, data, 7, 1) == 7);
    assert(result(&c, ACK | FIN) == 7);
    c.ack += 8;
    segment(&c, ACK | FIN, 0, 0);
    c.seq++;
    assert(!result(&c, ACK) && net_send(token, data, 0, 1) == -M_EIO);

    segment(&idle, ACK | FIN, get, sizeof get - 1);
    idle.seq += sizeof get;
    int next = net_receive(request, sizeof request);
    assert(next > 0 && next != token && !net_send(next, 0, 0, 1));
    assert(!result(&idle, ACK | FIN));
    ++idle.ack;
    segment(&idle, ACK, 0, 0);

    net_reset();
    c = connect_to(44556); // link reset preserves listener
    segment(&c, ACK, get, sizeof get - 1);
    token = net_receive(request, sizeof request);
    assert(token > 0);
    net_listen(0);
    assert(net_send(token, data, 1, 1) == -M_EIO && !net_output(out, sizeof out, now));
}

int main(void) {
    net_reset();
    addressing();
    tcp();
    puts("SwiftBSD-M ARP, DHCP, ICMP, fragmented HTTP headers, TCP backpressure and retry passed");
}
