#pragma once
// Whole time loop of cr_solver on the device (CUDA_PORT.md steps 8 and 9).
//
// Plain C++ interface (no CUDA types), so host-only files such as main_cuda.cpp
// can include it. Each step does, for all species at once:
//   source -> diffusion -> advection (if due) -> momentum (if on) -> nuclear (if on)
// which equals main.cpp's per-species loop, because only the nuclear step couples
// species and it runs after every species' transport, as on the CPU.
// Advection runs every advection_interval steps with the advection solver's dt
// (interval * dt), plus a final partial step of (steps % interval) * dt at the last
// step when steps is not a multiple of the interval, as main.cpp does.
//
// Step 9: all work goes to one stream owned by the evolver. By default run() records
// one step as a CUDA graph (one graph per step kind: with and without advection) and
// replays it, which removes the per-kernel launch overhead; the final partial
// advection step is launched directly. The kernels are the same either way, so the
// result is bitwise identical with and without graphs.

#include "../field.hpp"
#include "../momentum_solver.hpp"
#include "../nuclear_solver.hpp"
#include "../spatial_solver.hpp"

#include <memory>
#include <vector>

namespace cr_cuda {

    class GpuEvolver {
    public:
        // Solvers whose coefficient tables are uploaded once. A null pointer turns that
        // operator off (main.cpp: no wind -> no advection; no wind and vA = 0 -> no
        // momentum; proton mode -> no nuclear). The solvers need not outlive the constructor.
        struct Operators {
            const cr_diffusion::Solver &diffusion;
            const cr_advection::Solver *advection = nullptr; // built with dt * advection_interval
            const cr_momentum::Solver *momentum = nullptr;
            const cr_nuclear::Solver *nuclear = nullptr;
        };

        // Device time per operator, summed over the profiled steps (milliseconds).
        struct Profile {
            int steps = 0;
            double source = 0, diffusion = 0, advection = 0, momentum = 0, nuclear = 0;
            double total() const { return source + diffusion + advection + momentum + nuclear; }
        };

        // density: initial state (one Field3D per species, uploaded once).
        // source_profile, source_weights, dt, source_rate: as in main.cpp.
        GpuEvolver(const std::vector<Field3D> &density, const Field3D &source_profile, const std::vector<double> &source_weights,
                   double dt, double source_rate, int advection_interval, const Operators &operators);
        ~GpuEvolver();
        GpuEvolver(const GpuEvolver &) = delete;
        GpuEvolver &operator=(const GpuEvolver &) = delete;

        // Runs steps 0 .. steps-1 of main.cpp's loop (steps fixes the final partial
        // advection step) and waits for the device.
        void run(int steps);
        // Same steps as run(steps), launched directly (no graphs), with a cudaEvent pair
        // around every operator; synchronizes after each step. Advances the state.
        Profile profile(int steps);
        // Graph replay in run() (default on; off when built with -DCR_CUDA_DEBUG, whose
        // per-kernel synchronization cannot be captured).
        void use_graphs(bool on) noexcept;
        // Copies the state back into density (same species count and shape as the input).
        void download(std::vector<Field3D> &density) const;

    private:
        struct Impl;
        std::unique_ptr<Impl> impl_;
    };

} // namespace cr_cuda
