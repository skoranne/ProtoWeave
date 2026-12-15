"""Host side of 10BASE-T link pulses and auto-negotiation (IEEE 802.3 clauses 14 and 28) on ProtoWeave.

programs/eth10_flp_tx.pws sends what the host pushes into its TX FIFO: a 16-bit link code word becomes an FLP burst,
repeated every 16 ms until the next word arrives; 0 sends normal link pulses (NLPs) instead.
programs/eth10_flp_rx.pws pushes every link code word it receives into its RX FIFO, and 0 for each NLP.
The arbitration below (clause 28, simplified: base page only, no next pages) runs on the host, where a 16 ms cadence
is easy to keep up with.

    neg = Autoneg(T10 | T10FD)
    pw.push(TX_SM, [neg.word()])
    while not neg.complete:
        for w in neg.feed(pw.pop(RX_SM, pw.rx_level(RX_SM))):
            pw.push(TX_SM, [w])
    print(neg.resolved)           # "10BASE-T full duplex" against a 10/100 switch
    pw.push(TX_SM, [0])           # link up: NLPs from now on
"""

SELECTOR_8023 = 0x01
T10, T10FD, TX100, TX100FD, T4 = 1 << 5, 1 << 6, 1 << 7, 1 << 8, 1 << 9
PAUSE, ASM_DIR = 1 << 10, 1 << 11
RF, ACK, NP = 1 << 13, 1 << 14, 1 << 15
NLP = 0

PRIORITY = [(TX100FD, "100BASE-TX full duplex"), (T4, "100BASE-T4"), (TX100, "100BASE-TX"),
            (T10FD, "10BASE-T full duplex"), (T10, "10BASE-T")]          # 802.3 Annex 28B.3


def code_word(abilities, ack=False):
    return SELECTOR_8023 | (abilities & 0x1FE0) | (ACK if ack else 0)


def describe(word):
    if word == NLP:
        return "NLP (no auto-negotiation: 10BASE-T half duplex by parallel detection)"
    names = [n for b, n in PRIORITY if word & b]
    flags = [n for b, n in ((ACK, "Ack"), (RF, "remote fault"), (NP, "next page")) if word & b]
    sel = "802.3" if word & 0x1F == SELECTOR_8023 else "selector %d" % (word & 0x1F)
    return "%s: %s%s" % (sel, ", ".join(names) or "no abilities", "; " + ", ".join(flags) if flags else "")


def resolve(mine, theirs):
    """Highest common ability, or None."""
    if theirs == NLP:
        return "10BASE-T" if mine & T10 else None
    for b, n in PRIORITY:
        if mine & theirs & b:
            return n
    return None


class Autoneg:
    """Clause 28 arbitration, base page only. Feed it the RX FIFO words; it returns words to push to the TX SM."""

    def __init__(self, abilities, ack_bursts=7):
        self.mine = code_word(abilities)
        self.ack_bursts = ack_bursts            # 802.3: 6 to 8 more bursts with Ack after the match
        self.rx, self.acked_at = [], None
        self.partner, self.resolved, self.complete = None, None, False

    def word(self):
        return self.mine | (ACK if self.acked_at is not None else 0)

    def feed(self, words):
        out = []
        for w in words:
            self.rx.append(w)
            if w == NLP and self.acked_at is None and self.rx[-3:] == [NLP] * 3:
                self.partner, self.complete = NLP, True                       # parallel detection
                self.resolved = resolve(self.mine, NLP)
                return out
            last3 = [x & ~ACK for x in self.rx[-3:]]
            if self.acked_at is None and len(last3) == 3 and w != NLP and last3.count(last3[0]) == 3:
                self.partner, self.acked_at = w & ~ACK, len(self.rx)            # ability match
                out.append(self.word())
            if self.acked_at is not None and not self.complete:
                acks = sum(1 for x in self.rx[self.acked_at - 1:] if x & ACK)
                if len(self.rx) - self.acked_at >= self.ack_bursts and acks >= 3:
                    self.complete = True
                    self.resolved = resolve(self.mine, self.partner)
        return out


# --------------------------------------------------------------------------------- 10BASE-T frames on the fast lane
# Needs a 40 MHz chip clock (Manchester half-bit = 2 clocks). TD+/TD- on uo0/uo1 (shared with the link-pulse SM),
# RD on ui0. Frame buffers are program-SRAM quarters of stopped state machines: TX from SM2's (0x200), RX into SM3's
# (0x300), 1 KB each.
L_MODE, L_PINS, L_TX, L_RX, L_SYNC, L_SMASK, L_EOP, L_STAT = range(0x488, 0x490)
L_CRCPOLY, L_CRCINIT, L_CRCCHK = 0x490, 0x491, 0x492
TX_BUF, RX_BUF = 0x200, 0x300
PREAMBLE = bytes([0x55] * 7 + [0xD5])

