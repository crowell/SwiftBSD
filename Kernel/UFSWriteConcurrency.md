# Native file I/O on multiple CPUs

## Ownership

A worker handling a syscall keeps its installed VM and takes a shared
directory grant. Under the file metadata ticket it validates the open
description and claims the underlying inode number. The claim includes
aliases reached by other descriptors. It lasts until the worker has
published the new file metadata and, for a sequential transfer, advanced
the shared offset. The worker checks all user pages before copying data.

This path covers regular native files, resident buffers up to 128 KiB and
a VirtIO queue with at least twelve descriptors. Append operations resolve
EOF under the same claim as other writes. Complex cases
such as mapped or watched files, writes through hard links, pending
asynchronous requests and nonresident buffers can return to exclusive
dispatch. A caller can retry only before the first side effect.

For UFS files of at most 256 bytes, a single thread with a private
descriptor table can read a copy made under the directory writer. A
sequential read also needs exclusive ownership of its open description.
Before copying to user memory, the worker checks a generation counter.
Every UFS write submission and every new shared file mapping advances
the counter. Scheduling another process leaves the copy valid. Files with
existing shared mappings are ineligible because stores can bypass disk I/O.

## Write buffering

Each CPU can buffer one contiguous range of ordinary writes in a
512 KiB aligned file window. The four buffers occupy 2 MiB of the
existing 4 MiB block device arena. The kernel copies at most 128 KiB
from user space per call.
All source pages must be resident. An in-place range must fit inside a
file larger than 256 bytes. On UFS it must cover whole sectors inside
one allocated block.

A growing range starts exactly at the committed EOF. The owner includes
the pending length when resolving append offsets and clipping reads.
A tiny file snapshot expires when the kernel accepts the first append.
The next interval uses the size after the preceding commit.

UFS validates the old pointer tree and checks free maps for enough whole
blocks to grow four full intervals, including up to two new indirect
tables at each level per CPU. A direct allocation encountering such a
reservation retries after exclusive dispatch drains the intervals.
ZFS reserves both log slots and replay index memory for one full interval
per CPU. Direct writes preserve this reserve. Near capacity the ordinary
path can still spend all remaining space after draining the intervals.

The kernel copies the bytes before returning to the application. The
interval can grow in either direction within that window.
A later write replaces overlapping bytes. A gap forces a commit, so the
kernel never writes uninitialized bytes between two requests.

A pending interval reserves the inode across calls. Another CPU trying
to use that inode must retry under the directory writer. The owning CPU
drains the buffer before a read through any alias of that inode. It can
read a separate archive while accumulating writes to the extracted file.
A stat, seek or sync on the owning CPU still drains pending data. The scheduler drains all pending intervals before exclusive
dispatch, including close, fork, truncate, mapping, exit and reboot.
This bounds the lifetime of buffered data to a scheduling interval.
It can also put disk latency on the scheduler during a handoff.

`O_SYNC` and `O_DSYNC` bypass the buffer. `fsync` and `fdatasync` wait
for the commit. If that commit was for the requested inode, its final
barrier satisfies the sync. Otherwise the kernel issues a device flush.
A failed or short writeback disables writes to the root and latches an
I/O error for later syncs. Unsynced data in memory can be lost on power
failure. No writeback changes the ordering of a UFS commit or a ZFS log
append.

## Block requests

[The block driver](VirtioBlock.swift) reserves three descriptors per CPU.
Each CPU owns a header, a status byte, a 128 KiB transfer buffer and a
64 KiB staging buffer for UFS group writes. No user
pointer goes into the ring. A ticket protects submission, notification,
reaping and the completion table. The CPU copying data or waiting between
polls holds no ring ticket. Any CPU can reap a completion. The used ID
selects the owner, whose expected length and status must both match.
Failures disconnect the device before its buffers can be recycled.

Legacy requests and independent chains cannot mix in flight.
[VirtQueue](Virtio.swift) checks this on each submission. A ZFS writer
can use three additional read chains on a sufficiently large queue. The
writer owns the scratch space between the CPU buffers and UFS staging
buffers until all three reads have completed and it has copied the data.
AHCI and NVMe still use the original driver path.

