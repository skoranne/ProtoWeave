#!/bin/bash
# Pre-layout timing prediction for one RTL version of the tile. Runs inside ghcr.io/librelane/librelane:3.1.0rc1:
#   /w = a work dir holding src/ (the project's src with config_merged.json and the RTL to predict),
#   /pdk = the PDK cache, /t = tools/timing.
#   [WLM_Q=mean|q50|q75|q90|q95] predict_in_container.sh <wlm.json> [modes...]       (modes: asis rebuffer)
# 1. LibreLane up to Yosys.Synthesis (the same synthesis as the hardening flow);
# 2. predict.tcl per mode: slow-corner STA with the fan-out wire-load model fitted from a routed run (wlm_fit.py);
# 3. pareto.py on the violating paths.
set -e
WLM=$1; shift; MODES=${@:-asis rebuffer}
cd /w
if [ -z "${SKIP_SYNTH:-}" ]; then
rm -rf runs/pred; mkdir -p runs/pred
export PDK_ROOT=/pdk HOME=/tmp/home; mkdir -p $HOME
python3 - <<'PY'                                 # the TT PDN step is not needed (and not loaded) here
import json
c = json.load(open("src/config_merged.json"))
c.get("meta", {}).pop("substituting_steps", None)
json.dump(c, open("src/config_pred.json", "w"), indent=1)
PY
python3 -m librelane --pdk-root /pdk --pdk ihp-sg13cmos5l --run-tag pred --force-run-dir runs/pred \
  --to Yosys.Synthesis src/config_pred.json > synth.log 2>&1 || { tail -30 synth.log; exit 1; }
fi
NL=$(ls runs/pred/*-yosys-synthesis/*.nl.v | head -1)
export PDK_DIR=$(python3 -c "import json; print(json.load(open('runs/pred/resolved.json'))['PDK_ROOT'])")/ihp-sg13cmos5l
WLM_TABLE=$(python3 -c "import json; m = json.load(open('$WLM')); print(' '.join(map(str, m['tables_pf_fo1_32']['${WLM_Q:-mean}'])))")
for m in $MODES; do
  o=pred_${m}_${WLM_Q:-mean}; mkdir -p $o
  NETLIST=$NL OUT=/w/$o MODE=$m WLM_TABLE="$WLM_TABLE" SKEW=${SKEW:-0} CLOCK_PERIOD=${CLOCK_PERIOD:-20} \
    SDC=/w/src/protoweave.sdc PDK_DIR=$PDK_DIR openroad -exit -no_init /t/predict.tcl > $o/openroad.log 2>&1 \
    || { tail -20 $o/openroad.log; exit 1; }
  echo "== $o"; cat $o/summary.txt
  python3 /t/pareto.py $o/paths.json --names $NL --top 6 || true
done
