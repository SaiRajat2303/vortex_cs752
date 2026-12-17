#!/usr/bin/env python3
"""Bar charts from power_compare.csv: total power per corner, and the TT breakdown.
usage: plot_power.py <power_compare.csv> <outdir>"""
import csv, sys, os
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
src, outdir = sys.argv[1], sys.argv[2]
rows = list(csv.DictReader(open(src)))
val = {(r["corner"], r["group"]): (float(r["base_mW"]), float(r["cg_mW"])) for r in rows if r["component"] == "Total"}
BASE, CG, INK, MUTED, GRID = "#1F78B4", "#843C0C", "#111111", "#555555", "#E6E6E6"
plt.rcParams.update({"font.family": "DejaVu Sans", "font.size": 11, "axes.edgecolor": "#BFBFBF",
                     "axes.labelcolor": INK, "xtick.color": INK, "ytick.color": MUTED})

def style(ax, ylabel, loc="upper left"):
    ax.set_ylabel(ylabel)
    ax.yaxis.grid(True, color=GRID); ax.set_axisbelow(True)
    for s in ("top", "right"): ax.spines[s].set_visible(False)
    ax.legend(frameon=False, loc=loc)

# 1. total power per corner
corners = [c for c in ("tt", "ss", "ff") if (c, "Total") in val]
fig, ax = plt.subplots(figsize=(7, 4.2), dpi=200)
w, xs = 0.36, range(len(corners))
for k, (lab, col, off) in enumerate((("Baseline (no gating)", BASE, -w/2), ("Gating", CG, w/2))):
    ys = [val[(c, "Total")][k] for c in corners]
    bars = ax.bar([x + off for x in xs], ys, w - 0.03, color=col, label=lab)
    for b, y in zip(bars, ys):
        ax.text(b.get_x() + b.get_width()/2, y + 0.8, "%.1f" % y, ha="center", va="bottom", fontsize=10, color=MUTED)
for x, c in zip(xs, corners):
    b, g = val[(c, "Total")]
    ax.text(x, max(b, g) + 6, "−%.1f%%" % (100*(b-g)/b), ha="center", fontsize=11, fontweight="bold", color=INK)
ax.set_xticks(list(xs)); ax.set_xticklabels([c.upper() for c in corners])
ax.set_ylim(0, max(v[0] for k, v in val.items() if k[1] == "Total") * 1.25)
ax.set_title("Vortex core power, sgemm -n16, ASAP7 @ 800 MHz", loc="left", fontsize=12, color=INK)
style(ax, "Power (mW)")
fig.tight_layout(); fig.savefig(os.path.join(outdir, "cg_power_total.png"), facecolor="white"); plt.close(fig)

# 2. TT breakdown (clock nets = port-driven root net + gated nets/ICG)
c = "tt"
groups = [("Flops (sequential)", [val[(c, "Sequential")]]),
          ("Clock nets", [val[(c, "Clock net (port-driven)")], val[(c, "Clock")]]),
          ("Combinational", [val[(c, "Combinational")]])]
fig, ax = plt.subplots(figsize=(7, 4.2), dpi=200)
xs = range(len(groups))
for k, (lab, col, off) in enumerate((("Baseline (no gating)", BASE, -w/2), ("Gating", CG, w/2))):
    ys = [sum(p[k] for p in parts) for _, parts in groups]
    bars = ax.bar([x + off for x in xs], ys, w - 0.03, color=col, label=lab)
    for b, y in zip(bars, ys):
        ax.text(b.get_x() + b.get_width()/2, y + 0.5, "%.2f" % y, ha="center", va="bottom", fontsize=10, color=MUTED)
ax.set_xticks(list(xs)); ax.set_xticklabels([g for g, _ in groups])
ax.set_ylim(0, 45)
ax.set_title("Where the saving comes from (TT, mW)", loc="left", fontsize=12, color=INK)
style(ax, "Power (mW)", loc="upper right")
fig.tight_layout(); fig.savefig(os.path.join(outdir, "cg_power_breakdown_tt.png"), facecolor="white"); plt.close(fig)
print("ok")