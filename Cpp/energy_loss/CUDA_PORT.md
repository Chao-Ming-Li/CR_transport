# CUDA port plan

> **On branch `claude/pde-codex`:** this file is the history of the first port (branch `claude/pde`,
> steps 1–9, against the CPU solvers of that branch). The port onto the `codex/pde` physics is tracked in
> `CUDA_PORT_CODEX.md`; resume from there.

Status file for porting the time loop of `cr_solver` to an NVIDIA GPU
(target: RTX 3090, compute capability 8.6; the same pool also has an A100, 8.0). Update the checklist in the same
commit as the work it describes. A new session, a different agent, or a person
should be able to resume from this file plus `git log` alone.

## Resume here

1. Read this file and `git log --oneline` on branch `claude/pde`.
2. Find the first step in the checklist whose **Tests on 3090** column is not `pass`.
3. If that step is `written` but not compiled, ask for 3090 build output before writing more code.
4. Do not start a later step while an earlier one is unverified, except steps marked *independent*.

Development happens on a Mac without an NVIDIA GPU, so CUDA code is written
there but compiled and run only on the 3090 machine. **"Written" is not "done".**

## Goal and scope

- Run the whole time loop on the GPU: source injection, spatial diffusion (CN–ADI),
  advection (PLM + SSPRK2), momentum (CN in rigidity) and nuclear reactions
  (backward Euler). The results must match the CPU solver to round-off.
- Keep the CPU code as the reference implementation. The CPU build (`make`, `make test`)
  must stay working after every commit.
- Reuse the host side unchanged: config parsing, grids, initialization, the
  cross-section table, CFL checks and output.
- Same config file, same output files (`*.bin`, `resolved.cfg`, `settings.txt`).

Not in scope for the first version: FP32, multi-GPU, new physics, changes to the
numerical method (Strang splitting would be a separate project and applies to CPU and GPU alike).

## Expected performance (estimate, not measured)

| | Network (10 isotopes), ms/step | 1e9 yr at dt = 2.5e4 |
|---|---|---|
| Apple M3, 8 threads, CPU (measured) | 27 | ~19 min |
| RTX 3090, FP64 (target) | 3–5 | ~2–3.5 min |

The 3090 has 1/64-rate FP64 (~0.56 TFLOP/s), so the FP64 version is limited by
arithmetic, not by memory bandwidth. One step is ~0.9 GFLOP and moves 0.4–1 GB.

## Design decisions

- **Precision:** FP64 everywhere. The network spectra span ~1e-57 of their maximum, below the FP32 range.
- **Layout:** one contiguous device array for all species, `[species][rigidity][R + 4][z + 4]`,
  z fastest. Each species block has exactly the `Field3D` layout (2 ghost cells per side),
  so host↔device copies are one `cudaMemcpy` per species, with no repacking.
- **Coefficients:** taken from the existing CPU solver objects, not recomputed, so the
  GPU uses bit-identical factors. Add small `const` export methods to the CPU solvers
  (step 1) that return plain arrays:
  - diffusion: per-rigidity `lower, upper, a, cp, inverse_pivot` for the R and z axes
  - momentum: the `systems_` tables, plus a per-cell system index
  - advection: the per-face `AxisGeometry`, inverse volumes and widths, active-direction flags
  - nuclear: `destruction_`, `order_` and the transfer list
- **Boundary conditions:** applied inside kernels from the known ghost rules
  (reflecting lower faces, zero outer ghosts), instead of separate ghost-fill passes where possible.
- **Determinism and conservation:** each shared face flux is computed once and stored
  in a flux array (separate flux and update kernels). Two neighbours must never compute
  the same face independently, because FMA contraction could make them differ.
- **Timestep:** kernels take `dt` as an argument, so `advection_interval` and the final
  partial advection step need no extra objects.
- **Error handling:** every CUDA call is wrapped in `CUDA_CHECK`. After each kernel in debug
  builds, `cudaGetLastError` plus a synchronize.
- **Thread mapping:**

