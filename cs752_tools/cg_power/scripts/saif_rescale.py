#!/usr/bin/env python3
"""rtlsim advances Verilator time by 1 per clock edge, so its SAIF durations are in
half-cycles while the header says 1ps. Multiply DURATION and every per-net state
duration (T0 T1 TZ TX TB) by the half period in ps; toggle counts (TC, IG) stay.
usage: saif_rescale.py <in.saif> <out.saif> <half_period_ps>   (800 MHz -> 625)"""
import re, sys
src, dst, k = sys.argv[1], sys.argv[2], int(sys.argv[3])
dur = re.compile(r"\((T0|T1|TZ|TX|TB|DURATION)\s+(\d+)\)")
with open(src) as f, open(dst, "w") as g:
    for line in f:
        if "(T" in line or "DURATION" in line:
            line = dur.sub(lambda m: "(%s %d)" % (m.group(1), int(m.group(2)) * k), line)
        g.write(line)