ETH_MODE = (2               # Manchester
            | 1 << 4        # TX appends the CRC (FCS) ...
            | 4 << 5        # ... of 4 bytes
            | 8 << 8        # not over the 8 preamble / SFD bytes
            | 1 << 16       # unit (half-bit) = 2 clocks
            | 6 << 24)      # RX: an edge 6 half-clocks (75 ns) after the predicted mid-bit edge is the next one
ETH_PINS = 8 | 9 << 5 | 1 << 10 | 16 << 16      # TD+ uo0, TD- uo1 = !TD+, RD ui0
ETH_EOP = 0x1 | 6 << 2 | 7 << 16                # TP_IDL: TD+ high for 6 half-bits (300 ns); RX end: 7 clocks idle


def words_le(data):
    data = bytes(data) + bytes(-len(data) % 4)
    return [int.from_bytes(data[i:i + 4], "little") for i in range(0, len(data), 4)]


def lane_setup_eth10(pw):
    """Configure the lane for 10BASE-T (CRC-32 registers keep their Ethernet reset values)."""
    pw.write(L_MODE, [ETH_MODE, ETH_PINS])
    pw.write(L_SYNC, [0xD5550000, 0xFFFF0000, ETH_EOP])      # sync: 0x55 then the SFD 0xD5


def send_frame(pw, frame, buf=TX_BUF):
    """Send a MAC frame (destination .. payload, at least 60 bytes; the lane appends the FCS)."""
    if len(frame) < 60:
        frame = bytes(frame) + bytes(60 - len(frame))
    pk = PREAMBLE + bytes(frame)
    pw.write(buf, words_le(pk))
    pw.write(L_TX, [1 << 31 | buf << 16 | len(pk)])


def arm_receive(pw, buf=RX_BUF, lim=RX_BUF + 0x100):
    pw.write(L_RX, [1 << 31 | lim << 16 | buf])


def poll_frame(pw, buf=RX_BUF):
    """None while waiting; else (frame bytes with FCS, fcs_ok, overflow). Re-arm with arm_receive()."""
    st = pw.read(L_STAT)[0]
    if not st & 0x08:
        return None
    nbits = st >> 16
    words = pw.read(buf, min((nbits + 31) // 32, 256))
    data = b"".join(w.to_bytes(4, "little") for w in words)[:nbits // 8]
    return data, bool(st & 0x10), bool(st & 0x20)


def arp_reply(req, my_mac, my_ip):
    """The ARP reply to an ARP request frame for my_ip (bytes), or None."""
    if len(req) < 42 or req[12:14] != b"\x08\x06" or req[20:22] != b"\x00\x01" or req[38:42] != my_ip:
        return None
    sha, spa = req[22:28], req[28:32]
    return (sha + my_mac + b"\x08\x06" + b"\x00\x01\x08\x00\x06\x04\x00\x02" + my_mac + my_ip + sha + spa)


def _csum(b):
    b = bytes(b) + bytes(len(b) % 2)
    s = sum(int.from_bytes(b[i:i + 2], "big") for i in range(0, len(b), 2))
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    return (~s & 0xFFFF).to_bytes(2, "big")


def icmp_echo_reply(req, my_mac, my_ip):
    """The ICMP echo reply (ping answer) to an IPv4 echo request for my_ip, or None."""
    if len(req) < 42 or req[12:14] != b"\x08\x00" or req[23] != 1 or req[30:34] != my_ip:
        return None
    ihl = (req[14] & 0x0F) * 4
    tot = int.from_bytes(req[16:18], "big")
    ip, icmp = bytearray(req[14:14 + ihl]), bytearray(req[14 + ihl:14 + tot])
    if icmp[0] != 8:
        return None
    ip[12:16], ip[16:20] = req[30:34], req[26:30]
    ip[8] = 64
    ip[10:12] = b"\0\0"
    ip[10:12] = _csum(ip)
    icmp[0] = 0
    icmp[2:4] = b"\0\0"
    icmp[2:4] = _csum(icmp)
    return req[6:12] + my_mac + b"\x08\x00" + bytes(ip) + bytes(icmp)
