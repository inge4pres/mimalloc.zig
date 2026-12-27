//! usage: bench <smp|mimalloc|c> <local|mixed|handoff|churn|large|build>
//! Prints wall time and peak RSS. Linux only.
//! `c` is the C mimalloc, available when built with -Dmimalloc-c=<sources>.
const std = @import("std");
const mimalloc = @import("mimalloc");
const Allocator = std.mem.Allocator;

const have_c = @import("options").have_c;

extern fn mi_malloc(size: usize) ?[*]u8;
extern fn mi_malloc_aligned(size: usize, alignment: usize) ?[*]u8;
extern fn mi_expand(p: *anyopaque, size: usize) ?*anyopaque;
extern fn mi_free(p: *anyopaque) void;

const c_allocator: Allocator = .{ .ptr = undefined, .vtable = &.{
    .alloc = cAlloc,
    .resize = cResize,
    .remap = cRemap,
    .free = cFree,
} };

fn cAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    if (alignment.toByteUnits() <= 16) return mi_malloc(len);
    return mi_malloc_aligned(len, alignment.toByteUnits());
}

fn cResize(_: *anyopaque, memory: []u8, _: std.mem.Alignment, len: usize, _: usize) bool {
    return mi_expand(memory.ptr, len) != null;
}

fn cRemap(_: *anyopaque, memory: []u8, _: std.mem.Alignment, len: usize, _: usize) ?[*]u8 {
    return if (mi_expand(memory.ptr, len) != null) memory.ptr else null;
}

fn cFree(_: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
    mi_free(memory.ptr);
}

const Workload = enum { local, mixed, handoff, churn, large, build };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.Usage;
    const gpa = if (std.mem.eql(u8, args[1], "smp"))
        std.heap.smp_allocator
    else if (std.mem.eql(u8, args[1], "mimalloc"))
        mimalloc.allocator
    else if (have_c and std.mem.eql(u8, args[1], "c"))
        c_allocator
    else
        return error.Usage;
    const workload = std.meta.stringToEnum(Workload, args[2]) orelse
        return error.Usage;

    const start = std.Io.Timestamp.now(init.io, .awake);
    switch (workload) {
        .local => try spawnAll(8, local, .{gpa}),
        .mixed => {
            const shared = try init.arena.allocator().create(Shared);
            shared.* = @splat(.init(0));
            try spawnAll(8, mixed, .{ gpa, shared });
        },
        .handoff => try handoff(gpa),
        .large => try spawnAll(8, large, .{gpa}),
        .build => try spawnAll(8, build, .{gpa}),
        .churn => for (0..10_000) |_| try spawnAll(3, churn, .{gpa}),
    }
    const elapsed = start.durationTo(.now(init.io, .awake));
    std.debug.print("{s:>8} {s:<8} {d:>6} ms {d:>8} KiB\n", .{
        args[1],
        args[2],
        @as(u64, @intCast(elapsed.toMilliseconds())),
        try peakRssKib(init.io),
    });
}

fn spawnAll(comptime count: usize, comptime f: anytype, args: anytype) !void {
    var threads: [count]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| {
        thread.* = try std.Thread.spawn(.{}, f, .{i} ++ args);
    }
    for (threads) |thread| thread.join();
}

fn randomLen(random: std.Random) usize {
    return random.intRangeAtMost(usize, 16, @as(usize, 32) <<
        random.uintLessThan(u5, 7));
}

/// Each thread frees what it allocated.
fn local(seed: usize, gpa: Allocator) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    var blocks: [4096][]u8 = @splat(&.{});
    for (0..20_000_000) |_| {
        const block = &blocks[random.uintLessThan(usize, blocks.len)];
        gpa.free(block.*);
        block.* = gpa.alloc(u8, randomLen(random)) catch @panic("OOM");
        block.*[0] = 1;
    }
    for (blocks) |block| gpa.free(block);
}

