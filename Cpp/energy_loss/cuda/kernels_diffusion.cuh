#pragma once
// CN-ADI spatial diffusion on the device (CUDA_PORT.md step 4; codex tables, CUDA_PORT_CODEX.md C4).
// Reproduces cr_diffusion::Solver::advance(Field3D &) for every species at once,
// from the solver's exported Thomas factors (Solver::Tables):
//   1. R sweep, one thread per line (s, k, j):
//        line_i = n(i,j) + half_dt * (lz_j (n(i,j-1) - n(i,j)) + uz_j (n(i,j+1) - n(i,j)))
//        Thomas over i with the radial factors -> scratch (C11: each line_i feeds the
//        forward elimination as it is formed, one pass over memory less)
//   2. z sweep, one thread per line (s, k, i): the same with the axes swapped,
//        reading scratch and writing the state, plus this row's z ghosts; lines are
//        tiled through shared memory (C11: tile size from the device, three blocks per SM)
//   3. R ghost rows (launch_radial_ghosts, kernels_boundary.cuh).
// Ghost values follow apply_boundary_conditions (reflecting lower faces, zero
// outer ghosts). They are applied inline where a sweep reads them, so the input
// ghosts are ignored exactly as on the CPU. Every operation is rounded
// separately (__dmul_rn, __dadd_rn, __dsub_rn), with no FMA contraction, in the
// same order as the CPU expressions, so a non-contracting host build matches bitwise.

#include "cuda_check.cuh"
#include "device_state.cuh"
#include "device_tables.cuh"

namespace cr_cuda {

    class DeviceDiffusion {
    public:
        explicit DeviceDiffusion(const cr_diffusion::Solver::Tables &t);

        // Advances every species of state by one diffusion step dt (fixed by the tables).
        // Uses an internal scratch array of the state's size, allocated on first use.
        void apply(StateView state, cudaStream_t stream = nullptr);
        // Allocates the scratch array for state; apply() calls it. Call it before
        // capturing apply() in a CUDA graph (no allocation during stream capture).
        void prepare(StateView state);

        // False when the CPU solver would return without touching the density
        // (Tables::active: half_dt == 0, or uniform D == 0). apply() is then a no-op, ghosts included.
        bool active() const noexcept { return view_.active; }

        // Lines per block of the tiled z sweep: 0 = automatic (diffusion_tile_lines),
        // 1..1024 to force a size, -1 = untiled sweep. Every choice is bitwise identical;
        // forcing exists for tests and benchmarks.
        void set_tile_lines(int lines);

    private:
        DeviceDiffusionTables tables_;
        DiffusionView view_;
        int tile_lines_ = 0;
        DeviceBuffer<double> scratch_;
    };

    // Automatic tile size for rows of nz cells on the current device: the most lines of
    // which three blocks fit in one SM's shared memory (nz = 200: 20 lines with the 100 KB
    // of sm_86, 33 with the 164 KB of sm_80), or -1 (untiled) when not even one line fits.
    int diffusion_tile_lines(int nz);
    // Threads per block of the automatic tiled sweep: a third of an SM's threads (512 on sm_86, 672 on sm_80).
    int diffusion_tile_threads();

    // Low-level launches. scratch has the layout of state (at least
    // species * species_stride elements); only its physical cells are used.
    void launch_diffusion_radial(StateView state, double *scratch, DiffusionView t, cudaStream_t stream = nullptr);
    // tile_lines as in DeviceDiffusion::set_tile_lines. A forced tile above 48 KB opts in
    // to more shared memory (throws if the device allows less).
    void launch_diffusion_vertical(StateView state, const double *scratch, DiffusionView t, cudaStream_t stream = nullptr,
                                   int tile_lines = 0);
    // The tiled z sweep with L lines per block and `threads` threads per block (benchmarks).
    void launch_diffusion_vertical_tiled(StateView state, const double *scratch, DiffusionView t, int L, int threads,
                                         cudaStream_t stream = nullptr);

} // namespace cr_cuda
