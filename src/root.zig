//! A general purpose allocator inspired by mimalloc, written in pure Zig.
//!
//! Like `std.heap.smp_allocator` this is a process-wide singleton.
//!
//! ## Layout
//!
//! Memory is mapped in 4 MiB aligned segments. A segment is split in pages of
//! equal length, and a page serves blocks of a single size class. Masking a
//! block address finds the segment header, which holds all page metadata.
//! Anything above `block_size_max` is mapped directly.
//!
//! ## Ownership
//!
//! A segment belongs to one heap until it is unmapped, and a block always
//! returns to the page it came from. This is what bounds memory when one
//! thread allocates and another one frees.
//!
//! Like in mimalloc a heap belongs to one thread, which is why allocating
//! and freeing on the same thread need no atomic operation at all.
//!
//! Zig has no portable thread exit hook, so a heap is not abandoned when its
//! thread exits. Instead a thread without a heap looks for one whose owner is
//! gone, see `ownerAlive`, and takes it over with everything in it. Only when
//! there is none a new heap is created.
//!
//! ## Freeing
//!
//! The owner of the heap puts a block on `Page.free`. Any other thread pushes
//! it on the atomic `Page.remote_free`, which never waits.
//!
//! Full pages leave the queue of their size class, so allocation never scans
//! them. The first remote free into a full page clears `full_bit` and thereby
//! becomes the only one responsible for handing the page back to its heap,
//! through `Heap.delayed`.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Alignment = std.mem.Alignment;
const Allocator = std.mem.Allocator;
const PageAllocator = std.heap.PageAllocator;
const page_allocator = std.heap.page_allocator;
const native_os = builtin.os.tag;
const linux = std.os.linux;
const windows = std.os.windows;
const is_wasm = builtin.cpu.arch.isWasm();

comptime {
    if (is_wasm and !builtin.single_threaded) {
        @compileError("mimalloc: Wasm threads are not supported");
    }
}

/// Where threads cannot be probed, which are all targets that link libc, a
/// destructor releases the heap instead.
const exit_hook = !builtin.single_threaded and builtin.link_libc and
    native_os != .linux and native_os != .windows;

const segment_size: usize = 4 * 1024 * 1024;
const small_page_shift = 16;
const medium_page_shift = 19;
const small_size_max: u32 = 8 * 1024;
const block_size_max: u32 = 64 * 1024;

const word_size = 8;
const bin_count = binFromSize(block_size_max) + 1;

/// Set in `Page.remote_free` when the page is full and no remote free
/// happened since. Block addresses always leave this bit clear.
const full_bit: usize = 1;

const Block = struct {
    next: ?*Block,
};

