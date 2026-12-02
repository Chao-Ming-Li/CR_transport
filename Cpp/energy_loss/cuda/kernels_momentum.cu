// Momentum kernel (CUDA_PORT_CODEX.md step C6). See kernels_momentum.cuh.
#include "kernels_momentum.cuh"

#include <algorithm>
#include <stdexcept>

namespace cr_cuda {

    namespace {

        constexpr int NG = DeviceState::NG;
        constexpr int THREADS = 128;

        // One rigidity line of a spatial cell: element k at p[k * stride].
        struct Line {
            double *p;
            std::size_t stride;
            __device__ double &operator[](int k) const { return p[k * stride]; }
        };

        // Solver::remap. mass is the scratch line.
        __device__ void remap(const MomentumView &t, Line q, Line mass, double shift) {
            if (shift == 0.0) return;
            const int n = t.n;
            const double lo = -static_cast<double>(n), hi = static_cast<double>(n);
            shift = shift < lo ? lo : hi < shift ? hi : shift; // std::clamp
            const int offset = static_cast<int>(floor(shift));
            const double fraction = __dsub_rn(shift, static_cast<double>(offset));
            for (int k = 0; k < n; ++k) mass[k] = __dmul_rn(q[k], t.widths[k]);
            for (int k = 0; k < n; ++k) q[k] = 0.0;
            const bool lower_outflow = t.lower == cr_momentum::Boundary::Outflow;
            const bool upper_outflow = t.upper_boundary == cr_momentum::Boundary::Outflow;
            auto deposit = [&](long long dest, double amount) {
                if (dest < 0 && lower_outflow) return;
                if (dest >= n && upper_outflow) return;
                const int k = static_cast<int>(dest < 0 ? 0 : dest > n - 1 ? n - 1 : dest); // std::clamp
                q[k] = __dadd_rn(q[k], __ddiv_rn(amount, t.widths[k]));
            };
            // 0.5 * fraction * (1 - fraction), as the CPU's left-to-right product.
            const double weight = __dmul_rn(__dmul_rn(0.5, fraction), __dsub_rn(1.0, fraction));
            const double keep = __dsub_rn(1.0, fraction);
            double previous = 0.0, current = mass[0];
            for (int k = 0; k < n; ++k) {
                const double next = k + 1 < n ? mass[k + 1] : 0.0;
                double slope = 0.0;
                if (k > 0 && k + 1 < n) {
                    const double left = __dsub_rn(current, previous);
                    const double right = __dsub_rn(next, current);
                    if ((left > 0 && right > 0) || (left < 0 && right < 0))
                        slope = __dmul_rn(__dmul_rn(2.0, __ddiv_rn(left, __dadd_rn(left, right))), right);
                }
                const double correction = __dmul_rn(weight, slope);
                const long long dest = static_cast<long long>(k) + offset;
                deposit(dest, __dsub_rn(__dmul_rn(keep, current), correction));
                deposit(dest + 1, __dadd_rn(__dmul_rn(fraction, current), correction));
                previous = current;
                current = next;
            }
        }

        // The CN part of Solver::advance: rhs = q + half-step face fluxes, forward
        // elimination fused into the same upward sweep (same values, same order),
        // back substitution into q.
        __device__ void crank_nicolson(const MomentumView &t, Line q, Line rhs) {
            const int n = t.n;
            const double half_dt = __dmul_rn(0.5, t.dt);
            double q_previous = q[0];
            double r = q[0]; // rhs[k-1], before its update from face k
            double eliminated = 0.0; // eliminated rhs[k-2]
            for (int k = 1; k < n; ++k) {
                const double q_k = q[k];
                const double old_flux = __dadd_rn(__dmul_rn(t.left[k], q_previous), __dmul_rn(t.right[k], q_k));
                const double step = __dmul_rn(half_dt, old_flux);
                r = __dsub_rn(r, __ddiv_rn(step, t.widths[k - 1])); // rhs[k-1] is final
                if (k - 1 > 0) r = __dsub_rn(r, __dmul_rn(t.multiplier[k - 1], eliminated));
                rhs[k - 1] = r;
                eliminated = r;
                r = __dadd_rn(q_k, __ddiv_rn(step, t.widths[k])); // rhs[k] = q[k] + ...
                q_previous = q_k;
            }
            if (n - 1 > 0) r = __dsub_rn(r, __dmul_rn(t.multiplier[n - 1], eliminated));
            double x = __dmul_rn(r, t.inverse_pivot[n - 1]);
            q[n - 1] = x;
            for (int k = n - 2; k >= 0; --k) {
                x = __dmul_rn(__dsub_rn(rhs[k], __dmul_rn(t.upper[k], x)), t.inverse_pivot[k]);
                q[k] = x;
            }
        }

        // Thread = spatial cell (s, i, j), j fastest.
        __global__ void momentum_kernel(StateView v, double *scratch, MomentumView t, unsigned total) {
            const unsigned n = blockIdx.x * blockDim.x + threadIdx.x;
            if (n >= total) return;
            const unsigned cells = static_cast<unsigned>(v.nR) * v.nz;
            const unsigned s = n / cells;
            const unsigned r = n - s * cells;
            const int i = static_cast<int>(r / v.nz), j = static_cast<int>(r - i * v.nz);
            const std::size_t offset = s * v.species_stride + static_cast<std::size_t>(i + NG) * v.row + (j + NG);
            const Line q{v.q + offset, v.plane}, work{scratch + offset, v.plane};
            const double shift = t.shifts[r];
            if (!t.has_diffusion) {
                remap(t, q, work, shift);
                return;
            }
            const double half_shift = __dmul_rn(0.5, shift);
            remap(t, q, work, half_shift);
            crank_nicolson(t, q, work);
            remap(t, q, work, half_shift);
        }

    } // namespace

    void launch_momentum(StateView state, double *scratch, MomentumView t, cudaStream_t stream) {
        const std::size_t total = static_cast<std::size_t>(state.species) * state.nR * state.nz;
        if (total == 0 || t.n == 0) return;
        if (total >= (std::size_t{1} << 31))
            throw std::invalid_argument("Momentum state too large for 32-bit kernel indices");
        momentum_kernel<<<static_cast<unsigned>((total + THREADS - 1) / THREADS), THREADS, 0, stream>>>(
            state, scratch, t, static_cast<unsigned>(total));
        CUDA_CHECK_KERNEL();
    }

    void DeviceMomentum::prepare(StateView state) {
        scratch_.allocate(std::max(scratch_.size(), static_cast<std::size_t>(state.species) * state.species_stride));
    }

    void DeviceMomentum::apply(StateView state, cudaStream_t stream) {
        if (state.nR != view_.nR || state.nz != view_.nz || state.nrigidity != view_.n)
            throw std::invalid_argument("Momentum density must match construction grids");
        prepare(state);
        launch_momentum(state, scratch_.data(), view_, stream);
    }

} // namespace cr_cuda
