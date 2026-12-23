#!/bin/bash
# Run every *.spice of a directory in ngspice (batch), several at a time, each with its .log beside it.
#   analog/run_spice.sh <dir> [jobs=6]
# Needs ngspice with the IHP OSDI models: PDK_ROOT and PDK=ihp-sg13cmos5l set, as in the IIC-OSIC-TOOLS container,
# and the PDK's .spiceinit in the directory (copied here if absent).
set -e
D=${1:?directory}; J=${2:-6}
cd "$D"
[ -f .spiceinit ] || cp "$PDK_ROOT/$PDK/libs.tech/ngspice/.spiceinit" .spiceinit
NG=${NGSPICE:-ngspice}
ls *.spice | sed 's/\.spice$//' | xargs -P "$J" -I{} sh -c "[ -s {}.log ] && grep -q 'period\|DONE' {}.log || ($NG -b {}.spice > {}.log 2>&1; echo DONE >> {}.log)"
echo "ran $(ls *.spice | wc -l) netlists in $D"