The UFS read cache admits simultaneous hits. A writer invalidates before
submission. A completed write of at most 64 KiB repopulates
the affected sectors. A miss can fill the cache only if it began with no writes in
flight and its generation did not change during I/O. Cache ownership never
spans a request to the device.

## UFS durability

UFS checks each logical block and its allocation bits before writing.
Physically consecutive sectors share a request up to the transport
limit of 128 KiB on the native root. A gap, a partial sector or the
device limit ends a request. This leaves the metadata barriers in place.

When ARM64 reports CRC32 support, the kernel computes UFS metadata
checksums with CRC32C instructions. The software implementation remains
available for other CPUs and for unusual input sizes.

Each writer copies a sector-aligned range from a single filesystem block
into its own staging buffer and offers its inode, offset and length. One of these writers checks the superblock, inode
generations, allocation maps and physical ranges. It picks disjoint
overwrites from the waiting requests. A lone writer proceeds immediately.
Other writers wait for a change in the commit generation without competing
for the queue ticket.

1. Write and flush the dirty superblock.
2. Publish one descriptor chain per approved CPU and notify the device
   once for the group. Wait for all the payload completions, then flush the
   data. A device error disconnects the ring and fails the group.
3. Update inode times, revision counters and checksums in order. Re-read
   the inode sector for each update because adjacent inodes can share it.
4. Flush the metadata. On the installed VirtIO root, keep the latest
   checksummed clean superblock in memory while the disk stays dirty.
   Other transports immediately write and flush the clean superblock.

The next edit consumes the pending clean image before changing disk
bytes. It can reuse the durable dirty marker. A second edit that fails
leaves no previous clean image to publish. The staged counts are visible
to allocation checks and statfs. On the sixteenth edit or the first
finish or scheduler check after 10 ms, the kernel writes and flushes the
clean image. A sync, synchronous write or normal shutdown also forces
the clean barrier. A power loss while the primary is dirty can require
a foreground FreeBSD fsck before another read/write mount.

The group gives the filesystem a single dirty interval. An interruption
can leave a subset of data writes on disk. Once the dirty transition has
started, failure stops further group commits and returns an I/O error.
Allocation, partial sectors and writes crossing a block boundary take
exclusive ownership of the volume. VM work can continue on another CPU.

## ZFS

Readers take a shared volume grant, use private mutable node caches and
share a stable replay index. The sector cache can serve committed blocks
and published log records. Tail validation and read-back verification
always use device I/O. In one log region the predecessor, up to eight
targets and the blank successor fit in one 80 KiB read. If the queue
has at least 21 descriptors, the writer submits this read alongside
the label and uberblock sectors with one notification. Each response
must match its descriptor, length, status and expected contents before
the write. Smaller queues and other transports issue separate reads.
Rotation tests bypass the cache and use separate validation reads.

One writer at a time appends to the pool's single intent log. The volume
grant protects publication of the record index. Growth of the index
reserves physical memory under the VM frame allocator ticket. This does
not change the disk format, log capacity or checkpoint procedure.

A directory listing records the bounds of the registered children for
up to 64 ZFS directories. Every scan still checks the parent and link
count of each slot. Registering, moving or dropping a name invalidates
the affected directories. Removing a directory also invalidates its own
slot before reuse. The desktop overlay walks the pool whenever it needs
to identify pinned boot entries.

## Tests

`make test-virtqueue test-virtio-block test-ufs2` exercises the host-side
drivers and filesystem. `python3 Tests/ufs.py arm64 --accel hvf` creates
real FreeBSD volumes and exercises failures at every grouped write and
flush boundary. `python3 Tests/zfs_write.py arm64 --accel hvf` tests ZIL
faults, recovery and FreeBSD import. See [the native write benchmarks](../Docs/SMP.md#native-write-performance)
for the live guest tests and cold checks.
