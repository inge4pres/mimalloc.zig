const std = @import("std");
const builtin = @import("builtin");
const mimalloc = @import("root.zig");
const gpa = mimalloc.allocator;
const testing = std.testing;

test "std allocator suite" {
    try std.heap.testAllocator(gpa);
    try std.heap.testAllocatorAligned(gpa);
    try std.heap.testAllocatorLargeAlignment(gpa);
    try std.heap.testAllocatorAlignedShrink(gpa);
}

test "every alignment is honored" {
    for (0..21) |log2| {
        const alignment: std.mem.Alignment = @fromBackingInt(@intCast(log2));
        for ([_]usize{ 1, 7, 100, 2049, 9000, 65536, 65537, 300_000, 524_288, 524_289 }) |len| {
            var pointers: [9][*]u8 = undefined;
            for (&pointers) |*p| {
                p.* = gpa.rawAlloc(len, alignment, 0).?;
                try testing.expect(alignment.check(@intFromPtr(p.*)));
                @memset(p.*[0..len], 0xaa);
            }
            for (pointers) |p| gpa.rawFree(p[0..len], alignment, 0);
        }
    }
}

test "empty segments go back to the operating system" {
    const before = mimalloc.segmentsMapped();
    const blocks = try testing.allocator.alloc([]u8, 64 * 1024);
    defer testing.allocator.free(blocks);
    for (blocks) |*block| block.* = try gpa.alloc(u8, 1024);
    // 64 MiB are 16 segments, less what earlier tests left free in theirs.
    try testing.expect(mimalloc.segmentsMapped() >= before + 8);
    for (blocks) |block| gpa.free(block);
    try testing.expect(mimalloc.segmentsMapped() <= before + 1);
}

const Ring = struct {
    slots: [64]std.atomic.Value(?[*]u8) = @splat(.init(null)),

    fn consume(ring: *Ring, count: usize, len: usize) void {
        for (0..count) |i| {
            const slot = &ring.slots[i % ring.slots.len];
            const p = while (true) {
                if (slot.swap(null, .acquire)) |p| break p;
                std.Thread.yield() catch {};
            };
            gpa.free(p[0..len]);
        }
    }
};

// https://codeberg.org/ziglang/zig/issues/36969
test "one thread allocates and another one frees" {
    if (builtin.single_threaded) return error.SkipZigTest;
    for ([_]usize{ 16, 400, 3000, 20000 }) |len| {
        const before = mimalloc.segmentsMapped();
        const count = 100_000;
        var ring: Ring = .{};
        const thread = try std.Thread.spawn(
            .{},
            Ring.consume,
            .{ &ring, count, len },
        );
        for (0..count) |i| {
            const block = try gpa.alloc(u8, len);
            const slot = &ring.slots[i % ring.slots.len];
            while (slot.load(.monotonic) != null) std.Thread.yield() catch {};
            slot.store(block.ptr, .release);
        }
        thread.join();
        // At most 65 blocks are alive, which is less than one segment.
        try testing.expect(mimalloc.segmentsMapped() <= before + 2);
    }
}

fn churn(index: usize) void {
    var blocks: [32][]u8 = undefined;
    for (&blocks, 0..) |*block, i| {
        block.* = gpa.alloc(u8, 64 + 64 * ((index + i) % 8)) catch
            @panic("OOM");
        @memset(block.*, 1);
    }
    for (blocks) |block| gpa.free(block);
}

test "threads come and go" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const before = mimalloc.segmentsMapped();
    for (0..2000) |round| {
        var threads: [3]std.Thread = undefined;
        for (&threads, 0..) |*thread, i| {
            thread.* = try std.Thread.spawn(.{}, churn, .{round + i});
        }
        for (threads) |thread| thread.join();
    }
    const cpu_count = try std.Thread.getCpuCount();
    try testing.expect(mimalloc.segmentsMapped() <= before + cpu_count);
}

/// The first bytes of each block describe it, the others repeat `fill`.
const Tagged = struct {
    len: u32,
    log2: u8,
    fill: u8,

    fn create(random: std.Random) *Tagged {
        // Mostly small, with some medium and large ones.
        const len_max = @as(u32, 64) << random.uintLessThan(u5, 12);
        const len = random.intRangeAtMost(u32, @sizeOf(Tagged), len_max);
        const log2 = random.intRangeAtMost(u8, 2, 13);
        const fill = random.int(u8);
        const bytes = gpa.rawAlloc(len, @fromBackingInt(@intCast(log2)), 0) orelse
            @panic("OOM");
        if (@intFromPtr(bytes) % (@as(usize, 1) << @intCast(log2)) != 0)
            @panic("misaligned");
        @memset(bytes[0..len], fill);
        const tagged: *Tagged = @ptrCast(@alignCast(bytes));
        tagged.* = .{ .len = len, .log2 = log2, .fill = fill };
        return tagged;
    }

    fn destroy(tagged: *Tagged) void {
        const header = tagged.*;
        const bytes = @as([*]u8, @ptrCast(tagged))[0..header.len];
        for (bytes[@sizeOf(Tagged)..]) |byte| {
            if (byte != header.fill) @panic("corrupted block");
        }
        // Makes overlapping blocks more likely to be noticed.
        @memset(bytes, ~header.fill);
        gpa.rawFree(bytes, @fromBackingInt(@intCast(header.log2)), 0);
    }
};

fn stress(shared: []std.atomic.Value(?*Tagged), seed: u64) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    for (0..100_000) |_| {
        const slot = &shared[random.uintLessThan(usize, shared.len)];
        const new = if (random.boolean()) Tagged.create(random) else null;
        if (slot.swap(new, .acq_rel)) |old| old.destroy();
    }
}

test "stress with more threads than heaps" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var shared: [1024]std.atomic.Value(?*Tagged) = @splat(.init(null));
    var threads: [40]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| {
        thread.* = try std.Thread.spawn(.{}, stress, .{ &shared, i });
    }
    for (threads) |thread| thread.join();
    for (&shared) |*slot| {
        if (slot.load(.monotonic)) |tagged| tagged.destroy();
    }
}
