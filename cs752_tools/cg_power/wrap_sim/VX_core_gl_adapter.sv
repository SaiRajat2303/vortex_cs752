// rtlsim adapter for the CG power study: a module named VX_core with the RTL
// core's ports, whose body is the synthesized gate-level netlist
// (VX_core_gl_top, mapped to ASAP7 cells). Passing this file to Verilator ahead
// of the RTL search path replaces hw/rtl/core/VX_core.sv; the caches, memory,
// KMU and runtime around the core stay RTL, so the kernel runs closed-loop.
`include "VX_define.vh"

module VX_core import VX_gpu_pkg::*; #(
    parameter `STRING INSTANCE_ID = ""
) (
`ifdef SCOPE
    `SCOPE_IO_DECL
`endif
    input wire              clk,
    input wire              reset,
    input wire [CORE_ID_WIDTH-1:0] core_id,
`ifdef PERF_ENABLE
    input sysmem_perf_t     sysmem_perf,
`endif
    VX_dcr_bus_if.slave     dcr_bus_if,
    VX_mem_bus_if.master    dcache_bus_if [DCACHE_NUM_REQS],
    VX_mem_bus_if.master    icache_bus_if [ICACHE_NUM_REQS],
    input wire              dcache_path_drained,
    VX_kmu_bus_if.slave     kmu_bus_if,
    VX_gbar_bus_if.master   gbar_bus_if,
    input wire              launch_busy,
    output wire [`VX_CFG_NUM_LSU_BLOCKS-1:0] lsu_busy,
    output wire             busy
);
`ifdef PERF_ENABLE
    `UNUSED_VAR (sysmem_perf)
`endif
`ifdef VX_CFG_VM_ENABLE
    `STATIC_ASSERT(0, ("gate-level core adapter: VM is not supported"))
`endif
`ifdef VX_CFG_EXT_DXA_ENABLE
    `STATIC_ASSERT(0, ("gate-level core adapter: DXA is not supported"))
