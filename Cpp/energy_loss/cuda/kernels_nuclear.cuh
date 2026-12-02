#pragma once
// Nuclear reactions on the device (CUDA_PORT.md step 7; codex physics with Be10
// decay, CUDA_PORT_CODEX.md C7). Reproduces
// cr_nuclear::Solver::advance(std::vector<Field3D> &) for all species at once,
// from the solver's exported tables (Solver::Tables, CSR transfers).
//
// Block = 16 adjacent spatial cells (threadIdx.x, coalesced) x up to 64 rigidity
// lanes (threadIdx.y; step 9, was one thread per cell). Species are visited in the
// solver's parent-to-daughter order; the bins of one species are independent (a
// species is never its own parent) and are spread over the lanes; the block
// synchronizes after each species, so parents of the same cell are already updated
// when a daughter reads them, as on the CPU (the order puts Be10 before B10, so the
// decay parent is already updated too). For daughter bin k:
//   source = sum over CSR entries e of ((decay_e ? 1 : gas) * rate_e) * q[parent_e](parent_bin_e)
//            (starting from 0.0, in the CPU's transfer-list order)
//   q = (q + dt * source) / (1 + dt * (gas * destruction + decay_rate))
// No per-thread arrays; every operation is rounded separately (no FMA).
// Physical cells only: ghosts are untouched, as on the CPU. dt = 0 does nothing.

#include "cuda_check.cuh"
#include "device_state.cuh"
#include "device_tables.cuh"

namespace cr_cuda {

    class DeviceNuclear {
    public:
        explicit DeviceNuclear(const cr_nuclear::Solver::Tables &t) : tables_(t), view_(tables_.view()) {
            // The kernel updates the bins of a species in parallel, which needs every
            // transfer into species s to come from another species (true by construction).
            for (int s = 0; s < t.count; ++s)
                for (int e = t.offsets[static_cast<std::size_t>(s) * t.nRg]; e < t.offsets[static_cast<std::size_t>(s + 1) * t.nRg]; ++e)
                    if (t.parent[e] == s) throw std::invalid_argument("Nuclear transfer from a species into itself");
        }

        // Advances every species of state by one reaction step (dt fixed by the tables).
        // state must hold the solver's species, in the solver's isotope order.
        void apply(StateView state, cudaStream_t stream = nullptr) const;

        const NuclearView &view() const noexcept { return view_; }

    private:
        DeviceNuclearTables tables_;
        NuclearView view_;
    };

    void launch_nuclear(StateView state, NuclearView t, cudaStream_t stream = nullptr);

} // namespace cr_cuda
