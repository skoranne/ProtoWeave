#!/usr/bin/env bash
# Program-independent invariants of the generated core src/pw_core.v, proved with SymbiYosys (k-induction).
#   formal/yosys/run_props.sh [task ...]        tasks: inv quiet quiet_pdr (default: inv quiet)
# Needs yosys + sby (the librelane container has them). inv / quiet_pdr use ABC's PDR (built in); quiet uses
# smtbmc with z3, which the container lacks: put a z3 on PATH, e.g. a host binary plus the host's /lib64:
#   podman run --rm -v $PWD:/w:z -v /lib64:/lib64:ro -w /w ghcr.io/librelane/librelane:3.1.0rc1 \
#       bash -c 'PATH=/w/bin:$PATH formal/yosys/run_props.sh'        # /w/bin/z3: wrapper around the host z3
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
