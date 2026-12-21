// Single-peer USB Ethernet. The console task serializes all these operations.
#pragma once

struct net_stats { unsigned rx, tx, arp, dhcp, ping, syn, requests, retries; };
extern struct net_stats net_stats;

// Link reset clears queued frames and TCP, preserving listener and statistics.
// Input and output are whole Ethernet frames without an FCS. Time is ms.
void net_reset(void);
void net_input(const unsigned char *frame, unsigned n, unsigned now);
unsigned net_output(unsigned char *dst, unsigned capacity, unsigned now);

// A listener on TCP/80. Each token covers one request and its response.
// Receive returns 0 if idle, else a positive token and a NUL-terminated header.
// Send copies up to 1024 bytes or returns -M_EAGAIN for backpressure. Mark
// the last chunk final to close after delivery. Negative errors use mabi.h.
void net_listen(int enabled);
int net_receive(unsigned char *dst, unsigned capacity);
int net_send(unsigned token, const unsigned char *data, unsigned size, int final);
