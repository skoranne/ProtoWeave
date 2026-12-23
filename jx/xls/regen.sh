#!/bin/bash
# Rebuild src/pw_core.v from pw_core.opt.ir with the public XLS release, without JuliaXLS, and compare.
#   jx/xls/regen.sh <directory of xls-v0.0.0-11114-g37df26fa6-linux-x64>
# (https://github.com/google/xls/releases/tag/v0.0.0-11114-g37df26fa6; another release gives another netlist.)
set -e
X=${1:?directory with opt_main and codegen_main}; H=$(cd "$(dirname "$0")" && pwd); T=$(mktemp -d)
"$X/opt_main" "$H/pw_core.ir" --enable_resource_sharing --delay_model=asap7 --area_model=asap7 --output_path="$T/opt.ir"
cmp "$T/opt.ir" "$H/pw_core.opt.ir" && echo "pw_core.opt.ir: identical"
"$X/codegen_main" "$H/pw_core.opt.ir" --generator=pipeline --pipeline_stages=1 --delay_model=unit --scheduling_strategy=sdc \
  --module_name=pw_core --reset=rst_n --reset_active_low=true --reset_asynchronous=true --flop_inputs=false --flop_outputs=false \
  --use_system_verilog=false --output_verilog_path="$T/pw_core.v" > /dev/null
# src/pw_core.v is that file between the header (up to `default_nettype none) and the closing `default_nettype wire
sed '1,/^`default_nettype none$/d' "$H/../../src/pw_core.v" | sed '/^`default_nettype wire$/d' > "$T/repo.v"
diff -B "$T/pw_core.v" "$T/repo.v" && echo "src/pw_core.v: identical"
