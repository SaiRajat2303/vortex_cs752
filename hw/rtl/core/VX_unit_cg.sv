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

// Reactive clock gating, and optionally timeout power gating, of one execution unit.
//
// Clock gating: the unit's clock runs while an instruction is being dispatched to
// it, while any instruction it accepted has not yet committed, or while the unit
// reports other pending work (busy_in). The in-flight count is per instruction: +1
// on a dispatch packet with sop, -1 on a commit packet with eop, so gaps between
// the packets of one instruction never stop the clock early. The enable is
// combinational in the dispatch valid: VX_clockgate samples it while clk is low, so
// the edge that captures a new dispatch is passed and waking costs no cycle.
//
// Power gating (PG = 1): after TIMEOUT consecutive idle cycles (nothing dispatched,
// in flight or pending) the domain powers down. While powered down and while waking
// its clock is off, its reset is held and dispatch_ok is low, so the dispatcher's
// request waits. A dispatch request starts the wake-up: WAKE_LAT cycles, the last
// RESET_CYCLES of them with the clock running so the domain's synchronous resets
// take effect (its state is lost, as after a power-up), then the domain is on again.
// The controller runs on the free clock.

module VX_unit_cg #(
    parameter `STRING INSTANCE_ID = "",
    parameter NUM_PORTS    = 1,
    parameter CTR_W        = 10,
    parameter PG           = 0,
    parameter TIMEOUT      = 64,
    parameter WAKE_LAT     = 20,
    parameter RESET_CYCLES = 8
) (
    input  wire                 clk,
    input  wire                 reset,

    input  wire [NUM_PORTS-1:0] in_valid,     // dispatch request (before dispatch_ok)
    input  wire [NUM_PORTS-1:0] in_start,     // dispatch fire with sop
    input  wire [NUM_PORTS-1:0] out_end,      // commit fire with eop
    input  wire                 busy_in,      // unit-specific pending work

    output wire                 clk_out,
    output wire                 reset_out,    // unit reset: reset, or powered down
    output wire                 dispatch_ok   // the unit may accept a dispatch
);
`ifdef VX_CFG_UNIT_CG_ENABLE
    reg [CTR_W-1:0] inflight;

    wire [CTR_W-1:0] n_start = CTR_W'($countones(in_start));
    wire [CTR_W-1:0] n_end   = CTR_W'($countones(out_end));

    always @(posedge clk) begin
        if (reset) begin
            inflight <= '0;
        end else begin
            inflight <= inflight + n_start - n_end;
        end
    end

    `RUNTIME_ASSERT(reset || (inflight + n_start >= n_end),
        ("%t: *** %s clock-gate in-flight count underflow", $time, INSTANCE_ID))

    wire demand = (| in_valid);
    wire active = demand || (inflight != '0) || busy_in;

    wire powered_on;
    wire wake_reset;    // waking with the clock running and reset held

`ifdef VX_CFG_UNIT_PG_ENABLE
    if (PG != 0) begin : g_pg
        `STATIC_ASSERT(WAKE_LAT >= RESET_CYCLES, ("WAKE_LAT must cover the reset cycles"))
        `STATIC_ASSERT(RESET_CYCLES >= 1, ("at least one reset cycle"))

        localparam S_ON = 2'd0, S_PG = 2'd1, S_WAKE = 2'd2;
        localparam IDLE_W = `CLOG2(TIMEOUT + 1) + 1;
        localparam WAKE_W = `CLOG2(WAKE_LAT + 1) + 1;

        reg [1:0]        state;
        reg [IDLE_W-1:0] idle_cnt;
        reg [WAKE_W-1:0] wake_cnt;

        wire go_pg = (state == S_ON) && ~active && (idle_cnt >= IDLE_W'(TIMEOUT));

        always @(posedge clk) begin
            if (reset) begin
                state    <= S_ON;
                idle_cnt <= '0;
                wake_cnt <= '0;
            end else begin
                case (state)
                S_ON: begin
                    if (go_pg) begin
                        state <= S_PG;
                    end
                    idle_cnt <= active ? '0 : ((idle_cnt >= IDLE_W'(TIMEOUT)) ? idle_cnt : idle_cnt + IDLE_W'(1));
                end
                S_PG: begin
                    if (demand) begin
                        state    <= S_WAKE;
                        wake_cnt <= WAKE_W'(WAKE_LAT - 1);
                    end
                end
                default: begin
                    if (wake_cnt == '0) begin
                        state    <= S_ON;
                        idle_cnt <= '0;
                    end else begin
                        wake_cnt <= wake_cnt - WAKE_W'(1);
                    end
                end
                endcase
            end
        end

        // the domain must be idle when it powers down and must not move while off
        `RUNTIME_ASSERT(reset || (state == S_ON) || (inflight == '0 && ~busy_in),
            ("%t: *** %s power-gated with work in flight", $time, INSTANCE_ID))

        assign powered_on = (state == S_ON);
        assign wake_reset = (state == S_WAKE) && (wake_cnt < WAKE_W'(RESET_CYCLES));

    `ifdef SIMULATION
        reg [63:0] pg_cycles, wake_cycles, pg_entries, stall_cycles;
        always @(posedge clk) begin
            if (reset) begin
                pg_cycles    <= '0;
                wake_cycles  <= '0;
                pg_entries   <= '0;
                stall_cycles <= '0;
            end else begin
                pg_cycles    <= pg_cycles + 64'(state == S_PG);
                wake_cycles  <= wake_cycles + 64'(state == S_WAKE);
                pg_entries   <= pg_entries + 64'(go_pg);
                stall_cycles <= stall_cycles + 64'(demand && (state != S_ON));
            end
        end
        final begin
            $display("PG: %s pg=%0d waking=%0d entries=%0d stall=%0d timeout=%0d wake_lat=%0d",
                INSTANCE_ID, pg_cycles, wake_cycles, pg_entries, stall_cycles, TIMEOUT, WAKE_LAT);
        end
    `endif
    end else begin : g_no_pg
        assign powered_on = 1'b1;
        assign wake_reset = 1'b0;
    end
`else
    `UNUSED_PARAM (PG)
    `UNUSED_PARAM (TIMEOUT)
    `UNUSED_PARAM (WAKE_LAT)
    `UNUSED_PARAM (RESET_CYCLES)
    assign powered_on = 1'b1;
    assign wake_reset = 1'b0;
`endif

    wire clk_en = reset || wake_reset || (powered_on && active);

    VX_clockgate icg (
        .clk_in  (clk),
        .en      (clk_en),
        .clk_out (clk_out)
    );

    assign reset_out   = reset || ~powered_on;
    assign dispatch_ok = powered_on;

`ifdef SIMULATION
    reg [63:0] total_cycles, gated_cycles, wakes;
    reg        clk_en_r;
    always @(posedge clk) begin
        if (reset) begin
            total_cycles <= '0;
            gated_cycles <= '0;
            wakes        <= '0;
            clk_en_r     <= 1'b1;
        end else begin
            total_cycles <= total_cycles + 64'(1);
            gated_cycles <= gated_cycles + 64'(!clk_en);
            wakes        <= wakes + 64'(clk_en && ~clk_en_r);
            clk_en_r     <= clk_en;
        end
    end
    final begin
        $display("CG: %s gated=%0d total=%0d wakes=%0d", INSTANCE_ID, gated_cycles, total_cycles, wakes);
    end
`endif
`else
    `UNUSED_SPARAM (INSTANCE_ID)
    `UNUSED_PARAM (CTR_W)
    `UNUSED_PARAM (PG)
    `UNUSED_PARAM (TIMEOUT)
    `UNUSED_PARAM (WAKE_LAT)
    `UNUSED_PARAM (RESET_CYCLES)
    `UNUSED_VAR (in_valid)
    `UNUSED_VAR (in_start)
    `UNUSED_VAR (out_end)
    `UNUSED_VAR (busy_in)
    assign clk_out     = clk;
    assign reset_out   = reset;
    assign dispatch_ok = 1'b1;
`endif

endmodule
