#!/usr/bin/env python3
"""Make every port's net carry the port's own name in a JuliaXLS SKY130 DEF + SPEF (work-around for two flow issues):
 * output port buffers: the net between the logic and PORT_OBUF_<p> keeps the port's name while the port is on
   PORT_OBUF_<p>_net -> the inner net becomes PORT_OBUF_<p>_in and the port net becomes <p>;
 * the reset tree root: port rst_n is on net rst_n_root -> rst_n.
OpenROAD read_def + write_verilog otherwise aliases the inner net to the output port (double driver, X in simulation)
and leaves an input port whose net has another name unconnected (rst_n floating, X in simulation).
usage: fix_portnets.py in.def in.spef out.def out.spef"""
import re, sys
idef, ispef, odef, ospef = sys.argv[1:5]
d = open(idef).read()
pins = dict(re.findall(r"^\s*- (\S+) \+ NET (\S+) ", d, re.M))                 # port -> net
ren = {}
for p, n in pins.items():                                                        # internal nets named like a port
    if n != p: ren[p] = "PORT_OBUF_" + re.sub(r"[^A-Za-z0-9_]", "_", p) + "_in"
nets_now = set(re.findall(r"^\s*- (\S+) ", d[d.index("\nNETS "):], re.M))
ren = {k: v for k, v in ren.items() if k in nets_now}
for p, n in pins.items():                                                        # port nets take the port's name
    if n != p: ren[n] = p
i = d.index("\nNETS ")
head = re.sub(r"(\+ NET )(\S+)", lambda m: m.group(1) + ren.get(m.group(2), m.group(2)), d[:i])
body = re.sub(r"^(\s*- )(\S+)", lambda m: m.group(1) + ren.get(m.group(2), m.group(2)), d[i:], flags=re.M)
open(odef, "w").write(head + body)
out = []; cur = None
for line in open(ispef):
    if line.startswith("*D_NET "):
        nm = line.split()[1]; cur = nm if nm in ren else None
        if cur: line = line.replace(nm, ren[nm], 1)
    elif cur:
        line = re.sub(re.escape(cur) + r":", ren[cur] + ":", line)
    if line.startswith("*END"): cur = None
    out.append(line)
open(ospef, "w").writelines(out)
print(f"renamed {len(ren)} nets")
