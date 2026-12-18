#!/bin/sh
# SDF-timed lockstep of all traces (CVC), 32 at a time
cd /scratch1/skoranne/OSS_EDA_DOWNLOADS/sky_verify/gl || exit 1
rm -rf res_sdf; mkdir -p res_sdf
ls vec/*.hex | xargs -P32 -I{} sh -c 'b=$(basename {} .hex); n=$(wc -l < {}); ./cvcsim +vec={} +n=$n > res_sdf/$b.log 2>&1'
echo DONE > res_sdf/ALL_DONE
