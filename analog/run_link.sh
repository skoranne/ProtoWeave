#!/bin/bash
# Run every *.spice of a directory in ngspice, one thread each, writing <name>.raw; a run that aborts (time step too
# small) is repeated with a shorter maximum step.   analog/run_link.sh <dir> [jobs]
# Environment as for run_spice.sh. ngspice's own spinit asks for 8 threads per process, which is many times slower
# when several run at once; the num_threads line in .spiceinit undoes it.
cd "${1:?directory}"; export NG=${NGSPICE:-ngspice}
[ -f .spiceinit ] || cp "$PDK_ROOT/$PDK/libs.tech/ngspice/.spiceinit" .spiceinit
grep -q num_threads=1 .spiceinit || echo 'set num_threads=1' >> .spiceinit
one() {
  n=$1
  for div in 1 1.5 2.3 3.1 4.7; do
    grep -Eq '^\.tran [0-9.e-]+ [0-9.e-]+ 0 [0-9.e-]+$' $n.spice || { echo "$n: .tran needs plain numbers in seconds"; return; }
    awk -v d=$div '/^\.tran/{$5=$5/d; $2=$5} {print}' $n.spice > $n.try
    $NG -b -r $n.raw $n.try > $n.log 2>&1
    if ! grep -q 'aborted\|too small' $n.log && [ -s $n.raw ]; then echo "$n: complete (step / $div)"; rm -f $n.try; return; fi
  done
  echo "$n: FAILED"
}
export -f one
ls *.spice | grep -v '^sg13' | sed 's/\.spice$//' | xargs -P "${2:-6}" -I{} bash -c 'one {}'
