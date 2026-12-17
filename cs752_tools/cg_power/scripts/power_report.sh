#!/bin/bash
# Slice the gate-level core SAIF out of the full rtlsim SAIF and run OpenSTA
# report_power on the matching netlist, at each corner.
#   power_report.sh <variant: base|cg> [corners...]   (default: tt ss ff)
set -euo pipefail
v=$1; shift; CORNERS=${*:-tt ss ff}
CGP=${CGP:-/home/claude/cgpower}
BUILD=${BUILD:-$CGP/src/build}
SYN=$BUILD/hw/syn/yosys/gl_${v}_VX_core_gl_top
RUN=$CGP/runs/gate_$v
mkdir -p $RUN/power
# 1. core subtree (instance 'gl' under the RTL socket), re-rooted as VX_core_gl_top
if [[ ! -s $RUN/core_gate.saif ]]; then
  python3 $CGP/src/hw/scripts/saif_filter.py --instance core/gl --top VX_core_gl_top --rename-root \
    -o $RUN/core_gate.saif $RUN/trace_full.saif
fi
# rtlsim time is 1 unit per clock edge; rescale durations to ps at 800 MHz (625 ps/edge)
if [[ ! -s $RUN/core_gate_scaled.saif ]]; then
  python3 $CGP/scripts/saif_rescale.py $RUN/core_gate.saif $RUN/core_gate_scaled.saif ${HALF_PERIOD_PS:-625}
fi
# 2. OpenSTA, same units/constraints as hw/syn/yosys/run_sta.tcl
for c in $CORNERS; do
  LIB=$BUILD/hw/syn/libs/asap7/lib/asap7_rvt_$c.lib NET=$SYN/out/VX_core_gl_top_sta_short.v TOP=VX_core_gl_top \
  SDC=$SYN/out/VX_core_gl_top.resolved.sdc SAIF=$RUN/core_gate_scaled.saif SAIF_SCOPE=VX_core_gl_top \
  OUT=$RUN/power/power_$c.rpt DOMAINS=${DOMAINS:-} CLK_DRIVERS=${CLK_DRIVERS:-} \
    $CGP/tools/sta/bin/sta -no_init -exit $CGP/scripts/power.tcl > $RUN/power/sta_$c.log 2>&1
  echo "$v $c: $(grep -m1 'Annotated' $RUN/power/sta_$c.log)  $(grep '^Total' $RUN/power/power_$c.rpt)"
done