# Native UFS write concurrency boundary

`VirtQueue.request` can reserve two block heads, each with its own header,
payload and status descriptor. It rejects a third head until both complete,
even when head 3 completes before head 0. Completion order does not determine
buffer ownership. The queue test exercises both read and write heads.

`VirtioBlock.Driver.issue` still submits one write at a time. Its singleton
device, queue and DMA payload must not be called simultaneously by APs. The
same restriction applies to the global `NativeFiles` registry and sector cache.

An inode lock alone cannot permit concurrent `UFS2.write` calls. Every
`UFS2.update` marks the shared superblock dirty, flushes, writes data and
inode metadata, then flushes and marks that superblock clean. Two independent
updates would race those transitions and their checksums even if their data
sectors differ.

The next data I/O cut needs BSP prepared sector ranges, nonoverlapping
per-request DMA buffers, and completion ownership. A BSP transaction
coordinator must hold the dirty interval across all submitted data writes,
then commit inode/group metadata and the clean superblock in durable order.
Failure and power-cut tests must leave the volume fsck recoverable before
native writes are submitted from APs.