/// Extern to keep the fields in this order.
const Page = extern struct {
    // Only the heap owner touches this first cache line.
    free: ?*Block align(64) = null,
    queue_next: ?*Page = null,
    queue_prev: ?*Page = null,
    /// Blocks handed out, including remote frees not collected yet. While
    /// this is not zero the segment cannot be unmapped.
    used: u32 = 0,
    /// Blocks handed out at least once, those beyond were never touched.
    capacity: u32 = 0,
    reserved: u32 = 0,
    block_size: u32 = 0,
    /// Offset of the first block from the start of the segment.
    offset: u32 = 0,
    bin: u8 = 0,
    is_full: bool = false,

    // On a cache line of their own, or else each remote free would take the
    // line away from the owner, which writes `free` for every block.
    /// Pushed to by any thread, emptied by the heap owner only. Taking the
    /// whole list at once is what makes it immune to ABA.
    remote_free: std.atomic.Value(usize) align(64) = .init(0),
    /// Link in `Heap.delayed`.
    delayed_next: ?*Page = null,

    fn pop(page: *Page) ?*Block {
        assert(page.used <= page.capacity);
        assert(page.capacity <= page.reserved);
        if (page.free) |block| {
            @branchHint(.likely);
            page.free = block.next;
            page.used += 1;
            return block;
        }
        if (page.capacity == page.reserved) return null;

        const base = @intFromPtr(Segment.fromAddress(@intFromPtr(page)));
        const offset = page.offset +
            @as(usize, page.capacity) * page.block_size;
        assert(offset + page.block_size <= segment_size);
        page.capacity += 1;
        page.used += 1;
        return @ptrFromInt(base + offset);
    }

    /// Moves remote frees to the free list.
    fn collect(page: *Page) void {
        assert(!page.is_full);
        if (page.remote_free.load(.monotonic) == 0) return;
        const word = page.remote_free.swap(0, .acquire);
        assert(word & full_bit == 0);

        const head: *Block = @ptrFromInt(word);
        var tail = head;
        var count: u32 = 1;
        while (tail.next) |next| : (count += 1) {
            assert(count < page.used);
            tail = next;
        }
        assert(count <= page.used);
        tail.next = page.free;
        page.free = head;
        page.used -= count;
    }

    /// Fails when a remote free came in, in which case the page is not full.
    fn markFull(page: *Page) bool {
        assert(!page.is_full);
        assert(page.free == null);
        assert(page.used == page.reserved);
        // Pairs with the acquire in `freeRemote`: whoever clears the bit writes
        // `delayed_next`, which must not race with our last read of it.
        if (page.remote_free.cmpxchgStrong(
            0,
            full_bit,
            .release,
            .monotonic,
        ) != null) return false;
        page.is_full = true;
        return true;
    }

    /// Fails when a remote free came in, in which case that thread hands the
    /// page back through `Heap.delayed`.
    fn unmarkFull(page: *Page) bool {
        assert(page.is_full);
        assert(page.free != null);
        if (page.remote_free.cmpxchgStrong(
            full_bit,
            0,
            .monotonic,
            .monotonic,
        ) != null) return false;
        page.is_full = false;
        return true;
    }
};

const PageKind = enum {
    small,
    medium,

    fn fromBlockSize(block_size: u32) PageKind {
        assert(block_size >= word_size);
        assert(block_size <= block_size_max);
        return if (block_size <= small_size_max) .small else .medium;
    }

    fn pageShift(kind: PageKind) u5 {
        return switch (kind) {
            .small => small_page_shift,
            .medium => medium_page_shift,
        };
    }

    fn maskAll(kind: PageKind) u64 {
        const page_count = segment_size >> kind.pageShift();
        assert(page_count > 0);
        assert(page_count <= 64);
        return @as(u64, std.math.maxInt(u64)) >> @intCast(64 - page_count);
    }
};

/// Header at the start of each segment. It overlaps the first page, which
/// has room for fewer blocks as a consequence.
const Segment = struct {
    heap: *Heap,
    kind: PageKind,
    /// One bit for each page which is not in use.
    pages_free: u64,
    /// Links in `Heap.segments`, for segments with free pages.
    next: ?*Segment,
    prev: ?*Segment,
    pages: [segment_size >> small_page_shift]Page,

    comptime {
        // The header must leave room for a block in the first small page.
        assert(@sizeOf(Segment) + small_size_max <= 1 << small_page_shift);
        assert(@sizeOf(Page) == 128);
    }

    fn fromAddress(address: usize) *Segment {
        assert(address >= segment_size);
        return @ptrFromInt(address & ~(segment_size - 1));
    }

    fn pageOf(segment: *Segment, block: *const Block) *Page {
        const offset = @intFromPtr(block) - @intFromPtr(segment);
        assert(offset >= @sizeOf(Segment));
        assert(offset < segment_size);
        const page = &segment.pages[offset >> segment.kind.pageShift()];
        assert((offset - page.offset) % page.block_size == 0);
        return page;
    }

    /// Hands out an unused page, initialized for blocks of `bin`.
    fn pageTake(segment: *Segment, bin: u8) *Page {
        assert(segment.pages_free != 0);
        const block_size = sizeFromBin(bin);
        assert(segment.kind == PageKind.fromBlockSize(block_size));

        const index: u32 = @ctz(segment.pages_free);
        segment.pages_free &= segment.pages_free - 1;

        const page_size = @as(u32, 1) << segment.kind.pageShift();
        const page_start = index * page_size;
        // Aligned to the largest power of two dividing the block size, this
        // is what makes all blocks of the page aligned.
        const block_align = @as(u32, 1) << @intCast(@ctz(block_size));
        const offset = std.mem.alignForward(
            u32,
            @max(page_start, @sizeOf(Segment)),
            block_align,
        );
        const page = &segment.pages[index];
        page.* = .{
            .bin = bin,
            .block_size = block_size,
            .offset = offset,
            .reserved = @divFloor(
                page_start + page_size - offset,
                block_size,
            ),
        };
        assert(page.reserved > 0);
        return page;
    }

    fn pageReturn(segment: *Segment, page: *Page) void {
        assert(page.used == 0);
        assert(page.remote_free.load(.monotonic) == 0);
        const index = @divExact(
            @intFromPtr(page) - @intFromPtr(&segment.pages),
            @sizeOf(Page),
        );
        const bit = @as(u64, 1) << @intCast(index);
        assert(segment.pages_free & bit == 0);
        segment.pages_free |= bit;
    }
};

