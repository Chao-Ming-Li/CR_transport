#pragma once
// Momentum (rigidity) step on the device (codex physics, CUDA_PORT_CODEX.md step C6).
// Reproduces cr_momentum::Solver::advance(Field3D &) for every species at once,
// from the solver's exported tables (Solver::Tables).
//
// One thread per spatial cell (s, i, j), j fastest (coalesced). With shift =
// shifts[i*nz + j], each thread does exactly the CPU sequence:
//   no rigidity diffusion: remap(shift);
//   otherwise:             remap(shift/2), Crank-Nicolson solve, remap(shift/2).
// remap is the log-rigidity Van Leer PLM translation of Solver::remap: bin masses
// q*width go to a scratch line, q is zeroed, and each bin deposits into dest and
// dest+1 (dropped past an Outflow end, clamped onto the end bin otherwise) in the
// CPU's loop order, so every q accumulates the same terms in the same order.
// The CN right-hand side (shared face fluxes left*q[k-1] + right*q[k]) and the
// forward elimination run in one upward sweep; the eliminated values go to the
// scratch line and the downward back substitution writes q. Every operation is
// rounded separately (no FMA) in the CPU order. Physical cells only: spatial
// ghosts are untouched, as on the CPU.

#include "cuda_check.cuh"
#include "device_state.cuh"
#include "device_tables.cuh"

namespace cr_cuda {

    class DeviceMomentum {
    public:
        explicit DeviceMomentum(const cr_momentum::Solver::Tables &t) : tables_(t), view_(tables_.view()) {}

        // Advances every species of state by one momentum step (dt fixed by the tables).
        // Uses an internal scratch array of the state's size, allocated on first use.
        void apply(StateView state, cudaStream_t stream = nullptr);
        // Allocates the scratch array for state; apply() calls it. Call it before
        // capturing apply() in a CUDA graph (no allocation during stream capture).
        void prepare(StateView state);

        const MomentumView &view() const noexcept { return view_; }

    private:
        DeviceMomentumTables tables_;
        MomentumView view_;
        DeviceBuffer<double> scratch_;
    };

    // scratch has the layout of state (at least species * species_stride elements);
    // only its physical cells are used.
    void launch_momentum(StateView state, double *scratch, MomentumView t, cudaStream_t stream = nullptr);

} // namespace cr_cuda
