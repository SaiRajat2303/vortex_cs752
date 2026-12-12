# Step 7 — History-guided power gating (P1-C)

Branch `unit_level_cg_step`, on top of step 6. Each power-gating (PG) controller gets a small
history table keyed on the kernel entry PC (`entry_r`) that learns, per kernel, the timeout N\*
after which an idle domain powers down. This is the policy P1-C chosen in concern 11. Launch
detection, power-down at launch end and launch pre-wake (concern 5, moved here from step 6) are
part of this step. Everything is off by default.

## 1. Goals (task order, step 7)

- Per-core table keyed on `entry_r`. Per PG domain (FPU, TCU, TFU): a 4-bit N\* index over
  {0, 8, 16, …, 16384, ∞} and a 2-bit confidence; an idle-run histogram per launch.
- Choose N\* at the end of each launch under the 1% stall cap. ±1-bucket hysteresis, θ = 2,
  fallback = B3-global's N. N\* = 0 only means "start the launch powered down".
- Launch epochs per core (5a), power-down between kernels (5b), launch pre-wake (5c).
- Perf counters: ON / CG / PG / WAKING cycles, power-downs, wake stalls, pre-wakes, fallback launches.

## 2. Decisions taken for this step

| Question | Decision | Why |
|---|---|---|
| Corner for the constants | **ASAP7 SS 100 °C**: fallback (= B3 N) **128**; BET FPU **799**, TCU **198**, TFU **442** cycles. TT (8192; 7956 / 1947 / 4237) via `-D` | At TT, leakage is so small that the best timeout (8192) almost never power-gates inside a kernel, so the table would have nothing to decide (confirmed in §5.4) |
| Stall charged per wake in the cap check | **WAKE_LAT + 1 = 21** | The RTL sees demand at dispatch (step 6), so this is what a wake costs. The model's WAKE_LAT − 6 assumed decode-time detection |
| Table size | **8 entries, fully associative, LRU**, tag = `entry_r` | Each test launches 1–3 distinct kernels; 8 leaves room for the composed sequences |
| Histogram | 13 bins whose edges are the candidate timeouts, (0,8], (8,16], …, (8192,16384], (16384,∞). Per bin: 20-bit saturating count + 32-bit length sum. Lead and tail windows kept separately | With count and sum per edge, the cost of every candidate is exact: the RTL makes the same choice as the model from the same windows. 20 bits because short windows exceed 4 K per launch in `tfu` / `stencil3d` (the old 12-bit note was for the 3-bit candidate set) |
| Where the table lives | **One table per PG controller** (8 tags + that domain's N\*/confidence) | No activity has to be routed back to a shared core-level table. Equivalent to one per-core table with three per-domain fields in the default 1-slice config; tags are duplicated 3× (area noted for step 8) |
| Launch = epoch | **Start**: the core's first CTA with a new KMU context id, or the first CTA after the previous epoch ended. **End**: core drained (no active or pending warp, CTA dispatcher idle) ∧ no CTA of the launch can still arrive (`launch_busy`), or a CTA of a newer context arrives | The context id changes on every `start`, so each relaunch of the same kernel (`-r8`) is its own epoch and trains the table. The KMU's `running` drops when the last CTA is *sent*, so `launch_busy` also covers CTAs still in the launch links |
| B3 with the same launch rules | **Yes**: every PG config powers down at launch end and pre-wakes at launch | B3 and P1-C then differ only in where N comes from (concern 5c) |
| How the epoch reaches the units | A `pg_epoch` field {start, finish, entry} added to the existing `cta_bcast` struct | `cta_bcast` already reaches every execute structure (slices, stage-sliced backend, SFU blocks), so no new ports are needed below the scheduler |
| Training latency | A sequential FSM, one candidate per cycle (14 cycles). A launch that arrives during training waits for it to finish | Hidden behind the CTA prologue; avoids 14 parallel cost evaluations |

## 3. Design

### 3.1 Launch epochs (`VX_cta_dispatch`, new `launch_busy` wire)
- `launch_busy` = "a CTA of the current launch may still reach this core". It is built from the
  KMU's `busy` OR the valid bits of the launch links at each level (Vortex → cluster → socket →
  core), and enters the scheduler as a plain input at each level.
