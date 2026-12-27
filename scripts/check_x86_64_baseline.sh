#!/usr/bin/env bash
# Running the package on its build runner cannot expose accidental use of
# that runner's AVX features. Inspect the Linux x86_64 tools and libraries.
set -euo pipefail

prefix=${1:-zig-out}
for file in bin/zidl bin/zidl-gen-zzdds bin/zzdds-broker lib/libzzdds.so lib/libzzdds_jni.so python/zzdds/_zzdds_py.abi3.so; do
  # GNU objdump uses AT&T register names. Include 128-bit AVX instructions
  # like vmovdqu, operand-less/memory-only AVX ops (vzeroupper/vzeroall/
  # vldmxcsr/vstmxcsr), wider vectors, and AVX-512 mask registers.
  objdump -d --no-show-raw-insn "$prefix/$file" | awk -v file="$file" '
    $1 ~ /:$/ && ($0 ~ /%(ymm|zmm|k)[0-9]+/ || ($2 ~ /^v/ && /%xmm/) || $2 ~ /^(vzeroupper|vzeroall|vldmxcsr|vstmxcsr)$/) {
      if (!found) print "::error::Unexpected AVX in " file ": " $0
      found = 1
    }
    END { exit found ? 1 : 0 }
  '
done
