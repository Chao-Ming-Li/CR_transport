#pragma once
// Conservative cylindrical advection on the device (CUDA_PORT.md step 5; codex arithmetic, CUDA_PORT_CODEX.md C5).
// Reproduces cr_advection::Solver::advance(Field3D &) for every species at once,
// from the solver's exported tables, for every Options combination
// (Constant/PLM, Minmod/VanLeer/MC, Euler/SSPRK2, Unsplit/RadialThenVertical).
//
// One Euler stage out = base + dt * L(in) is two launches:
//   flux kernel, thread = face: fr[(sk*(nR+1) + i)*nz + j] for faces i = 1..nR and
//     fz[(sk*nR + i)*(nz+1) + j] for faces j = 1..nz. Face 0 stays zero (reflecting).
//     Each shared face is computed once, so neighbours never disagree.
//   PLM face value as codex face_value(): sl = (c-l)/dl, sr = (r-c)/dr, sc = (r-l)/(dl+dr),
//     reconstructed = c + slope*(xf-xc), clamped to the two face cells.
//   update kernel, thread = cell: value = 0 - (fr_up - fr_lo)/V - (fz_up - fz_lo)/dz,
//     out = base + dt * value (V = R_center*R_width, divided, not multiplied by an inverse).
//   C11: divisions by the fixed geometry (dl, dr, dl+dr, V, dz) use precomputed reciprocals
//     with divide() of fast_divide.cuh, which is bitwise IEEE division; the limiter's
//     divisions of two data values still use __ddiv_rn.
// Both directions are always computed, also where every velocity is zero: the CPU
// does, and the zero fluxes can change the sign of zero densities.
// SSPRK2 writes its stages to a scratch copy and averages 0.5*n + 0.5*stage into
// the state; Euler and the split scheme update the state in place (each update
// reads only flux arrays and its own cell). Finally the ghosts are filled as
// apply_boundary_conditions does. Ghost values the stencils read are applied
// inline, so input ghosts are ignored as on the CPU. All arithmetic is rounded
// per operation (no FMA), in the CPU expression order.

#include "cuda_check.cuh"
#include "device_state.cuh"
#include "device_tables.cuh"

namespace cr_cuda {

    // Reciprocals of the fixed divisors (fast_divide.cuh), side arrays indexed by face like
    // AdvectionSideView; sum = dl + dr as the CPU forms it.
    struct AdvectionSideReciprocals {
        const double *inverse_left, *inverse_right, *sum, *inverse_sum;
    };
    struct AdvectionReciprocals {
        AdvectionSideReciprocals radial_positive, radial_negative, vertical_positive, vertical_negative;
        const double *inverse_volume, *inverse_width;
    };

    class DeviceAdvection {
    public:
        explicit DeviceAdvection(const cr_advection::Solver::Tables &t);

        // One advection step with the construction dt.
        void apply(StateView state, cudaStream_t stream = nullptr) { apply(state, view_.dt, stream); }
        // One step with another dt: equals a CPU solver built with that dt and the
        // same grid, velocities and options (advection_interval's final partial step).
        // dt == 0 is a no-op, ghosts included, as on the CPU.
        void apply(StateView state, double dt, cudaStream_t stream = nullptr);

        // Allocates (and zeroes) the flux and stage arrays for state's shape. apply()
        // calls it; call it before capturing apply() in a CUDA graph, because
        // allocation and cudaMemset are not allowed during stream capture.
        void prepare(StateView state);

        const AdvectionView &view() const noexcept { return view_; }

    private:
        // out = base + dt L(in); with average != nullptr, average = 0.5 average + 0.5 (base + dt L(in)) instead.
        void euler(StateView state, const double *in, const double *base, double *out, double *average, double dt,
                   bool radial, bool vertical, cudaStream_t stream);
        DeviceAdvectionTables tables_;
        AdvectionView view_;
        DeviceBuffer<double> reciprocal_data_; // storage of rcp_
        AdvectionReciprocals rcp_{};
        DeviceBuffer<double> stage_, fr_, fz_;
        std::size_t planes_ = 0; // species * nrigidity the flux arrays are sized for.
    };

} // namespace cr_cuda
