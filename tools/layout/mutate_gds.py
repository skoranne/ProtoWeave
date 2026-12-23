# Fault injection for the layout checks: delete the k-th routing via instance of the top cell and write the GDS.
import pya
ly = pya.Layout(); ly.read(gds_path)
top = ly.top_cell(); n = 0
for i in top.each_inst():
    if i.cell.name == 'VIA_Via2_YX':
        n += 1
        if n == int(k):
            print('deleted', i.cell.name, 'at', i.trans.disp.x * ly.dbu, i.trans.disp.y * ly.dbu); i.delete(); break
ly.write(out)
