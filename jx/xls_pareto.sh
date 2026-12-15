#!/bin/bash
# XLS scheduling experiment on the JuliaXLS IR of pw_core (run inside the JuliaXLS container after build_rtl.jl):
#   for each XLS delay model and pipeline depth, the shortest clock period the XLS scheduler can meet, and the
#   pipeline registers it needs. pw_core is a Mealy machine (state feedback every clock), so extra stages can only
#   retime the combinational cone, not raise throughput: the scheduler must keep each state element's read and
#   write within one clock (II = 1).
#   bash jx/xls_pareto.sh jx/rtl  ->  jx/rtl/pareto.csv
set -u
R=${1:-jx/rtl}; CG=/opt/xls/bin/codegen_main; cd "$R"
echo "delay_model,stages,min_period_ps,pipeline_flops,status" > pareto.csv
for dm in unit sky130 asap7; do
  for st in 1 2 3 4; do
    log=$($CG pw_core.opt.ir --generator=pipeline --pipeline_stages=$st --delay_model=$dm --clock_period_ps=1 \
          --reset=rst_n --reset_active_low=true --reset_asynchronous=true --flop_inputs=false --flop_outputs=false \
          --output_verilog_path=/dev/null 2>&1)
    p=$(echo "$log" | grep -o 'clock_period_ps=[0-9]*' | head -1 | cut -d= -f2)
    if [ -z "$p" ]; then
      echo "$dm,$st,,,$(echo "$log" | grep -m1 -o 'Error: [^;]*' | tr ',' ' ' | cut -c1-150)" >> pareto.csv; continue
    fi
    v=pipe_${dm}_${st}.v
    $CG pw_core.opt.ir --generator=pipeline --pipeline_stages=$st --delay_model=$dm --clock_period_ps=$p \
        --reset=rst_n --reset_active_low=true --reset_asynchronous=true --flop_inputs=false --flop_outputs=false \
        --use_system_verilog=false --module_name=pw_core --output_verilog_path=$v \
        --output_schedule_path=sched_${dm}_${st}.textproto > /dev/null 2>&1 && ok=ok || ok=codegen_failed
    nf=$(grep -o 'reg \[[0-9]*:0\] p[0-9]_[A-Za-z0-9_]*\|reg p[0-9]_[A-Za-z0-9_]*' $v 2>/dev/null |
         awk '{ if ($2 ~ /^\[/) { split($2, a, /[\[:]/); s += a[2] + 1 } else s += 1 } END { print s + 0 }')
    echo "$dm,$st,$p,$nf,$ok" >> pareto.csv
  done
done
cat pareto.csv
