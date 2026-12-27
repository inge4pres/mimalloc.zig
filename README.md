# mimalloc.zig

A general purpose allocator inspired by
[mimalloc](https://github.com/microsoft/mimalloc), in pure Zig, without libc.
Requires Zig 0.17.1. Not ready for production.

```zig
const gpa = @import("mimalloc").allocator;
```

The design is described at the top of `src/root.zig`.

## Using it

In `build.zig`:

```zig
const mimalloc = b.dependency("mimalloc", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("mimalloc", mimalloc.module("mimalloc"));
```

## Options

### `remote-free-batch`, default `true`

What happens when a thread frees a block that another thread allocated. The
block has to go back to the page it came from, through an atomic list which
the allocating thread empties later.

- **On**: the freeing thread holds blocks back, grouped by page, and pushes
  all those of a page with a single atomic operation. It does so when a block
  of another page needs the slot (there are 16), when it holds 256 KiB, or
  the next time it allocates from a new page.
- **Off**: each block is pushed right away, with one atomic operation each.

Turn it off at build time:

```sh
zig build -Dremote-free-batch=false
```

```zig
const mimalloc = b.dependency("mimalloc", .{
    .target = target,
    .optimize = optimize,
    .@"remote-free-batch" = false,
});
```

It is a build option and not a runtime one, so the mode not chosen costs
nothing: with batching off, the code for it is not in the binary.

Which one to pick:

| | on | off |
|---|---|---|
| a thread frees many blocks of the same pages in a row, as a consumer of what a producer allocated | about twice as fast | |
| threads free each other's blocks in no order | | about 10% faster |
| freed blocks are available to the thread which allocated them | after the batch is pushed | at once |
| memory a thread can hold on to after its last free | up to 256 KiB, until it frees or allocates again, or until another thread takes over its heap after it exited | none |
| a thread which frees but never allocates | gets a heap of its own, which is one page | needs none |

The numbers behind the first two rows, as user CPU cycles of the `handoff`
and `mixed` benchmarks, best of three runs:

| | `handoff` | `mixed` |
|---|---|---|
| on  | 0.69 G | 40.8 G |
| off | 1.45 G | 35.2 G |
| C mimalloc, which batches too | 0.91 G | 47.9 G |

Leave it on unless you measured that off is better for your program: most
programs free most blocks on the thread which allocated them, and neither
mode changes that path.

## Development

```sh
zig build test --summary all                  # all tests
zig build test -Dtsan                         # under ThreadSanitizer, takes minutes
zig build test -Dremote-free-batch=false      # the other mode
zig build test -Dtest-filter="come and go"    # some tests
zig fmt --check .
```

`zig test src/root.zig` does not work, because the build options are a module
which only `zig build` provides.

For a target that the host cannot run, `test-bin` installs the test binary.
This is how the Wasm tests run, and for other targets it at least shows that
they compile:

```sh
zig build test-bin -Dtarget=wasm32-wasi && wasmtime zig-out/bin/test.wasm
zig build test-bin -Dtarget=aarch64-windows
```

CI runs all of the above on Linux, macOS and Windows, on x86_64 and aarch64,
and publishes the benchmarks of the two Linux runners in the summary of each
run.

## Targets

| target                         | state                                         |
|--------------------------------|-----------------------------------------------|
| Linux, x86_64 and aarch64      | tested in CI, with ThreadSanitizer too        |
| macOS, x86_64 and aarch64      | tested in CI                                  |
| Windows, x86_64 and aarch64    | tested in CI                                  |
| Wasm, single threaded          | tested in CI, with wasmtime                   |
| any 32-bit, single threaded    | tested by hand on x86 Linux                   |
| threads on 32-bit or other OS  | compile error                                 |

## Benchmarks

`bench` compares with `std.heap.smp_allocator`, and with the C mimalloc when
built with a checkout of it:

```sh
zig build -Doptimize=fast -Dmimalloc-c=../mimalloc
./zig-out/bin/bench c large
```

| workload  | what its threads do                                              |
|-----------|------------------------------------------------------------------|
| local     | 8 threads, each frees what it allocated, 16 B to 2 KiB           |
| mixed     | 8 threads free what any of them allocated, in no order           |
| handoff   | one thread allocates, another one frees, 1024 blocks at a time   |
| churn     | 30 000 short-lived threads, 3 at a time                          |
| large     | 8 threads with buffers of 8 KiB to 1 MiB                         |
| build     | 8 threads allocate 200 000 blocks, free them all, and again      |

CPU seconds, user and kernel, and peak memory, on an Intel i7-1260P, against
mimalloc 3.7.3. Lower is better. `bench` itself prints wall time, which on a
machine with two kinds of cores says little: these come from
`taskset -c 0-7 perf stat`.

| workload  | this            | C mimalloc      | smp_allocator    |
|-----------|-----------------|-----------------|------------------|
| local     | 11.5 s, 21 MiB  | 12.7 s, 28 MiB  | 15.7 s, 31 MiB   |
| mixed     | 27.8 s, 38 MiB  | 32.3 s, 28 MiB  | 16.0 s, 32 MiB   |
| handoff   | 0.3 s, 7 MiB    | 0.5 s, 8 MiB    | 0.6 s, 67 MiB    |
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
- A thread holds back up to 256 KiB of blocks it freed for other threads,
  until it frees or allocates again.
- No detection of double frees or use after free.
