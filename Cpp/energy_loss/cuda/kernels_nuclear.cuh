#pragma once
// Nuclear reactions on the device (CUDA_PORT.md step 7; codex physics with Be10
// decay, CUDA_PORT_CODEX.md C7; precomputed denominators and gas classes, C11).
// Reproduces cr_nuclear::Solver::advance(std::vector<Field3D> &) for all species at
// once, from the solver's exported tables (Solver::Tables, CSR transfers).
//
// Block = 16 adjacent spatial cells (threadIdx.x, coalesced) x up to 64 rigidity
// lanes (threadIdx.y). Species are visited in the solver's parent-to-daughter order;
// the bins of one species are independent (a species is never its own parent) and
// are spread over the lanes; the block synchronizes after each species, so parents
// of the same cell are already updated when a daughter reads them, as on the CPU
// (the order puts Be10 before B10, so the decay parent is already updated too).
// For daughter bin b = (s, k):
//   source = sum over CSR entries e of ((decay_e ? 1 : gas) * rate_e) * q[parent_e](parent_bin_e)
//            (starting from 0.0, in the CPU's transfer-list order)
//   q = (q + dt * source) / d_b,   d_b = 1 + dt * (gas * destruction_b + decay_rate_b)
// Every operation is rounded separately (no FMA contraction of the CPU's expressions).
//
// C11 (the kernel is FP64-bound on GeForce/RTX parts, so it does less FP64 work):
//  - d_b of every cell is fixed by the tables, so it is computed once at construction
//    (same operations), together with y_b = RN(1/d_b); the division is then divide() of
//    fast_divide.cuh (Markstein's correction, bitwise equal to IEEE division).
//  - When the gas takes at most max_gas_classes distinct values (uniform gas: one),
//    (decay_e ? 1 : gas) * rate_e and d_b are tables per gas class instead of per cell,
//    which saves one FP64 multiply per transfer. Otherwise d_b and y_b are stored per
//    cell (two arrays of the state's physical size).
// Physical cells only: ghosts are untouched, as on the CPU. dt = 0 does nothing.
//
// C14 (nuclear_interval > 1): apply_recording() is apply() that also stores every
// bin's source in a production array laid out like the state (Solver::advance_recording);
// apply_frozen() is one elementwise step q = (q + dt * production) / d_b with the stored
// production (Solver::advance_frozen), with the same d_b and divide().

#include "cuda_check.cuh"
#include "device_state.cuh"
#include "device_tables.cuh"

namespace cr_cuda {

    // Precomputed per-cell or per-class data of DeviceNuclear (device pointers).
    struct NuclearPrecomputed {
        const double *denominator;  // d_b: [b*cells + r] (per cell) or [class*bins + b] (classes)
        const double *reciprocal;   // RN(1/d_b), same layout; 0 where the division must use __ddiv_rn
        const unsigned char *gas_class; // [r], classes only
        const double *product;      // [class*entries + e]: (decay_e ? 1 : gas_class) * rate_e, classes only
        int classes;                // 0: per cell
        int entries;
    };

    class DeviceNuclear {
    public:
        static constexpr int DEFAULT_GAS_CLASSES = 16;

        // max_gas_classes: largest number of distinct gas values handled with per-class
        // tables (0 forces per-cell denominators; for tests). Both paths are bitwise identical.
        explicit DeviceNuclear(const cr_nuclear::Solver::Tables &t, int max_gas_classes = DEFAULT_GAS_CLASSES);

        // Advances every species of state by one reaction step (dt fixed by the tables).
        // state must hold the solver's species, in the solver's isotope order.
        void apply(StateView state, cudaStream_t stream = nullptr) const;
        // Allocates (once) and zeroes the production array for states of this shape;
        // call before apply_recording / apply_frozen and outside graph capture.
        void prepare(StateView state);
        void apply_recording(StateView state, cudaStream_t stream = nullptr) const;
        void apply_frozen(StateView state, cudaStream_t stream = nullptr) const;

        const NuclearView &view() const noexcept { return view_; }
        int gas_classes() const noexcept { return pre_.classes; }

    private:
        DeviceNuclearTables tables_;
        NuclearView view_;
        DeviceBuffer<double> denominator_, reciprocal_, product_, production_;
        DeviceBuffer<unsigned char> gas_class_;
        NuclearPrecomputed pre_{};
    };

} // namespace cr_cuda
