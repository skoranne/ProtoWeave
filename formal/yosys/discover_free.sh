#!/usr/bin/env bash
# Find the registers that may change while the host port is idle (P4 in pw_core.sby), when the RTL has been
# regenerated and the register numbering changed: run P4 as a bounded model check, and each counterexample names
# one register (the failing "assert (__st_k == reset)" line); add it to PW_FREE and repeat. Needs smtbmc with z3.
#   formal/yosys/discover_free.sh            -> prints the PW_FREE list to use with run_props.sh
set -euo pipefail
cd "$(dirname "$0")"
sed -e 's/^quiet: mode prove/quiet: mode bmc\nquiet: depth 8/' -e 's/^quiet: abc pdr/quiet: smtbmc z3/' pw_core.sby | sed "s#^build/pw_core_formal.v#pw_core_formal.v#" > build/discover.sby
free=""
for i in $(seq 1 20); do
  PW_FREE="$free" python3 gen_harness.py ../../src/pw_core.v build/pw_core_formal.v > /dev/null
  rm -rf build/discover_quiet
  sby -f -d build/discover_quiet build/discover.sby quiet > build/discover.log 2>&1 || true
  l=$(grep -o 'failed assertion [^ ]* at pw_core_formal.v:[0-9]*' build/discover.log | head -1 | grep -o '[0-9]*$' || true)
  if [ -z "$l" ]; then echo "PW_FREE=\"${free# }\""; exit 0; fi
  r=$(python3 -c "import sys,re; print(re.findall(r'__st_\d+', open('build/pw_core_formal.v').read().split(chr(10))[int(sys.argv[1])-1])[0])" "$l")
  echo "  moves while idle: $r" >&2
  free="$free $r"
done
exit 1
