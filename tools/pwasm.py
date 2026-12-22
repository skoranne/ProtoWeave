#!/usr/bin/env python3
"""ProtoWeave assembler.

    pwasm.py prog.pws [-o prog.json] [--hex prog.hex] [-D NAME=VALUE ...]

Assembles one ProtoWeave program (32-bit instructions, up to 256 per state machine) and its state-machine
configuration (clock divider, pin mapping, shift control, CRC setup) into JSON that the host loader
(pwhost.py) turns into SPI register writes. See docs/ISA.md for the instruction set.
"""
import json
import re
import sys

OPS = {"jmp": 0, "wait": 1, "in": 2, "out": 3, "push": 4, "pull": 5, "mov": 6, "set": 7, "pin": 8,
       "alu": 9, "crc": 10, "halt": 11}
JMP_COND = {"": 0, "always": 0, "!x": 1, "x--": 2, "!y": 3, "y--": 4, "x!=y": 5, "pin": 6, "!osre": 7,
            "!pin": 8, "z": 9, "nz": 10, "c": 11, "nc": 12, "txne": 13, "z--": 14, "crcok": 15}
IN_SRC = {"pins": 0, "x": 1, "y": 2, "null": 3, "z": 4, "time": 5, "isr": 6, "osr": 7}
OUT_DST = {"pins": 0, "x": 1, "y": 2, "null": 3, "pindirs": 4, "pc": 5, "isr": 6, "z": 7}
MOV_DST = {"pins": 0, "x": 1, "y": 2, "z": 3, "isr": 5, "osr": 6, "pc": 7, "pindirs": 8, "crc": 9, "crchi": 10,
           "lcmd": 11}
MOV_SRC = {"pins": 0, "x": 1, "y": 2, "z": 3, "pinshi": 4, "isr": 5, "osr": 6, "null": 7, "status": 8, "crc": 9,
           "time": 10, "rawpins": 11, "pc": 12, "crchi": 13, "lstat": 14, "llen": 15}
SET_DST = {"pins": 0, "x": 1, "y": 2, "z": 3, "pindirs": 5}
ALU_OPS = {"add": 0, "sub": 1, "and": 2, "or": 3, "xor": 4, "shl": 5, "shr": 6, "cmp": 7, "tst": 8, "par": 9,
           "ld": 10}
GPR = {"x": 0, "y": 1, "z": 2, "isr": 3}
CRC_SRC = {"x": 0, "y": 1, "z": 2, "isr": 3, "osr": 4, "pins": 5, "null": 6}

# TT pin names in the unified 32-pin space
PIN_NAMES = {**{f"uio{k}": k for k in range(8)}, **{f"uo{k}": 8 + k for k in range(8)},
             **{f"ui{k}": 16 + k for k in range(8)}, **{f"v{k}": 24 + k for k in range(8)}}


class AsmError(Exception):
    pass


def parse_int(tok, defs):
    """Integer expression: numbers, .define names, pin names (uio0..7, uo0..7, ui0..7, v0..7), parentheses and
    + - * // % << >> | & ^ ~ (Python precedence)."""
    import ast
    t = tok.strip().lower()
    try:
        tree = ast.parse(t, mode="eval")
    except SyntaxError:
        raise AsmError(f"bad number '{tok}'")

    def ev(n):
        if isinstance(n, ast.Expression):
            return ev(n.body)
        if isinstance(n, ast.Constant) and isinstance(n.value, int):
            return n.value
        if type(n).__name__ == "Num" and isinstance(n.n, int):      # Python < 3.8
            return n.n
        if isinstance(n, ast.Name):
            if n.id in defs:
                return defs[n.id]
            if n.id in PIN_NAMES:
                return PIN_NAMES[n.id]
            raise AsmError(f"undefined name '{n.id}'")
        if isinstance(n, ast.UnaryOp) and isinstance(n.op, (ast.USub, ast.Invert, ast.UAdd)):
            v = ev(n.operand)
            return -v if isinstance(n.op, ast.USub) else ~v if isinstance(n.op, ast.Invert) else v
        if isinstance(n, ast.BinOp):
            a, b = ev(n.left), ev(n.right)
            ops = {ast.Add: lambda: a + b, ast.Sub: lambda: a - b, ast.Mult: lambda: a * b,
                   ast.FloorDiv: lambda: a // b, ast.Mod: lambda: a % b, ast.LShift: lambda: a << b,
                   ast.RShift: lambda: a >> b, ast.BitOr: lambda: a | b, ast.BitAnd: lambda: a & b,
                   ast.BitXor: lambda: a ^ b}
            if type(n.op) in ops:
                return ops[type(n.op)]()
        raise AsmError(f"bad expression '{tok}'")
    return ev(tree)