- Under `VX_CFG_UNIT_PG_ENABLE`, the CTA dispatcher registers one-cycle `start` / `finish` pulses
  and drives `cta_bcast.pg_epoch` = {start, finish, entry = `entry_r`}. Otherwise the field is 0.

### 3.2 Controller (`VX_unit_cg`)
- `TIMEOUT` is now the B3 timeout and P1-C fallback. The timeout used at run time comes from the
  history (16-bit, plus a "never" flag).
- **Launch**: the controller pre-wakes (PG → WAKING) unless the history says *stay*. *Stay* means
  power down as soon as the domain is idle and remain off until demand.
- **Launch end** (`finish`): power down once idle.
- New counter `prewakes` on the `PG:` line, which also prints `timeout=hist fallback=<N>` in
  history mode.

### 3.3 History (`hw/rtl/core/VX_pg_history.sv`, new)
- **Lookup** at launch:
  - confidence ≥ θ and N\* ≠ 0 → timeout N\*;
  - confidence ≥ θ and N\* = 0 → stay, then the fallback timeout after the first wake;
  - miss or low confidence → fallback.
- **Measurement** during the launch, on the controller's `active` (dispatch, in flight or pending):
  - lead = idle run before first use; tail = idle run after last use;
  - every run between uses goes into the 13 bins;
  - an unused unit has lead = whole launch.
- **Training** at launch end, the model's `best_n` in hardware:
  - score per candidate n: `pg(n) − BET·wakes(n)`. This has the same argmax as the model's
    energy, since leakage per cycle is a positive constant.
  - constraint: `wakes·STALL·100 ≤ cycles·CAP_PCT`.
  - n = 0 is scored as "stay"; ∞ scores 0. Ties go to the smallest n (descending scan with ≥).
- **Table update**:
  - ±1 bucket → confidence +1 (saturates at 3); otherwise −1, and at 0 the entry is replaced
    (new confidence 1);
  - a miss allocates the first invalid or least recently used way.
- **Simulation output**:
  - one `PGH:` line per launch: lookup, choice, update and the full idle-run record;
  - a `PGHS:` summary per controller: launches / trusted / stay / fallback / replaced.

## 4. Files changed

| File | Change |
|---|---|
| `hw/rtl/core/VX_pg_history.sv` (new) | Table, histogram, training FSM, `PGH:`/`PGHS:` output |
| `hw/rtl/core/VX_unit_cg.sv` | Run-time timeout, `pg_epoch` input, launch pre-wake / stay, power-down at launch end, `BET` parameter, `prewakes` counter |
| `hw/rtl/VX_gpu_pkg.sv` | `pg_epoch_t`; `cta_bcast_t.pg_epoch` |
| `hw/rtl/core/VX_cta_dispatch.sv` | Epoch detection; `sched_idle`, `launch_busy` inputs |
| `hw/rtl/core/VX_scheduler.sv`, `VX_core.sv`, `VX_socket.sv`, `VX_cluster.sv`, `Vortex.sv` | `launch_busy` wire through the hierarchy |
| `hw/rtl/core/VX_execute_slice.sv`, `VX_execute.sv`, `VX_sfu_block.sv` | `pg_epoch` and per-domain `BET` passed to every `VX_unit_cg` |
| `hw/unittest/core/VX_core_top.sv`, `hw/unittest/cta_dispatcher/VX_cta_dispatch_top.sv` | Tie the new inputs low |
| `VX_config.toml` | `PG_TIMEOUT` 64 → 128; `VX_CFG_PG_HISTORY_ENABLE`, `PG_HIST_ENTRIES` 8, `PG_THETA` 2, `PG_CAP_PCT` 1, `PG_BET_FPU/TCU/TFU` 799/198/442 |
| `hw/rtl/VX_define.vh` | Error if history is set without PG |
| `cs752_tools/check_pgh.py` (new) | Replays every `PGH:` line with `gating_model.evaluate`/`best_n` and the table rules; reports mismatches |
| `cs752_tools/regress_cg.sh` | Also captures `PGH:`/`PGHS:` lines |
| `cs752_tools/cases/step7_{off,cg,b3,hist}_xlen{32,64}.txt` | Step-7 regression lists (step-6 tests + `sgemm_tcu -r8`) |

