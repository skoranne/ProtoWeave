# Mutation run: deliberate faults in the core, one at a time, against the model suites. A fault that every suite passes
# with is a hole in the tests (or changes nothing that can be seen).
#   julia --project=. jx/mutate.jl [-j jobs] [suite ...]      (default suites: v49 v47 protocols compiler finance)
# The suites run in this order for each fault and stop at the first that fails. Results: docs/VERIFICATION.md.
const ROOT = joinpath(@__DIR__, "..")
const M = [
    # host port and FIFOs
    ("a register read does not wait for the pops before it", "slot && h.ppop == 0x00 && pp == 0x00 && !pw", "slot"),
    ("an empty RX FIFO read still pops (the defect of 4.8)", " && (rbuf & 0x00070000) != 0x00000000", ""),
    ("a write to an unmapped address stays pending (4.8)", "hwp = hw && (is_imem(hwa) || is_smreg(hwa))", "hwp = hw && !is_glob(hwa) && !is_lpe(hwa) && !is_bist(hwa) && !is_radio(hwa)"),
    ("a push to a full TX FIFO is taken", "hreg == 0x0005 && old.tx.n != 0x04", "hreg == 0x0005"),
    ("the RX FIFO is full at 3", "rxf = s.rx.n == 0x04", "rxf = s.rx.n >= 0x03"),
    ("CS_n high keeps the marked pop", "phase = 0x00; bitc = 0x00; ppop = 0x00", "phase = 0x00; bitc = 0x00"),
    ("a host write reaches a running program", "wr = imw && stopped3", "wr = imw"),
    ("a host PINOUT write beats the SM", "pout = (pout & ~o.pm) | (o.pv & o.pm)", "pout = (gw && gwr == 0x0) ? pout : (pout & ~o.pm) | (o.pv & o.pm)"),
    ("FENCE does not mask SMEN", "smenv = hwd & ~UInt32(s.bist.fence)", "smenv = hwd"),
    ("a phase reset keeps a skipped fetch", "inv = f2 && smen && rd && n3.divcnt != 0x0000 && n3.dly == 0x00", "inv = false"),
    ("a phase reset does not enable the SRAM", "(nxt.divcnt == 0x0000 || (smen && bit(smenv, id3 + 0x08)))", "(nxt.divcnt == 0x0000)"),
    ("restart leaves the OSR count", "osrc = 0x10; divcnt = 0x0000; divacc = 0x00\n", "divcnt = 0x0000; divacc = 0x00\n"),
    ("restart leaves ISR (4.8)", "isr = 0x0000; isrc = 0x00; osrc = 0x10", "isrc = 0x00; osrc = 0x10"),
    ("open drain does not release the pin", "uio_oe = (padoe & ~s.od) | (~p8 & s.od)", "uio_oe = padoe | (~p8 & s.od)"),
    # instructions
    ("WAIT keeps C", "fc = tmo ? false : fc", "fc = fc"),
    ("WAIT pin ignores the base", "pval = bit(rel ? rotr32(pins, in_base) : pins, idx)", "pval = bit(pins, idx)"),
    ("SUB carry at equality", "(aop == 0x1 || aop == 0x7) ? a < b", "(aop == 0x1 || aop == 0x7) ? a <= b"),
    ("ADD has no carry", "cy = aop == 0x0 ? sum < a", "cy = aop == 0x0 ? false"),
    ("SHL has no carry", "aop == 0x5 ? bit16(a, 0x10 - (b & 0x000f)) && (b & 0x000f) != 0x0000", "aop == 0x5 ? false"),
    ("SHR has no carry", "aop == 0x6 ? bit16(a, (b & 0x000f) - 0x0001) && (b & 0x000f) != 0x0000", "aop == 0x6 ? false"),
    ("JMP z-- does not count", "z = cond == 0xe ? z - 0x0001 : z", "z = z"),
    ("PULL noblock gives 0, not X", "osr = blk ? osr : x;", "osr = blk ? osr : 0x0000;"),
    ("a stalled autopush counts in the CRC", "stall = true; crc_go = false", "stall = true"),
    ("CRC MSB first has no polynomial", "        c2 = crc << 1\n        return fb ? c2 ⊻ poly : c2", "        c2 = crc << 1\n        return c2"),
    ("MOV bswap does not swap", "mop == 0x3 ? bswap(d) : d", "mop == 0x3 ? d : d"),
    ("MOV time gives 0", "src == 0xa ? UInt16(time & 0x0000ffff)", "src == 0xa ? 0x0000"),
    ("side-set ignores pindirs", "if side_pindir\n", "if false\n"),
    ("PUSH ignores iffull", "if iffull && isrc < push_th", "if false && isrc < push_th"),
    ("PULL ignores ifempty", "if ifempty && osrc < pull_th", "if false && osrc < pull_th"),
    ("the divider has no fraction", "carry = acc2 < s.divacc", "carry = false"),
    ("TOGP sets", "(bit(pout, p) ? 0x0000 : 0x0001)", "0x0001"),
    # fast lane
    ("no overflow flag", "rovf = rovf || full", "rovf = rovf"),
    ("overflow waits for a slot (4.8)", "if wreq || (wpend && full)\n", "if wreq\n"),
    ("RX abort does nothing", "abort_r = r == 0x0f && bit(v, 30)", "abort_r = false"),
    ("TX abort does nothing", "abort_t = r == 0x0f && bit(v, 31)", "abort_t = false"),
    ("no stuffing error", "rserr = rserr || (b && ract)", "rserr = rserr"),
    ("invert does nothing", "inv = bit(md, 2);", "inv = false;"),
    ("no complementary output", "nen = bit(l.pinsel, 10)", "nen = false"),
]
function main(args)
    jobs = 5; i = findfirst(==("-j"), args); i === nothing || (jobs = parse(Int, args[i+1]); args = [args[1:i-1]; args[i+2:end]])
    suites = isempty(args) ? ["v49", "v47", "protocols", "compiler", "finance"] : args
    src = read(joinpath(ROOT, "jx", "pw_core.jl"), String); tmp = mktempdir(); res = fill("", length(M)); sem = Base.Semaphore(jobs)
    for (n, a, _) in M; length(findall(a, src)) == 1 || error("fault '$n': its text occurs $(length(findall(a, src))) times in pw_core.jl"); end
    function trial(k, text)
        d = joinpath(tmp, string(k)); mkpath(d); cp(joinpath(ROOT, "jx"), joinpath(d, "jx"); force=true)
        for x in ("tools", "programs", "examples", "docs"); symlink(abspath(joinpath(ROOT, x)), joinpath(d, x)); end
        write(joinpath(d, "jx", "pw_core.jl"), text)
        for t in suites
            p = run(pipeline(ignorestatus(`$(Base.julia_cmd()) --project=$(Base.active_project()) $(joinpath(d, "jx", "test_$t.jl"))`); stdout=devnull, stderr=devnull); wait=false)
            timer = Timer(_ -> kill(p), 900); wait(p); close(timer)
            success(p) || return p.termsignal != 0 ? "$t (hangs)" : t
        end
        return ""
    end
    base = trial(0, src); isempty(base) || error("the unchanged core fails $base")
    @sync for (k, (n, a, b)) in enumerate(M)
        @async Base.acquire(sem) do
            res[k] = trial(k, replace(src, a => b)); println(isempty(res[k]) ? "SURVIVES  " : "caught by ", rpad(res[k], 18), n)
        end
    end
    println(count(!isempty, res), " of ", length(M), " caught (suites: ", join(suites, " "), ")")
end
main(copy(ARGS))