def assemble(text, defines=None, fname="<input>"):
    defs = {k.lower(): v for k, v in (defines or {}).items()}
    cfg = {"clkdiv": 1 << 16, "out": (0, 0), "set": (0, 0), "side": (0, 0, False), "in": 0, "jmp_pin": 0,
           "in_right": True, "out_right": True, "autopush": False, "autopull": False, "push_th": 16, "pull_th": 16,
           "crcpoly": 0xEDB88320, "crccfg": 0, "crcchk": 0xDEBB20E3, "crcinit": None}
    glob = {}
    name = "prog"
    lines = []
    labels = {}
    wrap_target = None
    wrap = None
    # pass 1: directives, labels
    for ln, raw in enumerate(text.splitlines(), 1):
        line = re.split(r"[;#]|(?:^|\s)//", raw, maxsplit=1)[0].strip()   # `//` after a space: comment; else division
        if not line:
            continue
        while True:
            m = re.match(r"^([A-Za-z_][\w]*):\s*(.*)$", line)
            if not m:
                break
            labels[m.group(1).lower()] = len(lines)
            line = m.group(2).strip()
        if not line:
            continue
        if line.startswith("."):
            parts = line.split()
            d = parts[0].lower()
            a = parts[1:]
            try:
                if d == ".program":
                    name = a[0]
                elif d == ".define":            # -D on the command line takes precedence
                    defs.setdefault(a[0].lower(), parse_int(a[1], defs))
                elif d == ".clkdiv":
                    v = float(a[0])
                    i = int(v)
                    f = int(round((v - i) * 256))
                    if f == 256:
                        i, f = i + 1, 0
                    if not (1 <= i <= 65535):
                        raise AsmError("clkdiv out of range")
                    cfg["clkdiv"] = (i << 16) | (f << 8)
                elif d == ".out":
                    cfg["out"] = (parse_int(a[0], defs), parse_int(a[1], defs) if len(a) > 1 else 1)
                elif d == ".set":
                    cfg["set"] = (parse_int(a[0], defs), parse_int(a[1], defs) if len(a) > 1 else 1)
                elif d == ".sideset":
                    cfg["side"] = (parse_int(a[0], defs), parse_int(a[1], defs) if len(a) > 1 else 1,
                                   len(a) > 2 and a[2].lower() == "pindirs")
                elif d == ".in":
                    cfg["in"] = parse_int(a[0], defs)
                elif d == ".jmp_pin":
                    cfg["jmp_pin"] = parse_int(a[0], defs)
                elif d == ".shift":
                    for kv in a:
                        k, v = kv.lower().split("=")
                        if k == "in":
                            cfg["in_right"] = v == "right"
                        elif k == "out":
                            cfg["out_right"] = v == "right"
                        elif k == "autopush":
                            cfg["autopush"] = True
                            cfg["push_th"] = parse_int(v, defs)
                        elif k == "autopull":
                            cfg["autopull"] = True
                            cfg["pull_th"] = parse_int(v, defs)
                        elif k == "push_th":
                            cfg["push_th"] = parse_int(v, defs)
                        elif k == "pull_th":
                            cfg["pull_th"] = parse_int(v, defs)
                        else:
                            raise AsmError(f"unknown .shift key {k}")
                elif d == ".crc":
                    w, msb = 32, False
                    for kv in a:
                        if kv.lower() == "msb":
                            msb = True
                            continue
                        k, v = kv.lower().split("=")
                        if k == "poly":
                            cfg["crcpoly"] = parse_int(v, defs)
                        elif k == "width":
                            w = parse_int(v, defs)
                        elif k == "check":
                            cfg["crcchk"] = parse_int(v, defs)
                        elif k == "init":
                            cfg["crcinit"] = parse_int(v, defs)
                        else:
                            raise AsmError(f"unknown .crc key {k}")
                    cfg["crccfg"] = 0x20 if msb else 0
                    if msb and w < 32:          # MSB-first CRCs live left-aligned in the 32-bit register
                        sh = 32 - w
                        cfg["crcpoly"] = (cfg["crcpoly"] << sh) & 0xFFFFFFFF
                        cfg["crcchk"] = (cfg["crcchk"] << sh) & 0xFFFFFFFF
                        if cfg["crcinit"] is not None:
                            cfg["crcinit"] = (cfg["crcinit"] << sh) & 0xFFFFFFFF
                elif d == ".od":                # open-drain pins (ORed into the global mask)
                    glob["od"] = glob.get("od", 0) | parse_int(a[0], defs)
                elif d == ".init_pins":         # .init_pins MASK VALUE: pin output levels before start
                    m, v = parse_int(a[0], defs), parse_int(a[1], defs)
                    glob["pin_mask"] = glob.get("pin_mask", 0) | m
                    glob["pin_val"] = (glob.get("pin_val", 0) & ~m) | (v & m)
                elif d == ".init_dirs":         # .init_dirs MASK VALUE: output enables of pins 0-7 before start
                    m, v = parse_int(a[0], defs), parse_int(a[1], defs)
                    glob["dir_mask"] = glob.get("dir_mask", 0) | m
                    glob["dir_val"] = (glob.get("dir_val", 0) & ~m) | (v & m)
                elif d == ".wrap_target":
                    wrap_target = len(lines)
                elif d == ".wrap":
                    wrap = len(lines) - 1
                else:
                    raise AsmError(f"unknown directive {d}")
            except (IndexError, ValueError) as e:
                raise AsmError(f"{fname}:{ln}: bad directive '{line}': {e}")
            except AsmError as e:
                raise AsmError(f"{fname}:{ln}: {e}")
            continue
        lines.append((ln, line))
    if len(lines) > 256:
        raise AsmError(f"program has {len(lines)} instructions (max 256)")

    def target(tok):
        t = tok.strip().lower()
        if t in labels:
            return labels[t]
        return parse_int(t, defs)

    words = []
    listing = []
    edefs = {**labels, **defs}          # labels are also immediates (e.g. `set x, label` + `mov pc, x` returns)
    for addr, (ln, line) in enumerate(lines):
        try:
            w = encode(line, edefs, target, cfg)
        except AsmError as e:
            raise AsmError(f"{fname}:{ln}: {e}  ({line})")
        except (IndexError, ValueError, KeyError) as e:
            raise AsmError(f"{fname}:{ln}: cannot parse '{line}': {e}")
        words.append(w)
        listing.append(f"{addr:3d}: {w:08x}    {line}")

    side_base, side_count, side_pd = cfg["side"]
    pinctrl = ((cfg["out"][0] & 31) | ((cfg["out"][1] & 63) << 5) | ((cfg["set"][0] & 31) << 11) |
               ((cfg["set"][1] & 7) << 16) | ((side_base & 31) << 19) | ((side_count & 7) << 24) |
               ((cfg["in"] & 31) << 27))
    wt = wrap_target if wrap_target is not None else 0
    wr = wrap if wrap is not None else 255
    execctrl = (wt & 0xFF) | ((wr & 0xFF) << 8) | ((cfg["jmp_pin"] & 31) << 16) | ((1 if side_pd else 0) << 21)
    for k in ("push_th", "pull_th"):
        if not (1 <= cfg[k] <= 16):
            raise AsmError(f"{k} must be 1..16")
    shiftctrl = ((1 if cfg["in_right"] else 0) | (2 if cfg["out_right"] else 0) | (4 if cfg["autopush"] else 0) |
                 (8 if cfg["autopull"] else 0) | ((cfg["push_th"] & 31) << 4) | ((cfg["pull_th"] & 31) << 9))
    regs = {"clkdiv": cfg["clkdiv"], "pinctrl": pinctrl, "execctrl": execctrl, "shiftctrl": shiftctrl,
            "crcpoly": cfg["crcpoly"] & 0xFFFFFFFF, "crccfg": cfg["crccfg"], "crcchk": cfg["crcchk"] & 0xFFFFFFFF}
    if cfg["crcinit"] is not None:
        regs["crc"] = cfg["crcinit"] & 0xFFFFFFFF
    return {"program": name, "words": words, "regs": regs, "globals": glob,
            "labels": {k: v for k, v in labels.items()}, "listing": listing}


