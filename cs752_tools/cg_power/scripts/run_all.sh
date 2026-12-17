#!/bin/bash
# End-to-end clock-gating power study for one Vortex core (ASAP7 RVT, 800 MHz, sgemm -n16).
# Baseline = unit_level_cg_step with VX_CFG_UNIT_CG_ENABLE off; CG = same tree with it on.
# Layout: CGP holds tools/, src/ (repo copy, built in src/build), wrap/, wrap_sim/, scripts/, runs/.
# Prereqs (see README): toolchain in $CGP/tools (llvm-vortex, riscv32-gnu-toolchain, libc32,
# libcrt32, verilator 5.050, yosys 0.69 + slang, sta 3.1.0, circt), ASAP7 rvt installed, pyslang 12.
set -euo pipefail
CGP=${CGP:-/home/claude/cgpower}; export CGP
B=$CGP/src/build; S=$CGP/scripts
export PATH=$CGP/tools/verilator/bin:$PATH RAM_FOLD_PYTHON=${RAM_FOLD_PYTHON:-python3}
CFG="-DVX_CFG_NUM_WARPS=4 -DVX_CFG_NUM_THREADS=4"

# 0. RTL reference runs (cycle counts; same workload)
for v in base cg; do
  E=""; [[ $v == cg ]] && E="-DVX_CFG_UNIT_CG_ENABLE"
  mkdir -p $CGP/runs/rtl_$v
  ( cd $CGP/runs/rtl_$v && CONFIGS="$CFG -DVX_CFG_FPU_TYPE_STD $E" $B/ci/blackbox.sh --driver=rtlsim --app=sgemm --args="-n16" > run.log 2>&1 )
done

# 1. synthesis: identical settings, only the CG define differs
for v in base cg; do
  E=""; [[ $v == cg ]] && E="-DVX_CFG_UNIT_CG_ENABLE"
  make -C $B/hw/syn/yosys timing PREFIX=gl_$v TOP_LEVEL_ENTITY=VX_core_gl_top \
    EXTRA_INCLUDE="-I$CGP/wrap" EXTRA_CONFIGS="$CFG $E" > $CGP/runs/syn_$v.log 2>&1
  D=$B/hw/syn/yosys/gl_${v}_VX_core_gl_top/out
  python3 $S/restore_bb_params.py $D/VX_core_gl_top_syn.v $D/VX_core_gl_top_mapped.v $D/VX_core_gl_top_sim_mapped.v
  python3 $S/shorten_names.py $D/names.tsv $D/VX_core_gl_top_mapped.v $D/VX_core_gl_top_sta_short.v \
    $D/VX_core_gl_top_sim_mapped.v $D/VX_core_gl_top_sim_short_mapped.v
done

# 2. zero-delay cell models for every cell the two netlists use
cat $B/hw/syn/yosys/gl_{base,cg}_VX_core_gl_top/out/VX_core_gl_top_sta_short.v \
  | grep -oE "^\s+[A-Za-z0-9_]+_ASAP7_75t_R " | awk '{print $1}' | sort -u > $S/used_cells.txt
python3 $S/gen_cell_models.py $B/hw/syn/libs/asap7/lib/asap7_rvt_tt.lib $S/used_cells.txt $S/asap7_rvt_fast_cells.v

# 3. gate-level SAIF: sgemm on each netlist inside rtlsim (must PASS with the RTL cycle count)
for v in base cg; do $S/gate_rtlsim.sh $v -n16; done

# 4. OpenSTA report_power with the gate-level SAIF, three corners, then the table
$S/power_report.sh base tt ss ff
python3 $S/find_gated_domains.py $B/hw/syn/yosys/gl_cg_VX_core_gl_top/out/VX_core_gl_top_sta_short.v $B/hw/syn/yosys/gl_cg_VX_core_gl_top/out/names.tsv $CGP/runs/domains_cg.txt $CGP/runs/clkdrv_cg.txt
DOMAINS=$CGP/runs/domains_cg.txt CLK_DRIVERS=$CGP/runs/clkdrv_cg.txt $S/power_report.sh cg tt ss ff
python3 $S/compare.py $CGP/runs tt ss ff