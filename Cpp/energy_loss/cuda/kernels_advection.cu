// Advection flux / update kernels (CUDA_PORT.md step 5). See kernels_advection.cuh.
#include "kernels_advection.cuh"
#include "kernels_boundary.cuh"

#include <cmath>
#include <stdexcept>

namespace cr_cuda {

    namespace {

        using cr_advection::Limiter;
        constexpr int NG = DeviceState::NG;
        constexpr int THREADS = 128;

        unsigned blocks_for(std::size_t n) { return static_cast<unsigned>((n + THREADS - 1) / THREADS); }

        // limited_slope<L> of spatial_solver.cpp. std::min(a, b) is (b < a) ? b : a and
        // std::max(a, b) is (a < b) ? b : a; written out so signed zeros pick the same operand.
        template <Limiter L>
        __device__ __forceinline__ double limited_slope(double left, double center, double right) {
            if (!((left > 0 && right > 0) || (left < 0 && right < 0)))
                return 0.0;
            const double al = fabs(left), ar = fabs(right);
            const double small = ar < al ? ar : al;
            const double large = al < ar ? ar : al;
            if constexpr (L == Limiter::Minmod) {
                return copysign(small, left);
            } else if constexpr (L == Limiter::VanLeer) {
                return copysign(__dmul_rn(small, __ddiv_rn(2.0, __dadd_rn(1.0, __ddiv_rn(small, large)))), left);
            } else {
                const double twice = __dmul_rn(2.0, small), ac = fabs(center);
                return copysign(ac < twice ? ac : twice, left);
            }
        }

        // plm_face<L> of spatial_solver.cpp, including the std::clamp to the two face cells.
        template <Limiter L>
        __device__ __forceinline__ double plm_face(double l, double c, double r, const AdvectionSideView &s, int f, bool positive) {
            const double sl = __dmul_rn(__dsub_rn(c, l), s.inverse_left[f]);
            const double sr = __dmul_rn(__dsub_rn(r, c), s.inverse_right[f]);
            const double sc = __dmul_rn(__dsub_rn(r, l), s.inverse_central[f]);
            const double reconstructed = __dadd_rn(c, __dmul_rn(limited_slope<L>(sl, sc, sr), s.offset[f]));
            const double neighbor = positive ? r : l;
            const double lo = neighbor < c ? neighbor : c;
            const double hi = c < neighbor ? neighbor : c;
            return reconstructed < lo ? lo : hi < reconstructed ? hi : reconstructed;
        }

        // Cell value with the ghost rules of apply_boundary_conditions along one axis:
        // x(-1) = x(0), x(-2) = x(1), x(n) = x(n+1) = 0.
        __device__ __forceinline__ double axis_value(const double *p, std::size_t stride, int m, int n) {
            if (m >= n) return 0.0;
            if (m < 0) m = -1 - m;
            return p[m * stride];
        }

        template <Limiter L, bool Constant>
        __device__ __forceinline__ double face_value(const double *p, std::size_t stride, int n, int f, bool positive,
                                                     const AdvectionSideView &pos, const AdvectionSideView &neg) {
            const int cell = positive ? f - 1 : f;
            const double c = axis_value(p, stride, cell, n);
            if constexpr (Constant) {
                return c;
            } else {
                return plm_face<L>(axis_value(p, stride, cell - 1, n), c, axis_value(p, stride, cell + 1, n),
                                   positive ? pos : neg, f, positive);
            }
        }

        // Index math is 32-bit (64-bit integer division is slow on the GPU); apply()
        // checks that every flattened index fits. Products that address memory are
        // widened to size_t.

        // Radial faces i = 1..nR, rows j = 0..nz-1. Thread = (plane, i, j), j fastest.
        template <Limiter L, bool Constant>
        __global__ void radial_flux(StateView v, const double *in, double *fr, AdvectionView t, unsigned total) {
            const unsigned n = blockIdx.x * blockDim.x + threadIdx.x;
            if (n >= total) return;
            const unsigned faces = static_cast<unsigned>(v.nR) * v.nz;
            const unsigned sk = n / faces;
            const int r = static_cast<int>(n - sk * faces);
            const int i = r / v.nz + 1, j = r - (i - 1) * v.nz;
            const double *column = in + sk * v.plane + NG * v.row + (j + NG); // column[m*row] = n(m, j)
            const double vel = t.vR[(i + NG) * t.vR_stride + (j + NG)];
            const bool positive = vel >= 0;
            const double value = face_value<L, Constant>(column, v.row, v.nR, i, positive, t.radial_positive, t.radial_negative);
            fr[(static_cast<std::size_t>(sk) * (v.nR + 1) + i) * v.nz + j] = __dmul_rn(__dmul_rn(t.radial_face[i], vel), value);
        }