const Heap = struct {
    _: void align(std.atomic.cache_line) = {},

    /// Pages which might have a block to give, for each size class. An empty
    /// queue holds `page_empty`, which saves the fast path a null check.
    queues: [bin_count]*Page = @splat(&page_empty),
    /// Segments with free pages, for each page kind.
    segments: std.enums.EnumArray(PageKind, ?*Segment) = .initFill(null),
    /// Link in `heaps`, constant once published.
    next: ?*Heap = null,

    /// Thread id of the owner in the low half, zero when there is none. The
    /// high half counts the owners so far, so that taking over a heap fails
    /// when it is based on a stale read.
    owner: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),
    /// Process id of the owner, only meaningful on Linux.
    pid: std.atomic.Value(i32) = .init(0),
    /// Formerly full pages with remote frees. Pushed to by any thread.
    delayed: std.atomic.Value(?*Page) = .init(null),

    fn alloc(heap: *Heap, bin: u8) ?*Block {
        assert(bin > 0);
        assert(bin < bin_count);
        if (heap.queues[bin].pop()) |block| {
            @branchHint(.likely);
            return block;
        }
        return allocSlow(heap, bin);
    }

    fn allocSlow(heap_or_empty: *Heap, bin: u8) ?*Block {
        @branchHint(.cold);
        const heap = if (heap_or_empty == &heap_empty)
            heapAcquire() orelse return null
        else
            heap_or_empty;
        heap.delayedDrain();
        // Each iteration returns or removes the page, except when a remote
        // free wins the race with `markFull`: then the next one returns.
        while (heap.queueHead(bin)) |page| {
            page.collect();
            if (page.pop()) |block| return block;
            if (page.markFull()) heap.queueRemove(page);
        }
        const page = heap.pageFresh(bin) orelse return null;
        heap.queuePush(page);
        const block = page.pop();
        assert(block != null);
        return block;
    }

    /// For the owner of the heap.
    fn freeLocal(heap: *Heap, page: *Page, block: *Block) void {
        assert(page.used > 0);
        assert(page.used <= page.capacity);
        block.next = page.free;
        page.free = block;
        page.used -= 1;

        if (page.is_full) {
            @branchHint(.unlikely);
            if (!page.unmarkFull()) {
                // The pending remote free keeps the page alive.
                assert(page.used > 0);
                return;
            }
            heap.queuePush(page);
        }
        if (page.used == 0) heap.pageEmptied(page);
    }

    /// For any other thread, never waits. Once the block is pushed
    /// the page may be unmapped at any time, unless it was full: then it
    /// stays until the owner finds it in `delayed`.
    fn freeRemote(heap: *Heap, page: *Page, block: *Block) void {
        assert(@intFromPtr(block) & full_bit == 0);
        var word = page.remote_free.load(.monotonic);
        while (true) {
            block.next = @ptrFromInt(word & ~full_bit);
            word = page.remote_free.cmpxchgWeak(
                word,
                @intFromPtr(block),
                .acq_rel,
                .monotonic,
            ) orelse break;
        }
        if (word & full_bit == 0) return;

        assert(word == full_bit);
        var head = heap.delayed.load(.monotonic);
        while (true) {
            page.delayed_next = head;
            head = heap.delayed.cmpxchgWeak(
                head,
                page,
                .release,
                .monotonic,
            ) orelse break;
        }
    }

    fn delayedDrain(heap: *Heap) void {
        if (heap.delayed.load(.monotonic) == null) return;
        var next = heap.delayed.swap(null, .acquire);
        while (next) |page| {
            // Read first, because the page can be gone afterwards.
            next = page.delayed_next;
            assert(page.is_full);
            assert(page.used > 0);
            page.is_full = false;
            page.collect();
            heap.queuePush(page);
            if (page.used == 0) heap.pageEmptied(page);
        }
    }

    /// Keeps the last page of a size class, or else a program freeing and
    /// allocating a single block would initialize a page each time.
    fn pageEmptied(heap: *Heap, page: *Page) void {
        assert(page.used == 0);
        assert(!page.is_full);
        if (page.queue_next == null and page.queue_prev == null) return;
        heap.pageRelease(page);
    }

    fn pageRelease(heap: *Heap, page: *Page) void {
        assert(page.used == 0);
        heap.queueRemove(page);

        const segment = Segment.fromAddress(@intFromPtr(page));
        assert(segment.heap == heap);
        const was_exhausted = segment.pages_free == 0;
        segment.pageReturn(page);
        if (was_exhausted) heap.segmentPush(segment);

        if (segment.pages_free != segment.kind.maskAll()) return;
        // Keep one, for the same reason as in `pageEmptied`.
        if (segment.next == null and segment.prev == null) return;
        heap.segmentRemove(segment);
        segmentUnmap(segment);
    }

    fn pageFresh(heap: *Heap, bin: u8) ?*Page {
        assert(heap.queueHead(bin) == null);
        const kind: PageKind = .fromBlockSize(sizeFromBin(bin));
        if (heap.segments.get(kind) == null) {
            heap.collectAll();
            if (heap.segments.get(kind) == null) {
                const segment = segmentMap(heap, kind) orelse return null;
                heap.segmentPush(segment);
            }
        }
        const segment = heap.segments.get(kind).?;
        assert(segment.heap == heap);
        const page = segment.pageTake(bin);
        if (segment.pages_free == 0) heap.segmentRemove(segment);
        return page;
    }

    /// Last resort before asking memory to the operating system. Full pages
    /// are not in the queues, so this is cheap even for large heaps.
    fn collectAll(heap: *Heap) void {
        for (0..bin_count) |bin| {
            var next = heap.queueHead(@intCast(bin));
            while (next) |page| {
                next = page.queue_next;
                assert(!page.is_full);
                page.collect();
                if (page.used == 0) heap.pageRelease(page);
            }
        }
    }

    fn queueHead(heap: *const Heap, bin: u8) ?*Page {
        const page = heap.queues[bin];
        return if (page == &page_empty) null else page;
    }

    fn queuePush(heap: *Heap, page: *Page) void {
        assert(!page.is_full);
        assert(page.queue_next == null);
        assert(page.queue_prev == null);
        page.queue_next = heap.queueHead(page.bin);
        if (page.queue_next) |next| next.queue_prev = page;
        heap.queues[page.bin] = page;
    }

    fn queueRemove(heap: *Heap, page: *Page) void {
        assert(page != &page_empty);
        assert((page.queue_prev == null) == (heap.queues[page.bin] == page));
        if (page.queue_next) |next| next.queue_prev = page.queue_prev;
        if (page.queue_prev) |prev| {
            prev.queue_next = page.queue_next;
        } else {
            heap.queues[page.bin] = page.queue_next orelse &page_empty;
        }
        page.queue_next = null;
        page.queue_prev = null;
    }

    fn segmentPush(heap: *Heap, segment: *Segment) void {
        assert(segment.pages_free != 0);
        assert(segment.next == null);
        assert(segment.prev == null);
        const head = heap.segments.getPtr(segment.kind);
        segment.next = head.*;
        if (head.*) |next| next.prev = segment;
        head.* = segment;
    }

    fn segmentRemove(heap: *Heap, segment: *Segment) void {
        const head = heap.segments.getPtr(segment.kind);
        assert(head.* != null);
        assert((segment.prev == null) == (head.* == segment));
        if (segment.next) |next| next.prev = segment.prev;
        if (segment.prev) |prev| {
            prev.next = segment.next;
        } else {
            head.* = segment.next;
        }
        segment.next = null;
        segment.prev = null;
    }
};

