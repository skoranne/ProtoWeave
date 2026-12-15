#!/usr/bin/env python3
"""Pareto analysis of setup paths: which startpoints account for the negative slack.

    pareto.py paths.json [--period 20]      (OpenSTA `report_checks -format json`)
    pareto.py --violators violator_list.rpt (LibreLane STA post-PnR violator list)

Groups the endpoints' worst paths by startpoint register (bus index stripped, so `ir[0]` and `ir[5]` count as `ir`),
sorts by total negative slack, and prints the cumulative share: the few registers to fix first.
"""
import argparse
import collections
import json
import re


def group_name(pin):
    pin = re.sub(r"/(Q|Q_N|CLK|D|X|Y)$", "", pin)
    pin = pin.replace("\\", "")
    return re.sub(r"\[\d+\]", "", pin)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("paths", nargs="?")
    ap.add_argument("--violators")
    ap.add_argument("--names", help="netlist, to map flop instance names to their Q nets")
    ap.add_argument("--top", type=int, default=12)
    ap.add_argument("--group", default="clk", help="path group (clk: register to register); '' for all")
    ap.add_argument("--rtl", help="pw_core.v: label each __st_<k> register with its next-state expression")
    a = ap.parse_args()
    rows = []                                   # (startpoint, endpoint, slack)
    if a.paths:
        d = json.load(open(a.paths))
        for p in d.get("checks", []):
            if a.group and p.get("path_group") != a.group:
                continue
            rows.append((p["startpoint"], p["endpoint"], float(p["slack"]) * (1e9 if abs(float(p["slack"])) < 1e-6 else 1)))
    if a.violators:
        for line in open(a.violators):
            m = re.match(r"\[setup [^\]]*\]\s+(\S+)\s+->\s+(\S+)\s+:\s+(-?[\d.]+)", line)
            if m:
                rows.append((m.group(1), m.group(2), float(m.group(3))))
    qnet = {}
    if a.names:
        t = open(a.names).read()
        for inst, q in re.findall(r"\s(\S+)\s*\((?:[^;]*?)\.Q\(([^)]*)\)", t):
            qnet[inst] = q.strip()
    label = {}
    if a.rtl:
        for k, e in re.findall(r"(__st_\d+) <= ([^;]{1,60});", open(a.rtl).read()):
            if not re.fullmatch(r"\d+'h[0-9a-f_]+", e):
                label[k] = e.strip()
    neg = [(s, e, sl) for s, e, sl in rows if sl < 0]
    tns = sum(sl for _, _, sl in neg)
    print(f"paths {len(rows)}  violating {len(neg)}  WNS {min([sl for _, _, sl in rows], default=0):.3f} ns  TNS {tns:.3f} ns")
    if not neg:
        return
    g = collections.defaultdict(lambda: [0.0, 0, 0.0])
    for s, e, sl in neg:
        inst = re.sub(r"/\w+$", "", s)
        k = group_name(qnet.get(inst, s)).replace("core.", "")
        k = f"{k} (<= {label[k]})" if k in label else k
        g[k][0] += sl
        g[k][1] += 1
        g[k][2] = min(g[k][2], sl)
    acc = 0.0
    print(f"{'startpoint group':40s} {'paths':>6s} {'TNS ns':>9s} {'worst':>8s} {'cum %':>6s}")
    for k, (t, n, w) in sorted(g.items(), key=lambda kv: kv[1][0])[:a.top]:
        acc += t
        print(f"{k[:40]:40s} {n:6d} {t:9.3f} {w:8.3f} {100 * acc / tns:6.1f}")


if __name__ == "__main__":
    main()