| Operator | One thread per | Inner loop | Memory access across a warp |
|---|---|---|---|
| Source | cell (s, k, i, j) | – | coalesced |
| Diffusion, R sweep (implicit R) | line (s, k, j) | Thomas over i | coalesced (adjacent j) |
| Diffusion, z sweep (implicit z) | line (s, k, i) | Thomas over j | step 9: tiled through shared memory (32 lines per block), loads and stores coalesced |
| Advection flux | face | – | coalesced |
| Advection update | cell | – | coalesced |
| Momentum | cell (s, i, j) | Thomas over k (stride = plane) | coalesced (adjacent j) |
| Nuclear | block of up to 16 adjacent cells × up to 64 rigidity lanes (step 9) | species in `order_` (block barrier per species), bins over lanes | coalesced; cells staged in shared memory |

- **Nuclear without per-thread buffers:** regroup transfers as CSR by
  `(daughter species, daughter bin)`. Each thread then computes the production of
  bin k directly as a sum over its transfer range, so no 50-element local array spills.
  Parents are updated before daughters by looping species in `order_` inside the thread.

## File layout

```
Cpp/energy_loss/
  CUDA_PORT.md            this file
  cuda/
    cuda_check.cuh        CUDA_CHECK / CUDA_CHECK_KERNEL macros, DeviceBuffer<T> (RAII device array)
    device_tables.cuh     Device*Tables: device copies of the exported tables; view() = POD
                          struct of raw pointers that kernels take by value
    device_state.cuh      DeviceState: all species in one array; StateView for kernels
    gpu_job.sh            HTCondor wrapper: prints the GPU, runs the transferred binary
    test_cuda.sub         HTCondor submit file for test_cuda
    cr_solver_cuda.sub    HTCondor submit file for cr_solver_cuda (config=<file>, output/ transferred back)
    logs/                 job output (git-ignored)
    gpu_evolver.cuh       GpuEvolver class (plain C++ interface, pimpl): owns device state and stream, runs N steps, profile()
    gpu_evolver.cu        upload, step loop (main.cpp's order and advection schedule), CUDA graph replay, download
    kernels_source.cuh    DeviceSource (profile + per-species factors), SourceView, launch_source
    kernels_source.cu
    kernels_diffusion.cuh DeviceDiffusion (tables + scratch), launch_diffusion_radial/vertical, launch_radial_ghosts
    kernels_diffusion.cu
    kernels_boundary.cuh  launch_vertical_ghosts / launch_radial_ghosts / launch_boundary_conditions
    kernels_boundary.cu   (apply_boundary_conditions on the device; shared by diffusion and advection)
    kernels_advection.cuh DeviceAdvection (tables, stage and flux arrays), apply(state[, dt])
    kernels_advection.cu
    kernels_momentum.cuh  DeviceMomentum (CN systems), launch_momentum
    kernels_momentum.cu
    kernels_nuclear.cuh   DeviceNuclear (CSR transfers, update order), launch_nuclear
    kernels_nuclear.cu
  main_cuda.cpp           same flow as main.cpp, time loop replaced by GpuEvolver
  test_cuda.cu            GPU vs CPU comparison tests, operator by operator, then the whole loop
  compare.py              compares the *.bin outputs of two runs (numpy), exit 0 = within tolerance
```

The CPU files only gain the `const` export methods from step 1.

## Build

- Requires CUDA ≥ 12.0 (for `-std=c++20`) and a host compiler supported by that CUDA version.
  The cluster has CUDA 12.6 and GCC 11.5 on AlmaLinux 9, which qualifies.
- Makefile targets: `make cuda` builds `test_cuda` and `cr_solver_cuda`;
  `make test-cuda` builds and runs `test_cuda` (needs a GPU, so on the cluster use the submit file).
  - `NVCC ?= nvcc`
  - `CUDA_ARCH ?= 80 86` (a list; one `-gencode` per entry, so the binary runs on the A100 and the 3090)
  - flags: `-O3 -std=c++20 -gencode ... -Xcompiler -Wall,-Wextra`
  - `nvcc` compiles the `.cu` file and passes the host `.cpp` files to the host compiler
  - the CUDA runtime is linked statically, so GPU nodes need only the driver
- These targets must not change `all`, `test` or `openmp`.

## Validation criteria

- **Per operator, one step**, on the test grids and on the default 100×100×50 grid:
  - `max|gpu − cpu| / max|cpu| ≤ 1e-12`
  - total particle number equal to 1e-13 relative where the CPU operator conserves it
