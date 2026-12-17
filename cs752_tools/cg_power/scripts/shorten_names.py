#!/usr/bin/env python3
"""Rename every escaped identifier (\\a.b[0].c ) in a Yosys netlist to a short id
(gl_<n>), applying one mapping to several files so the simulation netlist and the
STA netlist keep identical names. Verilator 5.050 fails on some of the long
escaped names ("String not in reverse hash map"). Writes the mapping as TSV.
usage: shorten_names.py <map.tsv> <in1.v> <out1.v> [<in2.v> <out2.v> ...]"""
import re, sys
mapfile, pairs = sys.argv[1], sys.argv[2:]
ESC = re.compile(r"\\(\S+)")
names = {}
def short(m):
    k = m.group(1)
    if k not in names:
        names[k] = "gl_%d" % len(names)
    return names[k]
for i in range(0, len(pairs), 2):
    src, dst = pairs[i], pairs[i + 1]
    with open(src) as f, open(dst, "w") as g:
        for line in f:
            g.write(ESC.sub(short, line) if "\\" in line else line)
with open(mapfile, "w") as f:
    for k, v in names.items():
        f.write("%s\t%s\n" % (v, k))
print("renamed %d identifiers" % len(names))