Enable: `CONFIGS="… -DVX_CFG_UNIT_CG_ENABLE -DVX_CFG_UNIT_PG_ENABLE -DVX_CFG_PG_HISTORY_ENABLE"`.
TT corner: add `-DVX_CFG_PG_TIMEOUT=8192 -DVX_CFG_PG_BET_FPU=7956 -DVX_CFG_PG_BET_TCU=1947 -DVX_CFG_PG_BET_TFU=4237`.
Re-run `../configure` after pulling.

```bash
source ~/cs752_gpu_efficiency/vortex_cs752_env.sh
for m in off cg b3 hist; do
  cs752_tools/regress_cg.sh build   cs752_tools/cases/step7_${m}_xlen32.txt <out>/${m}32
  cs752_tools/regress_cg.sh build64 cs752_tools/cases/step7_${m}_xlen64.txt <out>/${m}64
done
python3 cs752_tools/check_pgh.py <out>/hist*/*.log
```
Outputs from this run: `/nobackup/sgoparaju/step7/regress/` (TT runs in `extra32/`).

## 5. Verification

### 5.1 Regression: 22 tests × {off, CG, B3, P1-C}, all pass
Same tests as step 6, plus `sgemm_tcu -r8` (8 relaunches). B3 and P1-C use the SS defaults
(timeout / fallback 128, wake 20). Cycles relative to off:

| Test | Off cycles | CG | B3 | P1-C |
|---|---|---|---|---|
| vecadd | 1,465 | same | +5.73% | +5.73% |
| sgemm | 787,625 | same | −0.04% | −0.04% |
| relu | 1,700 | same | +0.47% | +0.47% |
| multikernel | 44,429 | same | same | same |
| mixfu | 301,129 | same | same | same |
| **tfu** (15 launches) | 2,636,384 | same | +2.22% | **+0.80%** |
| sgemm_tcu | 80,859 | same | +0.59% | +0.59% |
| sgemm_tcu_wg | 9,500 | same | +0.44% | +0.44% |
| **dogfood** (25 launches) | 2,348,175 | same | +0.15% | **+0.00%** |
| diverge / fence / printf / sort | – | same | same | same |
| conv3 | 203,607 | same | +0.21% | +0.21% |
| dotproduct | 12,373 | same | +5.12% | +5.12% |
| stencil3d | 4,145,251 | same | +0.23% | +0.23% |
| sgemm_tcu_sp | 113,864 | same | −0.67% | −0.67% |
| sgemm_tcu_mx | 11,326 | same | +0.79% | +0.79% |
| sgemm_tcu_wg_sp | 76,227 | same | +1.11% | +1.11% |
| **sgemm_tcu -r8** (8 launches) | 646,435 | same | +0.60% | +0.60% |
| flash_attn (XLEN 64) | 203,591 | same | +0.47% | +0.47% |
| flash_attn_tcu_wg (XLEN 64) | 360,406 | same | +0.16% | +0.16% |

- Off and CG cycle counts are identical to step 6. CG is still exactly cycle-neutral.
- B3 at timeout 64 reproduces step 6 exactly (`sgemm_tcu`: 83,688 cycles, TCU 156 / FPU 33
  power-downs), so the epoch logic does not disturb it.