def encode(line, defs, target, cfg):
    # split off side-set and delay: "... side 1 [3]"
    delay = 0
    m = re.search(r"\[\s*([^\]]+)\]\s*$", line)
    if m:
        delay = parse_int(m.group(1), defs)
        line = line[:m.start()].strip()
    se, sv = 0, 0
    m = re.search(r"\bside\s+(\S+)\s*$", line, re.I)
    if m:
        se, sv = 1, parse_int(m.group(1), defs)
        line = line[:m.start()].strip()
        m2 = re.search(r"\[\s*([^\]]+)\]\s*$", line)
        if m2:
            delay = parse_int(m2.group(1), defs)
            line = line[:m2.start()].strip()
    if not (0 <= delay <= 31):
        raise AsmError(f"delay {delay} out of range 0..31")
    if not (0 <= sv <= 31):
        raise AsmError("side-set value out of range")
    parts = line.replace(",", " ").split()
    mn = parts[0].lower()
    a = [p.lower() for p in parts[1:]]
    f = 0
    if mn == "nop":
        op, f = OPS["mov"], (MOV_DST["y"] << 12) | MOV_SRC["y"]
    elif mn == "jmp":
        op = OPS["jmp"]
        if len(a) == 1:
            cond, tgt = "", a[0]
        else:
            cond, tgt = a[0], a[1]
        if cond not in JMP_COND:
            raise AsmError(f"unknown jmp condition {cond}")
        t = target(tgt)
        f = (JMP_COND[cond] << 12) | (t & 0xFF)
    elif mn == "wait":
        op = OPS["wait"]
        pol = parse_int(a[0], defs)
        kind = a[1]
        idx = parse_int(a[2], defs)
        tmo = len(a) > 3 and a[3] == "timeout"
        if kind not in ("pin", "gpio"):
            raise AsmError("wait source must be pin (relative to .in) or gpio (absolute)")
        f = ((pol & 1) << 15) | ((1 if kind == "pin" else 0) << 13) | ((1 if tmo else 0) << 12) | (idx & 31)
    elif mn in ("in", "out", "xchg"):
        # xchg dst, n (silicon 4.7): OUT dst, n that also shifts n bits in from the pins, in the same step
        op = OPS["out" if mn == "xchg" else mn]
        tbl = IN_SRC if mn == "in" else OUT_DST
        n = parse_int(a[1], defs)
        if not (1 <= n <= 16):
            raise AsmError("bit count must be 1..16")
        crc = len(a) > 2 and a[2] == "crc"
        f = (tbl[a[0]] << 13) | ((1 if crc else 0) << 12) | ((1 if mn == "xchg" else 0) << 11) | (n & 15)
    elif mn in ("push", "pull"):
        op = OPS[mn]
        blk = 1
        cond = 0
        for t in a:
            if t in ("iffull", "ifempty"):
                cond = 1
            elif t == "noblock":
                blk = 0
            elif t == "block":
                blk = 1
            else:
                raise AsmError(f"bad {mn} option {t}")
        f = (cond << 6) | (blk << 5)
    elif mn == "mov":
        op = OPS["mov"]
        dst = a[0]
        src = a[1]
        mop = 0
        if src.startswith("!") or src.startswith("~"):
            mop, src = 1, src[1:]
        elif src.startswith("::"):
            mop, src = 2, src[2:]
        elif src == "bswap":
            mop, src = 3, a[2]
        f = (MOV_DST[dst] << 12) | (mop << 10) | MOV_SRC[src]
    elif mn == "set":
        op = OPS["set"]
        v = parse_int(a[1], defs)
        if not (0 <= v < 8192):
            raise AsmError("set immediate must be 0..8191")
        f = (SET_DST[a[0]] << 13) | v
    elif mn in ("setp", "dirp", "togp"):
        op = OPS["pin"]
        kind = {"setp": 0, "dirp": 1, "togp": 2}[mn]
        p = parse_int(a[0], defs)
        v = parse_int(a[1], defs) if len(a) > 1 else 0
        f = (kind << 14) | ((v & 1) << 8) | (p & 31)
    elif mn in ALU_OPS:
        op = OPS["alu"]
        d = GPR[a[0]]
        if mn == "par" and len(a) == 2:
            pass
        s = a[1]
        if s in GPR:
            f = (ALU_OPS[mn] << 12) | (d << 10) | GPR[s]
        else:
            v = parse_int(s, defs)
            if not (0 <= v <= 255):
                raise AsmError("ALU immediate must be 0..255")
            f = (ALU_OPS[mn] << 12) | (d << 10) | (1 << 9) | v
    elif mn == "crc":
        op = OPS["crc"]
        f = CRC_SRC[a[0]] << 13
    elif mn == "halt":
        op = OPS["halt"]
    else:
        raise AsmError(f"unknown instruction {mn}")
    return (op << 27) | (se << 26) | ((sv & 31) << 21) | ((delay & 31) << 16) | (f & 0xFFFF)


def main(argv):
    import argparse
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("src")
    ap.add_argument("-o", "--output")
    ap.add_argument("--hex")
    ap.add_argument("-l", "--listing", action="store_true")
    ap.add_argument("-D", action="append", default=[])
    ns = ap.parse_args(argv)
    defs = {}
    for d in ns.D:
        k, v = d.split("=")
        defs[k] = int(v, 0)
    with open(ns.src) as fh:
        res = assemble(fh.read(), defs, ns.src)
    if ns.output:
        with open(ns.output, "w") as fh:
            json.dump(res, fh, indent=1)
    if ns.hex:
        with open(ns.hex, "w") as fh:
            fh.write("\n".join(f"{w:08x}" for w in res["words"]) + "\n")
    if ns.listing or not (ns.output or ns.hex):
        print("\n".join(res["listing"]))
        print("; regs: " + ", ".join(f"{k}=0x{v:08x}" for k, v in res["regs"].items()))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except AsmError as e:
        print(f"error: {e}", file=sys.stderr)
        sys.exit(1)
