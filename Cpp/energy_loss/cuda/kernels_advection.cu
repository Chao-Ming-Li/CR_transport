// Advection flux / update kernels (CUDA_PORT.md step 5, CUDA_PORT_CODEX.md C5). See kernels_advection.cuh.
#include "kernels_advection.cuh"
#include "kernels_boundary.cuh"
#include "fast_divide.cuh"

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

        // PLM branch of face_value() in spatial_solver.cpp, including the std::clamp to the two face cells.
        // C11: the geometric divisions use the precomputed reciprocals (divide(), bitwise IEEE).
        template <Limiter L>
        __device__ __forceinline__ double plm_face(double l, double c, double r, const AdvectionSideView &s,
                                                   const AdvectionSideReciprocals &y, int f, bool positive) {
            const double dl = s.left_spacing[f], dr = s.right_spacing[f];
            const double sl = divide(__dsub_rn(c, l), dl, y.inverse_left[f]);
            const double sr = divide(__dsub_rn(r, c), dr, y.inverse_right[f]);
            const double sc = L == Limiter::MC ? divide(__dsub_rn(r, l), y.sum[f], y.inverse_sum[f]) : 0.0; // only MC uses it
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
                                                     const AdvectionSideView &pos, const AdvectionSideView &neg,
                                                     const AdvectionSideReciprocals &ypos, const AdvectionSideReciprocals &yneg) {
            const int cell = positive ? f - 1 : f;
            const double c = axis_value(p, stride, cell, n);
            if constexpr (Constant) {
                return c;
            } else {
                return plm_face<L>(axis_value(p, stride, cell - 1, n), c, axis_value(p, stride, cell + 1, n),
                                   positive ? pos : neg, positive ? ypos : yneg, f, positive);
            }
        }

        // Index math is 32-bit (64-bit integer division is slow on the GPU); apply()
        // checks that every flattened index fits. Products that address memory are
        // widened to size_t.

        // Radial faces i = 1..nR, rows j = 0..nz-1. Thread = (plane, i, j), j fastest.
        template <Limiter L, bool Constant>
        __global__ void radial_flux(StateView v, const double *in, double *fr, AdvectionView t, AdvectionReciprocals y, unsigned total) {
            const unsigned n = blockIdx.x * blockDim.x + threadIdx.x;
            if (n >= total) return;
            const unsigned faces = static_cast<unsigned>(v.nR) * v.nz;
            const unsigned sk = n / faces;
            const int r = static_cast<int>(n - sk * faces);
            const int i = r / v.nz + 1, j = r - (i - 1) * v.nz;
            const double *column = in + sk * v.plane + NG * v.row + (j + NG); // column[m*row] = n(m, j)
            const double vel = t.vR[(i + NG) * t.vR_stride + (j + NG)];
            const bool positive = vel >= 0;
            const double value = face_value<L, Constant>(column, v.row, v.nR, i, positive, t.radial_positive, t.radial_negative,
                                                            y.radial_positive, y.radial_negative);
            fr[(static_cast<std::size_t>(sk) * (v.nR + 1) + i) * v.nz + j] = __dmul_rn(__dmul_rn(t.radial_face[i], vel), value);
        }

        // Vertical faces j = 1..nz, columns i = 0..nR-1. Thread = (plane, i, j), j fastest.
        template <Limiter L, bool Constant>
        __global__ void vertical_flux(StateView v, const double *in, double *fz, AdvectionView t, AdvectionReciprocals y, unsigned total) {
            const unsigned n = blockIdx.x * blockDim.x + threadIdx.x;
            if (n >= total) return;
            const unsigned faces = static_cast<unsigned>(v.nR) * v.nz;
            const unsigned sk = n / faces;
            const int r = static_cast<int>(n - sk * faces);
            const int i = r / v.nz, j = r - i * v.nz + 1;
            const double *row = in + sk * v.plane + static_cast<std::size_t>(i + NG) * v.row + NG; // row[m] = n(i, m)
            const double vel = t.vZ[(i + NG) * t.vZ_stride + (j + NG)];
            const bool positive = vel >= 0;
            const double value = face_value<L, Constant>(row, 1, v.nz, j, positive, t.vertical_positive, t.vertical_negative,
                                                            y.vertical_positive, y.vertical_negative);
            fz[(static_cast<std::size_t>(sk) * v.nR + i) * (v.nz + 1) + j] = __dmul_rn(vel, value);
        }

        // out = base + dt * L(n) from the stored face fluxes. Thread = cell (plane, i, j).
        // With average != nullptr (SSPRK2 second stage) the stage result r is not stored;
        // instead average = 0.5 * average + 0.5 * r, the CPU's final average, fused.
        __global__ void update(StateView v, const double *base, double *out, double *average, const double *fr, const double *fz,
                               AdvectionView t, AdvectionReciprocals y, double dt, bool radial, bool vertical, unsigned total) {
            const unsigned n = blockIdx.x * blockDim.x + threadIdx.x;
            if (n >= total) return;
            const unsigned cells = static_cast<unsigned>(v.nR) * v.nz;
            const unsigned sk = n / cells;
            const int r = static_cast<int>(n - sk * cells);
            const int i = r / v.nz, j = r - i * v.nz;
            double value = 0.0;
            if (radial) {
                const double *f = fr + (static_cast<std::size_t>(sk) * (v.nR + 1) + i) * v.nz + j;
                value = __dsub_rn(value, divide(__dsub_rn(f[v.nz], f[0]), t.radial_volume[i], y.inverse_volume[i]));
            }
            if (vertical) {
                const double *f = fz + (static_cast<std::size_t>(sk) * v.nR + i) * (v.nz + 1) + j;
                value = __dsub_rn(value, divide(__dsub_rn(f[1], f[0]), t.vertical_width[j], y.inverse_width[j]));
            }
            const std::size_t cell = sk * v.plane + static_cast<std::size_t>(i + NG) * v.row + (j + NG);
            const double result = __dadd_rn(base[cell], __dmul_rn(dt, value));
            if (average)
                average[cell] = __dadd_rn(__dmul_rn(0.5, average[cell]), __dmul_rn(0.5, result));
            else
                out[cell] = result;
        }

        template <Limiter L, bool Constant>
        void launch_fluxes(StateView v, const double *in, double *fr, double *fz, const AdvectionView &t,
                           const AdvectionReciprocals &y, bool radial, bool vertical, unsigned total, cudaStream_t stream) {
            if (radial) {
                radial_flux<L, Constant><<<blocks_for(total), THREADS, 0, stream>>>(v, in, fr, t, y, total);
                CUDA_CHECK_KERNEL();
            }
            if (vertical) {
                vertical_flux<L, Constant><<<blocks_for(total), THREADS, 0, stream>>>(v, in, fz, t, y, total);
                CUDA_CHECK_KERNEL();
            }
        }

        // Side reciprocals: 1/dl, 1/dr, dl + dr (as the CPU forms it) and 1/(dl + dr), per face.
        __global__ void side_reciprocals(AdvectionSideView s, int faces, double *inverse_left, double *inverse_right,
                                         double *sum, double *inverse_sum) {
            const int f = blockIdx.x * blockDim.x + threadIdx.x;
            if (f >= faces) return;
            const double dl = s.left_spacing[f], dr = s.right_spacing[f], total = __dadd_rn(dl, dr);
            inverse_left[f] = reciprocal_or_zero(dl);
            inverse_right[f] = reciprocal_or_zero(dr);
            sum[f] = total;
            inverse_sum[f] = reciprocal_or_zero(total);
        }

        __global__ void reciprocals(const double *d, int n, double *y) {
            const int m = blockIdx.x * blockDim.x + threadIdx.x;
            if (m < n) y[m] = reciprocal_or_zero(d[m]);
        }

    } // namespace

    DeviceAdvection::DeviceAdvection(const cr_advection::Solver::Tables &t) : tables_(t), view_(tables_.view()) {
        // Layout of reciprocal_data_: four sides of 4 arrays (radial sides nR+1 faces, vertical nz+1),
        // then 1/volume (nR) and 1/width (nz).
        const int nR = t.nR, nz = t.nz;
        const std::size_t size = 8 * static_cast<std::size_t>(nR + 1) + 8 * static_cast<std::size_t>(nz + 1) + nR + nz;
        reciprocal_data_.allocate(size);
        double *p = reciprocal_data_.data();
        auto side = [&](const AdvectionSideView &s, int faces) {
            AdvectionSideReciprocals y{p, p + faces, p + 2 * faces, p + 3 * faces};
            if (faces > 0)
                side_reciprocals<<<(faces + THREADS - 1) / THREADS, THREADS>>>(s, faces, p, p + faces, p + 2 * faces, p + 3 * faces);
            CUDA_CHECK_KERNEL();
            p += 4 * static_cast<std::size_t>(faces);
            return y;
        };
        rcp_.radial_positive = side(view_.radial_positive, nR + 1);
        rcp_.radial_negative = side(view_.radial_negative, nR + 1);
        rcp_.vertical_positive = side(view_.vertical_positive, nz + 1);
        rcp_.vertical_negative = side(view_.vertical_negative, nz + 1);
        rcp_.inverse_volume = p;
        if (nR > 0) reciprocals<<<(nR + THREADS - 1) / THREADS, THREADS>>>(view_.radial_volume, nR, p);
        CUDA_CHECK_KERNEL();
        p += nR;
        rcp_.inverse_width = p;
        if (nz > 0) reciprocals<<<(nz + THREADS - 1) / THREADS, THREADS>>>(view_.vertical_width, nz, p);
        CUDA_CHECK_KERNEL();
        CUDA_CHECK(cudaDeviceSynchronize());
    }

    void DeviceAdvection::euler(StateView state, const double *in, const double *base, double *out, double *average,
                                double dt, bool radial, bool vertical, cudaStream_t stream) {
        const unsigned total = static_cast<unsigned>(static_cast<std::size_t>(state.species) * state.nrigidity * state.nR * state.nz);
        if (total == 0) return;
        const bool constant = view_.options.reconstruction == cr_advection::Reconstruction::Constant;
        switch (view_.options.limiter) {
            case Limiter::Minmod:
                constant ? launch_fluxes<Limiter::Minmod, true>(state, in, fr_.data(), fz_.data(), view_, rcp_, radial, vertical, total, stream)
                         : launch_fluxes<Limiter::Minmod, false>(state, in, fr_.data(), fz_.data(), view_, rcp_, radial, vertical, total, stream);
                break;
            case Limiter::VanLeer:
                constant ? launch_fluxes<Limiter::VanLeer, true>(state, in, fr_.data(), fz_.data(), view_, rcp_, radial, vertical, total, stream)
                         : launch_fluxes<Limiter::VanLeer, false>(state, in, fr_.data(), fz_.data(), view_, rcp_, radial, vertical, total, stream);
                break;
            case Limiter::MC:
                constant ? launch_fluxes<Limiter::MC, true>(state, in, fr_.data(), fz_.data(), view_, rcp_, radial, vertical, total, stream)
                         : launch_fluxes<Limiter::MC, false>(state, in, fr_.data(), fz_.data(), view_, rcp_, radial, vertical, total, stream);
                break;
        }
        update<<<blocks_for(total), THREADS, 0, stream>>>(state, base, out, average, fr_.data(), fz_.data(), view_, rcp_, dt, radial, vertical, total);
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
        if (o.splitting != Splitting::RadialThenVertical && o.integrator != TimeIntegrator::Euler)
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
        } else {
            // SSPRK2: stage = n + dt L(n); n = 0.5 n + 0.5 (stage + dt L(stage)), the
            // average fused into the second update (same operations as the CPU).
            euler(state, q, q, stage_.data(), nullptr, dt, true, true, stream);
            euler(state, stage_.data(), stage_.data(), nullptr, q, dt, true, true, stream);
        }
        launch_boundary_conditions(state, stream);
    }

} // namespace cr_cuda