        // Vertical faces j = 1..nz, columns i = 0..nR-1. Thread = (plane, i, j), j fastest.
        template <Limiter L, bool Constant>
        __global__ void vertical_flux(StateView v, const double *in, double *fz, AdvectionView t, unsigned total) {
            const unsigned n = blockIdx.x * blockDim.x + threadIdx.x;
            if (n >= total) return;
            const unsigned faces = static_cast<unsigned>(v.nR) * v.nz;
            const unsigned sk = n / faces;
            const int r = static_cast<int>(n - sk * faces);
            const int i = r / v.nz, j = r - i * v.nz + 1;
            const double *row = in + sk * v.plane + static_cast<std::size_t>(i + NG) * v.row + NG; // row[m] = n(i, m)
            const double vel = t.vZ[(i + NG) * t.vZ_stride + (j + NG)];
            const bool positive = vel >= 0;
            const double value = face_value<L, Constant>(row, 1, v.nz, j, positive, t.vertical_positive, t.vertical_negative);
            fz[(static_cast<std::size_t>(sk) * v.nR + i) * (v.nz + 1) + j] = __dmul_rn(vel, value);
        }

        // out = base + dt * L(n) from the stored face fluxes. Thread = cell (plane, i, j).
        // With average != nullptr (SSPRK2 second stage) the stage result r is not stored;
        // instead average = 0.5 * average + 0.5 * r, the CPU's final average, fused.
        __global__ void update(StateView v, const double *base, double *out, double *average, const double *fr, const double *fz,
                               AdvectionView t, double dt, bool radial, bool vertical, unsigned total) {
            const unsigned n = blockIdx.x * blockDim.x + threadIdx.x;
            if (n >= total) return;
            const unsigned cells = static_cast<unsigned>(v.nR) * v.nz;
            const unsigned sk = n / cells;
            const int r = static_cast<int>(n - sk * cells);
            const int i = r / v.nz, j = r - i * v.nz;
            double value = 0.0;
            if (radial) {
                const double *f = fr + (static_cast<std::size_t>(sk) * (v.nR + 1) + i) * v.nz + j;
                value = __dsub_rn(value, __dmul_rn(__dsub_rn(f[v.nz], f[0]), t.inverse_radial_volume[i]));
            }
            if (vertical) {
                const double *f = fz + (static_cast<std::size_t>(sk) * v.nR + i) * (v.nz + 1) + j;
                value = __dsub_rn(value, __dmul_rn(__dsub_rn(f[1], f[0]), t.inverse_vertical_width[j]));
            }
            const std::size_t cell = sk * v.plane + static_cast<std::size_t>(i + NG) * v.row + (j + NG);
            const double result = __dadd_rn(base[cell], __dmul_rn(dt, value));
            if (average)
                average[cell] = __dadd_rn(__dmul_rn(0.5, average[cell]), __dmul_rn(0.5, result));
            else
                out[cell] = result;
        }

        // SSPRK2 average without an active direction: n = 0.5 * n + 0.5 * n. Thread = cell.
        __global__ void average_self(StateView v, unsigned total) {
            const unsigned n = blockIdx.x * blockDim.x + threadIdx.x;
            if (n >= total) return;
            const unsigned cells = static_cast<unsigned>(v.nR) * v.nz;
            const unsigned sk = n / cells;
            const int r = static_cast<int>(n - sk * cells);
            const int i = r / v.nz, j = r - i * v.nz;
            const std::size_t cell = sk * v.plane + static_cast<std::size_t>(i + NG) * v.row + (j + NG);
            v.q[cell] = __dadd_rn(__dmul_rn(0.5, v.q[cell]), __dmul_rn(0.5, v.q[cell]));
        }

        template <Limiter L, bool Constant>
        void launch_fluxes(StateView v, const double *in, double *fr, double *fz, const AdvectionView &t,
                           bool radial, bool vertical, unsigned total, cudaStream_t stream) {
            if (radial) {
                radial_flux<L, Constant><<<blocks_for(total), THREADS, 0, stream>>>(v, in, fr, t, total);
                CUDA_CHECK_KERNEL();
            }
            if (vertical) {
                vertical_flux<L, Constant><<<blocks_for(total), THREADS, 0, stream>>>(v, in, fz, t, total);
                CUDA_CHECK_KERNEL();
            }
        }

    } // namespace

    DeviceAdvection::DeviceAdvection(const cr_advection::Solver::Tables &t) : tables_(t), view_(tables_.view()) {}

