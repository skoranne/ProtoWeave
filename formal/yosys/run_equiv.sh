#!/usr/bin/env bash
# RTL vs gate-level equivalence of the whole Tiny Tapeout top (src/project.v + src/pw_core.v) against the netlist
# LibreLane's yosys-synthesis step wrote (IHP sg13cmos5l cells), with Yosys' equivalence checker:
#   equiv_make pairs the registers by name (synthesis keeps the RTL register names), equiv_simple proves each
#   paired signal from its fan-in cone, equiv_induct proves the remaining ones together by induction over the
#   register pairing, equiv_status -assert fails if any pair is unproven.
# The SRAM macro is cut out of both (cut_sram.py): its read data becomes one shared free input and the pins it
# receives (address, data, write / read / macro enable, delay, bit mask) become compared outputs. Standard cells are read with their logic functions from the liberty file.
#
#   formal/yosys/run_equiv.sh <netlist.nl.v> [liberty.lib]
#   PDK_ROOT must point at the PDK (…/ihp-sg13/versions/<hash>), or pass the liberty file.
# In the librelane container (mount the PDK read-only / shared, never relabel it privately):
#   podman run --rm -v $PWD:/w:z -v $PDK:$PDK:ro -w /w ghcr.io/librelane/librelane:3.1.0rc1 \
#       formal/yosys/run_equiv.sh runs/<tag>/06-yosys-synthesis/tt_um_jxls_protoweave.nl.v
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; root="$here/../.."
nl="$(realpath "$1")"
lib="${2:-${PDK_ROOT:-}/ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/lib/sg13cmos5l_stdcell_typ_1p20V_25C.lib}"
mkdir -p "$here/build"
python3 "$here/cut_sram.py" "$root/src/project.v" "$here/build/project_cut.v"
python3 "$here/cut_sram.py" "$nl" "$here/build/netlist_cut.v"
cat > "$here/build/equiv.ys" <<YS
# gold: the RTL, flattened (registers keep their names: core.__st_<k>)
read_verilog -sv $here/build/project_cut.v $root/src/pw_core.v
hierarchy -top tt_um_jxls_protoweave
proc; flatten; opt_clean
splitnets tt_um_jxls_protoweave      # internal buses into bits, named like the netlist's: \core.__st_36[0]
rename tt_um_jxls_protoweave gold
# gate: the netlist; the cells with their logic functions from liberty, flattened into it
read_liberty -ignore_miss_func $lib
read_verilog $here/build/netlist_cut.v
flatten tt_um_jxls_protoweave; opt_clean
rename tt_um_jxls_protoweave gate
async2sync
equiv_make gold gate equiv
hierarchy -top equiv
equiv_simple -seq 2
equiv_induct -seq 2
equiv_status -assert
YS
start=$(date +%s)
if yosys -l "$here/build/equiv.log" -q -s "$here/build/equiv.ys"; then r=PASS; else r=FAIL; fi
echo "equiv: $r ($(( $(date +%s) - start )) s)"
grep -E "Found [0-9]+ \\\$equiv cells|Of those cells|unproven" "$here/build/equiv.log" | tail -4
[ $r = PASS ]