/// Never written to: it has no block to give and no room to make one.
var page_empty: Page = .{};
/// What a thread has before its first allocation. Never written to either.
var heap_empty: Heap = .{};

threadlocal var heap_local: *Heap = &heap_empty;

/// All heaps ever created, which are never unmapped.
var heaps: std.atomic.Value(?*Heap) = .init(null);
var segments_mapped: std.atomic.Value(u32) = .init(0);

/// Segments given back on Wasm, where memory cannot be returned.
var wasm_segments: ?*Segment = null;

fn segmentMap(heap: *Heap, kind: PageKind) ?*Segment {
    const segment: *Segment = if (is_wasm)
        wasmSegmentMap() orelse return null
    else
        @ptrCast(@alignCast(PageAllocator.map(
            segment_size,
            .fromByteUnits(segment_size),
        ) orelse return null));
    assert(@intFromPtr(segment) % segment_size == 0);
    // The pages are initialized when they are taken.
    segment.heap = heap;
    segment.kind = kind;
    segment.pages_free = kind.maskAll();
    segment.next = null;
    segment.prev = null;
    _ = segments_mapped.fetchAdd(1, .monotonic);
    return segment;
}

fn segmentUnmap(segment: *Segment) void {
    assert(segment.pages_free == segment.kind.maskAll());
    assert(segment.next == null);
    assert(segment.prev == null);
    const before = segments_mapped.fetchSub(1, .monotonic);
    assert(before > 0);
    if (is_wasm) {
        segment.next = wasm_segments;
        wasm_segments = segment;
        return;
    }
    const bytes: [*]align(std.heap.page_size_min) u8 =
        @ptrCast(@alignCast(segment));
    PageAllocator.unmap(bytes[0..segment_size]);
}