    void DeviceAdvection::euler(StateView state, const double *in, const double *base, double *out, double *average,
                                double dt, bool radial, bool vertical, cudaStream_t stream) {
        radial = radial && view_.radial_active;
        vertical = vertical && view_.vertical_active;
        if (!radial && !vertical) return; // The CPU only refreshes ghosts, which are applied inline here.
        const unsigned total = static_cast<unsigned>(static_cast<std::size_t>(state.species) * state.nrigidity * state.nR * state.nz);
        if (total == 0) return;
        const bool constant = view_.options.reconstruction == cr_advection::Reconstruction::Constant;
        switch (view_.options.limiter) {
            case Limiter::Minmod:
                constant ? launch_fluxes<Limiter::Minmod, true>(state, in, fr_.data(), fz_.data(), view_, radial, vertical, total, stream)
                         : launch_fluxes<Limiter::Minmod, false>(state, in, fr_.data(), fz_.data(), view_, radial, vertical, total, stream);
                break;
            case Limiter::VanLeer:
                constant ? launch_fluxes<Limiter::VanLeer, true>(state, in, fr_.data(), fz_.data(), view_, radial, vertical, total, stream)
                         : launch_fluxes<Limiter::VanLeer, false>(state, in, fr_.data(), fz_.data(), view_, radial, vertical, total, stream);
                break;
            case Limiter::MC:
                constant ? launch_fluxes<Limiter::MC, true>(state, in, fr_.data(), fz_.data(), view_, radial, vertical, total, stream)
                         : launch_fluxes<Limiter::MC, false>(state, in, fr_.data(), fz_.data(), view_, radial, vertical, total, stream);
                break;
        }
        update<<<blocks_for(total), THREADS, 0, stream>>>(state, base, out, average, fr_.data(), fz_.data(), view_, dt, radial, vertical, total);
        CUDA_CHECK_KERNEL();
    }

    void DeviceAdvection::prepare(StateView state) {
        using namespace cr_advection;
        const std::size_t planes = static_cast<std::size_t>(state.species) * state.nrigidity;
        if (planes != planes_) {
            // Face 0 of every plane must stay zero (reflecting lower boundary); kernels never write it.
            fr_.allocate(planes * (state.nR + 1) * state.nz);
            fz_.allocate(planes * state.nR * (state.nz + 1));
            fr_.fill_zero();
            fz_.fill_zero();
            planes_ = planes;
        }
        const Options &o = view_.options;
        if (o.splitting != Splitting::RadialThenVertical && o.integrator != TimeIntegrator::Euler &&
            (view_.radial_active || view_.vertical_active))
            stage_.allocate(planes * state.plane);
    }

    void DeviceAdvection::apply(StateView state, double dt, cudaStream_t stream) {
        using namespace cr_advection;
        if (state.nR != view_.nR || state.nz != view_.nz)
            throw std::invalid_argument("Advection density must match the grid");
        if (!std::isfinite(dt) || dt < 0.0)
            throw std::invalid_argument("Advection timestep must be finite and nonnegative");
        if (dt == 0.0) return;
        if (static_cast<std::size_t>(state.species) * state.nrigidity * (state.nR + 1) * (state.nz + 1) >= (std::size_t{1} << 31))
            throw std::invalid_argument("Advection state too large for 32-bit kernel indices");
        prepare(state);

        double *q = state.q;
        const Options &o = view_.options;
        if (o.splitting == Splitting::RadialThenVertical) {
            euler(state, q, q, q, nullptr, dt, true, false, stream);
            euler(state, q, q, q, nullptr, dt, false, true, stream);
        } else if (o.integrator == TimeIntegrator::Euler) {
            euler(state, q, q, q, nullptr, dt, true, true, stream);
        } else if (view_.radial_active || view_.vertical_active) {
            // SSPRK2: stage = n + dt L(n); n = 0.5 n + 0.5 (stage + dt L(stage)), the
            // average fused into the second update (same operations as the CPU).
            euler(state, q, q, stage_.data(), nullptr, dt, true, true, stream);
            euler(state, stage_.data(), stage_.data(), nullptr, q, dt, true, true, stream);
        } else {
            const unsigned total = static_cast<unsigned>(static_cast<std::size_t>(state.species) * state.nrigidity * state.nR * state.nz);
            if (total > 0) {
                average_self<<<blocks_for(total), THREADS, 0, stream>>>(state, total);
                CUDA_CHECK_KERNEL();
            }
        }
        launch_boundary_conditions(state, stream);
    }

} // namespace cr_cuda