- **End to end:** compare the `*.bin` outputs of `cr_solver_cuda` and `cr_solver` with
  `compare.py` (see Open questions), for proton (200 steps) and network (50 steps).
  Worst relative difference ≤ 1e-11.
- **Long run:** proton and network to 1e8 yr at dt = 2.5e4. Worst relative difference ≤ 1e-9,
  and no negative densities beyond what the CPU run has.

## Checklist

Status values: `–` not started, `written`, `compiles`, `pass`, `fail (see notes)`.

| # | Step | Written | Compiles on 3090 | Tests on 3090 | Commit |
|---|---|---|---|---|---|
| 1 | CPU solvers: `const` export methods for coefficient tables; CPU tests still pass | written | n/a | pass (CPU, Mac) | see git log |
| 2 | `cuda_check.cuh`, `DeviceBuffer`, `device_tables.cuh`, `device_state.cuh`; Makefile `cuda` / `test-cuda` targets; HTCondor job; round-trip test | written (syntax-checked with clang CUDA mode on the Mac) | – (compiles on local RTX A2000 Laptop, sm_86, Windows) | – (pass on local RTX A2000 Laptop) | see git log |
| 3 | Source injection kernel + test | written | – (compiles on local RTX A2000 Laptop, sm_86, Windows) | – (pass on local RTX A2000 Laptop, bitwise equal to CPU) | see git log |
| 4 | Diffusion R and z sweep kernels + one-step and 20-step tests | written | – (compiles on local RTX A2000 Laptop, sm_86, Windows) | – (pass on local RTX A2000 Laptop, bitwise equal to CPU incl. ghosts) | see git log |
| 5 | Advection flux/update kernels, all limiters, Euler and SSPRK2, skip inactive directions + tests | written | – (compiles on local RTX A2000 Laptop, sm_86, Windows) | – (pass on local RTX A2000 Laptop, bitwise equal to CPU incl. ghosts) | see git log |
| 6 | Momentum kernel + tests (including outflow boundaries and a nonuniform-divergence case) | written | – (compiles on local RTX A2000 Laptop, sm_86, Windows) | – (pass on local RTX A2000 Laptop, bitwise equal to CPU) | see git log |
| 7 | Nuclear kernel with CSR transfers + tests (network and a reordered subset) | written | – (compiles on local RTX A2000 Laptop, sm_86, Windows) | – (pass on local RTX A2000 Laptop, bitwise equal to CPU) | see git log |
| 8 | `GpuEvolver` time loop, `main_cuda.cpp`, `advection_interval`; end-to-end comparisons | written | – (compiles on local RTX A2000 Laptop, sm_86, Windows) | – (pass on local RTX A2000 Laptop: test_cuda and end-to-end `*.bin` bitwise equal to CPU) | see git log |
| 9 | Performance: per-operator `cudaEvent` timings, shared-memory tiling for the z sweep, CUDA Graph for one step | written | – (compiles on local RTX A2000 Laptop, sm_86, Windows) | – (pass on local RTX A2000 Laptop, bitwise equal to CPU; timings in notes) | see git log |
| 10 | Long-run validation (1e8 yr) and benchmark table filled in below | – | – | – | |
| 11 | *Independent, optional:* FP32 experiment with per-bin rescaling, validated against FP64 | – | – | – | |

## 3090 round trip

The GPUs sit behind HTCondor at DESY Zeuthen (`ampere01–05`: RTX 3090; `amphion`: A100).
The login node has `nvcc` but no GPU, so build there and run as a batch job.
After getting branch `claude/pde` onto the cluster, from `Cpp/energy_loss`:

```bash
make cuda 2>&1 | tail -50          # on the login node
condor_submit cuda/test_cuda.sub
condor_q                           # wait until the job is gone
cat cuda/logs/test_cuda.*.out cuda/logs/test_cuda.*.err
```

Paste the build output and the job's `.out`/`.err` back. `test_cuda` exits with status 2
and says so when started on a node without a GPU.

For step 8 and later, also run the end-to-end comparison (`cr_solver_cuda` needs a GPU, so it runs as a job):

