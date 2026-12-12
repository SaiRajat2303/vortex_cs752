// Copyright © 2019-2023
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
// http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

`include "VX_define.vh"

module VX_execute import VX_gpu_pkg::*;
`ifdef VX_CFG_EXT_TCU_ENABLE
import VX_tcu_pkg::*;
`endif
#(
    parameter `STRING INSTANCE_ID = ""
) (
    `SCOPE_IO_DECL

    input wire              clk,
    input wire              reset,

    input wire [CORE_ID_WIDTH-1:0] core_id,

    // LSU memory paths
`ifdef PERF_ENABLE
    output wire [`VX_CFG_NUM_LSU_BLOCKS-1:0][`VX_CFG_NUM_LSU_LANES-1:0] lsu_perf_rd_req_fire,
    output wire [`VX_CFG_NUM_LSU_BLOCKS-1:0][`VX_CFG_NUM_LSU_LANES-1:0] lsu_perf_wr_req_fire,
    output wire [`VX_CFG_NUM_LSU_BLOCKS-1:0][`VX_CFG_NUM_LSU_LANES-1:0] lsu_perf_rsp_fire,
    output wire [`VX_CFG_NUM_LSU_BLOCKS-1:0][PERF_CTR_BITS-1:0] lsu_coalescer_misses,
`endif
    output wire [`VX_CFG_NUM_LSU_BLOCKS-1:0] lsu_sched_empty,
    output wire [`VX_CFG_NUM_LSU_BLOCKS-1:0] lsu_store_empty,
    output wire [`VX_CFG_NUM_LSU_BLOCKS-1:0] lsu_busy,
`ifdef VX_CFG_LMEM_ENABLE
    VX_lsu_mem_if.master    lmem_if [`VX_CFG_NUM_LSU_BLOCKS],
`endif
    VX_mem_bus_if.master    dcache_bus_if [DCACHE_NUM_REQS],

    // dispatch interface
    VX_dispatch_if.slave    dispatch_if [NUM_EX_UNITS * `VX_CFG_ISSUE_WIDTH],

    // commit interface
    VX_commit_if.master     commit_if [NUM_EX_UNITS * `VX_CFG_ISSUE_WIDTH],

    // per-block ports of the core-wide SFU and TCU services
`ifdef VX_CFG_EXT_DXA_ENABLE
    VX_dxa_req_bus_if.master dxa_req_bus_if [`VX_CFG_NUM_SFU_BLOCKS],
`endif

`ifdef VX_CFG_EXT_TEX_ENABLE
    VX_tex_bus_if.master    tex_bus_if [`VX_CFG_NUM_SFU_BLOCKS],
`endif

`ifdef VX_CFG_EXT_OM_ENABLE
`endif

`ifdef VX_CFG_EXT_RASTER_ENABLE
    // FWD raster payload-stage write port (from the core-level distributor).
`endif

`ifdef VX_CFG_EXT_RTU_ENABLE
    VX_rtu_bus_if.master    rtu_bus_if [`VX_CFG_NUM_SFU_BLOCKS],
    VX_sched_unlock_if.master sched_unlock_if [`VX_CFG_NUM_SFU_BLOCKS],
`endif

`ifdef VX_CFG_TCU_WGMMA_ENABLE
    output wire [`VX_CFG_NUM_TCU_BLOCKS-1:0] tcu_exec_valid,
    output wire [`VX_CFG_NUM_TCU_BLOCKS-1:0] tcu_exec_ready,
    output tcu_execute_t    tcu_exec_data [`VX_CFG_NUM_TCU_BLOCKS],
    input wire [`VX_CFG_NUM_TCU_BLOCKS-1:0][TCU_WG_A_DATA_SIZE-1:0][`VX_CFG_XLEN-1:0] tcu_tbuf_rs1_data,
    input wire [`VX_CFG_NUM_TCU_BLOCKS-1:0][TCU_WG_RS2_WIDTH-1:0][`VX_CFG_XLEN-1:0]   tcu_tbuf_rs2_data,
    input wire [`VX_CFG_NUM_TCU_BLOCKS-1:0] tcu_tbuf_ready,
`endif

    // scheduler interfaces
    VX_sched_csr_if.slave   sched_csr_if [`VX_CFG_NUM_SFU_BLOCKS],
    VX_branch_ctl_if.master branch_ctl_if [`VX_CFG_NUM_ALU_BLOCKS],
    VX_warp_shared_if.master warp_shared_if [`VX_CFG_NUM_SFU_BLOCKS],
    VX_warp_ctl_if.master   warp_ctl_if [`VX_CFG_NUM_SFU_BLOCKS],
    input cta_bcast_t       cta_bcast
);

`ifdef VX_CFG_EXT_F_ENABLE
    VX_fpu_csr_if fpu_csr_if[`VX_CFG_NUM_FPU_BLOCKS]();
    // The FPU blocks register their fflags writes to the CSR file; a write is pending
    // until the unit's next clock edge clears it.
    wire fpu_csr_write_pending;
    wire [`VX_CFG_NUM_FPU_BLOCKS-1:0] fpu_csr_write_enables;
    for (genvar i = 0; i < `VX_CFG_NUM_FPU_BLOCKS; ++i) begin : g_fpu_csr_pending
        assign fpu_csr_write_enables[i] = fpu_csr_if[i].write_enable;
    end
    assign fpu_csr_write_pending = (| fpu_csr_write_enables);
`endif

    // Unit-level clock gating (VX_CFG_UNIT_CG_ENABLE): one gated clock per unit, held
    // while the unit has nothing dispatched or in flight. Without the option each
    // unit clock is clk.
    // Power gating (VX_CFG_UNIT_PG_ENABLE) of the FPU and TCU units: while a unit is
    // powered down or waking, its reset is held and its dispatch handshakes are masked,
    // so the requests wait in the dispatcher.
`define UNIT_CG(name, ex, busy, pg, bet) \
    wire name``_clk, name``_reset, name``_dispatch_ok; \
    wire [`VX_CFG_ISSUE_WIDTH-1:0] name``_cg_valid, name``_cg_start, name``_cg_end; \
    for (genvar i = 0; i < `VX_CFG_ISSUE_WIDTH; ++i) begin : g_``name``_cg_ports \
        assign name``_cg_valid[i] = dispatch_if[ex * `VX_CFG_ISSUE_WIDTH + i].valid; \
        assign name``_cg_start[i] = dispatch_if[ex * `VX_CFG_ISSUE_WIDTH + i].valid \
                                 && dispatch_if[ex * `VX_CFG_ISSUE_WIDTH + i].ready \
                                 && dispatch_if[ex * `VX_CFG_ISSUE_WIDTH + i].data.sop; \
        assign name``_cg_end[i]   = commit_if[ex * `VX_CFG_ISSUE_WIDTH + i].valid \
                                 && commit_if[ex * `VX_CFG_ISSUE_WIDTH + i].ready \
                                 && commit_if[ex * `VX_CFG_ISSUE_WIDTH + i].data.eop; \
    end \
    VX_unit_cg #( \
        .INSTANCE_ID  (`SFORMATF(("%s-%s-cg", INSTANCE_ID, `"name`"))), \
        .NUM_PORTS    (`VX_CFG_ISSUE_WIDTH), \
        .PG           (pg), \
        .TIMEOUT      (`VX_CFG_PG_TIMEOUT), \
        .WAKE_LAT     (`VX_CFG_PG_WAKE_LAT), \
        .RESET_CYCLES (`VX_CFG_PG_RESET_CYCLES), \
        .BET          (bet) \
    ) name``_cg ( \
        .clk         (clk), \
        .reset       (reset), \
        .pg_epoch    (cta_bcast.pg_epoch), \
        .in_valid    (name``_cg_valid), \
        .in_start    (name``_cg_start), \
        .out_end     (name``_cg_end), \
        .busy_in     (busy), \
        .clk_out     (name``_clk), \
        .reset_out   (name``_reset), \
        .dispatch_ok (name``_dispatch_ok) \
    )

`define PG_DISPATCH(name, ex) \
    VX_dispatch_if name``_pg_dispatch_if[`VX_CFG_ISSUE_WIDTH](); \
    for (genvar i = 0; i < `VX_CFG_ISSUE_WIDTH; ++i) begin : g_``name``_pg_dispatch \
        assign name``_pg_dispatch_if[i].valid = dispatch_if[ex * `VX_CFG_ISSUE_WIDTH + i].valid && name``_dispatch_ok; \
        assign name``_pg_dispatch_if[i].data  = dispatch_if[ex * `VX_CFG_ISSUE_WIDTH + i].data; \
        assign dispatch_if[ex * `VX_CFG_ISSUE_WIDTH + i].ready = name``_pg_dispatch_if[i].ready && name``_dispatch_ok; \
    end

    // The TCU's metadata loads (TCU_META_ENABLE) go through the LSU: a TCU request
    // keeps the LSU clocked, a pending response keeps the TCU clocked.
    wire tcu_lsu_req_active, tcu_lsu_rsp_active;

    `UNIT_CG(alu, EX_ALU, 1'b0, 0, 0);
    `UNUSED_VAR ({alu_reset, alu_dispatch_ok})
    // The LSU keeps memory requests and stores pending after commit.
    `UNIT_CG(lsu, EX_LSU, ((| lsu_busy) || tcu_lsu_req_active), 0, 0);
    `UNUSED_VAR ({lsu_reset, lsu_dispatch_ok})
`ifdef VX_CFG_EXT_F_ENABLE
    `UNIT_CG(fpu, EX_FPU, fpu_csr_write_pending, 1, `VX_CFG_PG_BET_FPU);
    `PG_DISPATCH(fpu, EX_FPU)
`endif
`ifdef VX_CFG_EXT_TCU_ENABLE
    `UNIT_CG(tcu, EX_TCU, tcu_lsu_rsp_active, 1, `VX_CFG_PG_BET_TCU);
    `PG_DISPATCH(tcu, EX_TCU)
`else
    `UNUSED_VAR (tcu_lsu_rsp_active)
`endif
`undef PG_DISPATCH
`undef UNIT_CG

    VX_alu_unit #(
        .INSTANCE_ID (`SFORMATF(("%s-alu", INSTANCE_ID)))
    ) alu_unit (
        .clk            (alu_clk),
        .reset          (reset),
        .dispatch_if    (dispatch_if[EX_ALU * `VX_CFG_ISSUE_WIDTH +: `VX_CFG_ISSUE_WIDTH]),
        .commit_if      (commit_if[EX_ALU * `VX_CFG_ISSUE_WIDTH +: `VX_CFG_ISSUE_WIDTH]),
        .branch_ctl_if  (branch_ctl_if)
    );

`ifdef SCOPE
    localparam SCOPE_COUNT = 1 + `VX_CFG_EXT_TCU_ENABLED;
`endif
    `SCOPE_IO_SWITCH (SCOPE_COUNT);

`ifdef TCU_META_ENABLE
    // TCU_LD memory clients of the LSU blocks' schedulers
    VX_lsu_sched_if lsu_tcu_mem_if [`VX_CFG_NUM_LSU_BLOCKS]();
    wire [`VX_CFG_NUM_LSU_BLOCKS-1:0] tcu_lsu_req_valid, tcu_lsu_rsp_valid;
    for (genvar i = 0; i < `VX_CFG_NUM_LSU_BLOCKS; ++i) begin : g_tcu_lsu_active
        assign tcu_lsu_req_valid[i] = lsu_tcu_mem_if[i].req_valid;
        assign tcu_lsu_rsp_valid[i] = lsu_tcu_mem_if[i].rsp_valid;
    end
    assign tcu_lsu_req_active = (| tcu_lsu_req_valid);
    assign tcu_lsu_rsp_active = (| tcu_lsu_rsp_valid);
`else
    assign tcu_lsu_req_active = 1'b0;
    assign tcu_lsu_rsp_active = 1'b0;
`endif

    VX_lsu_unit #(
        .INSTANCE_ID (`SFORMATF(("%s-lsu", INSTANCE_ID)))
    ) lsu_unit (
        `SCOPE_IO_BIND  (0)
        .clk             (lsu_clk),
        .reset           (reset),
        .core_id         (core_id),
        .dispatch_if         (dispatch_if[EX_LSU * `VX_CFG_ISSUE_WIDTH +: `VX_CFG_ISSUE_WIDTH]),
        .commit_if           (commit_if[EX_LSU * `VX_CFG_ISSUE_WIDTH +: `VX_CFG_ISSUE_WIDTH]),
    `ifdef PERF_ENABLE
        .perf_rd_req_fire    (lsu_perf_rd_req_fire),
        .perf_wr_req_fire    (lsu_perf_wr_req_fire),
        .perf_rsp_fire       (lsu_perf_rsp_fire),
        .coalescer_misses    (lsu_coalescer_misses),
    `endif
    `ifdef TCU_META_ENABLE
        .tcu_mem_if          (lsu_tcu_mem_if),
    `endif
        .sched_empty         (lsu_sched_empty),
        .store_empty         (lsu_store_empty),
        .busy                (lsu_busy),
    `ifdef VX_CFG_LMEM_ENABLE
        .lmem_if             (lmem_if),
    `endif
        .dcache_bus_if       (dcache_bus_if)
    );

`ifdef VX_CFG_EXT_F_ENABLE
    VX_fpu_unit #(
        .INSTANCE_ID (`SFORMATF(("%s-fpu", INSTANCE_ID)))
    ) fpu_unit (
        .clk            (fpu_clk),
        .reset          (fpu_reset),
        .dispatch_if    (fpu_pg_dispatch_if),
        .commit_if      (commit_if[EX_FPU * `VX_CFG_ISSUE_WIDTH +: `VX_CFG_ISSUE_WIDTH]),
        .fpu_csr_if     (fpu_csr_if)
    );
`endif

`ifdef VX_CFG_EXT_TCU_ENABLE
    VX_tcu_unit #(
        .INSTANCE_ID (`SFORMATF(("%s-tcu", INSTANCE_ID)))
    ) tcu_unit (
        `SCOPE_IO_BIND  (1)
        .clk              (tcu_clk),
        .reset            (tcu_reset),
    `ifdef VX_CFG_TCU_WGMMA_ENABLE
        .exec_valid       (tcu_exec_valid),
        .exec_ready       (tcu_exec_ready),
        .exec_data        (tcu_exec_data),
        .tbuf_rs1_data    (tcu_tbuf_rs1_data),
        .tbuf_rs2_data    (tcu_tbuf_rs2_data),
        .tbuf_ready       (tcu_tbuf_ready),
    `endif
    `ifdef TCU_META_ENABLE
        .tcu_mem_if       (lsu_tcu_mem_if),
    `endif
        .dispatch_if      (tcu_pg_dispatch_if),
        .commit_if        (commit_if[EX_TCU * `VX_CFG_ISSUE_WIDTH +: `VX_CFG_ISSUE_WIDTH])
    );
`endif

    VX_sfu_unit #(
        .INSTANCE_ID (`SFORMATF(("%s-sfu", INSTANCE_ID)))
    ) sfu_unit (
        .clk            (clk),
        .reset          (reset),
        .core_id        (core_id),
        .dispatch_if    (dispatch_if[EX_SFU * `VX_CFG_ISSUE_WIDTH +: `VX_CFG_ISSUE_WIDTH]),
        .commit_if      (commit_if[EX_SFU * `VX_CFG_ISSUE_WIDTH +: `VX_CFG_ISSUE_WIDTH]),
    `ifdef VX_CFG_EXT_F_ENABLE
        .fpu_csr_if     (fpu_csr_if),
    `endif
    `ifdef VX_CFG_EXT_DXA_ENABLE
        .dxa_req_bus_if (dxa_req_bus_if),
    `endif
    `ifdef VX_CFG_EXT_TEX_ENABLE
        .tex_bus_if     (tex_bus_if),
    `endif
    `ifdef VX_CFG_EXT_RTU_ENABLE
        .rtu_bus_if     (rtu_bus_if),
        .sched_unlock_if (sched_unlock_if),
    `endif
        .sched_csr_if   (sched_csr_if),
        .warp_shared_if (warp_shared_if),
        .warp_ctl_if    (warp_ctl_if),
        .cta_bcast      (cta_bcast)
    );

endmodule
