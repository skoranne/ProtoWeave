# Power and SRAM-port connectivity of a hardened Tiny Tapeout GDS, from the layout itself (KLayout batch script):
#   klayout -b -rd gds_path=<final.gds> [-rd mutate=short|open] -r gds_power_check.py
# The flow's LVS (Magic + Netgen) takes the SRAM macro and the standard cells as black boxes: it checks that the
# routing reaches their pins, not what the metal inside them is connected to. Here every metal and via shape of
# the GDS, those inside the macro included, goes into one connectivity extraction (Metal1 .. TopMetal1), and the
# labels (VPWR / VGND on the top level, VDD / VSS in the cells, VDD! / VSS! / VDDARRAY! and the port names in the
# macro) name the nets. Reported:
#   1. a net that carries both a supply and a ground label (a short), anywhere in the hierarchy;
#   2. labelled supply nets inside any cell that do not reach the top-level VPWR / VGND (a floating supply);
#   3. each port of the SRAM macro: the top-level net it is on and how many other cell pins are on that net.
# mutate=short adds a Metal4 bar across the die (over stripes of both nets), mutate=open deletes the top-level
# power shapes over the macro: the check must report both (they show that it can fail).
import pya, collections, sys

ly = pya.Layout(); ly.read(gds_path)
top = ly.top_cell()
mut = globals().get('mutate', '')
SUP = ('VPWR', 'VDD', 'VDD!', 'VDDARRAY!'); GND = ('VGND', 'VSS', 'VSS!')
macro = [c for c in ly.each_cell() if c.name.startswith('RM_IHPSG13_1P_') and c.name.endswith('_bist')][0]
minst = [i for i in top.each_inst() if i.cell.cell_index() == macro.cell_index()][0]
mbox = minst.bbox()
if mut == 'open':
    # the stripes that feed the macro are top-level Metal4 and TopMetal1 shapes over it: take them away
    for l, d in ((50, 0), (126, 0), (125, 0), (49, 0)):
        li = ly.layer(l, d)
        dead = [s for s in top.shapes(li).each() if s.bbox().overlaps(mbox)]
        for s in dead: top.shapes(li).erase(s)
        print('mutate=open: removed', len(dead), 'top-level shapes on layer', (l, d), 'over the macro')
if mut == 'short':
    # a Metal4 bar across the whole die: it crosses stripes of both nets
    y = (top.bbox().top + top.bbox().bottom) // 2
    top.shapes(ly.layer(50, 0)).insert(pya.Box(top.bbox().left + 5000, y, top.bbox().right - 5000, y + 2000))
    print('mutate=short: Metal4 bar added at y =', y * ly.dbu)

l2n = pya.LayoutToNetlist(pya.RecursiveShapeIterator(ly, top, []))
l2n.threads = 8
P = lambda l, d, n: l2n.make_polygon_layer(ly.layer(l, d), n)
T = lambda l, d, n: l2n.make_text_layer(ly.layer(l, d), n)
m1, v1, m2, v2, m3, v3, m4, tv1, tm1 = (P(8, 0, 'm1'), P(19, 0, 'v1'), P(10, 0, 'm2'), P(29, 0, 'v2'), P(30, 0, 'm3'),
                                         P(49, 0, 'v3'), P(50, 0, 'm4'), P(125, 0, 'tv1'), P(126, 0, 'tm1'))
texts = [(m1, T(8, 25, 't1')), (m2, T(10, 25, 't2')), (m3, T(30, 25, 't3')), (m4, T(50, 25, 't4')), (tm1, T(126, 25, 't5')),
         (m1, T(8, 2, 'p1')), (m2, T(10, 2, 'p2')), (m3, T(30, 2, 'p3'))]
for lay in (m1, v1, m2, v2, m3, v3, m4, tv1, tm1): l2n.connect(lay)
for a, b in ((m1, v1), (v1, m2), (m2, v2), (v2, m3), (m3, v3), (v3, m4), (m4, tv1), (tv1, tm1)): l2n.connect(a, b)
for m, t in texts: l2n.connect(m, t)
l2n.extract_netlist()
nl = l2n.netlist()
tc = nl.circuit_by_name(top.name)
names = lambda net: set(net.name.split(',')) if net is not None and net.name else set()

# 1. shorts: a net with a supply label and a ground label, in any circuit
shorts = []
for c in nl.each_circuit():
    for n in c.each_net():
        s = names(n)
        if s & set(SUP) and s & set(GND): shorts.append((c.name, n.name))
print('RESULT shorts (nets with supply and ground labels):', len(shorts), shorts[:5])

# top-level supply nets
tn = collections.Counter()
for n in tc.each_net():
    for k in names(n) & {'VPWR', 'VGND'}: tn[k] += 1
print('RESULT top-level nets named VPWR / VGND:', dict(tn))

# 3. the macro's ports, before flattening
msc = [sc for sc in tc.each_subcircuit() if sc.circuit_ref().name == macro.name][0]
mc = msc.circuit_ref()
ports = collections.OrderedDict(); psup = collections.Counter()
for pin in mc.each_pin():
    inner = mc.net_for_pin(pin.id()); outer = msc.net_for_pin(pin.id())
    iname = ','.join(sorted(names(inner))) or '(unnamed)'
    oname = ','.join(sorted(names(outer))) if outer is not None else '(open)'
    others = (outer.subcircuit_pin_count() - 1) if outer is not None else 0
    if names(inner) & (set(SUP) | set(GND)):
        psup[(iname, oname)] += 1
    elif iname.startswith('A_'):
        ports[iname] = (oname or '(unnamed net)', others)
print('RESULT macro supply pins (label inside the macro -> top-level net):', dict(psup))
open_ports = [p for p, (o, k) in ports.items() if k < 1]
print('RESULT macro signal ports found:', len(ports), ' not connected to any other cell:', len(open_ports), open_ports[:12])
kinds = collections.Counter(p.split('<')[0] for p in ports)
print('RESULT macro signal ports by name:', dict(kinds))

# 2. floating supplies: flatten everything; a cell's labelled supply net that was not merged into a top-level net
#    keeps its own (prefixed) name
nl.flatten()
tc = nl.circuit_by_name(top.name)
float_sup = collections.Counter(); ex = collections.defaultdict(list); merged = collections.Counter()
for n in tc.each_net():
    s = names(n)
    if s & {'VPWR', 'VGND'}:
        merged[','.join(sorted(s & {'VPWR', 'VGND'}))] += 1
        continue
    for nm in s:
        last = nm.split('.')[-1]
        if last in SUP or last in GND:
            float_sup[last] += 1
            if len(ex[last]) < 4: ex[last].append(nm)
print('RESULT after flattening, nets carrying VPWR / VGND:', dict(merged))
print('RESULT labelled supply nets not connected to VPWR / VGND:', dict(float_sup), {k: v for k, v in ex.items()})
ok = not shorts and not float_sup and not open_ports and merged.get('VPWR') == 1 and merged.get('VGND') == 1
print('GDS_POWER_CHECK', 'PASS' if ok else 'FAIL')
