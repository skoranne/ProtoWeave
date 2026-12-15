#!/usr/bin/env python3
"""Cut the SRAM macro out of a Verilog top for equivalence checking: the instance `sram0` is removed and its pins
become top-level ports with fixed names (sram_dout input; sram_addr / sram_din / sram_wen / sram_ren / sram_men /
sram_dly / sram_bm outputs). The SRAM is a black box that a SAT solver cannot model; cut the same way in the RTL
and in the netlist, its read data becomes one shared free input and what it receives becomes compared outputs.

    cut_sram.py <in.v> <out.v>       (works on src/project.v and on the synthesized netlist)
"""
import re
import sys

src, dst = sys.argv[1], sys.argv[2]
v = open(src).read()
m = re.search(r"RM_IHPSG13_1P_1024x32_c2_bm_bist\s+sram0\s*\((.*?)\);", v, re.S)
if not m:
    sys.exit("cut_sram: no sram0 instance")
conns = dict(re.findall(r"\.(\w+)\s*\(\s*(.*?)\s*\)\s*(?:,|$)", m.group(1), re.S))
ports = [("A_DOUT", "sram_dout", 32, "input"), ("A_ADDR", "sram_addr", 10, "output"), ("A_DIN", "sram_din", 32, "output"),
         ("A_WEN", "sram_wen", 1, "output"), ("A_REN", "sram_ren", 1, "output"), ("A_MEN", "sram_men", 1, "output"),
         ("A_DLY", "sram_dly", 1, "output"), ("A_BM", "sram_bm", 32, "output")]
body = []
for pin, name, w, d in ports:
    e = " ".join(conns[pin].split())
    body.append(f"  assign {e} = {name};" if d == "input" else f"  assign {name} = {e} ;")   # space: ends an escaped identifier
v = v[:m.start()] + "\n".join(body) + "\n" + v[m.end():]
top = re.search(r"module\s+tt_um_jxls_protoweave\s*\(", v)
decl = "".join(f"  {d} wire {'[%d:0] ' % (w - 1) if w > 1 else ''}{name},\n" for _, name, w, d in ports)
if re.match(r"\s*(input|output)", v[top.end():]):            # ANSI header (project.v)
    v = v[:top.end()] + "\n" + decl + v[top.end():]
else:                                                         # netlist: port list, then declarations
    names = ", ".join(n for _, n, _, _ in ports)
    end = v.index(";", top.end())
    v = v[:top.end()] + names + ", " + v[top.end():end + 1] + "\n" + decl.replace(",\n", ";\n") + v[end + 1:]
open(dst, "w").write(v)
