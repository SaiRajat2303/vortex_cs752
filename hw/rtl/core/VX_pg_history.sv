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

// History-guided power-gating timeout of one PG domain.
//
// A small table keyed on the kernel entry PC holds, per kernel, the timeout index N*
// (candidates {0, 8, 16, ..., 16384, never}) and a 2-bit confidence. At a launch the
// entry is looked up: confidence >= THETA and N* != 0 runs the launch with timeout N*;
// N* = 0 starts the launch powered down and uses FALLBACK once the unit is woken; a
// miss or a low confidence runs with FALLBACK. During the launch the domain's idle
// runs are recorded: the run before first use (lead), the runs between uses (binned
// on the candidate edges, count and length sum per bin, so the per-candidate cost is
// exact) and the run after last use (tail). At the end of the launch the timeout with
// the largest leakage saving (power-gated cycles minus BET per wake) whose wake stalls
// (STALL cycles per wake) stay within CAP_PCT percent of the launch is chosen, the
// smallest such timeout on a tie and never if none qualifies. The entry's confidence
// rises when the new choice is within one candidate of the stored one and falls
// otherwise; at zero the entry is replaced.

module VX_pg_history import VX_gpu_pkg::*; #(
    parameter `STRING INSTANCE_ID = "",
    parameter BET      = 799,
    parameter FALLBACK = 128,
    parameter STALL    = 21,
    parameter CAP_PCT  = 1,
    parameter ENTRIES  = 8,
    parameter THETA    = 2,
    parameter CNT_W    = 20,
    parameter TO_W     = 16
) (
    input wire              clk,
    input wire              reset,

    input pg_epoch_t        pg_epoch,
    input wire              active,         // the domain is busy this cycle

    output wire [TO_W-1:0]  timeout,
    output wire             timeout_never,
    output wire             launch_valid,   // a launch's settings apply from now
    output wire             launch_stay     // start the launch powered down
);
    localparam NBINS   = 13;               // idle-run bins, bin j = (edge j, edge j+1]
    localparam IDX_NEVER = 4'd13;            // 14 timeout candidates, the last = never
    localparam WAY_W   = `UP(`CLOG2(ENTRIES));
    localparam LEN_W   = 32;
    localparam E_W     = 48;

    `STATIC_ASSERT (FALLBACK < (1 << TO_W), ("FALLBACK does not fit the timeout"))
    `STATIC_ASSERT (TO_W >= 15, ("the timeout must hold the largest candidate"))
    `STATIC_ASSERT (THETA >= 1 && THETA <= 3, ("invalid confidence threshold"))

    function automatic [LEN_W-1:0] cand_cycles(input [3:0] idx);
        cand_cycles = (idx == 4'd0) ? '0 : (LEN_W'(1) << (idx + 4'd2));
    endfunction

    function automatic [3:0] bin_of(input [LEN_W-1:0] len);
        bin_of = 4'd0;
        for (integer j = 1; j < NBINS; ++j) begin
            if (len > (LEN_W'(1) << (j + 2))) begin
                bin_of = 4'(j);
            end
        end
    endfunction

    function automatic [LEN_W-1:0] sat_inc(input [LEN_W-1:0] x);
        sat_inc = (& x) ? x : (x + LEN_W'(1));
    endfunction

    // ---- table ------------------------------------------------------------
    reg [ENTRIES-1:0]      tbl_valid;
    reg [PC_BITS-1:0]      tbl_tag  [ENTRIES];
    reg [3:0]              tbl_n    [ENTRIES];
    reg [1:0]              tbl_conf [ENTRIES];
    reg [WAY_W-1:0]        tbl_age  [ENTRIES];   // 0 = most recently used

    // ---- launch state -----------------------------------------------------
    localparam H_IDLE = 2'd0, H_RUN = 2'd1, H_TRAIN = 2'd2;
    reg [1:0]              hstate;
    reg                    pend_r;
    reg [PC_BITS-1:0]      pend_entry_r;

    reg [PC_BITS-1:0]      cur_entry_r;
    reg                    cur_hit_r;
    reg [WAY_W-1:0]        cur_way_r;

    reg [TO_W-1:0]         timeout_r;
    reg                    timeout_never_r;
    reg                    launch_valid_r;
    reg                    launch_stay_r;

    // ---- idle-run measurement ----------------------------------------------
    reg [LEN_W-1:0]        cycles_r;
    reg [LEN_W-1:0]        run_r;
    reg [LEN_W-1:0]        lead_r;
    reg [LEN_W-1:0]        tail_r;
    reg                    used_r;
    reg [CNT_W-1:0]        bin_cnt [NBINS];
    reg [LEN_W-1:0]        bin_sum [NBINS];
    reg                    sat_r;              // a counter saturated this launch

    // ---- training -----------------------------------------------------------
    reg [3:0]              step_r;
    reg [CNT_W+3:0]        suf_cnt_r;
    reg [LEN_W+3:0]        suf_sum_r;
    reg [3:0]              best_r;
    reg signed [E_W-1:0]   best_e_r;

    // lookup
    wire start_now = (hstate == H_IDLE) && (pend_r || pg_epoch.start);
    wire [PC_BITS-1:0] start_entry = pg_epoch.start ? pg_epoch.entry : pend_entry_r;

    reg [ENTRIES-1:0] match;
    always @(*) begin
        for (integer w = 0; w < ENTRIES; ++w) begin
            match[w] = tbl_valid[w] && (tbl_tag[w] == start_entry);
        end
    end
    wire look_hit = (| match);
    wire [WAY_W-1:0] look_way;
    VX_onehot_encoder #(
        .N (ENTRIES)
    ) look_enc (
        .data_in  (match),
        .data_out (look_way),
        `UNUSED_PIN (valid_out)
    );
    wire look_trusted = look_hit && (tbl_conf[look_way] >= 2'(THETA));
    wire [3:0] look_n = tbl_n[look_way];

    // replacement victim: the first invalid way, else the least recently used
    reg [WAY_W-1:0] victim;
    always @(*) begin
        victim = '0;
        for (integer w = ENTRIES-1; w >= 0; --w) begin
            if (tbl_age[w] == WAY_W'(ENTRIES-1)) begin
                victim = WAY_W'(w);
            end
        end
        for (integer w = ENTRIES-1; w >= 0; --w) begin
            if (~tbl_valid[w]) begin
                victim = WAY_W'(w);
            end
        end
    end

    // training step: candidate step_r with the suffix including bin step_r
    wire is_never = (step_r == IDX_NEVER);
    wire [CNT_W+3:0] t_cnt = is_never ? suf_cnt_r : (suf_cnt_r + (CNT_W+4)'(bin_cnt[step_r]));
    wire [LEN_W+3:0] t_sum = is_never ? suf_sum_r : (suf_sum_r + (LEN_W+4)'(bin_sum[step_r]));
    wire [LEN_W-1:0] t_n   = cand_cycles(step_r);

    reg [E_W-1:0] t_pg, t_wakes;
    always @(*) begin
        t_pg    = '0;
        t_wakes = '0;
        if (is_never) begin
            t_pg    = '0;
            t_wakes = '0;
        end else if (~used_r) begin
            // the whole launch is one idle window: no wake inside the launch
            t_pg = (step_r == 4'd0) ? E_W'(cycles_r)
                 : ((cycles_r > t_n) ? E_W'(cycles_r - t_n) : '0);
        end else begin
            // runs between uses longer than the timeout: each is a wake
            t_pg    = E_W'(t_sum) - ((step_r == 4'd0) ? E_W'(0) : (E_W'(t_cnt) << (step_r + 4'd2)));
            t_wakes = E_W'(t_cnt);
            if (step_r == 4'd0) begin
                // N* = 0: powered down from the launch to first use
                t_pg    = t_pg + E_W'(lead_r);
                t_wakes = t_wakes + E_W'(1);
            end else if (lead_r > t_n) begin
                t_pg    = t_pg + E_W'(lead_r - t_n);
                t_wakes = t_wakes + E_W'(1);
            end
            // the run after last use ends with the launch, without a wake
            if (tail_r > t_n) begin
                t_pg = t_pg + E_W'(tail_r - t_n);
            end
        end
    end
    wire signed [E_W-1:0] t_e = $signed(t_pg) - $signed(t_wakes * E_W'(BET));
    wire t_ok = (t_wakes * E_W'(STALL * 100)) <= (E_W'(cycles_r) * E_W'(CAP_PCT));
    // descending order with >= keeps the smallest timeout on a tie
    wire t_take = is_never || (t_ok && (t_e >= best_e_r));
    wire train_done = (hstate == H_TRAIN) && (step_r == 4'd0);
    wire [3:0] new_n = t_take ? step_r : best_r;

    wire [3:0] old_n = tbl_n[cur_way_r];
    wire [1:0] old_conf = tbl_conf[cur_way_r];
    wire near = (new_n >= old_n) ? ((new_n - old_n) <= 4'd1) : ((old_n - new_n) <= 4'd1);

    wire run_end = active && (run_r != '0) && used_r;

    always @(posedge clk) begin
        if (reset) begin
            hstate          <= H_IDLE;
            pend_r          <= 1'b0;
            tbl_valid       <= '0;
            timeout_r       <= TO_W'(FALLBACK);
            timeout_never_r <= 1'b0;
            launch_valid_r  <= 1'b0;
            launch_stay_r   <= 1'b0;
            for (integer w = 0; w < ENTRIES; ++w) begin
                tbl_age[w] <= WAY_W'(w);
            end
        end else begin
            launch_valid_r <= 1'b0;

            case (hstate)
            H_IDLE: begin
                if (start_now) begin
                    hstate         <= H_RUN;
                    pend_r         <= 1'b0;
                    cur_entry_r    <= start_entry;
                    cur_hit_r      <= look_hit;
                    cur_way_r      <= look_way;
                    launch_valid_r <= 1'b1;
                    launch_stay_r  <= look_trusted && (look_n == 4'd0);
                    if (look_trusted && (look_n != 4'd0)) begin
                        timeout_r       <= TO_W'(cand_cycles(look_n));
                        timeout_never_r <= (look_n == IDX_NEVER);
                    end else begin
                        timeout_r       <= TO_W'(FALLBACK);
                        timeout_never_r <= 1'b0;
                    end
                    if (look_hit) begin
                        for (integer w = 0; w < ENTRIES; ++w) begin
                            if (WAY_W'(w) == look_way) begin
                                tbl_age[w] <= '0;
                            end else if (tbl_age[w] < tbl_age[look_way]) begin
                                tbl_age[w] <= tbl_age[w] + WAY_W'(1);
                            end
                        end
                    end
                    cycles_r <= '0;
                    run_r    <= '0;
                    lead_r   <= '0;
                    tail_r   <= '0;
                    used_r   <= 1'b0;
                    sat_r    <= 1'b0;
                    for (integer j = 0; j < NBINS; ++j) begin
                        bin_cnt[j] <= '0;
                        bin_sum[j] <= '0;
                    end
                end
            end
            H_RUN: begin
                if (pg_epoch.finish || pg_epoch.start) begin
                    hstate    <= H_TRAIN;
                    step_r    <= IDX_NEVER;
                    suf_cnt_r <= '0;
                    suf_sum_r <= '0;
                    best_r    <= IDX_NEVER;
                    best_e_r  <= '0;
                    if (used_r) begin
                        tail_r <= run_r;
                    end else begin
                        lead_r <= cycles_r;
                    end
                    if (pg_epoch.start) begin
                        pend_r       <= 1'b1;
                        pend_entry_r <= pg_epoch.entry;
                    end
                end else begin
                    cycles_r <= sat_inc(cycles_r);
                    if (active) begin
                        run_r <= '0;
                        if (~used_r) begin
                            used_r <= 1'b1;
                            lead_r <= run_r;
                        end
                    end else begin
                        run_r <= sat_inc(run_r);
                    end
                    if (run_end) begin
                        if (& bin_cnt[bin_of(run_r)]) begin
                            sat_r <= 1'b1;
                        end else begin
                            bin_cnt[bin_of(run_r)] <= bin_cnt[bin_of(run_r)] + CNT_W'(1);
                        end
                        if ((bin_sum[bin_of(run_r)] + run_r) < run_r) begin
                            sat_r <= 1'b1;
                            bin_sum[bin_of(run_r)] <= '1;
                        end else begin
                            bin_sum[bin_of(run_r)] <= bin_sum[bin_of(run_r)] + run_r;
                        end
                    end
                end
            end
            default: begin // H_TRAIN
                if (pg_epoch.start) begin
                    pend_r       <= 1'b1;
                    pend_entry_r <= pg_epoch.entry;
                end
                suf_cnt_r <= t_cnt;
                suf_sum_r <= t_sum;
                if (t_take) begin
                    best_r   <= step_r;
                    best_e_r <= t_e;
                end
                if (train_done) begin
                    hstate <= H_IDLE;
                    if (cur_hit_r) begin
                        if (near) begin
                            tbl_conf[cur_way_r] <= (old_conf == 2'd3) ? 2'd3 : (old_conf + 2'd1);
                        end else if (old_conf <= 2'd1) begin
                            tbl_n[cur_way_r]    <= new_n;
                            tbl_conf[cur_way_r] <= 2'd1;
                        end else begin
                            tbl_conf[cur_way_r] <= old_conf - 2'd1;
                        end
                    end else begin
                        tbl_valid[victim] <= 1'b1;
                        tbl_tag[victim]   <= cur_entry_r;
                        tbl_n[victim]     <= new_n;
                        tbl_conf[victim]  <= 2'd1;
                        for (integer w = 0; w < ENTRIES; ++w) begin
                            if (WAY_W'(w) == victim) begin
                                tbl_age[w] <= '0;
                            end else if (tbl_age[w] < tbl_age[victim]) begin
                                tbl_age[w] <= tbl_age[w] + WAY_W'(1);
                            end
                        end
                    end
                end else begin
                    step_r <= step_r - 4'd1;
                end
            end
            endcase
        end
    end

    `RUNTIME_ASSERT(reset || ~(pg_epoch.start && (hstate == H_RUN) && ~pg_epoch.finish),
        ("%t: *** %s launch started without the previous one ending", $time, INSTANCE_ID))

    assign timeout       = timeout_r;
    assign timeout_never = timeout_never_r;
    assign launch_valid  = launch_valid_r;
    assign launch_stay   = launch_stay_r;

`ifdef SIMULATION
    // per-launch record (checked offline against the model by cs752_tools/check_pgh.py)
    reg [63:0] n_epochs, n_trusted, n_stay, n_fallback, n_repl;
    reg [1:0]  cur_conf_r;
    reg        cur_trusted_r, cur_stay_r;
    always @(posedge clk) begin
        if (reset) begin
            n_epochs   <= '0;
            n_trusted  <= '0;
            n_stay     <= '0;
            n_fallback <= '0;
            n_repl     <= '0;
        end else begin
            if (start_now) begin
                cur_conf_r    <= look_hit ? tbl_conf[look_way] : 2'd0;
                cur_trusted_r <= look_trusted;
                cur_stay_r    <= look_trusted && (look_n == 4'd0);
                n_epochs      <= n_epochs + 64'(1);
                n_trusted     <= n_trusted + 64'(look_trusted && (look_n != 4'd0));
                n_stay        <= n_stay + 64'(look_trusted && (look_n == 4'd0));
                n_fallback    <= n_fallback + 64'(!look_trusted);
            end
            if (train_done) begin
                automatic logic repl = ~cur_hit_r || (~near && (old_conf <= 2'd1));
                automatic logic [1:0] nconf = ~cur_hit_r ? 2'd1
                    : (near ? ((old_conf == 2'd3) ? 2'd3 : (old_conf + 2'd1))
                            : ((old_conf <= 2'd1) ? 2'd1 : (old_conf - 2'd1)));
                n_repl <= n_repl + 64'(repl);
                $write("PGH: %s epoch=%0d entry=0x%0h hit=%0d conf=%0d mode=",
                    INSTANCE_ID, n_epochs, cur_entry_r, cur_hit_r, cur_conf_r);
                if (cur_stay_r) begin
                    $write("stay");
                end else if (cur_trusted_r) begin
                    $write("hist");
                end else begin
                    $write("fallback");
                end
                $write(" n_used=%0d nn=%0d new_conf=%0d repl=%0d cycles=%0d used=%0d lead=%0d tail=%0d sat=%0d bet=%0d stall=%0d cap=%0d fallback=%0d cnt=",
                    (cur_trusted_r && ~cur_stay_r) ? tbl_n[cur_way_r] : 4'd15,
                    new_n, nconf, repl, cycles_r, used_r, lead_r, tail_r, sat_r,
                    BET, STALL, CAP_PCT, FALLBACK);
                for (integer j = 0; j < NBINS; ++j) begin
                    if (j != 0) $write(",");
                    $write("%0d", bin_cnt[j]);
                end
                $write(" sum=");
                for (integer j = 0; j < NBINS; ++j) begin
                    if (j != 0) $write(",");
                    $write("%0d", bin_sum[j]);
                end
                $write("\n");
            end
        end
    end
    final begin
        $display("PGHS: %s epochs=%0d hist=%0d stay=%0d fallback=%0d replaced=%0d",
            INSTANCE_ID, n_epochs, n_trusted, n_stay, n_fallback, n_repl);
    end
`endif

endmodule
