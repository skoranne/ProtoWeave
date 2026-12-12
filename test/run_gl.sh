#!/bin/bash
# Gate-level cocotb run on the hardened netlist, as the TT gl_test action does it: the submission netlist
# (tt_submission/<top>.v; for sg13cmos5l the unpowered "nl" view) with the IHP sg13cmos5l cell models and the SRAM
# behavioural model.
#   PDK_ROOT=<ciel pdk root> ./run_gl.sh [netlist.v]
set -e
cd "$(dirname "$0")"
NL=${1:-$(ls ../tt_submission/tt_um_*.v 2>/dev/null | head -1)}
[ -n "$NL" ] || NL=$(ls ../runs/wokwi/final/nl/*.nl.v 2>/dev/null | head -1)
[ -n "$NL" ] || { echo "no gate-level netlist (run tt_tool.py --create-tt-submission first)"; exit 1; }
cp "$NL" gate_level_netlist.v
make -B GATES=yes PDK=ihp-sg13cmos5l
