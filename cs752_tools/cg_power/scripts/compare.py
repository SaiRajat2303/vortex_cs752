#!/usr/bin/env python3
"""Tabulate OpenSTA report_power for base vs clock-gated runs and compute savings.
usage: compare.py <runs dir> [corners...]   -> prints markdown, writes power_compare.csv
Reads <runs>/gate_{base,cg}/power/power_<corner>.rpt (report_power -digits 6, Watts)."""
import csv, os, re, sys
runs = sys.argv[1]; corners = sys.argv[2:] or ["tt", "ss", "ff"]
ROWS = ["Sequential", "Combinational", "Clock", "Clock net (port-driven)", "Total"]
import math
VDD = {"tt": 0.70, "ss": 0.63, "ff": 0.77}     # ASAP7 RVT nom_voltage per corner
PERIOD_NS = 1.25                                # 800 MHz, 2 transitions per cycle
def clknet_mw(rpt, corner):
    """1/2 C V^2 * density for the port-driven clock net (density = 2/period)."""
    txt = open(rpt + ".clknet").read()
    lo, hi = map(float, re.search(r"Total capacitance:\s*([\d.]+)-([\d.]+)", txt).groups())
    c_f = 0.5 * (lo + hi) * 1e-15                # fF, mean of rise/fall
    return 0.5 * c_f * VDD[corner] ** 2 * (2 / (PERIOD_NS * 1e-9)) * 1e3, 0.5 * (lo + hi) / 1e3
def parse(path):
    d = {}
    for line in open(path):
        f = line.split()
        if f and f[0] in ("Sequential", "Combinational", "Clock", "Total") and len(f) >= 5:
            try:
                d[f[0]] = [float(x) * 1e3 for x in f[1:5]]   # W -> mW
            except ValueError:
                pass
    return d
out = []
for c in corners:
    pb = os.path.join(runs, "gate_base", "power", "power_%s.rpt" % c)
    pc = os.path.join(runs, "gate_cg", "power", "power_%s.rpt" % c)
    if not (os.path.exists(pb) and os.path.exists(pc)):
        continue
    b, g = parse(pb), parse(pc)
    cb, capb = clknet_mw(pb, c); cg_, capg = clknet_mw(pc, c)
    # add the root clock net as its own row and into Total switching/total
    b["Clock net (port-driven)"] = [0, cb, 0, cb]; g["Clock net (port-driven)"] = [0, cg_, 0, cg_]
    for d, x in ((b, cb), (g, cg_)):
        d["Total"] = [d["Total"][0], d["Total"][1] + x, d["Total"][2], d["Total"][3] + x]
    print("\nRoot clock net: %.2f pF base, %.2f pF CG (pin cap only, no wire model)" % (capb, capg))
    print("\n### Corner %s (mW)\n" % c.upper())
    print("| Group | Component | Baseline | Clock-gated | Saved | Saved % |")
    print("|---|---|---:|---:|---:|---:|")
    for r in ROWS:
        for i, comp in enumerate(["Internal", "Switching", "Leakage", "Total"]):
            if r != "Total" and comp != "Total":
                continue
            vb, vg = b.get(r, [0]*4)[i], g.get(r, [0]*4)[i]
            pct = 100 * (vb - vg) / vb if vb else float("nan")
            label = r if r != "Total" else "**Total**"
            print("| %s | %s | %.4f | %.4f | %.4f | %.1f%% |" % (label, comp, vb, vg, vb - vg, pct))
            out.append([c, r, comp, vb, vg, vb - vg, pct])
with open(os.path.join(runs, "power_compare.csv"), "w", newline="") as f:
    w = csv.writer(f); w.writerow(["corner", "group", "component", "base_mW", "cg_mW", "saved_mW", "saved_pct"])
    w.writerows(out)