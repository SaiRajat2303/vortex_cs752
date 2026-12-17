#!/usr/bin/env python3
"""Write a simulation copy of a Yosys mapped netlist with the SRAM black-box
parameters restored (run_synth.sh strips them for OpenSTA). Parameters come from
the pre-mapping netlist (<TOP>_syn.v) by instance name; WSELW is dropped because
the behavioral models derive it as a localparam.
usage: restore_bb_params.py <syn.v> <mapped.v> <out.v>"""
import re, sys
syn, mapped, out = sys.argv[1:4]
MODS = ("VX_dp_ram_asic", "VX_sp_ram_asic")
pat = re.compile(r"\b(%s)\s*#\s*\(" % "|".join(MODS))
text = open(syn).read()
params = {}
for m in pat.finditer(text):
    depth, i = 1, m.end()
    while depth:
        depth += {"(": 1, ")": -1}.get(text[i], 0); i += 1
    body = text[m.end():i-1]
    inst = re.match(r"\s*(\\\S+|\w+)", text[i:]).group(1)
    kept = [p.strip() for p in body.split(",") if p.strip() and not p.strip().startswith(".WSELW")]
    params[inst] = ", ".join(kept)
net = open(mapped).read()
n = 0
def sub(m):
    global n
    inst = m.group(2)
    if inst not in params:
        sys.exit("no parameters found for " + inst)
    n += 1
    return "%s #(%s) %s" % (m.group(1), params[inst], inst)
net = re.sub(r"\b(%s)\s+(\\\S+|\w+)(?=\s*\()" % "|".join(MODS), sub, net)
open(out, "w").write(net)
print("restored parameters on %d of %d black-box instances" % (n, len(params)))