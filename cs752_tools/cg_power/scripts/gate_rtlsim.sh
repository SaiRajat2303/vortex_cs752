#!/bin/bash
# Build rtlsim with the gate-level core in place of the RTL core, run sgemm on it,
# and keep the core's gate-level SAIF.
#   gate_rtlsim.sh <variant: base|cg> [app args]
# Paths below are this study's layout (CGP=/home/claude/cgpower); override via env.
set -euo pipefail
v=$1; shift; ARGS=${*:--n16}
CGP=${CGP:-/home/claude/cgpower}
BUILD=${BUILD:-$CGP/src/build}
NET=$BUILD/hw/syn/yosys/gl_${v}_VX_core_gl_top/out/VX_core_gl_top_sim_short_mapped.v
CELLS=$CGP/scripts/asap7_rvt_fast_cells.v   # zero-delay models generated from the Liberty (gen_cell_models.py)
NOMEM=$CGP/src/hw/syn/libs/no_mem
OUT=$CGP/runs/gate_$v; LIBDIR=$OUT/lib
BASECFG="-DVX_CFG_NUM_WARPS=4 -DVX_CFG_NUM_THREADS=4 -DVX_CFG_FPU_TYPE_STD"
[[ $v == cg ]] && BASECFG="$BASECFG -DVX_CFG_UNIT_CG_ENABLE"
[[ -s $NET ]] || { echo "missing netlist $NET"; exit 1; }
mkdir -p $LIBDIR
export PATH=$CGP/tools/verilator/bin:$PATH
# 1. librtlsim.so with the gate-level core (adapter replaces VX_core)
make -C $BUILD/sim/rtlsim DESTDIR=$LIBDIR $LIBDIR/librtlsim.so SAIF=1 THREADS=${THREADS:-2} \
  CONFIGS="$BASECFG" \
  RTL_PRE_SRCS="--trace-underscore -Wno-fatal $CGP/scripts/gl_waiver.vlt $CGP/wrap_sim/VX_core_gl_adapter.sv $NET $CELLS $NOMEM/VX_dp_ram_asic.v $NOMEM/VX_sp_ram_asic.v" \
  > $OUT/build.log 2>&1
# 2. run the app from its test directory (kernel.vxbin is loaded from cwd)
APPDIR=$BUILD/tests/regression/sgemm
( cd $APPDIR && rm -f trace.saif && \
  LD_LIBRARY_PATH=$LIBDIR:$BUILD/sw/runtime VORTEX_DRIVER=rtlsim ./sgemm $ARGS ) > $OUT/run.log 2>&1
mv $APPDIR/trace.saif $OUT/trace_full.saif
grep -E "PERF:|PASSED|FAILED" $OUT/run.log