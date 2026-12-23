# Cell-level netlist of a hardened GDS, from the layout alone (KLayout batch script):
#   klayout -b -rd gds_path=<final.gds> -rd out=<dump.txt> -r gds_netlist_dump.py
# Metal and via shapes of the whole hierarchy are extracted (Metal1 .. TopMetal1). Every cell placed in the top
# cell is one line 'I <cell> <pin>=<net> ...': the pin name is the label the cell's own layout carries on that
# net, the net name is the top-level label or the extractor's number. 'P <label>' lines are the top-level labels.
# gds_netlist_to_verilog.jl turns the dump into a Verilog netlist for simulation.
import pya
ly = pya.Layout(); ly.read(gds_path)
top = ly.top_cell()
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
with open(out, 'w') as f:
    for n in tc.each_net():
        if n.name: f.write('P ' + n.name + '\n')
    k = 0
    for sc in tc.each_subcircuit():
        c = sc.circuit_ref(); parts = []
        for pin in c.each_pin():
            inner = c.net_for_pin(pin.id()); outer = sc.net_for_pin(pin.id())
            if outer is None: continue
            parts.append((inner.name or '?') + '=' + outer.expanded_name())
        t = sc.trans.disp
        f.write('I %s @%d,%d %s\n' % (c.name, t.x, t.y, ' '.join(parts))); k += 1
print('instances written', k)
