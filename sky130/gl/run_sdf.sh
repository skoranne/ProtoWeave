#!/bin/sh
# SDF-timed lockstep of all traces (CVC), 32 at a time.
# GL_DIR: the directory that holds the compiled ./cvcsim and the trace vectors vec/*.hex
# (default: the directory of this script).
GL_DIR=${GL_DIR:-$(dirname "$0")}
cd "$GL_DIR" || exit 1
rm -rf res_sdf; mkdir -p res_sdf
ls vec/*.hex | xargs -P32 -I{} sh -c 'b=$(basename {} .hex); n=$(wc -l < {}); ./cvcsim +vec={} +n=$n > res_sdf/$b.log 2>&1'
echo DONE > res_sdf/ALL_DONE
