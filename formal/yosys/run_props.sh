#!/usr/bin/env bash
# Program-independent invariants of the generated core src/pw_core.v, proved with SymbiYosys (k-induction).
#   formal/yosys/run_props.sh [task ...]        tasks: inv quiet reach (default: inv quiet)
# Needs yosys + sby (engines: abc pdr / bmc3, built into yosys-abc; the librelane container has them):
#   podman run --rm -v $PWD:/w:z -w /w ghcr.io/librelane/librelane:3.1.0rc1 formal/yosys/run_props.sh
set -euo pipefail
cd "$(dirname "$0")"
python3 gen_harness.py ../../src/pw_core.v build/pw_core_formal.v
tasks=("$@"); [ ${#tasks[@]} -eq 0 ] && tasks=(inv quiet)
rc=0
for t in "${tasks[@]}"; do
  start=$(date +%s)
  if sby -f pw_core.sby "$t" > "build/sby_$t.log" 2>&1; then r=PASS; else r=FAIL; rc=1; fi
  echo "$t: $r ($(( $(date +%s) - start )) s)"
  grep -E "summary: |DONE" "build/sby_$t.log" | tail -4
done
exit $rc
