#pragma once
// Crank-Nicolson momentum (rigidity) step on the device (CUDA_PORT.md step 6).
// Reproduces cr_momentum::Solver::advance(Field3D &) for every species at once,
// from the solver's exported CN systems (Solver::Tables).
//
// One thread per spatial cell (s, i, j), j fastest (coalesced). Each thread runs
// one sweep up in k and one down, without a per-thread array:
//   up:   rhs_k = (diag_k q_k + lower_k q_(k-1)) + upper_k q_(k+1)   (old q, kept in registers)
//         y_k   = (rhs_k - sub_k y_(k-1)) * inverse_pivot_k            -> stored into q_k
//   down: q_k   = y_k - cp_k q_(k+1)
// Each old q_k is read before y_k overwrites it, so the explicit half step sees
// only old values, as the CPU (which builds every rhs first) does. Every
// operation is rounded separately (no FMA) in the CPU order. Physical cells only:
// spatial ghosts are untouched, as on the CPU.

#include "cuda_check.cuh"
#include "device_state.cuh"
#include "device_tables.cuh"

namespace cr_cuda {

    class DeviceMomentum {
    public:
        explicit DeviceMomentum(const cr_momentum::Solver::Tables &t) : tables_(t), view_(tables_.view()) {}

        // Advances every species of state by one momentum step (dt fixed by the tables).
        void apply(StateView state, cudaStream_t stream = nullptr) const;

        const MomentumView &view() const noexcept { return view_; }

    private:
        DeviceMomentumTables tables_;
        MomentumView view_;
    };

    void launch_momentum(StateView state, MomentumView t, cudaStream_t stream = nullptr);

} // namespace cr_cuda
