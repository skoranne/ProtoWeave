#!/usr/bin/env python3
"""Host side of the ProtoWeave coprocessors (docs/COPROCESSORS.md).

LWE client (key generation, encryption, decryption) for the linear-HE MAC, and FIX helpers (build, check,
templates with fixed-width placeholders). Register addresses match jx/pw_cop.jl. No dependencies beyond Python 3.

    from pwcop import Lwe, fix_build, fix_check, fix_template
    k = Lwe(n=511, log_t=4, sigma=2**19.5)       # 128-bit regime (see the doc); n=255, sigma ~ 23 for tests only
    c = k.encrypt(5)                              # 512 words for the chip
    m = k.decrypt(acc_words)
"""
import random
import secrets

HEA, HEW, HEC = 0x493, 0x494, 0x495
FBUF, FCTL, FTPL, FAUTO, FSTAT, FSEQ, FEXP, FTXSEQ, FTAGV, FTAGN = range(0x496, 0x4A0)
Q = 1 << 32
SOH = b"\x01"


class Lwe:
    """LWE mod 2^32 with a ternary secret. Plaintexts mod t = 2^log_t sit in the top bits."""

    def __init__(self, n=511, log_t=4, sigma=2 ** 19.5, rng=None):
        self.n, self.log_t, self.sigma = n, log_t, sigma
        self.rng = rng or random.SystemRandom()
        self.s = [self.rng.choice((-1, 0, 1)) for _ in range(n)]

    def encrypt(self, m):
        a = [secrets.randbits(32) for _ in range(self.n)]
        e = round(self.rng.gauss(0.0, self.sigma))
        b = (sum(x * y for x, y in zip(a, self.s)) + e + ((m % (1 << self.log_t)) << (32 - self.log_t))) % Q
        return a + [b]

    def decrypt(self, c):
        ph = (c[-1] - sum(x * y for x, y in zip(c[:-1], self.s))) % Q
        return ((ph + (1 << (31 - self.log_t))) % Q) >> (32 - self.log_t)


def he_mac(host, acc, src, w, words, first):
    """One MAC pass on the chip (host: tools/pwhost.py object with write(addr, words) / read(addr, n))."""
    host.write(HEA, [acc | (src << 16), w % Q])
    host.write(HEC, [(1 << 31) | ((1 << 30) if first else 0) | words])
    while host.read(HEC, 1)[0] & 0x10000:
        pass


def fix_build(fields, begin="FIX.4.4"):
    """fields: list of (tag, value). BodyLength and CheckSum are computed."""
    body = b"".join(f"{t}={v}".encode() + SOH for t, v in fields)
    msg = f"8={begin}".encode() + SOH + f"9={len(body)}".encode() + SOH + body
    return msg + f"10={sum(msg) % 256:03d}".encode() + SOH


def fix_check(m):
    """(ok, fields): ok when BodyLength and CheckSum are right."""
    parts = m.split(SOH)[:-1]
    fields = [(int(p.split(b"=", 1)[0]), p.split(b"=", 1)[1].decode()) for p in parts]
    if len(fields) < 3 or fields[0][0] != 8 or fields[1][0] != 9 or fields[-1][0] != 10:
        return False, fields
    tstart = m.rindex(b"10=")
    bstart = m.index(SOH, m.index(b"9=")) + 1
    return int(fields[1][1]) == tstart - bstart and fields[-1][1] == f"{sum(m[:tstart]) % 256:03d}", fields


def fix_template(fields, begin="FIX.4.4", blen_digits=5, seq_digits=8, echo_tag=None):
    """A finalize template: '9=' and '34=' placeholders, no trailer; optionally ends in '<echo_tag>='."""
    body = b"".join(f"{t}={v}".encode() + SOH for t, v in fields)
    if seq_digits:
        body = body.replace(b"34=#" + SOH, b"34=" + b"0" * seq_digits + SOH)
    t = f"8={begin}".encode() + SOH + b"9=" + b"0" * blen_digits + SOH + body
    return t + (f"{echo_tag}=".encode() if echo_tag else b"")


def bcd(n):
    return int(str(n), 16)


if __name__ == "__main__":
    k = Lwe(n=511, log_t=4)
    cs = [k.encrypt(m) for m in (5, 9, 3)]
    acc = [(x + y - z) % Q for x, y, z in zip(*cs)]
    assert k.decrypt(acc) == (5 + 9 - 3) % 16
    m = fix_build([(35, "1"), (49, "BROKER"), (56, "PWEAVE"), (34, 1), (112, "TEST-42")])
    assert fix_check(m)[0]
    print(fix_template([(35, "0"), (49, "PWEAVE"), (56, "BROKER"), (34, "#"), (52, "20261215-12:00:00.000")],
                       echo_tag=112).replace(SOH, b"|").decode())
    print("ok")
