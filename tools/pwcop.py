#!/usr/bin/env python3
"""Host side of the ProtoWeave coprocessor (docs/COPROCESSORS.md).

LWE client (key generation, encryption, decryption) for the vector multiply-accumulate coprocessor. Register addresses
match jx/pw_cop.jl. No dependencies beyond Python 3. The parameters are for experiments: no security level is claimed
(docs/COPROCESSORS.md).

    from pwcop import Lwe
    k = Lwe(n=511, log_t=4, sigma=2**19.5)       # large noise; n=255, sigma ~ 23 for tests only
    c = k.encrypt(5)                              # 512 words for the chip
    m = k.decrypt(acc_words)
"""
import random
import secrets

HEA, HEW, HEC = 0x493, 0x494, 0x495
Q = 1 << 32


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


if __name__ == "__main__":
    k = Lwe(n=511, log_t=4)
    cs = [k.encrypt(m) for m in (5, 9, 3)]
    acc = [(x + y - z) % Q for x, y, z in zip(*cs)]
    assert k.decrypt(acc) == (5 + 9 - 3) % 16
    print("ok")