`endif
    `UNUSED_SPARAM (INSTANCE_ID)

    wire [DCACHE_NUM_REQS-1:0]                         dc_req_valid, dc_req_rw, dc_req_ready;
    wire [DCACHE_NUM_REQS-1:0][DCACHE_WORD_SIZE-1:0]   dc_req_byteen;
    wire [DCACHE_NUM_REQS-1:0][DCACHE_ADDR_WIDTH-1:0]  dc_req_addr;
    wire [DCACHE_NUM_REQS-1:0][MEM_ATTR_WIDTH-1:0]     dc_req_attr;
    wire [DCACHE_NUM_REQS-1:0][DCACHE_WORD_SIZE*8-1:0] dc_req_data, dc_rsp_data;
    wire [DCACHE_NUM_REQS-1:0][DCACHE_TAG_WIDTH-1:0]   dc_req_tag, dc_rsp_tag;
    wire [DCACHE_NUM_REQS-1:0]                         dc_rsp_valid, dc_rsp_ready;

    for (genvar i = 0; i < DCACHE_NUM_REQS; ++i) begin : g_dc
        assign dcache_bus_if[i].req_valid       = dc_req_valid[i];
        assign dcache_bus_if[i].req_data.rw     = dc_req_rw[i];
        assign dcache_bus_if[i].req_data.byteen = dc_req_byteen[i];
        assign dcache_bus_if[i].req_data.addr   = dc_req_addr[i];
        assign dcache_bus_if[i].req_data.attr   = dc_req_attr[i];
        assign dcache_bus_if[i].req_data.data   = dc_req_data[i];
        assign dcache_bus_if[i].req_data.tag    = dc_req_tag[i];
        assign dc_req_ready[i]                  = dcache_bus_if[i].req_ready;
        assign dc_rsp_valid[i]                  = dcache_bus_if[i].rsp_valid;
        assign dc_rsp_data[i]                   = dcache_bus_if[i].rsp_data.data;
        assign dc_rsp_tag[i]                    = dcache_bus_if[i].rsp_data.tag;
        assign dcache_bus_if[i].rsp_ready       = dc_rsp_ready[i];
    end

    wire [ICACHE_NUM_REQS-1:0]                         ic_req_valid, ic_req_rw, ic_req_ready;
    wire [ICACHE_NUM_REQS-1:0][ICACHE_WORD_SIZE-1:0]   ic_req_byteen;
    wire [ICACHE_NUM_REQS-1:0][ICACHE_ADDR_WIDTH-1:0]  ic_req_addr;
    wire [ICACHE_NUM_REQS-1:0][ICACHE_WORD_SIZE*8-1:0] ic_req_data, ic_rsp_data;
    wire [ICACHE_NUM_REQS-1:0][ICACHE_TAG_WIDTH-1:0]   ic_req_tag, ic_rsp_tag;
    wire [ICACHE_NUM_REQS-1:0]                         ic_rsp_valid, ic_rsp_ready;

    for (genvar i = 0; i < ICACHE_NUM_REQS; ++i) begin : g_ic
        assign icache_bus_if[i].req_valid       = ic_req_valid[i];
        assign icache_bus_if[i].req_data.rw     = ic_req_rw[i];
        assign icache_bus_if[i].req_data.byteen = ic_req_byteen[i];
        assign icache_bus_if[i].req_data.addr   = ic_req_addr[i];
        assign icache_bus_if[i].req_data.attr   = '0;   // VX_core_top drops the icache attr too
        assign icache_bus_if[i].req_data.data   = ic_req_data[i];
        assign icache_bus_if[i].req_data.tag    = ic_req_tag[i];
        assign ic_req_ready[i]                  = icache_bus_if[i].req_ready;
        assign ic_rsp_valid[i]                  = icache_bus_if[i].rsp_valid;
        assign ic_rsp_data[i]                   = icache_bus_if[i].rsp_data.data;
        assign ic_rsp_tag[i]                    = icache_bus_if[i].rsp_data.tag;
        assign icache_bus_if[i].rsp_ready       = ic_rsp_ready[i];
    end

    VX_core_gl_top gl (
        .clk                 (clk),
        .reset               (reset),
        .core_id             (core_id),
        .dcache_path_drained (dcache_path_drained),
        .launch_busy         (launch_busy),

        .dcache_req_valid    (dc_req_valid),
        .dcache_req_rw       (dc_req_rw),
        .dcache_req_byteen   (dc_req_byteen),
        .dcache_req_addr     (dc_req_addr),
        .dcache_req_attr     (dc_req_attr),
        .dcache_req_data     (dc_req_data),
        .dcache_req_tag      (dc_req_tag),
        .dcache_req_ready    (dc_req_ready),
        .dcache_rsp_valid    (dc_rsp_valid),
        .dcache_rsp_data     (dc_rsp_data),
        .dcache_rsp_tag      (dc_rsp_tag),
        .dcache_rsp_ready    (dc_rsp_ready),

        .icache_req_valid    (ic_req_valid),
        .icache_req_rw       (ic_req_rw),
        .icache_req_byteen   (ic_req_byteen),
        .icache_req_addr     (ic_req_addr),
        .icache_req_data     (ic_req_data),
        .icache_req_tag      (ic_req_tag),
        .icache_req_ready    (ic_req_ready),
        .icache_rsp_valid    (ic_rsp_valid),
        .icache_rsp_data     (ic_rsp_data),
        .icache_rsp_tag      (ic_rsp_tag),
        .icache_rsp_ready    (ic_rsp_ready),

        .gbar_req_valid      (gbar_bus_if.req_valid),
        .gbar_req_id         (gbar_bus_if.req_data.id),
        .gbar_req_size_m1    (gbar_bus_if.req_data.size_m1),
        .gbar_req_core_id    (gbar_bus_if.req_data.core_id),
        .gbar_req_ready      (gbar_bus_if.req_ready),
        .gbar_rsp_valid      (gbar_bus_if.rsp_valid),
        .gbar_rsp_id         (gbar_bus_if.rsp_data.id),
        .gbar_rsp_ready      (gbar_bus_if.rsp_ready),

        .dcr_req_valid       (dcr_bus_if.req_valid),
        .dcr_req_rw          (dcr_bus_if.req_data.rw),
        .dcr_req_addr        (dcr_bus_if.req_data.addr),
        .dcr_req_data        (dcr_bus_if.req_data.data),
        .dcr_rsp_valid       (dcr_bus_if.rsp_valid),
        .dcr_rsp_data        (dcr_bus_if.rsp_data.data),

        .kmu_valid           (kmu_bus_if.valid),
        .kmu_kind            (kmu_bus_if.kind),
        .kmu_eop             (kmu_bus_if.eop),
        .kmu_dest            (kmu_bus_if.dest),
        .kmu_data            (kmu_bus_if.data),
        .kmu_ready           (kmu_bus_if.ready),

        .lsu_busy            (lsu_busy),
        .busy                (busy)
    );
endmodule