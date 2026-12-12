# Step 6 — Behavioral power gating with a timeout (B3)

Branch `unit_level_cg_step` (on top of step 5 and AK17111's four follow-up commits to step 5, see §3.3). Adds
power gating (PG) of the FPU, TCU and TFU domains on top of step 5's clock gating: a domain powers
down after a fixed number of idle cycles and wakes on demand. Off by default.

## 1. Goals (task order, step 6)

- Behavioral PG on the agreed domains (concern 6a): clock off in PG and WAKING, isolation,
  `WAKE_LAT`, state loss on power-down.
- Timeout PG = baseline **B3**.
- Regression with gating off / CG / CG + PG, including TCU tests with WGMMA, sparse and MX (6e).

## 2. Decisions taken for this step

| Question | Decision | Why |
|---|---|---|
| How to model state loss (6c) | **Hold the domain's reset for the whole PG + WAKING period** | Vortex units reset their control flops (valid bits, FSMs, counters) but not most datapath registers, and SystemVerilog has no generic way to scramble every internal flop. Control state is lost and comes back in its reset state; datapath registers keep stale values but are only read after being rewritten under a valid bit |
| TCU tile buffers (`tcu_shared`, abuf/bbuf) | **Stay powered (not gated)** | They live at core level; abuf already refetches on every WGMMA's first micro-op. Their leakage stays in the TCU domain in the energy model |
| Launch detection / launch pre-wake (5a, 5c) | **Moved to step 7** | Only P1-C needs them (training at launch end, pre-wake by N\*). B3 here is pure timeout with wake on demand; units still power-gate between kernels via the timeout |

## 3. Design

### 3.1 Controller (`hw/rtl/core/VX_unit_cg.sv`, extended)
New parameter `PG` (1 for FPU/TCU/TFU, 0 for ALU/LSU). Per-domain state machine on the free clock:

```
ON (clock-gated as in step 5)
  └─ TIMEOUT consecutive idle cycles (nothing dispatched, in flight or pending) ─► PG
PG:     clock off, domain reset held, dispatch masked
  └─ dispatch request (raw valid) ─► WAKING
WAKING: WAKE_LAT cycles, reset held, dispatch masked; the clock runs for the
        last RESET_CYCLES so the domain's synchronous resets take effect
  └─ done ─► ON (reset released, dispatch accepted)
```

- **Wake stall:** a dispatch to a powered-down domain waits `WAKE_LAT` + 1 cycles (detection +
  wake). Demand is detected at **dispatch**, not at decode as the step-4 model assumed (which hid
  ~6 cycles of lead time).
- **Dispatch masking shim:** for each PG domain the dispatch handshake is wrapped:
  `valid_to_unit = valid && dispatch_ok`, `ready_to_dispatcher = ready && dispatch_ok`. The
  in-flight count uses the masked handshake; demand uses the raw valid.
- **Isolation:** the domain's control outputs come out of reset (valid = 0) while powered down; an
  assertion checks the domain never powers down with work in flight.
- **Simulation counters** per PG domain: PG cycles, WAKING cycles, power-down entries, wake-stall
  cycles (`PG: …` line at end of simulation, next to step 5's `CG: …` line).

### 3.2 Drain-check additions found during verification
Two signals cross a domain boundary outside the dispatch/commit handshake and had to count as
domain activity (both also fix latent step-5 clock-gating issues):

1. **TCU metadata loads (sparse/MX, `TCU_META_ENABLE`).** The TCU issues `TCU_LD` memory
   requests through the LSU (`lsu_tcu_mem_if`). A TCU request now keeps the LSU clocked, and a
   pending response keeps the TCU clocked. Without this, sparse/MX tests hung (scoreboard timeout)
   with clock gating alone.
2. **FPU fflags write to the CSR file.** `VX_fpu_block` registers its fflags write
   (`fpu_csr_reg`); the registered `write_enable` clears only on the FPU's next clock edge. If the
   FPU clock stopped right after a response, the ungated CSR file kept OR-ing those stale flags in,
   undoing a later `csrwi fflags, 0`. Under CG the window was almost always closed by the next FPU
   instruction; PG's long off periods exposed it (`dogfood` `fflags-lanes`: 125 wrong flag
   results). A pending CSR write now keeps the FPU clocked one more edge. Diagnosed by elimination:
   the failure persisted with the PG reset disabled, so it was timing, not state loss.
   AK17111 found and fixed the same issue independently on top of step 5 (`fpu_csr_busy` /
   `fpu_csr_we`); the two fixes were equivalent, and the integration keeps one
   (`fpu_csr_write_pending`, wired through the PG macros).

### 3.3 Warp-control clock gating (AK17111, integrated here)
`VX_wctl_unit` inside `VX_sfu_block` is now clock-gated (`PG = 0`: it holds warp state). In-flight
counts execute packets in and result packets out (the unit's result buffer takes exactly one
entry per accepted execute packet); busy covers its side channels: `warp_ctl_if` tmc / split /
sjoin / wsync valids and `warp_shared_if` request / response valids. A barrier or shared-unit wait
keeps the instruction un-fired with its valid high, so the clock keeps running. This narrows the
step-5 deviation from concern 6a: warp control is clock-gated; the CSR unit, `csr_fpu` and the
CTA context RAM are still not (their CTA-broadcast/CSR inputs arrive independently of dispatch).
The integration connects the new `reset_out`/`dispatch_ok` ports (unused) and drops the
commented-out previous instance.

## 4. Files changed

| File | Change |
|---|---|
| `hw/rtl/core/VX_unit_cg.sv` | `PG`, `TIMEOUT`, `WAKE_LAT`, `RESET_CYCLES` parameters; state machine; `reset_out`, `dispatch_ok` outputs; PG counters and assertion |
| `hw/rtl/core/VX_execute_slice.sv` | FPU/TCU blocks: PG controller, dispatch shim, domain reset; TCU↔LSU and FPU→CSR activity signals |
| `hw/rtl/core/VX_execute.sv` | Same for the FPU/TCU units (stage-sliced back end) |
| `hw/rtl/core/VX_sfu_block.sv` | TFU: PG controller, execute-handshake shim, domain reset; warp-control CG (AK17111) adapted to the extended controller |
| `VX_config.toml` | `VX_CFG_UNIT_PG_ENABLE` (false), `VX_CFG_PG_TIMEOUT` (64), `VX_CFG_PG_WAKE_LAT` (20), `VX_CFG_PG_RESET_CYCLES` (8) |
| `hw/rtl/VX_define.vh` | Error if `UNIT_PG_ENABLE` is set without `UNIT_CG_ENABLE` |
| `cs752_tools/regress_cg.sh` | Captures `PG:` lines; recognizes `dogfood`'s per-sub-test `PASSED` |
| `cs752_tools/cases/step6_{base,off,cg,pg}_xlen{32,64}.txt` | Step-6 regression lists |

Enable: `CONFIGS="… -DVX_CFG_UNIT_CG_ENABLE -DVX_CFG_UNIT_PG_ENABLE"`; override
`-DVX_CFG_PG_TIMEOUT=<N> -DVX_CFG_PG_WAKE_LAT=<L>` as needed. Re-run `../configure` after pulling.

## 5. Verification

### 5.1 Regression: 21 tests × {off, CG, CG + PG} = 63 runs, all pass (before and after integration)
Tests: the 10 step-1 tests (both builds, both back-end structures), `dogfood` (25 ISA sub-tests),
`diverge`, `fence`, `printf`, `conv3`, `sort`, `dotproduct`, `stencil3d`, and for 6e
`sgemm_tcu_sp` (sparse fp16), `sgemm_tcu_mx` (MX fp8), `sgemm_tcu_wg_sp` (WGMMA + sparse,
2 issue slices → stage-sliced). PG uses the defaults (timeout 64, wake 20): a short timeout makes
domains power down often, the stress case for correctness.

| Test | Off cycles | CG | CG + PG |
|---|---|---|---|
| vecadd | 1,465 | same | +5.73% |
| sgemm | 787,625 | same | −0.03% |
| relu | 1,700 | same | +0.47% |
| multikernel | 44,429 | same | +0.00% |
| mixfu | 301,129 | same | +0.01% |
| tfu | 2,636,384 | same | +2.22% |
| sgemm_tcu | 80,859 | same | +3.50% |
| sgemm_tcu_wg | 9,500 | same | +0.44% |
| dogfood | 2,348,175 | same | +0.19% |
| diverge / fence / printf / sort | – | same | +0.00% |
| conv3 | 203,607 | same | −0.04% |
| dotproduct | 12,373 | same | +5.16% |
| stencil3d | 4,145,251 | same | +0.24% |
| sgemm_tcu_sp | 113,864 | same | −0.66% |
| sgemm_tcu_mx | 11,326 | same | +0.79% |
| sgemm_tcu_wg_sp | 76,227 | same | +0.97% |
| flash_attn (XLEN 64) | 203,591 | same | +0.97% |
| flash_attn_tcu_wg (XLEN 64) | 360,406 | same | +0.59% |

- CG remains exactly cycle-neutral after the step-6 changes.
- PG slowdown is −0.7% to +5.7%; the largest are tiny kernels where a few fixed-cost wakes dominate.
  A few runs get faster: wake stalls shift warp scheduling.
- Many wake stalls are hidden by other warps: `sgemm` accumulates 48,405 FPU stall cycles yet runs
  0.03% faster. The step-4 model, which charges every stall cycle against its 1% cap, is
  therefore conservative.

### 5.2 Power-gated time per domain (CG + PG, % of cycles)
| Test | Domain | PG | Waking | Power-downs |
|---|---|---|---|---|
| tfu | TFU | 84.6% | 2.8% | 3,841 |
| tfu | FPU | 87.9% | 1.5% | 2,049 |
| sgemm_tcu | TCU | 31.0% | 3.7% | 156 |
| sgemm_tcu | FPU | 90.2% | 0.8% | 33 |
| sgemm_tcu_wg | TCU | 94.5% | 0.4% | 3 |
| flash_attn_tcu_wg | TCU | 96.9% | 0.4% | 65 |
| flash_attn_tcu_wg | FPU | 46.0% | 3.5% | 634 |
| sgemm | FPU | 12.2% | 5.9% | 2,306 |
| stencil3d | FPU | 34.0% | 3.1% | 6,418 |
| multikernel, diverge, printf, sort | FPU | ~100% | 0% | 1 |

### 5.2b Warp-control clock gating (integration run)
The regression above was rerun on the integrated branch (`unit_level_cg_step` with AK17111's
commits): all 63 runs pass, CG cycle counts are identical to off, and every PG cycle count is
identical to the pre-integration run. Warp-control clock-gated time (CG mode):

| Test | Gated | Test | Gated |
|---|---|---|---|
| vecadd | 93.0% | dogfood | 93.9% |
| sgemm | 99.5% | diverge | 97.4% |
| multikernel | 95.8% | stencil3d | 98.4% |
| tfu | 93.0% | sgemm_tcu_wg_sp | 91.6% |
| sgemm_tcu | 99.4% | flash_attn (XLEN 64) | 93.9% |
| conv3 | 96.0% | flash_attn_tcu_wg (XLEN 64) | 96.3% |

### 5.3 Cross-check against the step-2 traces (timeout 64)
| Domain (test) | Trace: windows > 64 / cycles beyond 64 | RTL: power-downs / PG cycles |
|---|---|---|
| TFU (`tfu`) | 3,855 / 2,285,751 | 3,841 / 2,283,654 |
| FPU (`tfu`) | 2,063 / 2,350,027 | 2,049 / 2,374,296 |
| FPU (`vecadd`) | 4 / 1,055 | 5 / 1,385 |
| TCU (`sgemm_tcu`) | 51 / 23,769 | 156 / 26,055 |

The TFU/FPU numbers agree closely. For the TCU the RTL powers down 3× more often for a similar
total: wake stalls delay later instructions and stretch short gaps past the timeout, a feedback
effect the offline model cannot capture.

## 6. Limitations
- State loss is modelled by reset; datapath registers without reset keep stale values (see §2).
- Tile buffers are not power-gated (§2). The SFU's CSR unit, `csr_fpu` and CTA context RAM are not gated.
- Demand is detected at dispatch, so each wake stalls `WAKE_LAT` + 1 cycles (no lead-time hiding).
- The TCU in multi-slice configs is gated as one domain (whole unit).
- Counters are simulation-only.
- Coverage is the 21-test set, not the full `tests/regression` suite.

## 7. Next: step 7
P1-C history table keyed on `entry_r`: per-unit N\* + confidence, idle-run histograms, N\*
selection at launch end under the stall cap, θ = 2, global-timeout fallback, launch detection and
pre-wake. The PG controller's `TIMEOUT` becomes a per-launch input instead of a parameter.
