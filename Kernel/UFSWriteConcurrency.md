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

## Block requests

[The block driver](VirtioBlock.swift) reserves three descriptors per CPU.
Each CPU owns a header, a status byte, a 128 KiB transfer buffer and a
64 KiB staging buffer for UFS group writes. No user
pointer goes into the ring. A ticket protects submission, notification,
reaping and the completion table. The CPU copying data or waiting between
polls holds no ring ticket. Any CPU can reap a completion. The used ID
selects the owner, whose expected length and status must both match.
Failures disconnect the device before its buffers can be recycled.

Legacy requests and independent chains use different directory phases.
[VirtQueue](Virtio.swift) also rejects attempts to mix them in flight.
AHCI and NVMe still use the original driver path.

The UFS read cache admits simultaneous hits. A writer invalidates before
submission. A miss can fill the cache only if it began with no writes in
flight and its generation did not change during I/O. Cache ownership never
spans a request to the device.

## UFS durability

Each admitted writer to an existing sector-aligned range in one filesystem
block copies its bytes into its own staging buffer and offers its inode,
offset and length. One of these writers checks the superblock, inode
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
4. Flush the metadata, write the clean superblock and flush again. Release
   the callers only after the commit succeeds.

The group gives the filesystem a single dirty interval. An interruption
can leave a subset of data writes on disk. Once the dirty transition has
started, failure stops further group commits and returns an I/O error.
Allocation, partial sectors and writes crossing a block boundary take
exclusive ownership of the volume. VM work can continue on another CPU.

## ZFS

Readers take a shared volume grant, use private mutable node caches and
share a stable replay index. The sector cache can serve committed blocks
and published log records. Tail validation and read-back verification
always use device I/O. Rotation tests bypass this cache.

One writer at a time appends to the pool's single intent log. The volume
grant protects publication of the record index. Growth of the index
reserves physical memory under the VM frame allocator ticket. This does
not change the disk format, log capacity or checkpoint procedure.

## Tests

`make test-virtqueue test-virtio-block test-ufs2` exercises the host-side
drivers and filesystem. `python3 Tests/ufs.py arm64 --accel hvf` creates
real FreeBSD volumes and exercises failures at every grouped write and
flush boundary. See [the native SMP benchmark](../Docs/SMP.md#native-io-and-private-mappings)
for the live guest tests and cold checks.
