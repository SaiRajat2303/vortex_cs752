#!/usr/bin/env python3
"""List the gated clock nets of a mapped netlist (AND2 output whose input is an ICG
latch Q) with the flops each one clocks. Prints a table and writes a DOMAINS file
("<label> <net>") for power.tcl. The label is the unit name found in the net's
original (pre-shortening) name.
usage: find_gated_domains.py <netlist.v> <names.tsv> <domains.txt> [<clk_drivers.txt>]"""
import re, sys
netf, namesf, outf = sys.argv[1:4]
drvf = sys.argv[4] if len(sys.argv) > 4 else None
net = open(netf).read()
names = dict(l.rstrip("\n").split("\t") for l in open(namesf))
inst = re.compile(r"^\s+(\w+)\s+(\S+)\s*\((.*?)\);", re.S | re.M)
cells = []
for m in inst.finditer(net):
    pins = {k: v.strip() for k, v in re.findall(r"\.(\w+)\(([^()]*)\)", m.group(3))}
    cells.append((m.group(1), m.group(2), pins))
latq = {p["Q"] for t, n, p in cells if t.startswith("DLL")}
gate_cells = {p["Y"]: n for t, n, p in cells if t.startswith("AND2") and (p.get("A") in latq or p.get("B") in latq)}
gates = set(gate_cells)
flops = [p.get("CLK") for t, n, p in cells if t.startswith("DFF")]
lines = []
print("total flops: %d, gated: %d" % (len(flops), sum(c in gates for c in flops)))
for g in sorted(gates):
    orig = names.get(g, g)
    m = re.search(r"\.(\w+?)_(?:cg|block)\b|\.(alu|lsu|fpu|sfu)_block\.", orig)
    label = next((u for u in ("wctl", "alu", "lsu", "fpu", "tcu", "tfu") if u in orig), g)
    print("%-6s %-8s flops=%-6d %s" % (label, g, flops.count(g), orig))
    lines.append("%s %s" % (label, g))
open(outf, "w").write("\n".join(lines) + "\n")
if drvf:
    open(drvf, "w").write("".join("%s/Y\n" % gate_cells[g] for g in sorted(gates)))