fn wasmSegmentMap() ?*Segment {
    if (wasm_segments) |segment| {
        wasm_segments = segment.next;
        return segment;
    }
    const wasm_page_size = 64 * 1024;
    const pages = segment_size / wasm_page_size;
    // Memory grows in steps much smaller than a segment and others grow it
    // too, so the end of it is aligned only by chance. A segment at address
    // zero would be a null pointer.
    const current = @wasmMemorySize(0);
    const first = std.mem.alignForward(usize, @max(current, 1), pages);
    const index = @wasmMemoryGrow(0, first - current + pages);
    if (index == -1) return null;
    // Single threaded, so nobody grew the memory in between.
    assert(index == current);
    return @ptrFromInt(first * wasm_page_size);
}

fn threadId() u32 {
    return switch (native_os) {
        // Not `std.Thread.getCurrentId`: its cache is stale after a fork.
        .linux => @bitCast(linux.gettid()),
        .windows => windows.GetCurrentThreadId(),
        else => 1,
    };
}

/// Whether the thread `tid`, which owns `heap`, might still be running.
/// Wrongly answering yes only delays the reuse of the heap.
fn ownerAlive(heap: *const Heap, tid: u32, tid_self: u32, pid_self: i32) bool {
    assert(tid != 0);
    switch (native_os) {
        .linux => {
            // After a fork the thread ids of the parent mean nothing, and
            // the only thread left got a new one while keeping its heap.
            if (heap.pid.load(.monotonic) != pid_self) return true;
            // Ids are reused, so the former owner of our id is dead.
            if (tid == tid_self) return false;
            const result = linux.tgkill(pid_self, @bitCast(tid), @enumFromInt(0));
            return linux.errno(result) != .SRCH;
        },
        .windows => {
            if (tid == tid_self) return false;
            const ntdll = windows.ntdll;
            var handle: windows.HANDLE = undefined;
            const status = ntdll.NtOpenThread(
                &handle,
                .{ .STANDARD = .{ .SYNCHRONIZE = true } },
                &.{ .ObjectName = null },
                &.{ .UniqueProcess = null, .UniqueThread = @ptrFromInt(tid) },
            );
            if (status == .INVALID_CID) return false;
            if (status != .SUCCESS) return true;
            defer _ = ntdll.NtClose(handle);
            // The id of an exited thread stays valid while someone holds a
            // handle to it. An exited thread is signaled: no timeout then.
            const timeout: windows.LARGE_INTEGER = 0;
            return ntdll.NtWaitForSingleObject(handle, .FALSE, &timeout) != .SUCCESS;
        },
        // `exitHook` clears the owner.
        else => return true,
    }
}

