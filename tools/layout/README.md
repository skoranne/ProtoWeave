# Checks on the hardened layout (`tools/layout`)

The flow's LVS (Magic + Netgen) compares the routing with the netlist and takes the SRAM macro and the standard
cells as black boxes: it shows that the wires reach the pins of the abstracts, not what the metal inside the macro
is connected to. The flow's power-grid check (OpenROAD PSM) is of no help on this design: it reports
`Unconnected instance sram0/VDD!` and 12,839 unconnected shapes, on a grid that LVS accepts. The usual ways a
macro design dies on silicon are a supply of the macro left floating, a port left open and a supply short, so
these are checked here on the GDS itself.

| check | script | input | what it reports |
|---|---|---|---|
| supplies, shorts, SRAM ports | `gds_power_check.py` (KLayout) | final GDS | nets with a supply and a ground label; labelled supply nets of any cell that do not reach `VPWR` / `VGND`; ports of the SRAM macro that reach no other cell |
| netlist from the layout | `gds_netlist_dump.py` (KLayout), `gds_netlist_to_verilog.jl` | final GDS, cell models | the cells and nets found in the GDS as a Verilog netlist; pins that are no port of the model, open inputs, nets with two drivers, nets without a driver |
| simulation of that netlist | `test/run_gl.sh <netlist>` | the netlist above | the cocotb gate-level suite on what is in the GDS, not on the place-and-route netlist |
| net cross-check | `db_def2oasis`, `db_netxcheck` (MAGPARSER, the author's layout engine; not in this repository) | final DEF, LEFs, cell and macro GDS | every DEF net against the shapes: shorts, opens, pin conflicts, unconnected pins |
| fault injection | `gds_power_check.py -rd mutate=short\|open`, `mutate_gds.py` | final GDS | the checks above must fail on a layout with a supply short, a macro without power, a deleted via |

All metal and via layers (Metal1 to TopMetal1) of the whole hierarchy go into the extraction, the inside of the
macro and of every cell included. The labels name the nets: `VPWR` / `VGND` on the top level, `VDD` / `VSS` in the
cells, `VDD!` / `VSS!` / `VDDARRAY!` and the port names in the macro.

## Commands

```sh
GDS=runs/wokwi/final/gds/tt_um_jxls_protoweave.gds
PDK=$PDK_ROOT/ihp-sg13cmos5l/libs.ref

klayout -b -rd gds_path=$GDS -r tools/layout/gds_power_check.py            # last line: GDS_POWER_CHECK PASS
klayout -b -rd gds_path=$GDS -rd mutate=short -r tools/layout/gds_power_check.py   # must FAIL
klayout -b -rd gds_path=$GDS -rd mutate=open  -r tools/layout/gds_power_check.py   # must FAIL

klayout -b -rd gds_path=$GDS -rd out=gds_netlist.txt -r tools/layout/gds_netlist_dump.py
julia tools/layout/gds_netlist_to_verilog.jl gds_netlist.txt from_gds.v tt_um_jxls_protoweave \
      $PDK/sg13cmos5l_stdcell/verilog/sg13cmos5l_stdcell.v test/sram_model/RM_IHPSG13_1P_1024x32_c2_bm_bist.v
test/run_gl.sh $PWD/from_gds.v                                             # cocotb, gate level
```

Net cross-check with MAGPARSER (`src/db` of that project):

```sh
sed -E 's/^[[:space:]]*[Vv][Ii][Aa][[:space:]]+(Via|TopVia)/VIA \1/; s/^ViaRULE /VIARULE /' \
    $PDK/sg13cmos5l_stdcell/lef/sg13cmos5l_tech.lef > tech.lef     # the IHP file writes "Via" and "ViaRULE"
db_def2oasis runs/wokwi/final/def/tt_um_jxls_protoweave.def lake.oas --lef tech.lef \
    --lef $PDK/sg13cmos5l_stdcell/lef/sg13cmos5l_stdcell.lef \
    --lef $PDK/sg13cmos5l_sram/lef/RM_IHPSG13_1P_1024x32_c2_bm_bist.lef \
    --cells $PDK/sg13cmos5l_stdcell/gds/sg13cmos5l_stdcell.gds \
    --cells $PDK/sg13cmos5l_sram/gds/RM_IHPSG13_1P_1024x32_c2_bm_bist.gds \
    --map $PDK_ROOT/ihp-sg13cmos5l/libs.tech/klayout/tech/sg13cmos5l.map --check-connectivity
db_netxcheck lake.oas errors.oas --csv errors.csv
```

## Results on the 4.8 build (20 ns)

| check | result |
|---|---|
| nets with a supply and a ground label | 0 |
| top-level nets named `VPWR` / `VGND` | 1 / 1 |
| SRAM supplies | `VDD!` and `VDDARRAY!` on `VPWR`, `VSS!` on `VGND` |
| labelled supply nets of any cell not on `VPWR` / `VGND` | 0 |
| placed cells with supply on `VPWR` and ground on `VGND` | 91,660 of 91,660 (33,215 logic cells, 58,444 fill and decap, the macro) |
| SRAM signal ports found in the layout / reaching no other cell | 190 / 0 |
| cells in the netlist from the GDS | 33,216: 4,233 flip-flops, 100 clock gates, 1 SRAM; the counts of the flow's report |
| pins that are no port of the model, open inputs, nets with two drivers, nets without a driver | 0, 0, 0, 0 |
| cocotb gate-level suite on the netlist from the GDS | 9 / 9 pass |
| net cross-check (32,876 DEF nets, 5.37 M shapes, 865,517 pin probes) | 0 shorts, 0 opens, 0 pin conflicts, 0 unconnected pins |
| a Metal4 bar across the power stripes (`mutate=short`) | reported: one net carries `VPWR` and `VGND` |
| the power shapes over the macro removed (`mutate=open`) | reported: `VDD!`, `VDDARRAY!`, `VSS!` of the macro not connected |
| one routing via deleted (`mutate_gds.py`, the 50,000th `Via2_YX`; the three fault injections were run on the 4.7 layout) | reported: a net with one load and no driver |

The extraction of the GDS takes 12 s, the cross-check 5 s.

## What these checks do not show

- **No transistors.** The cells and the macro are taken at their pins and labels, with the PDK's Verilog models
  behind them. Nothing here extracts devices, so the inside of a standard cell and of the SRAM is IHP's.
- **Unlabelled metal inside the macro** is not checked: a rail of the macro that carries no label and is not tied
  to a labelled one would not be reported.
- **No parasitics in the simulation.** The netlist from the GDS is simulated functionally, without delays.
  Timing with the extracted parasitics is the flow's static timing analysis (three corners, SPEF); a simulation
  with the SDF annotated has not been run.
- **Wells, substrate and tap connections** are not checked (the precheck's KLayout DRC covers the layout rules).