/// Buffers from 16 KiB to 1 MiB, each touched once per 4 KiB.
fn large(seed: usize, gpa: Allocator) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    var blocks: [16][]u8 = @splat(&.{});
    for (0..200_000) |_| {
        const block = &blocks[random.uintLessThan(usize, blocks.len)];
        gpa.free(block.*);
        const len = random.intRangeAtMost(usize, 8 * 1024, @as(usize, 16 * 1024) <<
            random.uintLessThan(u5, 7));
        block.* = gpa.alloc(u8, len) catch @panic("OOM");
        var i: usize = 0;
        while (i < len) : (i += 4096) block.*[i] = 1;
    }
    for (blocks) |block| gpa.free(block);
}

/// Allocates a lot, then frees it all, like building and dropping a tree.
fn build(seed: usize, gpa: Allocator) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    const blocks = gpa.alloc([]u8, 200_000) catch @panic("OOM");
    defer gpa.free(blocks);
    for (0..50) |_| {
        for (blocks) |*block| {
            block.* = gpa.alloc(u8, random.intRangeAtMost(usize, 16, 256)) catch
                @panic("OOM");
            block.*[0] = 1;
        }
        for (blocks) |block| gpa.free(block);
    }
}

const Shared = [32 * 1024]std.atomic.Value(usize);

/// Threads mostly free what others allocated.
fn mixed(seed: usize, gpa: Allocator, shared: *Shared) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    for (0..10_000_000) |_| {
        const len = randomLen(random);
        const new = gpa.alignedAlloc(u8, .of(usize), len) catch @panic("OOM");
        @as(*usize, @ptrCast(new.ptr)).* = len;
        const slot = &shared[random.uintLessThan(usize, shared.len)];
        const old = slot.swap(@intFromPtr(new.ptr), .acq_rel);
        if (old == 0) continue;
        const bytes: [*]align(@alignOf(usize)) u8 = @ptrFromInt(old);
        gpa.free(bytes[0..@as(*usize, @ptrCast(bytes)).*]);
    }
}

const handoff_batches = 10_000;
const handoff_len = 400;
const Batch = [1024][*]u8;
/// A batch belongs to the producer while its flag is clear, and to the
/// consumer while it is set.
var batches: [8]Batch = undefined;
var batches_ready: [8]std.atomic.Value(bool) = @splat(.init(false));

fn handoffConsume(gpa: Allocator) void {
    for (0..handoff_batches) |i| {
        const ready = &batches_ready[i % batches.len];
        while (!ready.load(.acquire)) std.atomic.spinLoopHint();
        for (&batches[i % batches.len]) |p| gpa.free(p[0..handoff_len]);
        ready.store(false, .release);
    }
}

/// One thread allocates, another one frees. In batches, so that the threads
/// meet once per thousand blocks and the rest of the time is the allocator's.
fn handoff(gpa: Allocator) !void {
    const thread = try std.Thread.spawn(.{}, handoffConsume, .{gpa});
    for (0..handoff_batches) |i| {
        const ready = &batches_ready[i % batches.len];
        while (ready.load(.acquire)) std.atomic.spinLoopHint();
        for (&batches[i % batches.len]) |*p| {
            const block = try gpa.alloc(u8, handoff_len);
            block[0] = 1;
            p.* = block.ptr;
        }
        ready.store(true, .release);
    }
    thread.join();
}

/// Short-lived threads.
fn churn(seed: usize, gpa: Allocator) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    var blocks: [64][]u8 = undefined;
    for (&blocks) |*block| {
        block.* = gpa.alloc(u8, randomLen(prng.random())) catch @panic("OOM");
        @memset(block.*, 1);
    }
    for (blocks) |block| gpa.free(block);
}

fn peakRssKib(io: std.Io) !u64 {
    var buffer: [4096]u8 = undefined;
    const cwd = std.Io.Dir.cwd();
    const status = try cwd.readFile(io, "/proc/self/status", &buffer);
    const start = std.mem.find(u8, status, "VmHWM:") orelse
        return error.Unsupported;
    var words = std.mem.tokenizeAny(u8, status[start + 6 ..], " \t");
    return std.fmt.parseInt(u64, words.next().?, 10);
}