/// ThreadSanitizer cannot know that the former owner of a heap is dead. So
/// an owner releases the heap after each operation, as if it were a lock,
/// and the next owner acquires it once. Two living owners are still reported.
const tsan = struct {
    extern fn __tsan_acquire(address: *anyopaque) void;
    extern fn __tsan_release(address: *anyopaque) void;

    inline fn acquire(heap: *Heap) void {
        if (builtin.sanitize_thread) __tsan_acquire(heap);
    }

    inline fn release(heap: *Heap) void {
        if (builtin.sanitize_thread) __tsan_release(heap);
    }
};

/// Gives the calling thread a heap: one without a living owner, or else a new
/// one.
fn heapAcquire() ?*Heap {
    @branchHint(.cold);
    assert(heap_local == &heap_empty);
    const tid_self = threadId();
    const pid_self: i32 = if (native_os == .linux) linux.getpid() else 0;
    assert(tid_self != 0);

    // shortcut: probes every heap in use, which is one system call each on
    // Linux and three on Windows. Keep a list of candidates if programs with
    // thousands of threads start them too slowly.
    var next = heaps.load(.acquire);
    const heap = while (next) |heap| : (next = heap.next) {
        const word = heap.owner.load(.monotonic);
        const tid: u32 = @truncate(word);
        if (tid != 0 and ownerAlive(heap, tid, tid_self, pid_self)) continue;
        const word_new = ((word >> 32) + 1) << 32 | tid_self;
        if (heap.owner.cmpxchgStrong(
            word,
            word_new,
            .acquire,
            .monotonic,
        ) == null) {
            heap.pid.store(pid_self, .monotonic);
            break heap;
        }
    } else heapCreate(tid_self, pid_self) orelse return null;

    tsan.acquire(heap);
    heap_local = heap;
    if (exit_hook) exitHookArm(heap);
    return heap;
}

fn heapCreate(tid_self: u32, pid_self: i32) ?*Heap {
    const bytes = page_allocator.rawAlloc(
        @sizeOf(Heap),
        .of(Heap),
        @returnAddress(),
    ) orelse return null;
    const heap: *Heap = @ptrCast(@alignCast(bytes));
    heap.* = .{};
    heap.owner.store(tid_self, .monotonic);
    heap.pid.store(pid_self, .monotonic);

    var head = heaps.load(.monotonic);
    while (true) {
        heap.next = head;
        head = heaps.cmpxchgWeak(
            head,
            heap,
            .release,
            .monotonic,
        ) orelse break;
    }
    return heap;
}

var exit_key: std.c.pthread_key_t = undefined;
var exit_key_once: std.c.pthread_once_t = std.c.PTHREAD_ONCE_INIT;

fn exitKeyCreate() callconv(.c) void {
    // On failure heaps are never released, and each thread makes a new one.
    _ = std.c.pthread_key_create(&exit_key, exitHook);
}

fn exitHookArm(heap: *Heap) void {
    _ = std.c.pthread_once(&exit_key_once, exitKeyCreate);
    _ = std.c.pthread_setspecific(exit_key, heap);
}

fn exitHook(pointer: *anyopaque) callconv(.c) void {
    const heap: *Heap = @ptrCast(@alignCast(pointer));
    // Destructors running after this one may allocate: then the thread
    // acquires a heap again and this runs once more.
    heap_local = &heap_empty;
    const word = heap.owner.load(.monotonic);
    heap.owner.store(((word >> 32) + 1) << 32, .release);
}

/// The smallest size class which fits `size`. Four classes for each power of
/// two, which limits internal fragmentation to 20%, after the first eight
/// classes which are one word apart.
fn binFromSize(size: u32) u8 {
    assert(size > 0);
    assert(size <= block_size_max);
    const last = @divFloor(size - 1, word_size);
    // Without branches, because sizes are too random to predict them. From
    // five words on the classes follow one formula, which gives the first
    // four the numbers of the next four.
    const log2 = std.math.log2_int(u32, last | 4);
    const quarter = (last >> (log2 - 2)) & 3;
    const linear = @as(u32, @intFromBool(last < 4)) * 4;
    return @intCast(@as(u32, log2) * 4 + quarter - 3 - linear);
}