- B3 and P1-C are identical wherever a kernel runs once or twice. Those launches run on the
  fallback (= B3's N) until confidence reaches θ = 2. `multikernel`'s three launches are three
  different kernels, so all three miss.
- B3's slowdown is now lower than in step 6 (timeout 128 instead of 64).

### 5.2 Power-gated time on the relaunched kernels (SS defaults)
| Test | Domain | B3 PG% | B3 power-downs / stall cycles | P1-C PG% | P1-C power-downs / stall cycles | Launches (trusted / stay / fallback) |
|---|---|---|---|---|---|---|
| tfu | TFU | 75.4% | 3,855 / 80,640 | 8.7% | 527 / 10,752 | 15 (13 / 0 / 2) |
| tfu | FPU | 83.0% | 2,063 / 43,008 | 63.5% | 1,032 / 21,504 | 15 (4 / 7 / 4) |
| dogfood | FPU | 88.6% | 810 / 16,485 | 78.9% | 183 / 3,402 | 25 (17 / 4 / 4) |
| sgemm_tcu -r8 | TCU | 27.7% | 264 / 5,376 | 27.7% | 264 / 5,376 | 8 (6 / 0 / 2) |
| sgemm_tcu -r8 | FPU | 86.8% | 264 / 5,376 | 89.8% | 264 / 5,376 | 8 (6 / 0 / 2) |

- **`tfu`**: B3's stall is 3.1% of the run for the TFU (80,640 / 2.6 M), so it exceeds the 1%
  cap. P1-C keeps every launch under the cap by learning long TFU timeouts (and "stay" for the
  FPU in launches that do not use it). It gives up most of the TFU power-gated time and recovers
  1.4 points of performance. This is the same pattern step 4 found: B3-global saves more on
  `tfu` partly by exceeding the cap.
- **`dogfood`**: 4.4× fewer FPU power-downs, 0% slowdown, 9.7 points less PG time.
- **`sgemm_tcu -r8`**: the learned FPU timeout (32) adds 3 points of FPU PG time at the same
  stall. The TCU learns 128, which is B3's value.
  - Both domains show identical wake counts. That is real: each launch has exactly 31 long idle
    gaps for both units, at the same tile boundaries, plus the lead window.
- Pre-wakes: one per relaunch (7 in `sgemm_tcu -r8`, 14 in `tfu`), from the launch-end power-down.

### 5.3 RTL vs model (`check_pgh.py`)
- 147 launch records were checked (98 at SS, 49 at TT), with 0 mismatches.
- Checked fields: lookup hit and confidence, mode (trusted / stay / fallback), the N\* the
  hardware chose versus `gating_model.best_n` on the same record, the new confidence and
  replacement.
- No counter saturated.

### 5.4 TT sensitivity (fallback 8192, TT BETs)
| Test | B3 cycles | P1-C cycles | B3 PG% (domain) | P1-C PG% |
|---|---|---|---|---|
| sgemm_tcu -r8 | same as off | same as off | TCU/FPU 0.4% | 0.4% |
| tfu | same as off | +0.0008% | FPU 41.1%, TFU 0.1% | FPU 42.7%, TFU 0.1% |
| multikernel | same as off | same as off | FPU 47.5% | 47.5% |

At TT nothing power-gates inside a kernel: B3 and P1-C only power down at launch end (8 / 15 / 3
entries). History adds only the FPU "stay" launches in `tfu`. This confirms why SS is the default.

## 6. Limitations
- **Feedback:** the idle runs are measured while the policy acts, so wake stalls stretch later
  gaps (step 6, §5.3). The table learns from the gated behaviour, not from an ungated trace.
- **Workloads:** most tests launch each kernel only once or twice, so P1-C equals B3 there by
  construction. Only `tfu`, `dogfood` and `sgemm_tcu -r8` exercise trained entries.
- **Table area:** one table per controller duplicates the 8 tags per domain. Step 8 can merge them
  into one per-core table.
- **Launch end:** it needs the core to drain. A core that never drains between two launches gets
  the end with the next launch's first CTA (handled, but not exercised by these tests).
- **Simulation only:** counters and `PGH:` lines are simulation-only. Multi-core configs are not run.

## 7. Next: step 8
Synthesis and power for both stacks (without / with Yosys `clockgate`): area of the controllers,
ICGs and history tables; gate-level SAIF; OpenSTA power and timing. Combine with the analytical PG
model (PG savings counted as leakage on top of CG) for B0/B1, B2, B3 and P1-C.
