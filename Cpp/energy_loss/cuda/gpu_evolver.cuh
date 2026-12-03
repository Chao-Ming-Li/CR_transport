#pragma once
// Whole time loop of cr_solver on the device (CUDA_PORT.md steps 8-9; codex schedule,
// CUDA_PORT_CODEX.md steps C9, C13 and C14).
//
// Plain C++ interface (no CUDA types), so host-only files such as main_cuda.cpp
// can include it. Step n of codex main.cpp does, for all species at once:
//   source -> diffusion -> advection (if due) -> momentum (if due) -> nuclear (if on)
//   -> pp on the proton (if due)
// which equals main.cpp's per-species loop: only nuclear and pp act after every
// species' transport, as on the CPU.
//
// Advection, momentum and pp are each due when (n + 1) % interval == 0, with the main
// solver; otherwise at the last step (n + 1 == steps) with the tail solver, exactly as
// main.cpp chooses (pp: the main solver when there is no pp tail). The advection tail
// reuses the advection tables with the tail solver's dt (equal arithmetic: dt is only a
// factor in the update); the momentum and pp tails have tables of their own.
// Nuclear acts every step (C14): with nuclear_interval > 1 it recomputes and stores the
// production when n % nuclear_interval == 0 and reuses it otherwise, as main.cpp.
//
// All work goes to one stream owned by the evolver. run() replays each step as a CUDA
// graph, one per combination of due main operators (up to 16 kinds), captured on first
// use; a step that uses a tail solver (only the last one) is launched directly. The
// kernels are the same either way, so the result is bitwise identical with and without
// graphs.

#include "../field.hpp"
#include "../momentum_solver.hpp"
#include "../nuclear_solver.hpp"
#include "../pp_solver.hpp"
#include "../spatial_solver.hpp"

#include <memory>
#include <vector>

namespace cr_cuda {

    class GpuEvolver {
    public:
        // Solvers whose coefficient tables are uploaded once; they need not outlive the
        // constructor. A null pointer turns that operator off (codex main.cpp: no wind ->
        // no advection; no wind and vA = 0 -> no momentum; proton mode -> no nuclear;
        // pp_loss_model = off -> no pp). A tail is needed when its operator is on and
        // steps is not a multiple of its interval (pp: optional, as in main.cpp).
        struct Operators {
            const cr_diffusion::Solver &diffusion;
            const cr_advection::Solver *advection = nullptr;      // dt * min(steps, advection_interval)
            const cr_advection::Solver *advection_tail = nullptr; // dt * (steps % advection_interval)
            const cr_momentum::Solver *momentum = nullptr;
            const cr_momentum::Solver *momentum_tail = nullptr;
            const cr_nuclear::Solver *nuclear = nullptr;
            const cr_pp::Solver *pp = nullptr;
            const cr_pp::Solver *pp_tail = nullptr;
            int proton = -1; // species index pp acts on
        };

        // The step count fixes the tails; the intervals are main.cpp's.
        struct Schedule {
            int steps = 0;
            int advection_interval = 1, momentum_interval = 1, pp_interval = 1, nuclear_interval = 1;
        };

        // Device time per operator, summed over the profiled steps (milliseconds).
        struct Profile {
            int steps = 0;
            double source = 0, diffusion = 0, advection = 0, momentum = 0, nuclear = 0, pp = 0;
            double total() const { return source + diffusion + advection + momentum + nuclear + pp; }
        };

        // density: initial state (one Field3D per species, uploaded once).
        // source_profile, source_weights, dt, source_rate: as in main.cpp.
        GpuEvolver(const std::vector<Field3D> &density, const Field3D &source_profile, const std::vector<double> &source_weights,
                   double dt, double source_rate, const Schedule &schedule, const Operators &operators);
        ~GpuEvolver();
        GpuEvolver(const GpuEvolver &) = delete;
        GpuEvolver &operator=(const GpuEvolver &) = delete;

        // Runs the next `count` steps of the schedule (all remaining ones by default)
        // and waits for the device. Throws past the end of the schedule.
        void run(int count = -1);
        // Same as run(count), launched directly (no graphs), with a cudaEvent pair around
        // every operator; synchronizes after each step.
        Profile profile(int count = -1);
        // Graph replay in run() (default on; off when built with -DCR_CUDA_DEBUG, whose
        // per-kernel synchronization cannot be captured).
        void use_graphs(bool on) noexcept;
        // Steps done so far.
        int step() const noexcept;
        // Copies the state back into density (same species count and shape as the input).
        void download(std::vector<Field3D> &density) const;

    private:
        struct Impl;
        std::unique_ptr<Impl> impl_;
    };

} // namespace cr_cuda