fn sizeFromBin(bin: u8) u32 {
    assert(bin > 0);
    assert(bin < bin_count);
    if (bin <= 8) return @as(u32, bin) * word_size;
    const log2: u5 = @intCast(@divFloor(bin + 3, 4));
    const quarter: u32 = (bin + 3) % 4;
    return ((5 + quarter) << (log2 - 2)) * word_size;
}

/// Returns null when the allocation is too large for a page.
fn binFromRequest(len: usize, alignment: Alignment) ?u8 {
    assert(len > 0);
    if (len > block_size_max) return null;
    if (alignment.toByteUnits() > block_size_max) return null;
    // A multiple of the alignment always gets a block size which is one too.
    const bin = binFromSize(@intCast(alignment.forward(len)));
    assert(alignment.check(sizeFromBin(bin)));
    return bin;
}

pub const allocator: Allocator = .{ .ptr = undefined, .vtable = &vtable };

pub const vtable: Allocator.VTable = .{
    .alloc = alloc,
    .resize = resize,
    .remap = remap,
    .free = free,
};

fn alloc(
    _: *anyopaque,
    len: usize,
    alignment: Alignment,
    return_address: usize,
) ?[*]u8 {
    const bin = binFromRequest(len, alignment) orelse {
        @branchHint(.unlikely);
        return page_allocator.rawAlloc(len, alignment, return_address);
    };
    const block = heap_local.alloc(bin) orelse return null;
    tsan.release(heap_local);
    assert(alignment.check(@intFromPtr(block)));
    return @ptrCast(block);
}

fn resize(
    _: *anyopaque,
    memory: []u8,
    alignment: Alignment,
    len_new: usize,
    return_address: usize,
) bool {
    const bin_old = binFromRequest(memory.len, alignment);
    const bin_new = binFromRequest(len_new, alignment);
    if (bin_old != null or bin_new != null) return bin_old == bin_new;
    return page_allocator.rawResize(memory, alignment, len_new, return_address);
}

fn remap(
    _: *anyopaque,
    memory: []u8,
    alignment: Alignment,
    len_new: usize,
    return_address: usize,
) ?[*]u8 {
    const bin_old = binFromRequest(memory.len, alignment);
    const bin_new = binFromRequest(len_new, alignment);
    if (bin_old != null or bin_new != null) {
        return if (bin_old == bin_new) memory.ptr else null;
    }
    return page_allocator.rawRemap(memory, alignment, len_new, return_address);
}

fn free(
    _: *anyopaque,
    memory: []u8,
    alignment: Alignment,
    return_address: usize,
) void {
    const bin = binFromRequest(memory.len, alignment) orelse {
        @branchHint(.unlikely);
        return page_allocator.rawFree(memory, alignment, return_address);
    };
    const block: *Block = @ptrCast(@alignCast(memory.ptr));
    const segment = Segment.fromAddress(@intFromPtr(block));
    const page = segment.pageOf(block);
    assert(page.bin == bin);

    const heap = segment.heap;
    if (heap == heap_local) {
        @branchHint(.likely);
        heap.freeLocal(page, block);
        return tsan.release(heap);
    }
    heap.freeRemote(page, block);
}

test {
    _ = @import("test.zig");
}

test "size classes" {
    var bin_previous: u8 = 1;
    for (1..block_size_max + 1) |size_usize| {
        const size: u32 = @intCast(size_usize);
        const bin = binFromSize(size);
        const block_size = sizeFromBin(bin);
        try std.testing.expect(block_size >= size);
        try std.testing.expect(bin == bin_previous or bin == bin_previous + 1);
        if (bin > 1) try std.testing.expect(sizeFromBin(bin - 1) < size);
        if (size > 64) try std.testing.expect((block_size - size) * 5 <= block_size);
        bin_previous = bin;
    }
    try std.testing.expectEqual(bin_count - 1, bin_previous);
}

/// For tests. Segments kept for reuse are included.
pub fn segmentsMapped() u32 {
    return segments_mapped.load(.monotonic);
}
