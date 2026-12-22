#!/usr/bin/env bash
# ProtoWeave on SKY130, from the RTL to a signed-off layout, with the JuliaXLS + Physical flow (run_sky130.jl):
#   1. SRAM compiler: jx_sram_1024x32 (GDS, LEF, Liberty, SPICE, Verilog views), generated into <out>/sram
#   2. synthesis of project_sky130.v + ../src/pw_core.v (native + LSyn, every partition CEC-proved; Yosys fallback)
#   3. floorplan, PDN, macro and cell placement, CTS, high-fanout buffering, timing repair
#   4. global and detailed routing, antenna ECO, fillers
#   5. sign-off: DRC, LVS, STA on the routed parasitics (SPEF); GDS and OASIS of the final DEF
#
#   JULIAXLS=<JuliaXLS checkout> sky130/run_flow.sh [period_ns] [util] [out_dir]
#
# Defaults: 25 ns, 0.60 (of every cell placed before routing), sky130/out_<JuliaXLS commit>. Everything is rebuilt:
# an existing <out_dir> is refused unless FORCE=1 (which keeps a synthesized netlist found there).
# Env: JULIA_THREADS (8), BLOCK_LEC=1 (equivalence check at each handoff), and every SKY_* / BLOCK_* knob of
# run_sky130.jl. The SKY130 standard-cell views come with JuliaXLS (tech/sky130); no PDK install is needed.
# Outputs in <out_dir>: flow.log, versions.txt, sram/, <top>_synth.v, <top>_final.def, <top>.spef, <top>.gds / .oas,
# <top>_flow_report.txt; the last lines of the log are the sign-off summary this script prints.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
: "${JULIAXLS:?set JULIAXLS to a JuliaXLS checkout (the directory with its Project.toml)}"
[ -f "$JULIAXLS/Project.toml" ] || { echo "no Project.toml in $JULIAXLS"; exit 1; }
period="${1:-25}"
util="${2:-0.60}"
jrev="$(git -C "$JULIAXLS" rev-parse --short HEAD 2>/dev/null || echo unknown)"
out="${3:-$here/out_$jrev}"
top=tt_um_jxls_protoweave
if [ -e "$out" ] && [ "${FORCE:-0}" != 1 ]; then echo "$out exists (FORCE=1 to reuse it)"; exit 1; fi
mkdir -p "$out"
out="$(cd "$out" && pwd)"

{
  echo "date        $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "host        $(uname -srm)"
  echo "julia       $(julia --version)"
  echo "juliaxls    $JULIAXLS  $(git -C "$JULIAXLS" rev-parse HEAD 2>/dev/null || echo unknown)  ($(git -C "$JULIAXLS" rev-parse --abbrev-ref HEAD 2>/dev/null || echo -))"
  echo "protoweave  $(git -C "$here" rev-parse HEAD)"
  echo "pw_core.v   sha256 $(shasum -a 256 "$here/../src/pw_core.v" | cut -d' ' -f1)"
  echo "period_ns   $period"
  echo "util        $util (basis ${SKY_UTIL_BASIS:-final})"
} | tee "$out/versions.txt"

export SKY_SRAM_DIR="$out/sram" SKY_SRAM_REGEN=1 SKY_UTIL="$util"
julia -t "${JULIA_THREADS:-8}" --project="$JULIAXLS" "$here/run_sky130.jl" "$period" "$out" 2>&1 | tee "$out/flow.log"

rpt="$out/${top}_flow_report.txt"
[ -f "$rpt" ] || { echo "FAILED: no flow report (see $out/flow.log)"; exit 1; }
echo
echo "== sign-off summary ($rpt)"
grep -E '^(cells|die_um|pg_drc_clean|pg_lvs_clean|final_drc_shorts|route\.(nets_total|nets_failed|drc_violations|lvs_shorts|lvs_opens|lvs_floating|wns_ps|tns_ps|worst_slack_ps|antenna_violating_after|wirelength_um)|runtime_s|stream) ' "$rpt"
ls -l "$out/sram/"*.gds "$out/$top".gds "$out/$top".oas 2>/dev/null || true
ok=1
grep -q '^route.nets_failed = 0$' "$rpt" || ok=0
grep -q '^route.drc_violations = 0$' "$rpt" || ok=0
grep -q '^route.lvs_shorts = 0$' "$rpt" || ok=0
grep -q '^route.lvs_opens = 0$' "$rpt" || ok=0
grep -q '^final_drc_shorts = 0$' "$rpt" || ok=0
grep -Eq '^route.wns_ps = (0\.0|[0-9.e+]+)$' "$rpt" || ok=0
[ $ok = 1 ] && echo "RESULT: clean (routed, DRC 0, LVS 0, timing met at ${period} ns)" || { echo "RESULT: NOT clean"; exit 2; }
