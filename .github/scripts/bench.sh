#!/bin/sh
# usage: bench.sh <bench binary>
# Prints a Markdown report: best wall time of three runs, and peak memory.
set -eu
bin=$1
allocators="mimalloc c smp"

echo "| workload | this | C mimalloc | smp_allocator |"
echo "|---|---|---|---|"
for workload in local mixed handoff churn large build; do
    row="| $workload |"
    for allocator in $allocators; do
        best=""
        for _ in 1 2 3; do
            # "<allocator> <workload> <ms> ms <KiB> KiB", on stderr.
            line=$("$bin" "$allocator" "$workload" 2>&1)
            ms=$(echo "$line" | awk '{print $3}')
            kib=$(echo "$line" | awk '{print $5}')
            if [ -z "$best" ] || [ "$ms" -lt "$best" ]; then
                best=$ms
                mib=$((kib / 1024))
            fi
        done
        row="$row $best ms, $mib MiB |"
    done
    echo "$row"
done
