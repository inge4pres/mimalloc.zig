# mimalloc.zig

A general purpose allocator inspired by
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

## Targets

| target                         | state                                    |
|--------------------------------|------------------------------------------|
| Linux, 64-bit                  | tested, with ThreadSanitizer too         |
| Wasm, single threaded          | tested with wasmtime                     |
| any 32-bit, single threaded    | tested on x86 Linux                      |
| Windows, 64-bit                | compiles, never run                      |
| macOS, 64-bit                  | compiles, never run                      |
| threads on 32-bit or other OS  | compile error                            |

## Benchmarks

`bench` compares with `std.heap.smp_allocator`, and with the C mimalloc when
built with a checkout of it:

```sh
zig build -Doptimize=fast -Dmimalloc-c=../mimalloc
./zig-out/bin/bench c large
```

CPU seconds, user and kernel, and peak memory, of 8 threads on an Intel
i7-1260P, against mimalloc 3.7.3. Lower is better.

| workload  | this            | C mimalloc      | smp_allocator    |
|-----------|-----------------|-----------------|------------------|
| local     | 11.5 s, 21 MiB  | 12.7 s, 28 MiB  | 15.7 s, 31 MiB   |
| mixed     | 19.1 s, 37 MiB  | 25.0 s, 26 MiB  | 16.0 s, 32 MiB   |
| handoff   | 1.3 s, 4 MiB    | 1.0 s, 5 MiB    | 1.2 s, 71 MiB    |
| churn     | 1.9 s, 4 MiB    | 2.4 s, 8 MiB    | 1.9 s, 106 MiB   |
| large     | 2.1 s, 219 MiB  | 3.0 s, 116 MiB  | 259.8 s, 137 MiB |
| build     | 7.9 s, 284 MiB  | 11.9 s, 255 MiB | 15.3 s, 360 MiB  |

## Known limits

- A heap whose thread exited is only used again when a new thread starts, and
  what is free in it is held until then.
- Memory freed inside a segment is reused, but only goes back to the operating
  system when the whole 4 MiB segment is empty.
- Up to 128 MiB of freed segments are kept mapped for reuse. They are unmapped
  at 4 MiB per 100 ms while unused, but only as long as the program allocates.
- After a fork the child never reuses heaps of threads of the parent.
- No detection of double frees or use after free.
