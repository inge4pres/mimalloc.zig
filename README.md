# mimalloc.zig

A draft of a general purpose allocator inspired by
[mimalloc](https://github.com/microsoft/mimalloc), in pure Zig, without libc.
Requires Zig 0.17.1. Not ready for production.

```zig
const gpa = @import("mimalloc").allocator;
```

The design is described at the top of `src/root.zig`.

```sh
zig build test
zig build test -Dtsan
zig build -Doptimize=fast && ./zig-out/bin/bench mimalloc handoff
```

## Known limits

- No Windows and no WebAssembly, both are compile errors.
- Threads lease a heap for each operation, because Zig has no thread exit
  hook. This costs an atomic exchange that mimalloc does not need.
- Memory freed inside a segment is reused, but only goes back to the operating
  system when the whole 4 MiB segment is empty.
- Allocations above 64 KiB are mapped directly and not cached.
- At most 128 heaps. When all are leased, `alloc` yields until one is free.
- No detection of double frees or use after free.
