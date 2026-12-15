#!/usr/bin/env python3
"""Fit a fanout wire-load model from a routed design's SPEF.

    wlm_fit.py design.spef [--out wlm.json]

For every signal net: the total extracted capacitance (wire + coupling, as OpenRCX writes it in the *D_NET line) and
the fan-out (input pins in *CONN). Clock and power nets are left out. The model is

    C_wire(fo) = c0 + c1 * fo          (pF; least squares over all the nets)

plus the per-bin medians, which predict.tcl can use directly. Typical use: fit on one routed run of the tile, then
predict other RTL versions of the same tile before placing them (tools/timing/predict.tcl).
"""
import argparse
import json
import re
import statistics
import sys


def parse(path):
    nets = []
    name_map = {}
    cur = None
    in_conn = False
    in_map = False
    with open(path) as f:
        for line in f:
            if line.startswith("*NAME_MAP"):
                in_map = True
                continue
            if in_map:
                if line.startswith("*") and line[1:2].isdigit():
                    k, v = line.split(None, 1)
                    name_map[k] = v.strip()
                    continue
                if line.strip():
                    in_map = False
            if line.startswith("*D_NET"):
                _, n, c = line.split()[:3]
                cur = {"name": name_map.get(n, n), "cap": float(c), "fo": 0}
                in_conn = False
                continue
            if cur is None:
                continue
            if line.startswith("*CONN"):
                in_conn = True
            elif line.startswith("*CAP") or line.startswith("*RES"):
                in_conn = False
            elif in_conn and (line.startswith("*I") or line.startswith("*P")):
                parts = line.split()
                if len(parts) >= 3 and parts[2] == "I" and line.startswith("*I"):
                    cur["fo"] += 1
                elif line.startswith("*P") and len(parts) >= 3 and parts[2] == "O":
                    cur["fo"] += 1          # an output port is a load of the net
            elif line.startswith("*END"):
                nets.append(cur)
                cur = None
    return nets


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("spef")
    ap.add_argument("--out", default="wlm.json")
    a = ap.parse_args()
    nets = [n for n in parse(a.spef)
            if n["fo"] > 0 and not re.search(r"clk|clknet|VPWR|VGND|VDD|VSS", n["name"])]
    bins = {}
    for n in nets:
        bins.setdefault(min(n["fo"], 32), []).append(n["cap"])
    med = {fo: statistics.median(v) for fo, v in sorted(bins.items())}
    mean = {fo: statistics.fmean(v) for fo, v in sorted(bins.items())}
    # least squares over all nets (each net weighs the same): the mean capacitance at each fan-out
    xs = [n["fo"] for n in nets]
    ys = [n["cap"] for n in nets]
    mx, my = statistics.fmean(xs), statistics.fmean(ys)
    c1 = sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / sum((x - mx) ** 2 for x in xs)
    c0 = my - c1 * mx
    def q(v, f):
        v = sorted(v)
        return v[min(len(v) - 1, int(f * len(v)))]
    # per fan-out quantile tables; bins with few nets borrow the linear fit scaled to the quantile at fan-out 1-8
    tables = {}
    for name, f in (("q50", 0.50), ("q75", 0.75), ("q90", 0.90), ("q95", 0.95)):
        ref = [q(bins[fo], f) / max(1e-6, c0 + c1 * fo) for fo in range(1, 9) if fo in bins]
        scale = statistics.median(ref)
        tables[name] = [q(bins[fo], f) if fo in bins and len(bins[fo]) >= 50 else scale * max(1e-6, c0 + c1 * fo)
                        for fo in range(1, 33)]
    tables["mean"] = [max(0.0, c0 + c1 * fo) for fo in range(1, 33)]
    out = {"source": a.spef, "nets": len(nets), "c0_pf": c0, "c1_pf": c1, "tables_pf_fo1_32": tables,
           "bins": {str(fo): {"n": len(bins[fo]), "median_pf": med[fo], "mean_pf": mean[fo],
                              "q90_pf": q(bins[fo], 0.9)} for fo in med}}
    json.dump(out, open(a.out, "w"), indent=1)
    print(f"{len(nets)} nets; C_wire(fo) = {c0 * 1e3:.2f} fF + {c1 * 1e3:.2f} fF x fo")
    for fo in sorted(med)[:12]:
        print(f"  fo {fo:2d}: {len(bins[fo]):6d} nets  median {med[fo] * 1e3:6.2f} fF  mean {mean[fo] * 1e3:6.2f} fF"
              f"  q90 {q(bins[fo], 0.9) * 1e3:6.2f} fF")


if __name__ == "__main__":
    sys.exit(main())