```bash
make cr_solver && ./cr_solver model.cfg            # CPU reference in output/cr_solver
sed 's|^output_directory = .*|output_directory = output/cr_solver_cuda|' model.cfg > model_cuda.cfg
condor_submit cuda/cr_solver_cuda.sub              # or config=<file>; output/ comes back with the job
condor_q                                           # wait until the job is gone
cat cuda/logs/cr_solver_cuda.*.out cuda/logs/cr_solver_cuda.*.err
python3 compare.py output/cr_solver output/cr_solver_cuda   # needs numpy; exit 0 = pass
# Per-operator device times: add "environment = CR_CUDA_PROFILE=1" to the submit file (same result, bitwise).
```

## Open questions

- ~~CUDA version, OS and host compiler~~ Answered: CUDA 12.6, GCC 11.5, AlmaLinux 9, HTCondor pool.
- How the branch gets to the cluster: push `claude/pde` to `origin` (GitHub), or copy a `git bundle`.
- Whether a CPU baseline should also be timed on the 3090 machine, for a fair same-machine speedup.
- ~~Where `compare.py` should live in the repo~~ Answered: `Cpp/energy_loss/compare.py` (step 8).

## Benchmarks (fill in on the 3090)

| Case | CPU ms/step | GPU ms/step | Speedup | Notes |
|---|---|---|---|---|
| proton, default grid | | | | |
| network, default grid | | | | |

## Notes

(Record failures, compiler errors, surprises and decisions taken during the port here, newest first.)

- **Step 9 (2026-12-02).** Performance work, built and tested on the local RTX A2000 Laptop. Every
  change keeps the arithmetic per value and its order, so all step 2–8 tests stay 0 cells differ bitwise,
  and the end-to-end `*.bin` files (proton, network, both with advection_interval 4) stay identical.
  - **Per-operator timing:** `GpuEvolver::profile(steps)` runs the same schedule with direct launches and
    a `cudaEvent` pair around each operator; `cr_solver_cuda` uses it when `CR_CUDA_PROFILE=1` is set.
    `test_cuda` step 9 prints the breakdown and ms/step for the default grid, proton and network.
    Nsight Compute could not be used locally (ERR_NVGPUCTRPERM: counters need an admin driver setting).
  - **Measured before any change (network, default grid, device ms/step):** source 0.78, diffusion 16.9
    (radial sweep 1.8, vertical sweep 15.1), advection 8.9, momentum 1.05, nuclear 2.9; sum 30.5.
  - **z sweep tiled:** `vertical_sweep_tiled`, 32 lines per block, 256 threads, rows (ghosts included)
    in shared memory with an odd pitch; explicit half step and write-back coalesced, Thomas per line
    in shared memory. Falls back to the untiled kernel when 32 rows exceed 48 KB (nz > ~180).
    Vertical sweep 15.1 → 1.8 ms (tried 16/32 lines with 64/128/256 threads; 32 × 256 was best).
  - **Advection:** the SSPRK2 average is fused into the second stage's update (same operations, one
    full pass less), and index math is 32-bit (`apply` throws if indices could overflow). Only ~0.3 ms
    gained: the PLM flux is FP64-arithmetic-bound (VanLeer has two divisions per face).
  - **Nuclear:** block = up to 16 adjacent cells × up to 64 rigidity lanes, bins of a species spread
    over lanes with a block barrier per species (valid because no transfer goes from a species into
    itself; `DeviceNuclear` checks this), and the block's cells staged in shared memory (falls back to
    in-place reads when they do not fit). No gain locally (2.9 ms): ~40 M multiply-adds and 5 M divisions
    per step, FP64-bound on the A2000 (1/64 FP64 rate). It cuts global traffic ~4×, which may matter on the 3090.
  - **CUDA graphs:** the evolver now owns a stream; `run()` captures one step per kind (with / without
    advection) on first use and replays it; the final partial advection step is launched directly.
    Allocation moved to `prepare()` (diffusion scratch, advection flux/stage arrays), called at
    construction, because capture forbids `cudaMalloc`/`cudaMemset`. Graphs are off under `CR_CUDA_DEBUG`.
    Gain ~0.02 ms/step: at this grid size the step is GPU-bound, not launch-bound.
  - **After (network, default grid, device ms/step):** source 0.78, diffusion 3.2, advection 8.4,
    momentum 1.05, nuclear 2.9; sum 16.2 (was 30.5). cr_solver_cuda wall time 17.0 ms/step vs ~270 ms/step
    for the single-threaded MSVC CPU build on the same laptop. Proton: 1.89 → 1.43 ms/step.
  - What remains is FP64 arithmetic (advection flux, nuclear), which only a faster FP64 GPU or
    FMA contraction would reduce, and FMA would break bitwise equality with the CPU. The 3090 has ~4× the
    A2000's FP64 throughput, so 3–5 ms/step there is plausible; to be measured in step 10.
  - MSVC warns C4996 on `std::getenv` in `main_cuda.cpp` (Windows only; harmless).

