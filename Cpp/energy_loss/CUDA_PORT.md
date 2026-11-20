# CUDA port plan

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
| Diffusion, z sweep (implicit z) | line (s, k, i) | Thomas over j | strided; v1 accepts this, step 9 tiles it through shared memory |
| Advection flux | face | – | coalesced |
| Advection update | cell | – | coalesced |
| Momentum | cell (s, i, j) | Thomas over k (stride = plane) | coalesced (adjacent j) |
| Nuclear | spatial cell (i, j) | species in `order_`, then rigidity bins | coalesced |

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
    logs/                 job output (git-ignored)
    gpu_evolver.cuh       GpuEvolver class: owns device state, runs N steps
    gpu_evolver.cu        upload, step loop, download
    kernels_source.cu
    kernels_diffusion.cu
    kernels_advection.cu
    kernels_momentum.cu
    kernels_nuclear.cu
  main_cuda.cpp           same flow as main.cpp, time loop replaced by GpuEvolver
  test_cuda.cu            GPU vs CPU comparison tests, operator by operator
```

The CPU files only gain the `const` export methods from step 1.

## Build

- Requires CUDA ≥ 12.0 (for `-std=c++20`) and a host compiler supported by that CUDA version.
  The cluster has CUDA 12.6 and GCC 11.5 on AlmaLinux 9, which qualifies.
- Makefile targets: `make cuda` builds `test_cuda` now and `cr_solver_cuda` from step 8;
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
| 2 | `cuda_check.cuh`, `DeviceBuffer`, `device_tables.cuh`, `device_state.cuh`; Makefile `cuda` / `test-cuda` targets; HTCondor job; round-trip test | written (syntax-checked with clang CUDA mode on the Mac) | – | – | see git log |
| 3 | Source injection kernel + test | – | – | – | |
| 4 | Diffusion R and z sweep kernels + one-step and 20-step tests | – | – | – | |
| 5 | Advection flux/update kernels, all limiters, Euler and SSPRK2, skip inactive directions + tests | – | – | – | |
| 6 | Momentum kernel + tests (including outflow boundaries and a nonuniform-divergence case) | – | – | – | |
| 7 | Nuclear kernel with CSR transfers + tests (network and a reordered subset) | – | – | – | |
| 8 | `GpuEvolver` time loop, `main_cuda.cpp`, `advection_interval`; end-to-end comparisons | – | – | – | |
| 9 | Performance: per-operator `cudaEvent` timings, shared-memory tiling for the z sweep, CUDA Graph for one step | – | – | – | |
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

For step 8 and later, also run:

```bash
./cr_solver model.cfg && ./cr_solver_cuda model_cuda.cfg && python3 compare.py output/cr_solver output/cr_solver_cuda
# model_cuda.cfg = model.cfg with a different output_directory
# (output/cr_solver_cuda); compare.py must be in the repo first (see Open questions).
```

## Open questions

- ~~CUDA version, OS and host compiler~~ Answered: CUDA 12.6, GCC 11.5, AlmaLinux 9, HTCondor pool.
- How the branch gets to the cluster: push `claude/pde` to `origin` (GitHub), or copy a `git bundle`.
- Whether a CPU baseline should also be timed on the 3090 machine, for a fair same-machine speedup.
- Where `compare.py` should live in the repo (currently a scratch script).

## Benchmarks (fill in on the 3090)

| Case | CPU ms/step | GPU ms/step | Speedup | Notes |
|---|---|---|---|---|
| proton, default grid | | | | |
| network, default grid | | | | |

## Notes

(Record failures, compiler errors, surprises and decisions taken during the port here, newest first.)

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
