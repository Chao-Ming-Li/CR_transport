#pragma once
// pp energy losses of the proton density on the device (CUDA_PORT_CODEX.md step C8).
// Reproduces cr_pp::Solver::advance(Field3D &) for one species of the state
// (main.cpp: the proton), from the solver's exported tables.
//
// One thread per spatial cell (i, j), j fastest (coalesced); each walks the
// rigidity bins from the top down, as the CPU does, so every incoming parent is
// already updated:
//   discrete:   q_k += (gas * coefficient_e) * q_parent_e   (CSR order), then
//               q_k /= 1 + gas * removal_k.                       Every cell, as on the CPU.
//   continuous: cells with gas == 0 are skipped. With the log-log minmod face factor
//               f_k(q_(k-1) old, q_k old, q_(k+1) old) of pp_solver.cpp:
//               q_k += ((gas * coefficient) * f_(k+1)) * q_(k+1)   (one incoming bin, k+1)
//               q_k /= 1 + (gas * removal_k) * f_k.
// All arithmetic is rounded per operation (no FMA) in the CPU order, so the discrete
// model is bitwise equal to the CPU. The continuous face factor needs log and expm1 of
// the current densities: CUDA's log/expm1 may differ from the host libm by an ulp, so
// that model matches to ~1e-15 per step, not bitwise (CUDA_PORT_CODEX.md). The per-bin
// constant expm1(log_width)/log_width is computed on the host with the CPU's libm.
// Physical cells only; ghosts and other species are untouched.

#include "cuda_check.cuh"
#include "device_state.cuh"
#include "device_tables.cuh"

namespace cr_cuda {

    class DevicePp {
    public:
        explicit DevicePp(const cr_pp::Solver::Tables &t);

        // Advances species `species` of state (the proton) by one pp step (dt fixed by the tables).
        void apply(StateView state, int species, cudaStream_t stream = nullptr) const;

        const PpView &view() const noexcept { return view_; }

    private:
        DevicePpTables tables_;
        PpView view_;
        DeviceBuffer<double> bin_factor_; // expm1(log_width)/log_width per bin (continuous only).
    };

} // namespace cr_cuda