- **Step 8 (2026-12-02).** Time loop, `cr_solver_cuda` and end-to-end comparison, built and tested
  on the local RTX A2000 Laptop.
  - `GpuEvolver(density, source_profile, source_weights, dt, source_rate, advection_interval, Operators)`.
    `Operators` holds the CPU diffusion solver and optional advection / momentum / nuclear solvers
    (null = off, as main.cpp's `evolve_*` flags); their tables are uploaded once. The header is plain
    C++ (pimpl), so `main_cuda.cpp` stays a host file.
  - One step = source, diffusion, advection (if due), momentum, nuclear, each over all species in one
    launch sequence. Equal to main.cpp's per-species loop because only nuclear couples species and it
    runs after every species' transport. Advection: the solver built with `interval * dt` every
    `interval` steps; on the last step, when `steps % interval != 0`, the same tables with
    `(steps % interval) * dt` (same expression as main.cpp's `final_advection`; step 5 showed the
    dt override equals a CPU solver built with that dt).
  - `main_cuda.cpp` = main.cpp with the loop replaced; it also prints upload time and ms/step.
  - `test_cuda` step 8 copies main.cpp's loop literally (no OpenMP) and compares, ghosts included:
    test grid with nonuniform gas and mixed-sign wind: network every step, interval 3 with partial
    final step, interval 4 without, proton, network without wind, proton with no wind and vA = 0;
    default model.cfg grid (100×100 kpc, 50 bins): network 20 steps, proton dt = 3e3 interval 3 for
    50 steps. Result: 0 cells differ bitwise.
  - End to end on Windows (cr_solver built with MSVC `/O2`, cr_solver_cuda with nvcc + MSVC), model.cfg
    with `compare.py`: proton 200 steps, network 50 steps, network dt = 2500 interval 4, proton 202 steps
    interval 4 (partial). All `*.bin` files bitwise equal, no negative values; `resolved.cfg` and
    `settings.txt` differ only in `output_directory`.
  - Local timings (A2000 Laptop, not the target; CPU single thread): default grid network ~44 ms/step
    GPU vs ~300 ms/step CPU; proton ~2 ms/step. The A2000 has fewer FP64 units than the 3090; real
    numbers belong to step 9/10.
  - New `compare.py` (numpy): per file max relative difference, bitwise-differing count, negative
    counts; exit 1 on a missing file, size mismatch or difference above `--tolerance` (default 1e-11).
  - New `cuda/cr_solver_cuda.sub`: runs `cr_solver_cuda <config>` on a GPU node and transfers `output/`
    back. Not yet tried on HTCondor.
  - Makefile: `gpu_evolver.cu` in `CUDA_SOURCES`, `cr_solver_cuda` target, `cuda` builds both binaries,
    `clean` removes it.

- **Step 7 (2026-11-28).** Nuclear reactions written, built and tested on the local RTX A2000 Laptop.
  - `DeviceNuclear(Solver::Tables)`, one thread per spatial cell (i, j), j fastest (coalesced). The
    thread loops species in `order` (parent to daughter), then rigidity bins, so a daughter reads its
    parents of the same cell already updated, as the CPU row loop does.
  - Production of bin k is the sum over its CSR range `offsets[s*nRg + k] .. offsets[s*nRg + k + 1]`
    of `rate * q[parent](parent_bin)`, starting from 0.0, in the CPU accumulation order; then
    `q = (q + (dt*gas)*production) / (1 + (dt*destruction)*gas)`. No per-thread arrays; explicit
    `__d*_rn`, no FMA.
  - Physical cells only; ghosts untouched. `dt == 0` is a no-op. Rejects a state whose species count,
    grid or bin count differs from the tables.
  - `test_cuda` compares with `cr_nuclear::Solver::advance(std::vector<Field3D>&)` after 1 and 20 steps,
    with nonuniform gas and Gamma*dt ~ 0.3 on the test grid: full network (700 transfers), network with
    helium enhancement 1.4, reordered subset {B11, C12, Be7, O16}, the network stored in reverse order
    (update order ≠ storage order), C12 alone (loss only, no transfers); and the default 100×100 grid,
    50 bins, nH = 1, dt = 1e4 yr, full network (4058 transfers). Result: 0 cells differ bitwise.
    Plus the dt = 0 no-op and the shape checks.
  - `compare_steps` in `test_cuda.cu` now wraps `compare_network_steps`, which takes a CPU step over the
    whole species vector (needed for coupled species).
  - Makefile: `kernels_nuclear.cu` added to `CUDA_SOURCES`, `kernels_nuclear.cuh` to `CUDA_HEADERS`.

- **Step 6 (2026-11-28).** Momentum CN written, built and tested on the local RTX A2000 Laptop.
  - `DeviceMomentum(Solver::Tables)`, one thread per spatial cell (s, i, j), j fastest (coalesced);
    the system is `cell_system[i*nz + j]`, the rigidity stride is `plane`.
  - No per-thread array: the upward sweep keeps the old q(k-1), q(k), q(k+1) in registers, forms
    `rhs = (diag*q_k + lower*q_(k-1)) + upper*q_(k+1)` (the CPU accumulation order), eliminates
    `y_k = (rhs - sub*y_(k-1)) * inverse_pivot` and stores y_k into q_k after q_k was read. The downward
    sweep does `q_k = y_k - cp*q_(k+1)` in place. So the explicit half step sees only old values, as the
    CPU (which builds all rhs first) does. Explicit `__d*_rn`, no FMA.
  - Physical cells only; spatial ghosts untouched, as the CPU. Rejects a state with a different bin count.
  - `test_cuda` compares with `cr_momentum::Solver::advance(Field3D&)` after 1 and 20 steps on the test
    grid with nonuniform divergence (>10 systems, compression and expansion), for all four
    Outflow/ZeroFlux boundary combinations, wind only (vA = 0) and reacceleration only (no wind, 1
    system); and on the default grid with the model.cfg wind, D0, delta, vA = 30 km/s, dt = 1e4 yr,
    outflow/outflow (3 systems: the bottom-row divergence rounds differently across R). Result: 0 cells
    differ bitwise. Zero-flux particle number sum_k q_k*width_k changes by at most 1.9e-15 per cell in
    20 steps (criterion 1e-13).
  - Surprise: the default wind gives 3 CN systems, not 2; the test now only bounds the count.
  - Makefile: `kernels_momentum.cu` added to `CUDA_SOURCES`.

- **Step 5 (2026-11-28).** Advection written, built and tested on the local RTX A2000 Laptop.
  - New `kernels_boundary.cu`: the ghost fill of `apply_boundary_conditions` (z ghosts per physical
    row, then R ghost rows over all columns). `launch_radial_ghosts` moved there from the diffusion file.
  - `DeviceAdvection(Solver::Tables)`: one Euler stage = flux kernel(s) + one update kernel.
    - `radial_flux` / `vertical_flux`, thread = face, templated on limiter and Constant/PLM.
      Fluxes go to `fr[(sk*(nR+1) + i)*nz + j]` and `fz[(sk*nR + i)*(nz+1) + j]` (the step 1
      reference layout, one block per plane sk = s*nrigidity + k). Face 0 is zeroed once at allocation
      and never written (reflecting lower boundary), as in the CPU workspace.
    - `update`, thread = cell: `value = 0 - (fr_up - fr_lo)*invV - (fz_up - fz_lo)*invdz`,
      `out = base + dt*value`, same operation order and signed-zero behaviour as the CPU.
    - Euler and RadialThenVertical update the state in place; SSPRK2 writes both stages to a scratch
      copy, then `average` does `n = 0.5*n + 0.5*stage`. With no active direction SSPRK2 still runs the
      average (0.5x + 0.5x can round for subnormals, so it is not skipped), as the CPU does.
    - Ghosts read by the stencils use the boundary rules inline (`x(-1) = x(0)`, `x(-2) = x(1)`,
      `x(n) = x(n+1) = 0`), so no per-stage ghost pass; the final state gets the full ghost fill.
    - `std::min`/`std::max`/`std::clamp` are written as the same ternaries, so ±0 picks the same operand;
      every arithmetic operation is an explicit `__d*_rn` intrinsic (no FMA).
  - `apply(state, dt)` takes the step dt (default: the table's dt) for `advection_interval` and the final
    partial step; `dt == 0` is a no-op, ghosts included, as the CPU's early return.
  - `test_cuda` compares with `cr_advection::Solver::advance(Field3D&)`, ghosts included, after 1 and
    20 steps, from garbage ghosts: 54 cases on the test grid = {mixed-sign wind, z-only wind, no wind}
    × {Constant, PLM} × {Minmod, VanLeer, MC} × {Euler, SSPRK2, Euler split}; a dt override against a
    CPU solver built with that dt; the dt = 0 no-op; the default 100×100 grid with 50 bins, 10 species
    and the model.cfg wind (100 km/s, dt = 500 yr, radial direction inactive). Result: 0 cells differ bitwise.
  - Makefile: `kernels_boundary.cu`, `kernels_advection.cu` added to `CUDA_SOURCES`.

- **Step 4 (2026-11-28).** CN–ADI diffusion written, built and tested on the local RTX A2000 Laptop.
  - `DeviceDiffusion(Solver::Tables)` holds the device tables and a scratch array of the state's
    size (allocated on first `apply`). `apply` advances all species in three launches:
    1. `radial_sweep`, thread = line (s, k, j): explicit z half step into scratch, then Thomas over i
       in place (stride = row). Coalesced across adjacent j.
    2. `vertical_sweep`, thread = line (s, k, i): explicit R half step from scratch into the state,
       Thomas over j in place, then this row's z ghosts. Strided across the warp (accepted for v1, step 9).
    3. `radial_ghosts`, thread = (s, k, column incl. ghost columns): the R ghost rows.
  - Ghost rules are applied inline where the sweeps read them (n(i,-1) = n(i,0), n(i,nz) = 0, same in R),
    so neither `initial` nor `intermediate` needs a ghost-fill pass; input ghosts are ignored as on the CPU.
    The final ghost writes follow the loop order of `apply_boundary_conditions`, so corners match too.
  - All arithmetic uses `__dmul_rn`/`__dadd_rn`/`__dsub_rn` in the CPU expression order (no FMA).
  - `active()` mirrors the CPU early return: no-op when `half_dt == 0` or uniform D = 0
    (detected as all `upper` coefficients zero). A rigidity-dependent table rejects a state with a
    different bin count, as the CPU does.
  - `test_cuda` compares with `cr_diffusion::Solver::advance(Field3D&)` per species, including ghosts,
    after 1 and 20 steps, starting from garbage ghosts (-1e30): test grid with D(Rg) (3 species),
    test grid with uniform D (2 species), default 100×100 grid with 50 bins, dt = 1e4 yr and the
    model.cfg D0/delta (10 species); plus the D = 0 no-op and the shape check.
    Result: 0 cells differ bitwise in every case.
  - Makefile: `kernels_diffusion.cu` added to `CUDA_SOURCES`.

- **Step 3 (2026-11-28).** Source injection written, built and tested on the local RTX A2000 Laptop
  (same toolchain as the step 2 local check; build command now also lists `cuda/kernels_source.cu`).
  - `DeviceSource` uploads the source profile once (single-species Field3D layout, ghosts included,
    so it is indexed with the state's `plane`/`row`) and per-species factors
    `dt * source_rate * weights[s]`, formed on the host with the same association as `main.cpp`.
  - Kernel: one thread per physical cell (s, k, i, j), j fastest, flattened 1D grid of 256 threads.
    It does `q = __dadd_rn(q, __dmul_rn(factor[s], profile[cell]))`: FMA contraction is disabled
    explicitly so the GPU matches a host build without contraction (GCC x86-64 at `-std=c++20`, MSVC).
    A host build that contracts (Apple clang on arm64 defaults to `-ffp-contract=on`) may differ by
    1 ulp; that is inside the 1e-12 criterion.
  - All species are injected in one launch. On the CPU the source of species s is added right before
    that species' transport, which is equivalent because injection does not read other species.
  - `test_cuda` compares against the literal `main.cpp` loop on the test grid (3 species) and the
    default 100×100×50 grid (10 species, one zero weight), after 1 and 20 steps; ghosts must stay
    bitwise unchanged; a state of the wrong shape must be rejected. Result: 0 cells differ bitwise.
  - Makefile: `CUDA_SOURCES = cuda/kernels_source.cu` added to the `test_cuda` rule.

- **Step 2, local GPU check (2026-11-28).** Built and run on a Windows 11 laptop with an
  NVIDIA RTX A2000 8GB Laptop GPU (compute capability 8.6, same as the 3090; 20 SMs).
  - Toolchain: CUDA 13.4 (nvcc V13.4.92), MSVC 14.44 (VS 2022 Build Tools), driver 595.95.
    No `make` on this machine, so nvcc was called directly after `vcvars64.bat`:
    `nvcc -O3 -std=c++20 -gencode arch=compute_86,code=sm_86 -Xcompiler "/EHsc /W3 /Zc:__cplusplus /utf-8" test_cuda.cu <SOURCES> -o test_cuda.exe`
    (MSVC needs `/W3` instead of the Makefile's GCC-style `-Wall,-Wextra`).
  - Compiled with no errors or warnings under nvcc's EDG front end + MSVC.
  - `test_cuda` passed every step 2 check (buffer round trip/move/offsets/range check,
    FP64 `__fma_rn` bit-exact, state on test grid and default 10-species 43.3 MB grid,
    all tables uploaded bit-exact), exit status 0.
  - The 3090 columns stay unverified: the target build there is CUDA 12.6 + GCC 11.5 with
    `CUDA_ARCH = 80 86`.

- **Step 2 (2026-11-20).** Written, not yet compiled with nvcc.
  - `gpu_tables.hpp` became `device_tables.cuh`: the host `Tables` structs already exist
    from step 1, so this header holds their device copies instead. Each `Device*Tables`
    owns `DeviceBuffer`s; `view()` returns a POD struct of pointers (`DiffusionView`,
    `AdvectionView`, `MomentumView`, `NuclearView`) for kernels. Diffusion kernels index the
    factors with `kk = uniform ? 0 : k`.
  - `DeviceState` holds every species in one array with the Field3D layout; `StateView`
    gives kernels `q[s*species_stride + k*plane + (i+NG)*row + (j+NG)]`.
  - `test_cuda` checks: device query; `CUDA_CHECK` throws; `DeviceBuffer` round trip, move,
    offsets, range check; a kernel's `__fma_rn` equals host `std::fma` bit for bit (also on
    subnormals); `DeviceState` round trip and indexing (physical cells negated, ghosts untouched)
    on the test grid and the default 100×100×50, 10-species size (43 MB); every table
    uploaded and read back bitwise.
  - On the Mac, `test_cuda.cu` passes `clang++ -x cuda --cuda-host-only` and
    `--cuda-device-only -fsyntax-only` against a stub `cuda_runtime.h`. That catches C++
    errors, not nvcc/EDG-specific ones.

- **Step 1 (2026-11-19).** Each solver has `Tables tables() const` returning plain
  `std::vector`s: `cr_diffusion`, `cr_advection`, `cr_momentum` and `cr_nuclear` `::Solver::Tables`.
  - Nuclear transfers are exported in CSR form by (daughter, daughter bin), keeping the
    CPU accumulation order, so the GPU sums round identically.
  - New `test_tables.cpp` (in `make test`) rebuilds every operator from the tables alone,
    with the per-line / per-cell loops planned for the kernels, and matches the CPU solvers
    to < 1e-14. It covers:
    - rigidity-dependent and uniform diffusion
    - 36 advection scheme/wind cases
    - momentum with outflow boundaries and several systems
    - the full network and a reordered subset with nonuniform gas
  - Perturbing a coefficient by 1e-6 or less makes it fail, so it is sensitive.
  - Use `test_tables.cpp` as the line-by-line template when writing the kernels in steps 3–7.
  - Advection flux arrays in the reference: `fr[i*nz + j]` (faces i = 0..nR) and
    `fz[i*(nz+1) + j]` (faces j = 0..nz).
